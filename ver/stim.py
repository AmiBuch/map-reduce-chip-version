"""Stimulus for the scheduler: seeded random closed-loop runs and directed tests.

Random runs: four core agents (Python generators) talk to a model through a
one-access-per-cycle arbiter (SPEC section 8: MMIO accesses reach the
scheduler one at a time, at grant time).  The agents react to read data, so a
run is generated in closed loop against the reference model.  The recorded
trace is then open-loop stimulus plus expected read data for the RTL.

Directed tests: each test is a list of accesses with HAND-WRITTEN expected
read data and state checks.  They do not use the model to compute the
expected values.
"""

import random

from sched_model import (Access, R, W, WAIT, END, MASK32, NCORES, PENDING, LEASED,
                         DONE, OFF_CORE_ID, OFF_TASK, OFF_DONE, OFF_HEARTBEAT,
                         OFF_NTASKS, OFF_OUTBASE, OFF_SLOTLOG2, OFF_START,
                         OFF_PHASE, OFF_CYCLE, make_token, split_token, is_token)

# ====================================================================== trace


class Trace:
    """One run: per-cycle access, read data and state before the access."""

    def __init__(self, name, lease, meta=None):
        self.name = name
        self.lease = lease
        self.meta = dict(meta or {})
        self.rows = []          # (acc or None, rdata or None, phase_before, done_before)
        self.final = None       # snapshot after the last cycle

    def __len__(self):
        return len(self.rows)


def step_and_check(model, acc, checker, trace):
    P = model.snapshot() if checker is not None else None
    ph, jd = model.phase, model.finished
    rd = model.step(acc)
    if checker is not None:
        checker.check(P, acc, rd, model.snapshot())
    if trace is not None:
        trace.rows.append((acc, rd, ph, jd))
    return rd

# ====================================================================== random


LEASES = (8, 12, 20, 40, 100)
KINDS = ("good", "hb", "slow", "crash", "dup", "forger", "abandoner", "mixed")
RELIABLE = ("good", "dup", "forger", "abandoner", "mixed")


def random_config(rng):
    """Returns PH_NTASKS[0..3] (total <= 64), outbase, slotlog2."""
    r = rng.random()
    if r < 0.04:
        nt = [0, rng.randint(1, 8), 0, 0]          # no phase 0: END at START
    else:
        nph = rng.randint(1, 4)
        total = rng.choice((nph, 4, 8, 16, 32, 64, rng.randint(nph, 64)))
        total = max(nph, min(64, total))
        cuts = sorted(rng.sample(range(1, total), nph - 1)) if nph > 1 else []
        sizes = [b - a for a, b in zip([0] + cuts, cuts + [total])]
        nt = sizes + [0] * (4 - nph)
        if nph <= 2 and rng.random() < 0.1:         # gap: phase after a zero
            nt[nph + 1] = rng.randint(1, 64 - total) if total < 64 else 0
    ob = [0x20000 + 0x1000 * k for k in range(4)]
    sl = [rng.randint(2, 6) for _ in range(4)]
    return nt, ob, sl


class Ctx:
    def __init__(self, rng, lease, cfg):
        self.rng = rng
        self.L = lease
        self.cfg = cfg
        self.tokens = []        # every token ever granted: (core, token)
        self.held = {}          # core -> token it believes it holds


def boot(ctx, c):
    rng = ctx.rng
    nt, ob, sl = ctx.cfg
    writes = []
    for k in range(4):
        writes += [(OFF_NTASKS + 4 * k, nt[k]), (OFF_OUTBASE + 4 * k, ob[k]),
                   (OFF_SLOTLOG2 + 4 * k, sl[k])]
    rng.shuffle(writes)
    for off, v in writes:
        if off >= OFF_OUTBASE and rng.random() < 0.1:
            yield W(c, off, rng.getrandbits(32))      # overwritten below
        if off < OFF_OUTBASE and rng.random() < 0.2:
            v |= rng.getrandbits(25) << 7        # C11: bits 31:7 are ignored
        yield W(c, off, v)
        if rng.random() < 0.2:
            yield rng.randint(0, 3)
    yield W(c, OFF_START, rng.getrandbits(32))


def forge(ctx, c, tok):
    rng = ctx.rng
    idx, ep, ph, mode, hi = split_token(tok)
    nt = ctx.cfg[0]
    choices = [
        lambda: make_token(ph, idx, ep + 1),
        lambda: make_token(ph, idx, ep - 1),
        lambda: make_token(ph + 1, idx, ep),
        lambda: make_token(ph - 1, idx, ep),
        lambda: make_token(ph, idx + nt[ph], ep),                  # alias next phase
        lambda: make_token(ph - 1, idx + nt[ph - 1] if ph else idx, ep),  # alias back
        lambda: tok | (rng.randint(1, 3) << 18),
        lambda: tok | (rng.randint(1, 0xFFF) << 20),
        lambda: rng.getrandbits(32),
        lambda: rng.choice((WAIT, END)),
        lambda: rng.choice(ctx.tokens)[1] if ctx.tokens else tok ^ 0x100,
        lambda: next((t for (d, t) in reversed(ctx.tokens) if d != c), tok ^ 0x100),
    ]
    return rng.choice(choices)() & MASK32


