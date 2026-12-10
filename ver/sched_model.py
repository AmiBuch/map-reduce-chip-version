"""Cycle-level reference model of the tier-1 scheduler (SPEC sections 6 and 7).

Written by WP-VER from docs/SPEC.md and docs/DECISIONS.md only.

Cycle semantics (the numbers refer to the ambiguity list in docs/wp_ver_report.md):

  * Cycle t is the t-th clock after reset, t = 0, 1, 2, ...  `now` == t during
    cycle t (A1).  CYCLE reads return `now` of the grant cycle.
  * One cycle = step(access):
      1. The access (if any) acts on the state at the start of the cycle, with
         now = t.  Reads return their data in this step (A3).
      2. The watchdog acts on the state *after* the access (A4):
         every LEASED task with now > deadline expires (strict '>', A2).
         Consequences: an accepted DONE, a HEARTBEAT renewal or an abandon in
         the same cycle all win over expiry; a task that expires in cycle t
         becomes grantable in cycle t+1, never in cycle t (A5).
      3. Phase advance: if every task of the current phase is DONE, the next
         phase starts (or the job ends) at the end of this cycle (A6).  A
         TASK read in cycle t+1 sees the new phase.
      4. now += 1.
  * deadline = (now + LEASE) mod 2^32; the comparison is unsigned 32-bit (A11).
  * Grant at cycle g -> lease is valid in cycles g .. g+LEASE; it expires in
    cycle g+LEASE+1; a DONE in cycle g+LEASE+1 is still accepted.

Optional alternative semantics (class Semantics) exist only so that phase 2
can test a documented alternative resolution; the defaults are the proposed
resolutions.  `bugs` injects deliberate faults for the self-test.
"""

from dataclasses import dataclass

MASK32 = 0xFFFFFFFF
WAIT = 0xFFFFFFFE
END = 0xFFFFFFFF
NCORES = 4
NTASKS_MAX = 64
NPHASES_MAX = 4

PENDING, LEASED, DONE = 0, 1, 2
STATE_NAME = {PENDING: "PENDING", LEASED: "LEASED", DONE: "DONE"}

# MMIO offsets (SPEC section 6)
OFF_CORE_ID = 0x00
OFF_TASK = 0x04
OFF_DONE = 0x08
OFF_HEARTBEAT = 0x0C
OFF_NTASKS = 0x10      # + 4k
OFF_OUTBASE = 0x20     # + 4k
OFF_SLOTLOG2 = 0x30    # + 4k
OFF_START = 0x40
OFF_PHASE = 0x44
OFF_CYCLE = 0x48

MODE_COMMIT = 0
MODE_VERIFY = 1


@dataclass(frozen=True)
class Access:
    core: int
    we: bool
    off: int
    wdata: int = 0

    def __str__(self):
        if self.we:
            return f"c{self.core} W {self.off:02x} {self.wdata:08x}"
        return f"c{self.core} R {self.off:02x}"


def R(core, off):
    return Access(core, False, off, 0)


def W(core, off, data):
    return Access(core, True, off, data & MASK32)


def make_token(phase, index, epoch, mode=MODE_COMMIT):
    return ((index & 0xFF) | ((epoch & 0xFF) << 8) | ((phase & 3) << 16)
            | ((mode & 3) << 18))


def split_token(t):
    """-> (index, epoch, phase, mode, hi) with hi = bits [31:20]."""
    return (t & 0xFF, (t >> 8) & 0xFF, (t >> 16) & 3, (t >> 18) & 3,
            (t >> 20) & 0xFFF)


def is_token(v):
    return v is not None and v not in (WAIT, END)


class ConfigError(Exception):
    """The configuration at START violates SPEC 6 (total > 64)."""


@dataclass
class Semantics:
    expire_ge: bool = False     # A2 alternative: expire when now >= deadline
    strict_token: bool = True   # A13: DONE with mode != 0 or bits[31:20] != 0 is stale
    adv_delay: int = 0          # A6 alternative: extra cycles before phase advance


