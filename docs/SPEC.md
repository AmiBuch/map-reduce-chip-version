# SPEC: Fault-Tolerant 4-Core MapReduce System

This document specifies the four-core system and the tier 1 (central) scheduler.
`SPEC_T2.md` (ring scheduler) and `SPEC_EXT.md` (verification extension) extend it.

Sections 13 to 15 make earlier sections exact. If a clarification and an earlier section disagree, the clarification applies.

---

## 1. Terms

| Term | Definition |
| --- | --- |
| core | One copy of the Project 7 hart, with its own I-cache and D-cache. |
| memsys | The shared memory system: port adapters, arbiters, RAMs and the MMIO decoder. |
| scheduler | The MMIO device that gives tasks to cores and tracks their state. |
| job | One complete MapReduce program run, for example word count. |
| phase | A set of tasks. Phase k+1 starts only after phase k is complete. |
| barrier | The rule that stops phase k+1 until phase k is complete. |
| task | One unit of work in a phase. A task has a phase number and an index. |
| global id | The task number in the scheduler table. It is the sum of earlier phase sizes plus the index. |
| lease | The right of one core to run one task until a deadline. |
| epoch | An 8-bit counter for each task. It increments each time the scheduler revokes a lease. |
| token | The 32-bit word that TASK returns and DONE receives. |
| home core | The core whose queue holds a task at the start of a phase. |
| steal | A grant of a task from the queue of a different core. |
| slot | The fixed-size output area of one task. |
| scratch | The private memory area of one core. It holds the stack. |
| uncached alias | An address with bit 31 set. It reaches RAM without the D-cache. |
| crash | A fault that stops the core clock for ever (crash-stop). |
| straggler | A fault that runs the core clock at a fraction of the normal rate. |
| SDC | Silent data corruption. The core computes a wrong value and gives no trap. |
| stale DONE | A DONE whose epoch, owner or state does not match the task table. |
| ce | Clock enable of one core. The core clock is `clk & ce`. |

## 2. System overview

- Four cores run the same program from address 0.
- Each core has a private I-cache and D-cache (Project 7 design, 1 KB each).
- The memsys connects 4 I-ports to one instruction RAM.
- The memsys connects 4 D-ports to one data RAM and to the scheduler.
- Software talks to the scheduler only with `lw` and `sw`.
- There are no new instructions, no CSRs and no atomic instructions.

## 3. Data address map

| Address range | Size | Use | Access rule |
| --- | --- | --- | --- |
| `0x0000_0000`–`0x0000_7FFF` | 32 KB | program image (text, rodata) | cached, read only |
| `0x0000_8000`–`0x0000_FFFF` | 32 KB | scratch: core c owns `0x8000 + c*0x2000` to `+0x1FFF` | cached, private |
| `0x0001_0000`–`0x0001_FFFF` | 64 KB | input region | cached, read only |
| `0x0002_0000`–`0x0003_FFFF` | 128 KB | output region (slots) | uncached alias only |
| `0x8000_0000` + a | — | uncached alias of RAM address a | bypasses the D-cache |
| `0xC000_0000`–`0xC000_00FF` | 256 B | scheduler MMIO | uncached |

Decode rule in the memsys:

- If `addr[31:30] == 2'b11`, the access goes to the scheduler. The offset is `addr[7:0]`.
- Else the access goes to the data RAM. The RAM word index is `addr[17:2]`.
- Bit 31 has no effect on the RAM index. It only tells the D-cache to bypass.
- If `addr[29:18] != 0` on a RAM access, the simulation prints `ERROR: wild address` and continues.

Instruction RAM: 32 KB at `0x0000_0000`. It holds the same program image.

## 4. Changed core (`rtl/core/`)

The multicore uses a copy of `Project7/*.v`. The original files stay unchanged.
The copy adds one parameter, `UNCACHED_EN`, to `cache` and `hart`. The default is 0.

When `UNCACHED_EN == 0`, the copy must behave exactly like the original.
"Exactly" means: the same retire trace and the same cycle count on every test.

