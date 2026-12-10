# SPEC-EXT: Lease-Checked Verification (extension N1 + N2)

This document extends `SPEC.md` (tier 1). The ring (tier 2) is out of scope.

Status: the extension (`rtl/ext/`, `scripts/ext/`) is not finished and not verified. Nothing else in the project uses it.

## 1. Goal

Tier 1 survives cores that stop. It does not detect a core that computes a wrong value (SDC, a "mercurial core").
The extension adds one check at the store hook of the memsys (SPEC §8, C40) and uses idle cores to re-run finished tasks:

- **N2, lease fence.** A store into the output region is allowed only if the storing core holds a valid lease for the slot that contains the address.
- **N1, fingerprint and replica.** Every allowed or suppressed slot store of a lease is folded into a fingerprint of that lease. Idle cores re-run DONE tasks in VERIFY mode. A VERIFY run's slot stores are suppressed, but fingerprinted. The scheduler compares fingerprints, runs a third copy on a mismatch, and gives strikes.

Software does not change. A VERIFY token has mode = 1 (SPEC §6.1). Software runs it like a COMMIT token.

## 2. Terms

| Term | Definition |
| --- | --- |
| COMMIT run | The normal run of a task. Its slot stores reach RAM. |
| VERIFY run | A re-run of a DONE task on a different core. Its slot stores do not reach RAM. |
| VOTE run | A VERIFY run that decides a mismatch. It runs on a third core. |
| fingerprint (fp) | A 32-bit value that summarizes the slot stores of one run, in store order. |
| verified | A task whose VERIFY run gave the same fp as its COMMIT run. |
| disputed | A task whose VERIFY fp differed from its COMMIT fp, and no vote has ended yet. |
| strike | A count against a core that lost a vote. |
| quarantined | A core with strikes ≥ `Q`. It gets `END` on its next TASK read. |
| output region | RAM byte addresses `0x2_0000`–`0x3_FFFF` (SPEC §3). Bit 31 is ignored. |

## 3. Parameters (Verilog parameters of the scheduler; testbench overrides)

| Name | Values | Default | Meaning |
| --- | --- | --- | --- |
| `VPOL` | 0 OFF, 1 OPP, 2 OPP_WAIT, 3 FULL | 0 | Verification policy (§6). |
| `FENCE_EN` | 0, 1 | 0 | N2 lease fence (§4). |
| `SAMPLE_S` | 0, or S ≥ 2 | 0 | Forced sample: every S-th grant is a VERIFY grant if a candidate exists, even when COMMIT work is PENDING. 0 = never. |
| `Q` | ≥ 1 | 2 | Strikes before quarantine. |
| `STEAL_EN` | 0, 1 | 1 | 0 = a core takes only home tasks. |

**Equivalence rule.** With `VPOL = 0`, `FENCE_EN = 0`, `SAMPLE_S = 0`, `STEAL_EN = 1`, the new scheduler must be cycle-identical to `rtl/mc/mc_sched.v`: same read data every cycle, same counters, same job cycles. The check uses the tier 1 test vectors (`ver/run_vec.py` against the new file) and system runs against `tb_mc`.

## 4. Store check (N2) and fingerprint fold (N1)

For each store at the hook (core c, address a, data d), with `a' = a & 0x7FFF_FFFF`:

1. If `a'` is not in the output region: allow. No other action.
2. Let L be the current lease of core c (valid, global id g, mode). Let slot(g) = `[PH_OUTBASE[phase(g)] + (index(g) << PH_SLOTLOG2[phase(g)]), + (1 << PH_SLOTLOG2[phase(g)]))`.
3. If `FENCE_EN = 1` and (no valid L, or `a'` not in slot(g)): block the store (`allow = 0`). Count a fence drop for core c. Do not fold.
4. Else, if L is valid and `a'` is in slot(g): fold `fp[c] = rotl(fp[c], 5) ^ d ^ {off, off}` where `off` is the 16-bit word offset of `a'` in slot(g). Allow if mode = COMMIT. Block if mode = VERIFY (a VERIFY run never writes RAM, also when `FENCE_EN = 0`).
5. Else (`FENCE_EN = 0`, store outside the leased slot): allow. No fold. (Tier 1 behaviour.)

`fp[c]` is set to `32'h811C_9DC5` at each grant to core c. MMIO stores are never blocked (C40).

## 5. Task state additions

