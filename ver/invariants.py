"""Model-independent properties of the tier-1 scheduler.

The checker sees only (P, A, R, Q) per cycle:
  P = observable state at the start of the cycle (snapshot dict),
  A = the access of the cycle (or None), R = its read data,
  Q = observable state at the start of the next cycle.
It does not call the reference model.  The same checker can run on state that
an RTL testbench dumps, if the dump uses the snapshot keys of sched_model.

Each property has an id (INV-xx).  docs/wp_ver_report.md lists them.
"""

from sched_model import (MASK32, WAIT, END, NCORES, NTASKS_MAX, PENDING, LEASED,
                         DONE, OFF_CORE_ID, OFF_TASK, OFF_DONE, OFF_HEARTBEAT,
                         OFF_NTASKS, OFF_START, OFF_PHASE, OFF_CYCLE, split_token,
                         is_token)

INVARIANTS = {
    "INV-01": "now increments by exactly 1 per cycle; CYCLE returns now",
    "INV-02": "CORE_ID returns the requester; PHASE returns the phase; other reads return 0",
    "INV-03": "started, finished and phase are monotonic; phase steps by +1 only",
    "INV-04": "configuration registers never change after START",
    "INV-05": "at most one LEASED task per core; every LEASED task is in the current phase",
    "INV-06": "a DONE task never changes state or epoch",
    "INV-07": "epoch changes only by +1 (mod 256) and only on a LEASED->PENDING revocation; epoch == revocations mod 256",
    "INV-08": "every state transition has a legal cause (grant, accepted DONE, abandon, expiry, heartbeat)",
    "INV-09": "expiry only when now has passed the deadline; it sets suspect[owner]",
    "INV-10": "no LEASED task remains at the end of a cycle with its deadline passed",
    "INV-11": "a grant returns a well-formed COMMIT token of the current phase for a non-DONE task; owner, epoch, deadline match",
    "INV-12": "barrier: no task of phase k+1 is granted or initialised before all phase-k tasks are DONE",
    "INV-13": "selection: home lowest index first; else steal from max-count core, ring tie-break, highest index",
    "INV-14": "WAIT only when nothing in the current phase is grantable (or before START)",
    "INV-15": "END only after the last phase completes; after the job ends every TASK returns END",
    "INV-16": "a stale DONE changes no task state; it increments the stale counter of the writer",
    "INV-17": "an acceptable DONE always moves the task to DONE (DONE wins over expiry)",
    "INV-18": "HEARTBEAT renews only the writer's own lease to now + LEASE",
    "INV-19": "suspect is set only by expiry of the owner's lease; cleared only by that core's TASK",
    "INV-20": "fencing: the same (task, epoch) is never granted twice without 256 revocations between",
    "INV-21": "counters are monotonic and match the events of the cycle",
    "INV-22": "liveness: with a working core, every task of every phase is DONE exactly once and the job ends",
    "INV-23": "a TASK read before START or after END has no side effect",
}


class Violation(Exception):
    pass