class SchedModel:
    def __init__(self, lease, sem=None, bugs=()):
        if lease < 1:
            raise ValueError("LEASE must be >= 1")
        self.L = lease
        self.sem = sem or Semantics()
        self.bugs = frozenset(bugs)
        self.reset()

    # ------------------------------------------------------------ state
    def reset(self):
        self.now = 0
        self.cfg_ntasks = [0] * 4
        self.cfg_outbase = [0] * 4
        self.cfg_slotlog2 = [0] * 4
        self.started = False
        self.finished = False
        self.phase = 0
        self.nph = 0                 # number of phases, fixed at START
        self.bases = [0] * 4         # global id of index 0, per phase
        self.sizes = [0] * 4
        self.st = [PENDING] * NTASKS_MAX
        self.ep = [0] * NTASKS_MAX
        self.own = [0] * NTASKS_MAX
        self.dl = [0] * NTASKS_MAX
        self.suspect = [0] * NCORES
        self.adv_wait = None
        # counters (SPEC 7.8)
        self.c_grants = [0] * NCORES
        self.c_steals = [0] * NCORES
        self.c_done_ok = [0] * NCORES
        self.c_done_stale = [0] * NCORES
        self.c_expiries = 0
        self.c_false_susp = 0
        self.c_abandons = 0
        self.start_cycle = None
        self.phase_cycles = []       # cycle of each phase change k -> k+1
        self.end_cycle = None

    def snapshot(self):
        """Observable state at the start of the next cycle (implementation-neutral)."""
        return {
            "now": self.now,
            "started": self.started,
            "finished": self.finished,
            "job_done": self.finished,
            "phase": self.phase,
            "cfg_ntasks": tuple(self.cfg_ntasks),
            "cfg_outbase": tuple(self.cfg_outbase),
            "cfg_slotlog2": tuple(self.cfg_slotlog2),
            "tasks": tuple(zip(self.st, self.ep, self.own, self.dl)),
            "suspect": tuple(self.suspect),
            "cnt": {
                "grants": tuple(self.c_grants),
                "steals": tuple(self.c_steals),
                "done_ok": tuple(self.c_done_ok),
                "done_stale": tuple(self.c_done_stale),
                "expiries": self.c_expiries,
                "false_susp": self.c_false_susp,
                "abandons": self.c_abandons,
                "start_cycle": self.start_cycle,
                "phase_cycles": tuple(self.phase_cycles),
                "end_cycle": self.end_cycle,
            },
        }

    # ------------------------------------------------------------ helpers
    def _range(self, k):
        return range(self.bases[k], self.bases[k] + self.sizes[k])

    def _held(self, c):
        for g in range(NTASKS_MAX):
            if self.st[g] == LEASED and self.own[g] == c:
                return g
        return None

    def _revoke(self, g):
        self.st[g] = PENDING
        if not ("abandon_no_epoch" in self.bugs and self._revoking_abandon):
            self.ep[g] = (self.ep[g] + 1) & 0xFF

    def _expired(self, g, now32):
        if self.sem.expire_ge or "expire_ge" in self.bugs:
            return now32 >= self.dl[g]
        return now32 > self.dl[g]

    def _init_phase(self, k):
        for g in self._range(k):
            self.st[g] = PENDING
            self.ep[g] = 0
            self.own[g] = 0
            self.dl[g] = 0

    # ------------------------------------------------------------ cycle
    def step(self, acc=None):
        """Advance one cycle.  Return read data for a read, else None."""
        n = self.now
        rd = None
        if "expiry_beats_done" in self.bugs:
            self._watchdog(n)
        if acc is not None:
            rd = self._access(acc, n)
        if "expiry_beats_done" not in self.bugs:
            self._watchdog(n)
        self._advance(n)
        self.now = n + 1
        return rd

    def _access(self, a, n):
        c = a.core
        off = a.off & 0xFC   # word offset (A15)
        if not a.we:
            if off == OFF_CORE_ID:
                return c
            if off == OFF_TASK:
                return self._task(c, n)
            if off == OFF_PHASE:
                return self.phase
            if off == OFF_CYCLE:
                return n & MASK32
            return 0         # write-only or unmapped (A14)
        d = a.wdata & MASK32
        if off == OFF_DONE:
            self._done(c, d)
        elif off == OFF_HEARTBEAT:
            self._heartbeat(c, n)
        elif OFF_NTASKS <= off < OFF_START:
            if not self.started or "cfg_after_start" in self.bugs:
                k = (off >> 2) & 3
                grp = (off - OFF_NTASKS) >> 4
                if grp == 0:
                    d &= 0x7F        # C11: PH_NTASKS is bits 6:0
                [self.cfg_ntasks, self.cfg_outbase, self.cfg_slotlog2][grp][k] = d
                if self.started and grp == 0:
                    self._recompute_layout(keep_current=True)
        elif off == OFF_START:
            if not self.started:
                self._start(n)
        return None

    def _recompute_layout(self, keep_current=False):
        nt = self.cfg_ntasks
        nph = 0
        while nph < NPHASES_MAX and nt[nph] != 0:
            nph += 1
        total = sum(nt[:nph])
        if total > NTASKS_MAX and not keep_current:
            raise ConfigError(f"total tasks {total} > 64")
        b = 0
        for k in range(4):
            if keep_current and k <= self.phase:
                b = self.bases[k] + self.sizes[k]
                continue
            self.bases[k] = b
            self.sizes[k] = min(nt[k], NTASKS_MAX - b) if k < nph else 0
            b += self.sizes[k]
        self.nph = nph

    def _start(self, n):
        self._recompute_layout()
        self.started = True
        self.phase = 0
        self.start_cycle = n
        if self.nph == 0:          # A8: PH_NTASKS[0] == 0 -> job ends at START
            self.finished = True
            self.end_cycle = n
        else:
            self._init_phase(0)

    def _task(self, c, n):
        if not self.started:
            return WAIT
        if self.finished:
            return END
        if "no_abandon" not in self.bugs:
            g = self._held(c)
            if g is not None:
                self._revoking_abandon = True
                self._revoke(g)
                self._revoking_abandon = False
                self.c_abandons += 1
        if self.suspect[c] and "suspect_sticky" not in self.bugs:
            self.suspect[c] = 0
            self.c_false_susp += 1
        k = self.phase
        pend = {h: [] for h in range(NCORES)}
        for g in self._range(k):
            ok = self.st[g] == PENDING
            if "grant_done" in self.bugs:
                ok = self.st[g] != LEASED
            if ok:
                i = g - self.bases[k]
                pend[i & 3].append(i)
        if pend[c]:
            i = max(pend[c]) if "home_high_index" in self.bugs else min(pend[c])
            steal = False
        else:
            if "no_steal" in self.bugs:
                return WAIT
            order = [(c + j) & 3 for j in (1, 2, 3)]
            if "steal_tie_low" in self.bugs:
                order = sorted(order)
            best, victim = 0, None
            for d in order:
                if len(pend[d]) > best:
                    best, victim = len(pend[d]), d
            if victim is None:
                return WAIT
            i = min(pend[victim]) if "steal_low_index" in self.bugs else max(pend[victim])
            steal = True
        g = self.bases[k] + i
        self.st[g] = LEASED
        self.own[g] = c
        lease = self.L - 1 if "deadline_short" in self.bugs else self.L
        self.dl[g] = (n + lease) & MASK32
        self.c_grants[c] += 1
        if steal:
            self.c_steals[c] += 1
        return make_token(k, i, self.ep[g], MODE_COMMIT)

    def _done(self, c, t):
        idx, ep, ph, mode, hi = split_token(t)
        ok = self.started and not self.finished
        if self.sem.strict_token and (mode != 0 or hi != 0):
            ok = False
        if "done_no_phase" in self.bugs:
            if ok and ph < 4:
                g = self.bases[ph] + idx
                ok = g < NTASKS_MAX
        else:
            ok = ok and ph == self.phase and idx < self.sizes[ph]
            g = self.bases[ph] + idx if ok else None
        if ok:
            ok = (self.st[g] == LEASED
                  and (self.own[g] == c or "done_no_owner" in self.bugs)
                  and (self.ep[g] == ep or "done_no_epoch" in self.bugs))
        if ok:
            self.st[g] = DONE
            self.c_done_ok[c] += 1
        else:
            self.c_done_stale[c] += 1

    def _heartbeat(self, c, n):
        if "hb_ignored" in self.bugs:
            return
        g = self._held(c)
        if g is not None:
            self.dl[g] = (n + self.L) & MASK32

    def _watchdog(self, n):
        if not self.started or self.finished:
            return
        n32 = n & MASK32
        for g in self._range(self.phase):
            if self.st[g] == LEASED and self._expired(g, n32):
                self.st[g] = PENDING
                if "expiry_no_epoch" not in self.bugs:
                    self.ep[g] = (self.ep[g] + 1) & 0xFF
                self.suspect[self.own[g]] = 1
                self.c_expiries += 1

    def _phase_complete(self):
        r = self._range(self.phase)
        if "barrier_early" in self.bugs:
            return all(self.st[g] != PENDING for g in r)
        return all(self.st[g] == DONE for g in r)

    def _advance(self, n):
        if not self.started or self.finished:
            return
        if self.adv_wait is None:
            if not self._phase_complete():
                return
            self.adv_wait = self.sem.adv_delay
        if self.adv_wait > 0:
            self.adv_wait -= 1
            return
        self.adv_wait = None
        k = self.phase
        if k < 3 and self.sizes[k + 1] != 0:
            self.phase = k + 1
            self.phase_cycles.append(n)
            self._init_phase(k + 1)
        else:
            self.finished = True
            self.end_cycle = n

    _revoking_abandon = False