Per global id g: `committer` (2 bits), `fp_commit` (32 bits), `verified`, `disputed`, `in_verify` (a VERIFY or VOTE lease exists), `verifier` (2 bits), `fp_verify` (32 bits).
Per core: `strikes`, `quarantined`. Global counters: verify grants, vote grants, verified, mismatches, votes decided, outvoted committers, outvoted verifiers, unresolved (three different fps), fence drops per core, re-commits.

## 6. Policies

**Candidates for a VERIFY grant to core c:** DONE tasks of any started phase with `verified = 0`, `in_verify = 0`, `disputed = 0`, `committer ≠ c`. **Vote candidates** for core c: disputed tasks with no vote lease, `committer ≠ c`, `verifier ≠ c`. Votes have priority over plain VERIFY grants. Among candidates, take the lowest global id whose committer is the next core in a round-robin pointer over committers (so each core's work gets checked in turn); if none, the lowest global id.

**TASK read by core c (after SPEC §7.3 steps 1–4):**
- If c is quarantined: return `END`.
- If `SAMPLE_S ≥ 2`, the grant counter is a multiple of S, `VPOL ≠ 0` and a vote or verify candidate exists: grant VERIFY.
- Else if a COMMIT task is PENDING (tier 1 choice, with `STEAL_EN`): grant COMMIT.
- Else if `VPOL ≠ 0` and a vote or verify candidate exists: grant VERIFY (mode 1).
- Else `WAIT`.

**DONE of a VERIFY lease** (token must match, C23):
- First VERIFY: equal fp → `verified = 1`. Different → `disputed = 1`, store `fp_verify`, `verifier = c`, count a mismatch.
- VOTE: if vote fp = `fp_commit`: verifier gets a strike; `verified = 1`, `disputed = 0`. If vote fp = `fp_verify`: committer gets a strike; the task returns to PENDING in COMMIT mode with a new epoch (`committer` must be a different core: the grant skips the old committer if another live core asks; count a re-commit); `disputed = 0`. If all three differ: count unresolved; `disputed = 0`, `verified = 0` (no strike).
- A VERIFY DONE never changes the DONE bit of the task and never changes the phase.

**Expiry of a VERIFY lease:** clear `in_verify`. No re-queue, no suspect flag. A VERIFY DONE after the job end is stale (C25).

**Barrier and job end:**
- `VPOL = 1` (OPP): the phase advances when all COMMIT runs are DONE and no task of the phase is waiting for a re-commit. Verification of older phases continues in later idle time.
- `VPOL = 2` (OPP_WAIT): as OPP, and the phase also waits until no VERIFY or VOTE lease of the phase is in flight and no task of the phase is disputed. No new plain VERIFY of the phase starts after its last COMMIT DONE.
- `VPOL = 3` (FULL): the phase advances only when every task of the phase is verified (two matching runs). The job ends only after the last phase is fully verified.
- For OPP and OPP_WAIT, the job end waits for in-flight VERIFY and VOTE leases, so the last phase (the reduce phase) can be checked.

**Quarantine:** when `strikes[c] ≥ Q`, set `quarantined[c]`, unless c is the last core that is not quarantined and not suspected dead.

## 7. Fault injection (testbench only)

- **SDC (mercurial core).** Plusargs `+sdc_core=<c> +sdc_rate=<per-mille> +sdc_bit=<b> +sdc_seed=<s>`. A shadow ALU in the testbench recomputes core c's ALU result from the same inputs. A `force` on the real ALU output flips bit b when a deterministic hash of (operands, opcode, seed) is below the rate. The trigger depends on data, as real mercurial faults do (Hochschild 2021). The core RTL does not change.
- **Trap as crash.** Plusarg `+trap_is_crash=1`: a core that retires a trap is stopped (ce = 0) and the run continues. An SDC can send a core into a trap.
- Existing faults stay: `+kill`, `+slow`.

## 8. Limits

- The scheduler, memsys, fingerprint unit and RAM are trusted.
- A 32-bit fingerprint can alias. A fault that does not change any slot store is not detected (it is also harmless to the output).
- An SDC can corrupt a store address or control flow; N2 and trap-as-crash handle some of these, not all (an SDC can also hang a core in a loop with heartbeats; then only the lease of a run without heartbeats expires).
- With 4 cores, a vote needs 3 healthy cores. After one quarantine, a second bad core cannot be voted out.