When `UNCACHED_EN == 1`, a D-cache request with `addr[31] == 1` is uncached:

- **Uncached load.** The cache waits until its write FIFO is empty. It sends one word read to the memory port, with the full address. It keeps `o_busy` high until the response arrives. It returns the response word on the cycle that `o_busy` falls. It does not allocate a line. It does not change tags, valid bits, data or NMRU state.
- **Uncached store.** The cache sends `i_req_wdata` as one word write through its write FIFO. Order with earlier stores stays the same. It does not change tags, valid bits, data or NMRU state.
- **Store size.** Software must use `sw` for uncached stores. The memory port always writes 4 bytes.
- The I-cache always uses `UNCACHED_EN == 0`.

## 5. Memory port timing (same as Project 7)

Each core port uses the Project 7 interface: `ready`, `addr`, `ren`, `wen`, `wdata`, `valid`, `rdata`.

- A request is accepted on a core clock edge where `ready && (ren || wen)`.
- Read responses return in request order. `valid` is high for one core clock edge per response.
- Writes return no response.
- Latency is not fixed. The core must not assume a latency.

## 6. Scheduler MMIO map

Offsets are from `0xC000_0000`. All accesses are 32-bit `lw` or `sw`.

| Offset | Name | Access | Function |
| --- | --- | --- | --- |
| `0x00` | `CORE_ID` | R | Returns the number of the requesting core, 0 to 3. |
| `0x04` | `TASK` | R | Requests a task. Returns a token, `WAIT` or `END`. The read has side effects. |
| `0x08` | `DONE` | W | Reports that the task in the written token is complete. |
| `0x0C` | `HEARTBEAT` | W | Renews the lease of the writer's current task. The data has no effect. |
| `0x10 + 4k` | `PH_NTASKS[k]` | W | Number of tasks in phase k, k = 0..3. Zero means "no phase". Total is at most 64. |
| `0x20 + 4k` | `PH_OUTBASE[k]` | W | RAM byte address of slot 0 of phase k. Bit 31 is clear. |
| `0x30 + 4k` | `PH_SLOTLOG2[k]` | W | log2 of the slot size in bytes. |
| `0x40` | `START` | W | Ends configuration. The first write starts the job. |
| `0x44` | `PHASE` | R | Returns the current phase number. For debug only. |
| `0x48` | `CYCLE` | R | Returns a free-running 32-bit cycle counter. |

- A read of a write-only register returns 0.
- The scheduler ignores configuration writes after `START`.
- All cores write the same configuration. The writes are idempotent. So no single core must survive the start.

### 6.1 Token format

| Bits | Field | Meaning |
| --- | --- | --- |
| `[7:0]` | index | Task index within its phase. |
| `[15:8]` | epoch | Epoch of the lease. |
| `[17:16]` | phase | Phase number. |
| `[19:18]` | mode | 0 = COMMIT. 1 = VERIFY. 2 and 3 are reserved. |
| `[31:20]` | zero | Always 0 in a token. |

Special values: `WAIT = 0xFFFF_FFFE`, `END = 0xFFFF_FFFF`.

Software must run a VERIFY task exactly like a COMMIT task. Only the hardware treats them differently.

## 7. Scheduler behaviour (tier 1)

### 7.1 State

- A task table holds up to 64 tasks, indexed by global id.
- Each task has: state (PENDING, LEASED or DONE), epoch (8 bits), owner (2 bits), deadline (32 bits).
- A global 32-bit cycle counter `now` increments each clock.
- `LEASE` is the lease length in cycles. Its reset value is the parameter `LEASE_DEFAULT`.
- Each core has a `suspect` flag. Reset clears it.

### 7.2 Phase start

- After `START`, the current phase is 0.
- At the start of a phase, all its tasks are PENDING and their epochs are 0.
- The home core of task index i is `i mod 4` (that is, `i[1:0]`).

### 7.3 TASK read by core c

The scheduler processes the steps in this order:

1. If the job has not started, return `WAIT`.
2. If the job is finished, return `END`.
3. If core c holds a LEASED task, revoke that lease first. (Set it to PENDING and increment its epoch.) Count an "abandon" event. Correct software never causes this.
4. If `suspect[c]` is set, clear it. Count a "false suspicion" event. A request is proof that the core is alive.
5. Select a task from the current phase:
   - First choice: the PENDING task with the lowest index whose home core is c.
   - Second choice (steal): find the other core with the most PENDING home tasks. A tie goes to the first core after c in ring order (c+1, c+2, c+3). Take its PENDING task with the highest index.
   - If no task is PENDING, return `WAIT`.
6. Grant the task: state = LEASED, owner = c, deadline = now + LEASE. Return the token with mode = COMMIT.

### 7.4 DONE write by core c with token t

- Compute the global id from the phase and index in t.
- Accept the DONE only if all are true: the task phase is the current phase, state is LEASED, owner is c, and epoch equals the token epoch.
- If accepted: state = DONE.
- Else: drop it and count a "stale DONE" event.

### 7.5 Watchdog

- Each cycle, the watchdog checks every LEASED task.
- If `now` has passed the deadline, the lease expires:
  state = PENDING, epoch = epoch + 1, `suspect[owner] = 1`. Count an "expiry" event.
- If a DONE is accepted for a task in the same cycle, the DONE wins. No expiry occurs.

### 7.6 HEARTBEAT write by core c

- If core c holds a LEASED task, set its deadline to now + LEASE.

### 7.7 Phase advance and job end

- When every task of the current phase is DONE, the phase is complete.
- If the next phase exists (`PH_NTASKS[k+1] != 0` and k < 3), the scheduler starts it.
- Else the job is finished. The scheduler raises `o_job_done`.

### 7.8 Event counters (simulation only)

Per core: grants, steals, accepted DONEs, stale DONEs.
Global: expiries, false suspicions, abandons, the cycle of each phase change, the cycle of job end.
The testbench prints them at the end.

## 8. Memsys behaviour

- Each core port has an adapter with a request FIFO (depth 2) and a response FIFO (depth 8).
- Port `ready` is "request FIFO is not full". It comes only from registers.
  So no combinational path goes from `ren`/`wen` to `ready`.
- The adapter samples a request only on a cycle where the core's `ce` is 1.
- The adapter shows `valid` while its response FIFO is not empty. It pops one response on each cycle where `ce` is 1.
- A round-robin arbiter sends at most one request per cycle to each RAM.
- Each RAM has latency `MEM_LATENCY` (default 4) and initiation interval `MEM_INTERVAL` (default 1).
- RAM reads and writes take effect in grant order.
- An MMIO access to the scheduler happens at grant time. A read result then moves through the same latency pipeline. So responses stay in grant order.
- The memsys gives the scheduler a store hook at grant time: core, address, data. In tier 1 the hook always allows the store.

## 9. Fault injection (testbench only)

- **Crash:** `ce[c]` becomes 0 for ever at a chosen cycle.
- **Straggler:** `ce[c]` is 1 on one cycle out of every D cycles.
- **SDC:** a shadow ALU in the testbench recomputes the ALU result of a chosen core. A `force` flips a chosen bit of the real ALU output when a chosen condition is true. The core RTL does not change.
- `ce` changes only at the negative clock edge.

## 10. Software rules

| Rule | Text |
| --- | --- |
| R1 | A task reads only: the image, the input region, its own scratch, and slots of earlier phases. |
| R2 | A task writes only its own scratch and its own slot. |
| R3 | A task writes its slot through the uncached alias, with `sw` only. |
| R4 | A task never reads its own slot. A slot is write-only for its task. |
| R5 | A task output is a pure function of the input. Each run writes every checked word of its slot. |
| R6 | Reduce tasks read earlier slots through the uncached alias. |
| R7 | There are no mutable globals. `.data`, `.sdata`, `.bss` and `.sbss` must be empty. |
| R8 | The code uses RV32I only: no `mul`/`div`, no libgcc calls, no CSR, no atomics. |
| R9 | `crt0` sets `sp = 0x8000 + (CORE_ID + 1) * 0x2000`. It does not clear `.bss`. |
| R10 | The worker loop: write config, write `START`, then loop on TASK. On `END`, return, then `ebreak`. |