# Every deliberate bug the self-test injects, with a short description.
BUGS = {
    "steal_tie_low": "steal tie goes to the lowest core id, not ring order",
    "steal_low_index": "thief takes the lowest PENDING index, not the highest",
    "home_high_index": "home core takes its highest PENDING index",
    "no_steal": "no stealing: WAIT when the home queue is empty",
    "done_no_epoch": "DONE does not compare the epoch",
    "done_no_owner": "DONE does not compare the owner",
    "done_no_phase": "DONE does not check phase/bound (global-id aliasing)",
    "expire_ge": "watchdog expires at now >= deadline",
    "expiry_beats_done": "watchdog acts before the access (expiry beats DONE/HB)",
    "abandon_no_epoch": "abandon does not increment the epoch",
    "expiry_no_epoch": "expiry does not increment the epoch",
    "hb_ignored": "HEARTBEAT has no effect",
    "barrier_early": "phase completes when no task is PENDING (LEASED counts)",
    "grant_done": "selection treats DONE tasks as grantable",
    "cfg_after_start": "configuration writes after START take effect",
    "suspect_sticky": "TASK does not clear the suspect flag",
    "no_abandon": "TASK while holding a lease does not revoke it",
    "deadline_short": "grant deadline is now + LEASE - 1",
}
