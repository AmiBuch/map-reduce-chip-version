# SPEC-T2: Ring Scheduler (Tier 2)

This document defines the tier 2 protocol. It extends `SPEC.md`. Where this document says nothing, `SPEC.md` applies.

Sections 1 to 11 give the base protocol. Sections 12 and 13 give fixes that the model checker (`ver_t2/`) and RTL traces found necessary. Where sections 12 and 13 disagree with an earlier section, sections 12 and 13 apply.

---

## 1. Goal and limits

Tier 1 has one central scheduler. If it fails, the whole job fails.
Tier 2 replaces it with four queue units (QU0 to QU3), one for each core. No unit has a special role.

The software interface does not change. Software uses the same MMIO map, token format and rules (SPEC §6, §10).

**What stays shared and reliable.** Two small blocks stay shared: the configuration registers and the DONE table (§3).
We assume them reliable, as we assume the RAM reliable. This is a stated limit.
The decision logic (task choice, stealing, failure detection, recovery) is fully distributed.

## 2. Terms

| Term | Definition |
| --- | --- |
| tile | One core and its queue unit. |
| QU | Queue unit. It serves the MMIO accesses of its own core. |
| core crash | The core stops. Its QU continues. |
| tile crash | The core and its QU stop together (crash-stop). |
| successor, `succ(c)` | The next live tile in ring order 0 → 1 → 2 → 3 → 0. |
| predecessor, `pred(c)` | The previous live tile in ring order. |
| OWN | A 64-bit vector in each QU. Bit g is 1 if this QU is responsible for task g (queued or leased to its own core). |
| SHADOW | A 64-bit vector in each QU. It is the last received copy of OWN of its predecessor. |
| spare task | A task in OWN that is not DONE and not leased to the QU's own core. |
| link | A one-way message channel from one QU to another, with a receive FIFO. |
| BEAT | A message that a QU sends at a fixed interval to show that it is alive. |
| sweep | The recovery step that adopts every task of the phase that is not DONE (§9). |

## 3. Shared state

| Block | Content | Access |
| --- | --- | --- |
| CFG | `PH_NTASKS`, `PH_OUTBASE`, `PH_SLOTLOG2`, `START` flag | Written as in SPEC §6 (all cores, idempotent). Read by every QU at every cycle. |
| DONE | 64 bits, one for each global id | Any QU can set a bit. No QU clears a bit during a job. Every QU reads all bits at every cycle. |

If two QUs set DONE bits in one cycle, both bits are set. A QU sees that its set was a duplicate if the bit was already 1 at the start of the cycle.

## 4. State in each QU

| Field | Meaning |
| --- | --- |
| `phase` | Current phase. All QUs compute it from DONE and CFG in the same way (§8). |
| `OWN` | Tasks this QU is responsible for. |
| `LEASE` | The lease of its own core: valid flag, global id, issued token, deadline. At most one. |
| `grant_ctr` | 8-bit counter. It gives the epoch field of each new token. It increments at each grant. |
| `SHADOW` | Copy of OWN of the predecessor. |
| `own_dirty` | 1 if OWN changed since the last SNAPSHOT that this QU sent. |
| `succ`, `pred` | Current successor and predecessor. At reset, `c+1` and `c−1` (mod 4). |
| `adopted` | 4-bit vector of dead tiles whose home tasks this QU takes at each phase start. |
| `steal_state` | IDLE or WAITING (one steal request in flight), with a timer. |
| `sweep_timer` | Counts cycles while the conditions of §9 hold. |
| `watch_timer` | Counts cycles since the last BEAT from the predecessor. |
| `suspect` | Suspect flag of its own core. |

## 5. Links and messages

Each QU has a link to `c+1` and a skip link to `c+2`. It sends on the link to its current `succ`.
Each link carries one message per cycle. The receive FIFO has 4 entries. A message is lost if the receiver is dead.

| Message | Fields | Sent when |
| --- | --- | --- |
| `BEAT` | sender | Every `H` cycles, to `succ`. |
| `SNAPSHOT` | sender, OWN (64 bits) | When `own_dirty` is 1 and the link is free, to `succ`. |
| `STEAL_REQ` | thief | The thief starts a steal, or a QU forwards a request. |
| `STEAL_RESP` | thief, global id or EMPTY | A victim gives a task, or the request came back to the thief. |
| `DEAD` | dead tile id | A QU detects that its predecessor died. It sends the notice forward. |