Reason for R4: a VERIFY run (later tiers) suppresses stores to the slot. A task that reads its own slot would then see wrong data.

## 11. File formats

- `program.mem`: one 32-bit word per line, hex, word address order from address 0. Load with `$readmemh` into a word array.
- `input.mem`: the same format. The testbench loads it at RAM word index `0x4000` (byte `0x1_0000`).
- `out.mem`: the testbench writes the output region (`0x2_0000`–`0x3_FFFF`), one word per line.
- `golden.mem` (per job): the expected output words, in the format `<hex byte address> <hex word>` per line. Only listed words are checked.

## 12. Directory layout

| Directory | Content |
| --- | --- |
| `docs/` | specifications |
| `rtl/core/` | changed copy of the Project 7 core |
| `rtl/mc/` | memsys, scheduler, `mc_top` |
| `tb/` | unit and system testbenches |
| `sw/` | crt0, linker script, workloads, Makefile |
| `ref/` | input generators, golden models, ISS |
| `ver/` | reference model of the tier 1 scheduler and its test vectors |
| `scripts/` | build, regression and campaign scripts |
| `results/` | raw and summarized measurements |

## 13. Clarifications: timing, configuration, access, state

### 13.1 Time and order in one cycle

| ID | Rule |
| --- | --- |
| C1 | `now` is 0 in the first cycle after reset. It counts main-clock cycles from reset, not from `START`. An access in cycle t sees `now = t`. `CYCLE` returns `now` of the grant cycle. |
| C2 | A lease expires when `now > deadline` (strict). A grant in cycle g is valid in cycles g to g + LEASE. It expires in cycle g + LEASE + 1. |
| C3 | Read data and all side effects of an MMIO access happen in the grant cycle. The memsys adds the read latency after that. |
| C4 | In one cycle, the access acts first. Then the watchdog acts on the result. So an accepted DONE, a HEARTBEAT and an abandon each win over an expiry in the same cycle. An abandon in the expiry cycle gives one epoch step. It sets no suspect flag and counts no expiry. |
| C5 | A task that expires in cycle t becomes PENDING at the end of cycle t. A grant can take it from cycle t + 1. |
| C6 | The DONE that completes a phase starts the next phase at the end of its cycle. A TASK or PHASE read in the next cycle sees the new phase. |
| C7 | The watchdog checks all LEASED tasks in parallel, every cycle. Expiry timing is exact. |
| C8 | The scheduler runs on the main clock. It has no clock enable. |

### 13.2 Configuration

| ID | Rule |
| --- | --- |
| C9 | If `PH_NTASKS[0] = 0` at `START`, the job ends in the `START` cycle. TASK returns `END` after that. |
| C10 | The job has phases 0 to k−1, where k is the first phase with `PH_NTASKS = 0`. Later phases are ignored. Global ids count only phases 0 to k−1. |
| C11 | `PH_NTASKS[k]` is a 7-bit field (bits 6:0). The scheduler ignores bits 31:7. A total above 64 is a software error. The hardware behaviour is then undefined. |
| C12 | Before `START`, the last write to a configuration register wins. |
| C13 | The data of a `START` write has no effect. A second `START` has no effect. The first `START` uses the register values of that cycle. |
| C14 | The lease length `LEASE` comes from the static input `i_lease_cfg[31:0]`. It has no MMIO register. It does not change during a run. |

### 13.3 Register access

| ID | Rule |
| --- | --- |
| C15 | A read of an unmapped offset returns 0. A write to a read-only register or to an unmapped offset has no effect. |
| C16 | The scheduler decodes the offset from `addr[7:2]`. |
| C17 | `PHASE` returns 0 before `START`. After the job ends, it returns the number of the last phase. |
| C18 | `o_job_done` is a register. It is 1 from the cycle after the last accepted DONE, until reset. In case C9 it is 1 from the cycle after `START`. |