class InvariantChecker:
    def __init__(self, lease, expire_ge=False, strict_token=True, adv_delay=0,
                 stop_on_first=True):
        self.L = lease
        self.expire_ge = expire_ge
        self.strict = strict_token
        self.adv_delay = adv_delay
        self.stop = stop_on_first
        self.violations = []
        self.layout = None            # (sizes, bases, nph) fixed at START
        self.rev = [0] * NTASKS_MAX   # revocations since the task's phase init
        self.issued = {}              # (gid, epoch) -> rev count at issue
        self.end_seen = False
        self.cycles = 0
        self.cov = {}                 # coverage of corner events

    def _cov(self, key):
        self.cov[key] = self.cov.get(key, 0) + 1

    # ---------------------------------------------------------------
    def fail(self, inv, n, msg):
        v = f"{inv} @cycle {n}: {msg}"
        self.violations.append(v)
        if self.stop:
            raise Violation(v)

    def _layout_from(self, cfg):
        sizes, nph = [0] * 4, 0
        while nph < 4 and cfg[nph] != 0:
            nph += 1
        bases, b = [0] * 4, 0
        for k in range(4):
            bases[k] = b
            if k < nph:
                sizes[k] = cfg[k]
                b += cfg[k]
        return sizes, bases, nph

    def _phase_of(self, g):
        sizes, bases, _ = self.layout
        for k in range(4):
            if bases[k] <= g < bases[k] + sizes[k]:
                return k
        return None

    def _rng(self, k):
        sizes, bases, _ = self.layout
        return range(bases[k], bases[k] + sizes[k])

    def _expired(self, n32, dl):
        return n32 >= dl if self.expire_ge else n32 > dl

    # ---------------------------------------------------------------
    def check(self, P, A, Rd, Q):
        self.cycles += 1
        n = P["now"]
        n32 = n & MASK32
        L = self.L
        f = lambda inv, msg: self.fail(inv, n, msg)

        # INV-01
        if Q["now"] != n + 1:
            f("INV-01", f"now {n} -> {Q['now']}")
        # INV-03
        if P["started"] and not Q["started"]:
            f("INV-03", "started fell")
        if P["finished"] and not Q["finished"]:
            f("INV-03", "finished fell")
        if Q["job_done"] != Q["finished"]:
            f("INV-03", "job_done != finished")
        if Q["phase"] < P["phase"] or Q["phase"] > P["phase"] + 1:
            f("INV-03", f"phase {P['phase']} -> {Q['phase']}")

        # INV-04 and layout capture
        cfgkeys = ("cfg_ntasks", "cfg_outbase", "cfg_slotlog2")
        if P["started"]:
            for k in cfgkeys:
                if P[k] != Q[k]:
                    f("INV-04", f"{k} changed after START: {P[k]} -> {Q[k]}")
        just_started = not P["started"] and Q["started"]
        if just_started:
            if not (A and A.we and (A.off & 0xFC) == OFF_START):
                f("INV-03", "started without a START write")
            self.layout = self._layout_from(Q["cfg_ntasks"])
            for g in range(NTASKS_MAX):
                self.rev[g] = 0
            self.issued.clear()
        elif not P["started"] and A and A.we and OFF_NTASKS <= (A.off & 0xFC) < OFF_START:
            off = A.off & 0xFC
            grp, k = (off - OFF_NTASKS) >> 4, (off >> 2) & 3
            exp = list(P[cfgkeys[grp]])
            exp[k] = A.wdata & (0x7F if grp == 0 else MASK32)   # C11
            if tuple(exp) != Q[cfgkeys[grp]]:
                f("INV-04", "configuration write not stored")

        # Reads: INV-01, INV-02
        if A is not None and not A.we:
            off = A.off & 0xFC
            if off == OFF_CORE_ID and Rd != A.core:
                f("INV-02", f"CORE_ID returned {Rd} to core {A.core}")
            elif off == OFF_PHASE and Rd != P["phase"]:
                f("INV-02", f"PHASE returned {Rd}, phase {P['phase']}")
            elif off == OFF_CYCLE and Rd != n32:
                f("INV-01", f"CYCLE returned {Rd}, now {n32}")
            elif off not in (OFF_CORE_ID, OFF_TASK, OFF_PHASE, OFF_CYCLE) and Rd != 0:
                f("INV-02", f"read of offset {off:#x} returned {Rd:#x}")
        if A is not None and A.we and Rd is not None:
            f("INV-02", "write returned data")

        PT, QT = P["tasks"], Q["tasks"]
        PC, QC = P["cnt"], Q["cnt"]

        # INV-21: monotonic counters
        for k in ("grants", "steals", "done_ok", "done_stale"):
            for c in range(NCORES):
                if QC[k][c] < PC[k][c]:
                    f("INV-21", f"{k}[{c}] decreased")
        for k in ("expiries", "false_susp", "abandons"):
            if QC[k] < PC[k]:
                f("INV-21", f"{k} decreased")

        is_task = A is not None and not A.we and (A.off & 0xFC) == OFF_TASK
        is_done = A is not None and A.we and (A.off & 0xFC) == OFF_DONE
        is_hb = A is not None and A.we and (A.off & 0xFC) == OFF_HEARTBEAT
        c = A.core if A is not None else None

        # Before START: nothing but configuration may change.
        if not P["started"]:
            if is_task:
                self._cov("task_before_start")
            if is_task and Rd != WAIT:
                f("INV-23", f"TASK before START returned {Rd:#x}")
            if not just_started and PT != QT:
                f("INV-23", "task table changed before START")
            if P["suspect"] != Q["suspect"]:
                f("INV-23", "suspect changed before START")
            for k in ("grants", "steals", "done_ok", "expiries", "false_susp", "abandons"):
                if PC[k] != QC[k]:
                    f("INV-21", f"{k} changed before START")
            self._check_done_counters(P, Q, is_done, c, accepted=False, f=f)
            if just_started:
                self._check_phase_init(0, Q, f)
                if self.layout[2] == 0 and not Q["finished"]:
                    f("INV-15", "START with PH_NTASKS[0]==0 did not end the job")
            return

        sizes, bases, nph = self.layout
        k = P["phase"]

        # After the end of the job: no change at all except DONE stale counts.
        if P["finished"]:
            if is_task:
                self._cov("task_after_end")
            if is_task and Rd != END:
                f("INV-15", f"TASK after job end returned {Rd:#x}")
            if PT != QT or P["suspect"] != Q["suspect"] or Q["phase"] != k:
                f("INV-23", "state changed after job end")
            for kk in ("grants", "steals", "done_ok", "expiries", "false_susp", "abandons"):
                if PC[kk] != QC[kk]:
                    f("INV-21", f"{kk} changed after job end")
            self._check_done_counters(P, Q, is_done, c, accepted=False, f=f)
            return

        if is_task and Rd == END:
            f("INV-15", "END returned before the job finished")

        cur = self._rng(k)
        # INV-06 / INV-12: tasks outside the current phase do not change,
        # except the initialisation of the next phase.
        phase_adv = Q["phase"] == k + 1
        for g in range(NTASKS_MAX):
            if g in cur:
                continue
            if phase_adv and g in self._rng(k + 1):
                continue
            if PT[g] != QT[g] and self._phase_of(g) is not None:
                f("INV-12", f"task {g} of a non-current phase changed: {PT[g]} -> {QT[g]}")

        # Phase advance / job end: INV-03, INV-12, INV-15
        all_done_q = all(QT[g][0] == DONE for g in cur)
        if phase_adv or (Q["finished"] and not P["finished"]):
            if not all_done_q:
                f("INV-12", f"phase {k} ended with tasks not DONE")
            nxt_exists = k < 3 and sizes[k + 1] != 0
            if phase_adv and not nxt_exists:
                f("INV-15", "advanced to a phase that does not exist")
            if Q["finished"] and nxt_exists:
                f("INV-15", "job ended while a next phase exists")
            if phase_adv and Q["finished"]:
                f("INV-15", "advanced and ended in one cycle")
            if phase_adv:
                self._check_phase_init(k + 1, Q, f)
                self._cov("phase_advance")
            else:
                self._cov("job_end")
        elif all_done_q and self.adv_delay == 0:
            f("INV-12", f"phase {k} complete but not advanced")

        # Pre-watchdog view after an abandon (for selection checks)
        held = [g for g in cur if PT[g][0] == LEASED and PT[g][2] == c] if c is not None else []
        for d in range(NCORES):
            if sum(1 for g in cur if PT[g][0] == LEASED and PT[g][2] == d) > 1:
                f("INV-05", f"core {d} held two leases at cycle start")
        abandon_g = held[0] if (is_task and held) else None

        # DONE acceptability from P (rule text 7.4)
        done_g, done_ok = None, False
        if is_done:
            idx, ep, ph, mode, hi = split_token(A.wdata)
            if (ph == k and idx < sizes[k] and (not self.strict or (mode == 0 and hi == 0))):
                g = bases[k] + idx
                if PT[g][0] == LEASED and PT[g][2] == c and PT[g][1] == ep:
                    done_g, done_ok = g, True
        self._check_done_counters(P, Q, is_done, c, accepted=done_ok, f=f)
        if is_done:
            self._cov("done_accepted" if done_ok else "done_stale")
            if done_ok and self._expired(n32, PT[done_g][3]):
                self._cov("done_wins_in_expiry_cycle")
        if is_hb and held and self._expired(n32, PT[held[0]][3]):
            self._cov("hb_in_expiry_cycle")
        if abandon_g is not None:
            self._cov("abandon")
            if self._expired(n32, PT[abandon_g][3]):
                self._cov("abandon_in_expiry_cycle")

        # Grant decode
        grant_g = None
        if is_task and is_token(Rd):
            idx, ep, ph, mode, hi = split_token(Rd)
            if hi != 0 or mode != 0:
                f("INV-11", f"malformed token {Rd:#x}")
            if ph != k:
                f("INV-12", f"granted phase {ph} while in phase {k}")
            elif idx >= sizes[k]:
                f("INV-11", f"granted index {idx} >= {sizes[k]}")
            else:
                grant_g = bases[k] + idx
                q = QT[grant_g]
                if PT[grant_g][0] == DONE:
                    f("INV-11", f"granted DONE task {grant_g}")
                if q[0] != LEASED or q[2] != c or q[1] != ep or q[3] != (n + L) & MASK32:
                    f("INV-11", f"grant of {grant_g} not recorded: {q}, token ep {ep}")
                if PT[grant_g][0] == LEASED and grant_g != abandon_g:
                    f("INV-11", f"granted task {grant_g} leased by another core")
                # INV-20 fencing
                key = (grant_g, ep)
                r = self.rev[grant_g] + (1 if grant_g == abandon_g else 0)
                if key in self.issued and self.issued[key] == r:
                    f("INV-20", f"token (gid {grant_g}, epoch {ep}) granted twice")
                self.issued[key] = r
                # INV-12 barrier
                for g in range(bases[k]):
                    if PT[g][0] != DONE:
                        f("INV-12", f"grant in phase {k} while task {g} not DONE")
                        break
                self._check_selection(c, k, idx, PT, abandon_g, f)
        if is_task and Rd == WAIT:
            pend = [g for g in cur if PT[g][0] == PENDING or g == abandon_g]
            self._cov("wait")
            if any(QT[g][0] == PENDING and PT[g][0] == LEASED for g in cur):
                self._cov("wait_in_expiry_cycle")
            if pend:
                f("INV-14", f"WAIT while tasks {pend} grantable")
        if is_task and not is_token(Rd) and Rd not in (WAIT, END):
            f("INV-11", f"TASK returned {Rd}")

        # Per-task transitions: INV-06..INV-10, INV-16..INV-18
        expired_owners = set()
        n_expiry = 0
        n_rev = {}
        for g in cur:
            ps, pe, po, pd = PT[g]
            qs, qe, qo, qd = QT[g]
            cause = None
            if ps == DONE:
                if QT[g] != PT[g]:
                    f("INV-06", f"DONE task {g} changed to {QT[g]}")
                continue
            if g == abandon_g:
                # revoked by the requester; maybe re-granted to it
                if qe != (pe + 1) & 0xFF:
                    f("INV-07", f"abandon of {g}: epoch {pe} -> {qe}")
                if qs == LEASED and g != grant_g:
                    f("INV-08", f"abandoned task {g} still LEASED without regrant")
                if qs == DONE:
                    f("INV-08", f"abandoned task {g} became DONE")
                n_rev[g] = 1
                continue
            if g == grant_g:
                if ps != PENDING:
                    f("INV-08", f"granted task {g} was {ps}")
                if qe != pe:
                    f("INV-07", f"grant changed epoch of {g}")
                continue
            if g == done_g:
                if qs != DONE:
                    f("INV-17", f"acceptable DONE of {g} not applied (state {qs})")
                if qe != pe:
                    f("INV-07", f"DONE changed epoch of {g}")
                continue
            if ps == PENDING:
                if QT[g] != PT[g] and not (qs == PENDING and qe == pe):
                    f("INV-08", f"PENDING task {g} changed without a grant: {PT[g]} -> {QT[g]}")
                continue
            # ps == LEASED, not touched by grant/abandon/accepted DONE
            renewed = is_hb and c == po
            eff_dl = (n + L) & MASK32 if renewed else pd
            if qs == DONE:
                f("INV-16", f"task {g} became DONE without an acceptable DONE")
            elif qs == PENDING:
                if not self._expired(n32, eff_dl):
                    f("INV-09", f"task {g} expired early: now {n32}, deadline {eff_dl}")
                if qe != (pe + 1) & 0xFF:
                    f("INV-07", f"expiry of {g}: epoch {pe} -> {qe}")
                if not Q["suspect"][po]:
                    f("INV-09", f"expiry of {g} did not set suspect[{po}]")
                expired_owners.add(po)
                n_expiry += 1
                n_rev[g] = 1
                self._cov("expiry")
            else:  # LEASED -> LEASED
                if qo != po or qe != pe:
                    f("INV-08", f"lease of {g} changed owner/epoch without cause")
                if renewed:
                    if qd != (n + L) & MASK32:
                        f("INV-18", f"HEARTBEAT did not renew {g}: deadline {qd}")
                elif qd != pd:
                    f("INV-18", f"deadline of {g} changed without HEARTBEAT")
                if self._expired(n32, eff_dl):
                    f("INV-10", f"task {g} passed its deadline but stayed LEASED")

        # rev counts and INV-07 epoch == rev mod 256
        for g, v in n_rev.items():
            self.rev[g] += v
        if not phase_adv:
            for g in cur:
                if QT[g][1] != self.rev[g] & 0xFF:
                    f("INV-07", f"task {g} epoch {QT[g][1]} != revocations {self.rev[g]} mod 256")

        # HEARTBEAT effects (INV-18): no other lease touched; checked above.
        # INV-05 on Q
        owners = {}
        for g in range(NTASKS_MAX):
            if QT[g][0] == LEASED and self._phase_of(g) is not None:
                if Q["phase"] != self._phase_of(g):
                    f("INV-05", f"LEASED task {g} outside the current phase")
                if QT[g][2] in owners:
                    f("INV-05", f"core {QT[g][2]} holds tasks {owners[QT[g][2]]} and {g}")
                owners[QT[g][2]] = g
                if self._expired(n32, QT[g][3]) and not phase_adv:
                    f("INV-10", f"task {g} LEASED with passed deadline {QT[g][3]}")

        # INV-19 suspect
        for d in range(NCORES):
            ps, qs = P["suspect"][d], Q["suspect"][d]
            if not ps and qs and d not in expired_owners:
                f("INV-19", f"suspect[{d}] set without an expiry")
            if ps and not qs and not (is_task and c == d):
                f("INV-19", f"suspect[{d}] cleared without a TASK from core {d}")
            if is_task and d == c and qs and d not in expired_owners:
                f("INV-19", f"suspect[{d}] still set after its TASK")
            if d in expired_owners and not qs:
                f("INV-19", f"suspect[{d}] not set after expiry")

        # INV-21 counter deltas
        if QC["expiries"] - PC["expiries"] != n_expiry:
            f("INV-21", f"expiries +{QC['expiries'] - PC['expiries']}, observed {n_expiry}")
        exp_ab = 1 if abandon_g is not None else 0
        if QC["abandons"] - PC["abandons"] != exp_ab:
            f("INV-21", "abandon counter mismatch")
        exp_fs = 1 if (is_task and P["suspect"][c]) else 0
        if exp_fs:
            self._cov("false_suspicion")
        if A is not None and A.we and P["started"] and OFF_NTASKS <= (A.off & 0xFC) <= OFF_START:
            self._cov("config_after_start")
        if QC["false_susp"] - PC["false_susp"] != exp_fs:
            f("INV-21", "false suspicion counter mismatch")
        for d in range(NCORES):
            eg = 1 if (grant_g is not None and d == c) else 0
            if QC["grants"][d] - PC["grants"][d] != eg:
                f("INV-21", f"grants[{d}] mismatch")
            es = 1 if (eg and ((grant_g - bases[k]) & 3) != c) else 0
            if QC["steals"][d] - PC["steals"][d] != es:
                f("INV-21", f"steals[{d}] mismatch")

    # ---------------------------------------------------------------
    def _check_done_counters(self, P, Q, is_done, c, accepted, f):
        PC, QC = P["cnt"], Q["cnt"]
        for d in range(NCORES):
            eo = 1 if (is_done and d == c and accepted) else 0
            es = 1 if (is_done and d == c and not accepted) else 0
            if QC["done_ok"][d] - PC["done_ok"][d] != eo:
                f("INV-16" if not accepted else "INV-17", f"done_ok[{d}] delta wrong")
            if QC["done_stale"][d] - PC["done_stale"][d] != es:
                f("INV-16", f"done_stale[{d}] delta wrong")

    def _check_phase_init(self, k, Q, f):
        for g in self._rng(k):
            if Q["tasks"][g][0] != PENDING or Q["tasks"][g][1] != 0:
                f("INV-12", f"phase {k} task {g} not PENDING/epoch 0 at phase start")
            self.rev[g] = 0

    def _check_selection(self, c, k, idx, PT, abandon_g, f):
        sizes, bases, _ = self.layout
        pend = {h: [] for h in range(NCORES)}
        for i in range(sizes[k]):
            g = bases[k] + i
            if PT[g][0] == PENDING or g == abandon_g:
                pend[i & 3].append(i)
        if pend[c]:
            if idx != min(pend[c]):
                f("INV-13", f"core {c} got {idx}, lowest home PENDING is {min(pend[c])}")
            return
        counts = [len(pend[(c + j) & 3]) for j in (1, 2, 3)]
        best = max(counts)
        self._cov("steal")
        if counts.count(best) > 1:
            self._cov("steal_tie")
            if (c + 1 + counts.index(best)) & 3 != min(
                    (c + 1 + j) & 3 for j in range(3) if counts[j] == best):
                self._cov("steal_tie_ring_differs_from_lowest_id")
        victim = (c + 1 + counts.index(best)) & 3
        if idx not in pend[victim] or idx != max(pend[victim]):
            f("INV-13", f"core {c} stole {idx}; expected {max(pend[victim])} of core {victim}")

    # ---------------------------------------------------------------
    def final(self, Q, expect_complete):
        """INV-22.  Call after the last cycle."""
        n = Q["now"]
        if not expect_complete:
            return
        if not Q["started"] or not Q["finished"]:
            self.fail("INV-22", n, "job did not finish")
            return
        sizes, bases, nph = self.layout
        total = sum(sizes[:nph])
        for g in range(total):
            if Q["tasks"][g][0] != DONE:
                self.fail("INV-22", n, f"task {g} not DONE at end")
        if sum(Q["cnt"]["done_ok"]) != total:
            self.fail("INV-22", n, f"accepted DONEs {sum(Q['cnt']['done_ok'])} != tasks {total}")