Message priority on one link: `STEAL_RESP` > `STEAL_REQ` > `DEAD` > `SNAPSHOT` > `BEAT`.

**Liveness rule (R-T2).** Any message that arrives on the link from `pred` resets the receiver's `watch_timer`. A `BEAT` is needed only when the link is otherwise idle.
Reason: with BEAT at the lowest priority, a busy link could delay BEATs. A live tile could then be declared dead. Under R-T2, a busy link is itself a proof of life.

**Order rule (R-T1).** A victim sends the `STEAL_RESP` that carries task g before the SNAPSHOT that no longer contains g.
Both use the same link and the FIFO keeps the order. So the successor either sees g in the old SNAPSHOT, or receives the response that carries g. In both cases g survives a crash of the victim.

## 6. MMIO behaviour of QU c

Accesses from core c go to QU c only. CFG writes and `START` go to the shared CFG block.

### 6.1 TASK read

1. If the job has not started, return `WAIT`.
2. If the job is finished, return `END`.
3. If `LEASE` is valid, revoke it: clear `LEASE`. The task stays in OWN. Count an abandon.
4. If `suspect` is 1, clear it. Count a false suspicion.
5. Remove from OWN every task that is DONE.
6. If OWN has a task of the current phase: take the lowest global id. Grant it. `LEASE` = {g, token, now + LEASE_LEN}. Return the token. Its epoch field is `grant_ctr`.
7. Else return `WAIT`. If `steal_state` is IDLE, start a steal (§7).

### 6.2 DONE write with token t

- Accept only if `LEASE` is valid and t equals the issued token bit for bit (C23).
- If accepted: set DONE[g]. Clear `LEASE`. Clear bit g in OWN. Count a duplicate if DONE[g] was already 1.
- Else count a stale DONE.

### 6.3 HEARTBEAT write

If `LEASE` is valid, set its deadline to now + LEASE_LEN.

### 6.4 CORE_ID, PHASE, CYCLE

As in SPEC §6. `CORE_ID` returns c.

### 6.5 Lease watchdog (core crash)

If `LEASE` is valid and now > deadline: clear `LEASE`, set `suspect`. Count an expiry.
The task stays in OWN as a spare task. Other QUs can steal it.

## 7. Stealing

- The thief sends `STEAL_REQ(thief)` to `succ`. It sets `steal_state` = WAITING and starts a timer.
- A QU that receives `STEAL_REQ(T)` with T ≠ itself:
  - If it has a spare task of the current phase: it takes the spare task with the highest global id. It clears that bit in OWN. It sends `STEAL_RESP(T, g)` to `succ`. Then `own_dirty` = 1 (R-T1).
  - Else it forwards `STEAL_REQ(T)` to `succ`.
- A QU that receives `STEAL_RESP(T, x)` with T ≠ itself forwards it to `succ`.
- The thief that receives `STEAL_RESP(T, g)`: adds g to OWN if DONE[g] is 0, sets `own_dirty` = 1, sets `steal_state` = IDLE.
- The thief that receives its own `STEAL_REQ(T)` back: no tile had a spare task. It sets `steal_state` = IDLE and records "ring empty".
- If the timer passes `STEAL_TIMEOUT`, the thief sets `steal_state` = IDLE. (A crash can lose a request or a response.)

The victim is the first tile after the thief, in ring order, that has a spare task. Tier 1 chooses the tile with the most PENDING tasks. This difference is a direct result of the missing global view. We measure its effect.

## 8. Phases and job end

- Every QU computes `phase_complete` = all DONE bits of the current phase are 1.
- When `phase_complete` is 1 and a next phase exists, every QU moves to the next phase in the same cycle.
  It sets OWN = its home tasks of the new phase (index mod 4 = c), plus the home tasks of each tile in `adopted`. Then `own_dirty` = 1.
- When the last phase completes, the job is finished. TASK returns `END`.

All QUs see the same DONE and CFG. So all QUs change phase in the same cycle without a message.

## 9. Failure detection and recovery

### 9.1 Tile crash: takeover by the successor