def fuzz(ctx, c):
    rng = ctx.rng
    r = rng.random()
    if r < 0.3:
        return R(c, rng.choice((OFF_CORE_ID, OFF_PHASE, OFF_CYCLE, OFF_DONE,
                                OFF_HEARTBEAT, OFF_START, 0x10, 0x2C, 0x4C, 0xFC)))
    if r < 0.5:
        return W(c, OFF_HEARTBEAT, rng.getrandbits(32))
    if r < 0.7:   # late configuration (ignored after START)
        return W(c, rng.choice(range(OFF_NTASKS, OFF_START, 4)), rng.randint(0, 64))
    if r < 0.8:
        return W(c, OFF_START, 0)
    if r < 0.9:
        return W(c, rng.choice((OFF_CORE_ID, OFF_TASK, OFF_PHASE, OFF_CYCLE, 0x80)),
                 rng.getrandbits(32))
    return W(c, OFF_DONE, rng.getrandbits(32))


def agent(ctx, c, kind, start_delay):
    rng = ctx.rng
    L = ctx.L
    if start_delay:
        yield start_delay
    yield from boot(ctx, c)
    p_fuzz = 0.05
    while True:
        if rng.random() < p_fuzz:
            yield fuzz(ctx, c)
        t = yield R(c, OFF_TASK)
        if t == WAIT:
            yield rng.randint(0, 10)
            continue
        if t == END:
            ctx.held.pop(c, None)
            for _ in range(rng.randint(0, 2)):
                yield rng.randint(0, 5)
                yield R(c, OFF_TASK)
            if rng.random() < 0.3:
                yield fuzz(ctx, c)
            return
        ctx.tokens.append((c, t))
        ctx.held[c] = t
        k = kind
        if kind == "mixed":
            k = rng.choice(("good", "good", "good", "hb", "slow", "dup", "forger",
                            "abandoner"))
        if k == "hb":
            work = rng.randint(L, 3 * L)
            step = max(1, L // 4)
            while work > 0:
                d = min(step, work)
                yield d
                work -= d
                if work > 0:
                    yield W(c, OFF_HEARTBEAT, rng.getrandbits(32))
        elif k == "slow":
            yield rng.randint(L + 1, 3 * L)
        else:
            yield rng.randint(0, max(1, L // 2))
        if k == "abandoner" and rng.random() < 0.3:
            continue                                  # TASK while holding a lease
        if k == "forger" and rng.random() < 0.6:
            for _ in range(rng.randint(1, 3)):
                yield W(c, OFF_DONE, forge(ctx, c, t))
        if rng.random() < 0.05:
            yield W(c, OFF_HEARTBEAT, 0)
        yield W(c, OFF_DONE, t)
        ctx.held.pop(c, None)
        if k == "dup" and rng.random() < 0.5:
            yield rng.randint(0, 3)
            yield W(c, OFF_DONE, t)


class _Agent:
    def __init__(self, gen, crash_at):
        self.gen = gen
        self.crash_at = crash_at
        self.pending = None
        self.ready_at = 0
        self.finished = False

    def advance(self, value, now):
        delay = 0
        try:
            y = self.gen.send(value)
            while isinstance(y, int):
                delay += y
                y = self.gen.send(None)
        except StopIteration:
            self.finished = True
            self.pending = None
            return
        self.pending = y
        self.ready_at = now + 1 + delay


def random_run(seed, model_factory, checker_factory=None, max_cycles=None,
               kinds=None, record=True):
    """Generates one random closed-loop run.

    model_factory(lease) -> model; checker_factory(lease) -> checker or None.
    Returns (trace, model, checker, expect_complete).
    """
    rng = random.Random(seed)
    L = rng.choice(LEASES)
    cfg = random_config(rng)
    if kinds is None:
        kinds = [rng.choice(KINDS) for _ in range(NCORES)]
        if rng.random() < 0.7 and not any(k in RELIABLE for k in kinds):
            kinds[rng.randrange(NCORES)] = "good"
    nt = cfg[0]
    total = 0
    for v in nt:
        if v == 0:
            break
        total += v
    if max_cycles is None:
        max_cycles = min(200000, 3000 + total * L * 10)
    crash = {}
    for c, k in enumerate(kinds):
        if k == "crash":
            crash[c] = rng.randint(0, max(50, total * L * 2))
    ctx = Ctx(rng, L, cfg)
    agents = []
    for c, k in enumerate(kinds):
        kk = "good" if k == "crash" else k
        delay = rng.randint(0, 3 * L) if rng.random() < 0.25 else 0
        a = _Agent(agent(ctx, c, kk, delay), crash.get(c, 1 << 60))
        a.advance(None, -1)
        agents.append(a)
    model = model_factory(L)
    checker = checker_factory(L) if checker_factory else None
    tr = Trace(f"rand_{seed}", L, {"seed": seed, "kinds": kinds, "cfg_ntasks": nt,
                                   "crash_at": crash}) if record else None
    expect_complete = any(k in RELIABLE for k in kinds)
    quiet_until = -1
    rr = 0
    for n in range(max_cycles):
        acc, who = None, None
        if n >= quiet_until:
            if rng.random() < 0.002:
                quiet_until = n + rng.randint(L, 3 * L)
            else:
                cand = [i for i, a in enumerate(agents)
                        if a.pending is not None and n >= a.ready_at and n < a.crash_at]
                if cand:
                    if rng.random() < 0.5:
                        who = rng.choice(cand)
                    else:                       # round robin
                        who = min(cand, key=lambda i: (i - rr) % NCORES)
                        rr = (who + 1) % NCORES
                    acc = agents[who].pending
        rd = step_and_check(model, acc, checker, tr)
        if who is not None:
            agents[who].advance(rd, n)
        if all(a.finished or n >= a.crash_at for a in agents):
            # a short idle tail so that pending expiries are visible
            for _ in range(rng.randint(0, 2 * L)):
                step_and_check(model, None, checker, tr)
            break
    if tr is not None:
        tr.final = model.snapshot()
    return tr, model, checker, expect_complete

# ====================================================================== directed


def tok(ph, idx, ep, mode=0):
    return make_token(ph, idx, ep, mode)


class Seq:
    """A directed test.  Expected values are written by hand, not by a model."""

    def __init__(self, name, lease, desc):
        self.name = name
        self.lease = lease
        self.desc = desc
        self.items = []
        self.t = 0               # cycle number of the next item

    def r(self, core, off, exp):
        self.items.append(("acc", R(core, off), exp, self.t))
        self.t += 1
        return self

    def w(self, core, off, data):
        self.items.append(("acc", W(core, off, data), None, self.t))
        self.t += 1
        return self

    def idle(self, n):
        for _ in range(n):
            self.items.append(("acc", None, None, self.t))
            self.t += 1
        return self

    def idle_to(self, t):
        assert t >= self.t, (t, self.t)
        return self.idle(t - self.t)

    def check(self, label, fn):
        """fn(snapshot) -> bool, evaluated at the start of cycle self.t."""
        self.items.append(("chk", label, fn, self.t))
        return self

    def config(self, core, nt, start=True):
        for k in range(4):
            self.w(core, OFF_NTASKS + 4 * k, nt[k])
            self.w(core, OFF_OUTBASE + 4 * k, 0x20000 + 0x1000 * k)
            self.w(core, OFF_SLOTLOG2 + 4 * k, 4)
        if start:
            self.w(core, OFF_START, 1)
        return self


def T(S, g):
    return S["tasks"][g]


def directed_tests():
    tests = []

    # ---------------------------------------------------------------- D01
    s = Seq("d01_prestart_regs", 10, "reads before START, write-only/unmapped regs, "
            "config last-write-wins, config after START ignored, abandon")
    s.r(0, OFF_CORE_ID, 0).r(3, OFF_CORE_ID, 3).r(2, OFF_CORE_ID, 2)
    s.r(1, OFF_TASK, WAIT)
    for off in (OFF_DONE, OFF_HEARTBEAT, OFF_NTASKS, OFF_OUTBASE + 4, OFF_SLOTLOG2 + 12,
                OFF_START, 0x4C, 0x80, 0xFC):
        s.r(0, off, 0)
    s.r(0, OFF_PHASE, 0)
    s.r(2, OFF_CYCLE, s.t)
    s.w(1, OFF_DONE, tok(0, 0, 0)).w(1, OFF_HEARTBEAT, 0)
    s.check("pre-START DONE is stale", lambda S: S["cnt"]["done_stale"] == (0, 1, 0, 0))
    s.check("not started", lambda S: not S["started"] and S["suspect"] == (0, 0, 0, 0))
    s.w(0, OFF_NTASKS, 9)
    s.config(0, [4, 0, 0, 0], start=False)
    s.check("NTASKS[0] last write wins", lambda S: S["cfg_ntasks"] == (4, 0, 0, 0))
    s.w(2, OFF_START, 0xDEAD)
    s.check("started", lambda S: S["started"] and S["phase"] == 0)
    s.w(2, OFF_NTASKS, 7).w(1, OFF_NTASKS + 4, 5).w(3, OFF_START, 1)
    s.w(0, OFF_OUTBASE, 0x1234)
    s.check("config ignored after START", lambda S: S["cfg_ntasks"] == (4, 0, 0, 0)
            and S["cfg_outbase"][0] == 0x20000)
    s.r(0, OFF_TASK, tok(0, 0, 0)).r(1, OFF_TASK, tok(0, 1, 0))
    s.r(2, OFF_TASK, tok(0, 2, 0)).r(3, OFF_TASK, tok(0, 3, 0))
    s.r(0, OFF_TASK, tok(0, 0, 1))         # abandon task 0 and get it again
    s.check("abandon counted", lambda S: S["cnt"]["abandons"] == 1 and T(S, 0)[1] == 1)
    s.w(0, OFF_DONE, tok(0, 0, 0))          # old epoch: stale
    s.w(0, OFF_DONE, tok(0, 0, 1)).w(1, OFF_DONE, tok(0, 1, 0))
    s.w(2, OFF_DONE, tok(0, 2, 0)).w(3, OFF_DONE, tok(0, 3, 0))
    s.check("job finished with 4 tasks", lambda S: S["finished"] and S["job_done"])
    s.r(0, OFF_TASK, END).r(1, OFF_TASK, END).r(0, OFF_PHASE, 0)
    s.check("counters", lambda S: S["cnt"]["done_ok"] == (1, 1, 1, 1)
            and S["cnt"]["done_stale"] == (1, 1, 0, 0) and S["cnt"]["grants"] == (2, 1, 1, 1))
    tests.append(s)

    # ---------------------------------------------------------------- D02
    s = Seq("d02_home_and_steal_order", 1000, "home lowest index; steal from max count; "
            "ring tie-break; highest index")
    s.config(0, [9, 0, 0, 0])
    seq1 = [1, 5, 8, 6, 7, 4, 2, 3, 0]
    # c1 home {1,5}; then counts c0{0,4,8}=3 -> 8; then c0{0,4},c2{2,6},c3{3,7}: tie -> c2 -> 6;
    # c2{2}=1,c3{3,7}=2,c0{0,4}=2: tie c3/c0, ring c2,c3,c0 -> c3 -> 7; c0{0,4}=2 -> 4;
    # all 1: ring -> c2 -> 2; c3{3},c0{0}: ring c3 -> 3; then c0 -> 0.
    for i in seq1:
        s.r(1, OFF_TASK, tok(0, i, 0)).w(1, OFF_DONE, tok(0, i, 0))
    s.r(1, OFF_TASK, END)
    s.check("grants/steals", lambda S: S["cnt"]["grants"][1] == 9 and S["cnt"]["steals"][1] == 7)
    tests.append(s)

    s = Seq("d03_ring_wrap_and_home_lowest", 1000, "core 3 ring wraps to core 0; "
            "core 0 home order 0,4,8; abandon re-grants the same task")
    s.config(3, [12, 0, 0, 0])
    s.r(0, OFF_TASK, tok(0, 0, 0)).w(0, OFF_DONE, tok(0, 0, 0))
    s.r(0, OFF_TASK, tok(0, 4, 0)).w(0, OFF_DONE, tok(0, 4, 0))
    s.r(0, OFF_TASK, tok(0, 8, 0)).w(0, OFF_DONE, tok(0, 8, 0))
    s.r(3, OFF_TASK, tok(0, 3, 0)).w(3, OFF_DONE, tok(0, 3, 0))
    s.r(3, OFF_TASK, tok(0, 7, 0)).w(3, OFF_DONE, tok(0, 7, 0))
    s.r(3, OFF_TASK, tok(0, 11, 0)).w(3, OFF_DONE, tok(0, 11, 0))
    # c3 now: c0{}=0, c1{1,5,9}=3, c2{2,6,10}=3 -> tie, ring c0,c1,c2 -> c1 -> 9
    s.r(3, OFF_TASK, tok(0, 9, 0))
    # c0: c1{1,5}=2, c2{2,6,10}=3 -> c2 -> 10
    s.r(0, OFF_TASK, tok(0, 10, 0))
    # c2 home lowest -> 2; then TASK again: abandon 2 (epoch 1) and get 2 again
    s.r(2, OFF_TASK, tok(0, 2, 0)).r(2, OFF_TASK, tok(0, 2, 1))
    # c2 TASK again: epoch 2.  Then c1 (holds nothing) gets 1.
    s.r(2, OFF_TASK, tok(0, 2, 2)).r(1, OFF_TASK, tok(0, 1, 0))
    # c3 holds 9: TASK abandons 9 -> c1{5,9}=2, c2{6}=1, c0{}=0 -> ring c0,c1 -> c1 -> 9 again
    s.r(3, OFF_TASK, tok(0, 9, 1))
    s.check("abandons=3, epochs", lambda S: S["cnt"]["abandons"] == 3 and T(S, 9)[1] == 1
            and T(S, 2)[1] == 2 and T(S, 9)[2] == 3)
    # c0 holds 10 -> abandon; c0 home {} ; c1{5}=1, c2{6,10}=2 -> 10 again
    s.r(0, OFF_TASK, tok(0, 10, 1))
    tests.append(s)

    s = Seq("d03b_steal_ties_core2", 1000, "core 2 steal tie between core 3 and core 0")
    s.config(2, [8, 0, 0, 0])
    s.r(1, OFF_TASK, tok(0, 1, 0)).w(1, OFF_DONE, tok(0, 1, 0))
    s.r(1, OFF_TASK, tok(0, 5, 0)).w(1, OFF_DONE, tok(0, 5, 0))
    s.r(2, OFF_TASK, tok(0, 2, 0)).w(2, OFF_DONE, tok(0, 2, 0))
    s.r(2, OFF_TASK, tok(0, 6, 0)).w(2, OFF_DONE, tok(0, 6, 0))
    # c2: c3{3,7}=2, c0{0,4}=2, c1{}=0 -> tie, ring c3,c0,c1 -> c3 -> 7
    s.r(2, OFF_TASK, tok(0, 7, 0))
    # c1: c2{}=0, c3{3}=1, c0{0,4}=2 -> c0 -> 4
    s.r(1, OFF_TASK, tok(0, 4, 0))
    # c0 home lowest -> 0 ; c3 home -> 3 ; then c3 nothing pending -> WAIT
    s.r(0, OFF_TASK, tok(0, 0, 0)).r(3, OFF_TASK, tok(0, 3, 0))
    s.w(3, OFF_DONE, tok(0, 3, 0)).r(3, OFF_TASK, WAIT)
    tests.append(s)

    # ---------------------------------------------------------------- D04
    s = Seq("d04_stale_dones", 1000, "wrong epoch/owner/phase/mode/hi bits, WAIT/END, "
            "duplicate, aliasing into the next phase")
    s.config(0, [4, 4, 0, 0])
    s.r(0, OFF_TASK, tok(0, 0, 0))
    s.w(0, OFF_DONE, tok(0, 0, 1))                    # epoch
    s.w(1, OFF_DONE, tok(0, 0, 0))                    # owner
    s.w(0, OFF_DONE, tok(1, 0, 0))                    # phase
    s.w(0, OFF_DONE, tok(0, 0, 0, mode=1))            # VERIFY mode
    s.w(0, OFF_DONE, tok(0, 0, 0) | (1 << 20))        # hi bits
    s.w(0, OFF_DONE, tok(0, 0, 0) | (1 << 31))
    s.w(0, OFF_DONE, WAIT).w(0, OFF_DONE, END)
    s.w(0, OFF_DONE, tok(0, 4, 0))                    # index >= NTASKS[0]
    s.check("task 0 still leased", lambda S: T(S, 0)[:3] == (LEASED, 0, 0)
            and S["cnt"]["done_stale"] == (8, 1, 0, 0))
    s.w(0, OFF_DONE, tok(0, 0, 0))
    s.w(0, OFF_DONE, tok(0, 0, 0))                    # duplicate
    s.check("accepted once", lambda S: T(S, 0)[0] == DONE
            and S["cnt"]["done_ok"] == (1, 0, 0, 0) and S["cnt"]["done_stale"][0] == 9)
    for i in (1, 2, 3):
        s.r(i, OFF_TASK, tok(0, i, 0)).w(i, OFF_DONE, tok(0, i, 0))
    s.r(0, OFF_PHASE, 1)
    # phase 1 (gids 4..7): core 1 gets index 1 = gid 5
    s.r(1, OFF_TASK, tok(1, 1, 0))
    s.w(1, OFF_DONE, tok(0, 5, 0))                    # alias: base0 + 5 = gid 5
    s.w(1, OFF_DONE, tok(0, 1, 0))                    # old phase, same index
    s.w(1, OFF_DONE, tok(2, 1, 0)).w(1, OFF_DONE, tok(3, 1, 0))
    s.check("gid 5 still leased", lambda S: T(S, 5)[:3] == (LEASED, 0, 1)
            and S["cnt"]["done_stale"][1] == 5)
    s.w(1, OFF_DONE, tok(1, 1, 0))
    s.check("gid 5 done", lambda S: T(S, 5)[0] == DONE)
    tests.append(s)

    # ---------------------------------------------------------------- D05
    L = 10
    s = Seq("d05_watchdog_timing", L, "lease valid g..g+L; expiry at g+L+1; "
            "DONE at g+L+1 wins; DONE at g+L+2 stale; false suspicion")
    s.config(0, [3, 0, 0, 0])
    g0 = s.t
    s.r(0, OFF_TASK, tok(0, 0, 0))
    g1 = s.t
    s.r(1, OFF_TASK, tok(0, 1, 0))
    s.idle_to(g0 + L + 1)
    s.check("task 0 leased at start of g+L+1", lambda S, g0=g0, L=L: T(S, 0)[0] == LEASED
            and T(S, 0)[3] == g0 + L)
    s.w(0, OFF_DONE, tok(0, 0, 0))                    # cycle g0+L+1: DONE wins
    s.check("task 0 DONE, no expiry", lambda S: T(S, 0)[0] == DONE and S["cnt"]["expiries"] == 0
            and S["suspect"][0] == 0)
    # task 1: g1 = g0+1, expires in cycle g1+L+1 = g0+L+2 (now)
    s.check("task 1 still leased at start of g1+L+1", lambda S: T(S, 1)[0] == LEASED)
    s.idle(1)
    s.check("task 1 expired", lambda S: T(S, 1)[:2] == (PENDING, 1) and S["suspect"][1] == 1
            and S["cnt"]["expiries"] == 1)
    s.w(1, OFF_DONE, tok(0, 1, 0))                    # late: stale
    s.check("late DONE stale", lambda S: T(S, 1)[0] == PENDING
            and S["cnt"]["done_stale"][1] == 1)
    s.r(1, OFF_TASK, tok(0, 1, 1))                    # false suspicion, regrant epoch 1
    s.check("suspect cleared", lambda S: S["suspect"][1] == 0 and S["cnt"]["false_susp"] == 1)
    s.w(1, OFF_DONE, tok(0, 1, 1))
    # expiry and grant in the same cycle: task 2 (home c2) granted to c2, expires,
    # a TASK from c3 in the expiry cycle gets WAIT; next cycle it steals with epoch 1.
    g2 = s.t
    s.r(2, OFF_TASK, tok(0, 2, 0))
    s.idle_to(g2 + L + 1)
    s.r(3, OFF_TASK, WAIT)
    s.r(3, OFF_TASK, tok(0, 2, 1))
    s.check("steal after expiry", lambda S: S["cnt"]["steals"][3] == 1 and S["suspect"][2] == 1)
    s.w(2, OFF_DONE, tok(0, 2, 0))                    # stale
    s.w(3, OFF_DONE, tok(0, 2, 1))
    s.check("finished; c2 still suspect", lambda S: S["finished"] and S["suspect"] == (0, 0, 1, 0))
    s.r(2, OFF_TASK, END)
    s.check("TASK after END keeps suspect", lambda S: S["suspect"][2] == 1
            and S["cnt"]["false_susp"] == 1)
    tests.append(s)

    # ---------------------------------------------------------------- D06
    L = 10
    s = Seq("d06_heartbeat", L, "HEARTBEAT renews own lease; HEARTBEAT in the "
            "expiry cycle wins; HEARTBEAT without lease has no effect")
    s.config(0, [2, 0, 0, 0])
    s.w(1, OFF_HEARTBEAT, 0)                          # no lease
    g = s.t
    s.r(0, OFF_TASK, tok(0, 0, 0))
    s.idle(3)
    h = s.t
    s.w(0, OFF_HEARTBEAT, 0x55)
    s.check("renewed", lambda S, h=h, L=L: T(S, 0)[3] == h + L)
    s.w(1, OFF_HEARTBEAT, 0)                          # c1 has no lease: no effect
    s.check("unchanged", lambda S, h=h, L=L: T(S, 0)[3] == h + L)
    s.idle_to(h + L + 1)                              # expiry cycle of task 0
    h2 = s.t
    s.w(0, OFF_HEARTBEAT, 0)                          # wins over expiry
    s.check("HB in expiry cycle wins", lambda S, h2=h2, L=L: T(S, 0)[:3] == (LEASED, 0, 0)
            and T(S, 0)[3] == h2 + L and S["cnt"]["expiries"] == 0)
    s.idle_to(h2 + L + 1)
    s.check("still leased at start of expiry cycle", lambda S: T(S, 0)[0] == LEASED)
    s.idle(1)
    s.check("expired", lambda S: T(S, 0)[:2] == (PENDING, 1) and S["suspect"][0] == 1)
    s.w(0, OFF_HEARTBEAT, 0)                          # lease gone: no effect
    s.check("HB after expiry no effect", lambda S: T(S, 0)[:2] == (PENDING, 1))
    tests.append(s)

    # ---------------------------------------------------------------- D07
    s = Seq("d07_barrier_and_end", 1000, "phase k+1 waits for all of phase k; "
            "PHASE register; END after last phase; post-END behaviour")
    s.config(1, [2, 3, 1, 0])
    s.r(0, OFF_TASK, tok(0, 0, 0)).r(1, OFF_TASK, tok(0, 1, 0))
    s.r(2, OFF_TASK, WAIT)
    s.w(0, OFF_DONE, tok(0, 0, 0))
    s.r(2, OFF_TASK, WAIT).r(3, OFF_PHASE, 0)
    x = s.t
    s.w(1, OFF_DONE, tok(0, 1, 0))
    s.check("phase change at cycle x", lambda S, x=x: S["phase"] == 1
            and S["cnt"]["phase_cycles"] == (x,))
    s.r(3, OFF_PHASE, 1)
    s.r(2, OFF_TASK, tok(1, 2, 0))                    # gid 4
    s.r(0, OFF_TASK, tok(1, 0, 0))                    # gid 2
    s.r(3, OFF_TASK, tok(1, 1, 0))                    # steal from c1, gid 3
    s.w(0, OFF_DONE, tok(0, 2, 0))                    # alias of gid 2: stale
    s.w(0, OFF_DONE, tok(0, 0, 0))                    # old phase: stale
    s.check("phase 1 tasks leased", lambda S: T(S, 2)[0] == LEASED and T(S, 3)[0] == LEASED
            and T(S, 4)[0] == LEASED and T(S, 5)[0] == PENDING)
    s.w(2, OFF_DONE, tok(1, 2, 0)).w(0, OFF_DONE, tok(1, 0, 0))
    s.r(1, OFF_TASK, WAIT)
    y = s.t
    s.w(3, OFF_DONE, tok(1, 1, 0))
    s.r(1, OFF_TASK, tok(2, 0, 0))                    # gid 5, steal from c0
    s.check("phase 2", lambda S, x=x, y=y: S["phase"] == 2 and S["cnt"]["phase_cycles"] == (x, y))
    z = s.t
    s.w(1, OFF_DONE, tok(2, 0, 0))
    s.check("job end", lambda S, z=z: S["finished"] and S["cnt"]["end_cycle"] == z)
    s.r(0, OFF_TASK, END).r(1, OFF_TASK, END).r(2, OFF_PHASE, 2)
    s.w(1, OFF_DONE, tok(2, 0, 0)).w(1, OFF_HEARTBEAT, 0)
    s.r(3, OFF_TASK, END)
    s.check("post END", lambda S: S["cnt"]["done_stale"][1] == 1 and S["cnt"]["done_ok"] == (2, 2, 1, 1))
    tests.append(s)

    # ---------------------------------------------------------------- D08
    s = Seq("d08_zero_phase0", 50, "PH_NTASKS[0] == 0: the job ends at START")
    s.config(0, [0, 5, 0, 0])
    s.check("finished at START", lambda S: S["finished"] and S["started"])
    s.r(1, OFF_TASK, END).r(0, OFF_PHASE, 0)
    tests.append(s)

    s = Seq("d09_phase_gap", 50, "PH_NTASKS = [1,0,5,0]: the job ends after phase 0")
    s.config(0, [1, 0, 5, 0])
    s.r(2, OFF_TASK, tok(0, 0, 0)).w(2, OFF_DONE, tok(0, 0, 0))
    s.r(2, OFF_TASK, END)
    tests.append(s)

    # ---------------------------------------------------------------- D10
    s = Seq("d10_epoch_wrap", 1000, "epoch wraps 255 -> 0; the old token then matches (ABA)")
    s.config(0, [1, 0, 0, 0])
    for k in range(258):
        s.r(0, OFF_TASK, tok(0, 0, k & 0xFF))
    s.check("abandons 257", lambda S: S["cnt"]["abandons"] == 257 and T(S, 0)[1] == 1)
    s.w(0, OFF_DONE, tok(0, 0, 1))
    s.r(0, OFF_TASK, END)
    tests.append(s)

    # ---------------------------------------------------------------- D11
    L = 20
    s = Seq("d11_crash_recovery", L, "core 0 crashes holding a lease; others finish")
    s.config(1, [4, 0, 0, 0])
    g = s.t
    s.r(0, OFF_TASK, tok(0, 0, 0))                    # core 0 then stops
    s.r(1, OFF_TASK, tok(0, 1, 0)).w(1, OFF_DONE, tok(0, 1, 0))
    s.r(1, OFF_TASK, tok(0, 2, 0))                    # c2{2}=1,c3{3}=1,c0{}=0 -> c2
    s.r(3, OFF_TASK, tok(0, 3, 0))
    s.w(1, OFF_DONE, tok(0, 2, 0)).w(3, OFF_DONE, tok(0, 3, 0))
    s.r(2, OFF_TASK, WAIT)
    s.idle_to(g + L + 1)
    s.r(2, OFF_TASK, WAIT)                            # expiry cycle: not yet PENDING
    s.r(2, OFF_TASK, tok(0, 0, 1))
    s.w(2, OFF_DONE, tok(0, 0, 1))
    s.r(1, OFF_TASK, END)
    s.check("suspect c0 only", lambda S: S["suspect"] == (1, 0, 0, 0) and S["cnt"]["expiries"] == 1)
    tests.append(s)

    # ---------------------------------------------------------------- D12
    s = Seq("d12_full_64_four_phases", 1000, "64 tasks in 4 phases, one core does all")
    s.config(0, [16, 16, 16, 16])
    for ph in range(4):
        # core 0 order in a 16-task phase: home 0,4,8,12 then steals.
        # after home: c1{1,5,9,13}=4,c2=4,c3=4 tie -> c1 -> 13; then c2 (4) -> 14;
        # c3 (4) -> 15; then c1{1,5,9}=3, c2=3, c3=3 -> 9, 10, 11; -> 5, 6, 7; -> 1, 2, 3
        order = [0, 4, 8, 12, 13, 14, 15, 9, 10, 11, 5, 6, 7, 1, 2, 3]
        for i in order:
            s.r(0, OFF_TASK, tok(ph, i, 0)).w(0, OFF_DONE, tok(ph, i, 0))
        s.r(0, OFF_PHASE, ph if ph == 3 else ph + 1)
    s.r(0, OFF_TASK, END)
    s.check("64 accepted", lambda S: S["cnt"]["done_ok"][0] == 64 and S["cnt"]["grants"][0] == 64
            and S["cnt"]["steals"][0] == 48)
    tests.append(s)

    # ---------------------------------------------------------------- D13
    L = 8
    s = Seq("d13_lease_after_heartbeat_abandon", L, "abandon in the expiry cycle "
            "beats the watchdog (one epoch step); abandoned task re-granted")
    s.config(0, [1, 0, 0, 0])
    g = s.t
    s.r(0, OFF_TASK, tok(0, 0, 0))
    s.idle_to(g + L + 1)
    s.r(0, OFF_TASK, tok(0, 0, 1))                    # abandon wins; one increment only
    s.check("one increment, no expiry, no suspect", lambda S: T(S, 0)[1] == 1
            and S["cnt"]["expiries"] == 0 and S["suspect"][0] == 0 and S["cnt"]["abandons"] == 1)
    tests.append(s)

    # ---------------------------------------------------------------- D14
    s = Seq("d14_unaligned_offsets", 50, "C16: decode addr[7:2]; C11: PH_NTASKS bits 6:0")
    s.r(2, 0x01, 2)                                   # CORE_ID
    s.r(1, 0x06, WAIT)                                # TASK before START
    s.w(0, 0x13, 0x84)                                # PH_NTASKS[0] = 0x84 & 0x7F = 4
    s.w(0, 0x42, 0)                                   # START
    s.check("ntasks 4, started", lambda S: S["cfg_ntasks"] == (4, 0, 0, 0) and S["started"])
    s.r(1, 0x05, tok(0, 1, 0))
    s.w(1, 0x0A, tok(0, 1, 0))                        # DONE
    s.w(1, 0x0F, 0)                                   # HEARTBEAT, no lease
    s.r(3, 0x4B, s.t)                                 # CYCLE
    s.r(0, 0x47, 0)                                   # PHASE
    s.r(0, 0x4D, 0)                                   # unmapped
    s.check("done once", lambda S: S["cnt"]["done_ok"] == (0, 1, 0, 0) and T(S, 1)[0] == DONE)
    tests.append(s)

    # ---------------------------------------------------------------- D15
    s = Seq("d15_lease_one", 1, "LEASE = 1: valid g..g+1, expiry at g+2; C11 high bits")
    s.w(0, OFF_NTASKS, 0xFFFFFF82)                    # 0x82 & 0x7F = 2
    s.w(0, OFF_START, 0)
    s.r(0, OFF_TASK, tok(0, 0, 0))                    # cycle g, deadline g+1
    s.w(0, OFF_DONE, tok(0, 0, 0))                    # cycle g+1: valid
    s.r(1, OFF_TASK, tok(0, 1, 0))                    # cycle h
    s.idle(2)                                         # h+1, h+2 (expiry in h+2)
    s.w(1, OFF_DONE, tok(0, 1, 0))                    # h+3: stale
    s.check("expired once", lambda S: T(S, 1)[:2] == (PENDING, 1) and S["cnt"]["expiries"] == 1
            and S["cnt"]["done_stale"] == (0, 1, 0, 0))
    s.r(1, OFF_TASK, tok(0, 1, 1))                    # k, deadline k+1
    s.w(1, OFF_HEARTBEAT, 0)                          # k+1: deadline k+2
    s.idle(1)                                         # k+2
    s.w(1, OFF_DONE, tok(0, 1, 1))                    # k+3: expiry cycle, DONE wins
    s.check("finished", lambda S: S["finished"] and S["cnt"]["expiries"] == 1
            and S["cnt"]["false_susp"] == 1 and S["suspect"] == (0, 0, 0, 0))
    tests.append(s)

    return tests


def run_directed(seq, model, checker=None, trace=None):
    """Runs a directed test.  Returns a list of mismatch strings (empty = pass)."""
    errs = []
    for it in seq.items:
        if it[0] == "acc":
            _, acc, exp, t = it
            if model.now != t:
                errs.append(f"cycle bookkeeping: model now {model.now} != {t}")
                return errs
            rd = step_and_check(model, acc, checker, trace)
            if exp is not None and rd != exp:
                errs.append(f"cycle {t}: {acc} -> {rd:#010x}, expected {exp:#010x}")
        else:
            _, label, fn, t = it
            try:
                ok = fn(model.snapshot())
            except Exception as e:      # noqa: BLE001
                ok = False
                label += f" ({e})"
            if not ok:
                errs.append(f"cycle {t}: check failed: {label}")
    if trace is not None:
        trace.final = model.snapshot()
    return errs