### 13.4 TASK

| ID | Rule |
| --- | --- |
| C19 | A TASK read before `START` or after the job end has no side effect. It changes no abandon, suspect flag or counter. |
| C20 | After an abandon (step 3 of §7.3), the same request can grant the abandoned task again, with its new epoch. |
| C21 | The home core is the phase-local index mod 4, not the global id mod 4. |
| C22 | Steal counts include only PENDING tasks of the current phase. If all counts are 0, TASK returns `WAIT`. |

### 13.5 DONE

| ID | Rule |
| --- | --- |
| C23 | A DONE is accepted only if the written word equals the token that the scheduler issued for the current lease, bit for bit. So a nonzero mode in tier 1, or any set bit in 31:20, makes the DONE stale. |
| C24 | A DONE whose index is at or above `PH_NTASKS` of its phase is stale. |
| C25 | A DONE before `START` or after the job end is stale. It counts against the writer. |
| C26 | The epoch is 8 bits and wraps after 256 revocations of one task. This is a known limit of tier 1. |

### 13.6 Watchdog and HEARTBEAT

| ID | Rule |
| --- | --- |
| C27 | `now` and the deadlines are 32 bits. Runs must stay below 2^31 cycles. This is a known limit. |
| C28 | A HEARTBEAT cannot meet a lease of an old phase. A phase ends only when all its tasks are DONE. |
| C29 | A HEARTBEAT from a core with no lease has no effect and changes no counter. |
| C30 | Setting a suspect flag that is already 1 leaves it at 1. In tier 1 the flag does not change task selection. |

### 13.7 State and counters

| ID | Rule |
| --- | --- |
| C31 | A core holds at most one LEASED task. |
| C32 | Owner and deadline of a PENDING or DONE task have no meaning. Entries of a phase that has not started have no meaning. Tests compare them only where they have meaning. |
| C33 | Grants include steals. A steal is a grant to a core that is not the home core. Stale DONEs count per writer. An abandon is not an expiry and sets no suspect flag. A phase-change cycle and the job-end cycle are `now` of the cycle with the completing DONE. The `START` cycle is recorded separately. |

## 14. Clarifications: software and testbench

| ID | Rule |
| --- | --- |
| C34 | The testbench loads `program.mem` into the instruction RAM and into the data RAM, both at address 0. Software reads its configuration table from `.rodata` with `lw`. |
| C35 | Before reset ends, the testbench fills every word of the output region (`0x2_0000`–`0x3_FFFF`) with `0xDEADBEEF`. So a slot word that a task does not write cannot match a golden zero. |
| C36 | Software writes `HEARTBEAT` at fixed points in long loops. The interval is about 2 000 to 5 000 instructions. So the lease length does not depend on the task length. |
| C37 | After a `WAIT`, software runs a fixed delay of 64 loop steps with no memory access. Then it reads `TASK` again. |

## 15. Clarifications: memory system

| ID | Rule |
| --- | --- |
| C38 | `MEM_LATENCY` counts from the grant to the read response at the port adapter. The request FIFO adds one cycle. So an idle core sees a load latency of `MEM_LATENCY + 1`. |
| C39 | On the I-side, an address with any of bits 29:15 set is wild. |
| C40 | The store hook sees every granted store, to RAM and to MMIO. `allow = 0` blocks only RAM stores. MMIO stores always reach the scheduler, so a DONE is never blocked. |
| C41 | A port of a crashed core keeps up to 8 responses. Later responses are dropped and counted. |
| C42 | `ce` is 1 during reset. A kill takes effect only after reset ends. |
| C43 | The RAM supports byte masks. The cores always write 4 bytes. |
| C44 | `LEASE_DEFAULT` is only the testbench default for `i_lease_cfg`. C14 applies. |
| C45 | All deadlines are distinct, because at most one grant or HEARTBEAT happens per cycle. So at most one lease expires per cycle. Kill cycles count from reset release, the same origin as `now`. |
| C46 | Epoch wrap is not handled. C26 applies. |