- Each QU sends `BEAT` to `succ` every `H` cycles.
- If QU c receives no message from `pred` for `W` cycles (W > H + link delay; rule R-T2), it declares `pred` dead. Let d = `pred`.
  - OWN = OWN | (SHADOW & not DONE & current phase). `own_dirty` = 1. Count a takeover.
  - `adopted` |= {d} and `adopted` |= the `adopted` vector of d (carried in d's SNAPSHOT; see F2).
  - `pred` = the tile before d. SHADOW = 0. Reset `watch_timer`.
  - Send `DEAD(d)` to `succ`.
- A QU that receives `DEAD(d)`:
  - If d = its `succ`: set `succ` = the tile after d (use the skip link). Set `own_dirty` = 1, so the new successor gets a full SNAPSHOT.
  - Else forward `DEAD(d)` to `succ`, unless the notice came back to its sender.

### 9.2 Lost tasks: the sweep

A task can still be lost: for example, a tile crashes after it received a stolen task and before its SNAPSHOT reached its successor.
The sweep recovers every lost task.

- A QU starts its `sweep_timer` when all of these hold: the phase is not complete, OWN has no task of the phase, and its last steal ended "ring empty" or by timeout.
- If the conditions hold for `SWEEP_T` cycles, the QU sweeps: OWN = OWN | (all tasks of the phase) & not DONE. `own_dirty` = 1. Count a sweep.
- A sweep can duplicate a task that a live core is running. A duplicate is safe: tasks are deterministic (R5). The first accepted DONE sets the DONE bit. The second counts as a duplicate.

The sweep is the safety net. The takeover is the fast path. The model checker reports which faults need the sweep.

## 10. Properties to check

| ID | Property |
| --- | --- |
| T-S1 | The job never ends while a task of any phase is not DONE. |
| T-S2 | No QU moves to phase k+1 before all DONE bits of phase k are 1. |
| T-S3 | A DONE that does not match the current lease of its QU never sets a DONE bit. |
| T-S4 | A QU never grants a task whose DONE bit is 1 at the grant cycle. |
| T-L1 | If at least one tile stays live and its core keeps working, the job always finishes. |
| T-L2 | With one tile crash and the sweep turned off, the job always finishes. (We expect this to fail. The checker must show how.) |
| T-L3 | With no crash, the job finishes with no sweep and no duplicate. |

## 11. Parameters

| Name | Meaning | First value |
| --- | --- | --- |
| `LEASE_LEN` | Lease length for own core (from `i_lease_cfg`) | as tier 1 |
| `H` | BEAT interval | 16 cycles |
| `W` | Watch timeout | 64 cycles |
| `STEAL_TIMEOUT` | Give up a steal | 256 cycles |
| `SWEEP_T` | Wait before a sweep | 2 × `LEASE_LEN` |

## 12. Fixes from the model check

The model check of the base protocol (sections 1 to 11) found four faults (C1–C4). Each fix below was checked in the model, alone and together.
With F1–F8, every completed configuration passes T-S1 to T-S4, "a job end is always reachable" (AG EF done) and the fair-cycle check.
T-L2 still fails, as §10 expects: some losses need the sweep.

### 12.1 The faults

| ID | Fault in the base protocol | Property broken |
| --- | --- | --- |
| C1 | A stolen task can pass between idle thieves for ever. A thief receives task g, then gives g to the next STEAL_REQ before its own core asks. No crash is needed. | T-L1, T-L3 |
| C2 | The sweep can never fire. Each new steal resets its guard. | T-L1 |
| C3 | The sweep can fire with no crash. It then causes duplicate runs. | T-L3 |
| C4 | A tile that crashes just after reset or a phase start loses its home tasks. The successor's SHADOW is still empty. | loss that only the sweep recovers |

### 12.2 The fixes

| ID | Rule | Fixes |
| --- | --- | --- |
| F1 | SHADOW starts as the home tasks of `pred` (plus the home tasks of the tiles in `pred`'s `adopted`). This happens at reset and at each phase start. A SNAPSHOT carries the sender's phase. A QU ignores a SNAPSHOT of an older phase. | C4 |
| F2 | A SNAPSHOT also carries the sender's `adopted` vector. At takeover of d, the QU also adopts every tile in d's `adopted` vector. | loss of adopted tasks after a second crash |
| F3 | A QU that knows that tile T is dead drops `STEAL_REQ(T)`. It does not forward `STEAL_RESP(T, g)`: it adds g to its own OWN (if g is not DONE) and sets `own_dirty`. | loss of a task sent to a dead thief |
| F4 | The sweep is armed only after the QU knows at least one dead tile (`KNOWN` is not empty). | C3 |
| F5 | At takeover of d: if `succ` is d, set `succ` to the next live tile after d. (This occurs when only two tiles remain.) | message loss on a 2-tile ring |
| F6 | A QU that already knows d is dead drops a `DEAD(d)` notice instead of forwarding it. | DEAD notices that circle |
| F7 | A thief that receives `STEAL_RESP(T = self, g)` reserves g for its own core: it sets `LEASE` = g with a "reserved" flag and deadline now + LEASE_LEN. A reserved task is not a spare task. At the next TASK read, the QU delivers the reserved task: it returns a new token for g and clears the flag. A reserved lease is not revoked as an abandon (§6.1 step 3 applies only to a delivered lease). The watchdog treats a reserved lease like a delivered one, so a dead core cannot hold it for ever. | C1 |
| F8 | A new steal does not clear the result "ring empty" or "timeout" for the sweep guard. Only a received task or a phase change clears it. | C2 |

### 12.3 New state

| Field | Meaning |
| --- | --- |
| `KNOWN` | 4-bit vector of tiles this QU knows are dead. It sets "the tile before d" and "the tile after d" (§9.1), and it arms the sweep (F4). |
| `LEASE.reserved` | 1 if the lease was made by F7 and not yet delivered to the core. |
| `SHADOW_ADOPTED` | The `adopted` vector from the last SNAPSHOT of `pred` (F2). |

### 12.4 Remaining limits

- The sweep is the only recovery for three loss classes. Example: a tile crashes after it receives a stolen task and before its SNAPSHOT reaches its successor. The sweep makes the job finish, with possible duplicate runs.
- A full receive FIFO stops the sender. The RTL must not drop a message on a full FIFO. It must hold it.
- Double crashes are checked only for small configurations (3 tiles).

## 13. Fixes from the RTL

### 13.1 Fault found in the RTL

**C5.** After a tile crash, F4 arms the sweep. In the sort reduce phase, a task runs about 220 000 cycles, much longer than SWEEP_T (2 × lease = 30 000).
An idle QU then sweeps a task that a live core is still running. A trace of one run showed two duplicate runs of one reduce task.
The output stayed exact and the job time did not change. But two cores did more than 200 000 cycles of useless work each.
Root cause: the sweep cannot tell a lost task from a running one.

### 13.2 Fixes

| ID | Rule | Fixes |
| --- | --- | --- |
| F10 | A global activity pulse is 1 in a cycle with an accepted grant, a DONE write or a HEARTBEAT write at any QU. Every QU resets its sweep timer on it. So a sweep fires only after the chip has been quiet for SWEEP_T cycles. Timing rule: every task writes HEARTBEAT at intervals shorter than SWEEP_T (C36 gives at most G, and SWEEP_T = 2 × lease = 4·G). | C5 |
| F11 | A lease does not expire after the job end. (A late duplicate run otherwise gave one false expiry count.) | counter error |
| R-T3 | A takeover waits until the receive FIFO from the dead predecessor is empty. (The RTL already does this: a message still in that FIFO counts as a sign of life.) | model gap |

The activity pulse is a shared signal, like the DONE table. It is one more item in the shared, reliable part (§1).

### 13.3 Evidence

- The model checks F1–F8 + F10 exhaustively for 3 tiles, in six configurations (0 to 2 crashes, 1 or 2 phases). All safety properties, "a job end is always reachable" and "no fair non-progress loop" hold.
  F10 lowers the duplicate steps after a tile crash by 30 % to 35 %.
- Remaining duplicates come mostly from the takeover, not the sweep. This is the intended price of R-T1: the old SHADOW keeps a task that the victim gave away, so a victim crash cannot lose it. A duplicate is safe under R5.

### 13.4 Known limits

- The links are c+1 and c+2 (§5). They tolerate any one tile crash directly. After two adjacent crashes in a 4-tile ring, a survivor needs a link to c+3 (model loss class K7). Without it, recovery uses the sweep. The RTL has the option `NLINK = 3`. With 4 tiles that is a full mesh; the default stays at 2 links.
- At a phase start, the RTL adopts the home tasks of the whole run of dead tiles before the QU. So a gap of two adjacent dead tiles keeps its home tasks.
