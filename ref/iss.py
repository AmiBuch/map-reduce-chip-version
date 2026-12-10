#!/usr/bin/env python3
"""
iss.py -- RV32I instruction-set simulator (no timing) for the 4-core MapReduce system.

It models:
  * 1 to 4 cores. Each core is RV32I as our Project 7 decoder accepts it: the base
    integer instructions and ebreak. FENCE, ECALL, CSR and every other opcode trap.
    Misaligned fetch, jump target, load or store also count as a trap.
  * The SPEC v1.0 memory map: 32 KB instruction RAM; 256 KB data RAM (word index
    addr[17:2]); bit 31 = uncached alias; addr[31:30] == 3 -> scheduler MMIO.
  * A functional scheduler (SPEC section 7): home queues (i mod 4), steal from the
    core with the most PENDING home tasks (ring tie-break, highest index), barrier,
    DONE validation (phase, state, owner, epoch), abandon, suspect flags, and a
    watchdog. Scheduler time `now` = (instructions executed by all cores) // ncores,
    so a lease is measured in per-core instructions under round-robin.
  * Interleavings: round-robin with a fixed quantum, or seeded random core choice
    with random run lengths.
  * Faults (optional): crash-stop of one core after N of its own instructions;
    forced lease expiries at given global instruction counts (--expire T1,T2,...):
    each one revokes a random LEASED task (a false suspicion). This forces
    re-execution while the first owner still runs, and so gives stale DONEs.

It flags rule violations (SPEC section 10) as errors:
  stores outside own scratch / own current slot; cached slot stores (R3); uncached
  sub-word stores; stores to image/input; any read of the core's own (or a
  same-phase / later-phase) slot (R1, R4); cached reads of the output region (R6);
  reads of another core's scratch; wild addresses; undefined MMIO offsets;
  sub-word MMIO access; configuration that differs between cores; traps.
  It also checks R5: each task run writes every golden word of its slot.

Stale-data detection: scratch starts with random words, and on every task grant the
dead stack area [scratch base, sp) is refilled with random words. A task that reads
a value it did not write in this run then gives a wrong (detected) result.

At the end it compares the output region with golden.mem and prints per-task
instruction counts (grant -> DONE store, per accepted run) and the longest
heartbeat gap per task: the most instructions between two consecutive events of
the sequence grant, HEARTBEAT, ..., HEARTBEAT, DONE (SPEC C36). The ISS
reports a HEARTBEAT outside a task as an error (stricter than SPEC 7.6).

Usage:
  iss.py --program P.mem --input I.mem --golden G.mem [--cores N]
         [--sched rr:Q | rand:MAXLEN] [--seed S] [--crash C:N] [--lease L] [--expire T1,T2,..]
         [--json OUT] [--quiet]
Exit status: 0 = pass, 1 = mismatch or violation, 2 = usage error.
"""
import argparse
import json
import random
import sys

M32 = 0xFFFFFFFF
SIGN = 0x80000000
IMEM_WORDS = 8192            # 32 KB instruction RAM
DMEM_WORDS = 65536           # 256 KB data RAM
SCRATCH_BASE, SCRATCH_SIZE = 0x8000, 0x2000
INPUT_BASE, INPUT_END = 0x10000, 0x20000
OUT_BASE, OUT_END = 0x20000, 0x40000
IMAGE_END = 0x8000
WAIT, END = 0xFFFFFFFE, 0xFFFFFFFF
POISON = 0xDEADBEEF          # initial value of the output region

# ---- instruction kinds ----
(LUI, AUIPC, JAL, JALR, BEQ, BNE, BLT, BGE, BLTU, BGEU,
 LB, LH, LW, LBU, LHU, SB, SH, SW,
 ADDI, SLTI, SLTIU, XORI, ORI, ANDI, SLLI, SRLI, SRAI,
 ADD, SUB, SLL, SLT, SLTU, XOR, SRL, SRA, OR, AND,
 EBREAK, ILLEGAL, NOP) = range(40)


def sext(v, bits):
    m = 1 << (bits - 1)
    return (v & ((1 << bits) - 1) ^ m) - m


def decode(w):
    """Return (kind, rd, rs1, rs2, imm). imm is a signed Python int."""
    op = w & 0x7F
    rd = (w >> 7) & 31
    f3 = (w >> 12) & 7
    rs1 = (w >> 15) & 31
    rs2 = (w >> 20) & 31
    f7 = w >> 25
    ii = sext(w >> 20, 12)
    if op == 0x37:
        return (LUI if rd else NOP, rd, 0, 0, w & 0xFFFFF000)
    if op == 0x17:
        return (AUIPC if rd else NOP, rd, 0, 0, w & 0xFFFFF000)
    if op == 0x6F:
        imm = ((w >> 31) << 20) | (((w >> 12) & 0xFF) << 12) | (((w >> 20) & 1) << 11) \
            | (((w >> 21) & 0x3FF) << 1)
        return (JAL, rd, 0, 0, sext(imm, 21))
    if op == 0x67:
        if f3 != 0:
            return (ILLEGAL, 0, 0, 0, w)
        return (JALR, rd, rs1, 0, ii)
    if op == 0x63:
        imm = ((w >> 31) << 12) | (((w >> 7) & 1) << 11) | (((w >> 25) & 0x3F) << 5) \
            | (((w >> 8) & 0xF) << 1)
        k = {0: BEQ, 1: BNE, 4: BLT, 5: BGE, 6: BLTU, 7: BGEU}.get(f3)
        if k is None:
            return (ILLEGAL, 0, 0, 0, w)
        return (k, 0, rs1, rs2, sext(imm, 13))
    if op == 0x03:
        k = {0: LB, 1: LH, 2: LW, 4: LBU, 5: LHU}.get(f3)
        if k is None:
            return (ILLEGAL, 0, 0, 0, w)
        return (k, rd, rs1, 0, ii)
    if op == 0x23:
        k = {0: SB, 1: SH, 2: SW}.get(f3)
        if k is None:
            return (ILLEGAL, 0, 0, 0, w)
        return (k, 0, rs1, rs2, sext((f7 << 5) | rd, 12))
    if op == 0x13:
        if f3 == 1:
            if f7 != 0:
                return (ILLEGAL, 0, 0, 0, w)
            k, imm = SLLI, rs2
        elif f3 == 5:
            if f7 == 0:
                k = SRLI
            elif f7 == 0x20:
                k = SRAI
            else:
                return (ILLEGAL, 0, 0, 0, w)
            imm = rs2
        else:
            k = {0: ADDI, 2: SLTI, 3: SLTIU, 4: XORI, 6: ORI, 7: ANDI}[f3]
            imm = ii
        return (k if rd else NOP, rd, rs1, 0, imm)
    if op == 0x33:
        if f7 == 0:
            k = {0: ADD, 1: SLL, 2: SLT, 3: SLTU, 4: XOR, 5: SRL, 6: OR, 7: AND}[f3]
        elif f7 == 0x20 and f3 in (0, 5):
            k = SUB if f3 == 0 else SRA
        else:
            return (ILLEGAL, 0, 0, 0, w)
        return (k if rd else NOP, rd, rs1, rs2, 0)
    if w == 0x00100073:
        return (EBREAK, 0, 0, 0, 0)
    return (ILLEGAL, 0, 0, 0, w)


def read_mem(path):
    out = []
    with open(path) as f:
        for line in f:
            line = line.split("//")[0].strip()
            if line:
                out.append(int(line, 16))
    return out


def read_golden(path):
    g = {}
    with open(path) as f:
        for line in f:
            p = line.split()
            if len(p) == 2:
                g[int(p[0], 16)] = int(p[1], 16)
    return g


class Violation(Exception):
    pass


# ======================================================================
# Scheduler (SPEC section 7, functional)
# ======================================================================
class Scheduler:
    PENDING, LEASED, DONE = 0, 1, 2

    def __init__(self, ncores, lease):
        self.ncores = ncores
        self.lease = lease
        self.ntasks = [0] * 4
        self.outbase = [0] * 4
        self.slotlog2 = [0] * 4
        self.started = False
        self.finished = False
        self.phase = 0
        self.suspect = [False] * 4
        self.ev = dict(grants=[0] * 4, steals=[0] * 4, done_ok=[0] * 4, done_stale=[0] * 4,
                       expiries=0, false_suspicions=0, abandons=0, phase_changes=[], job_end=None)

    # -- configuration --
    def config_write(self, off, v):
        if self.started:
            return
        k = (off >> 2) & 3
        if 0x10 <= off < 0x20:
            self.ntasks[k] = v
        elif 0x20 <= off < 0x30:
            self.outbase[k] = v
        else:
            self.slotlog2[k] = v

    def start(self, now):
        if self.started:
            return
        self.started = True
        if sum(self.ntasks) > 64 or self.ntasks[0] == 0:
            raise Violation("bad configuration: ntasks %s" % self.ntasks)
        self.nphases = 0
        while self.nphases < 4 and self.ntasks[self.nphases]:
            self.nphases += 1
        self._begin_phase(0, now)

    def _begin_phase(self, k, now):
        self.phase = k
        n = self.ntasks[k]
        self.state = [self.PENDING] * n
        self.epoch = [0] * n
        self.owner = [0] * n
        self.deadline = [0] * n
        self.ev["phase_changes"].append((k, now))

    def held(self, c):
        for i, s in enumerate(self.state):
            if s == self.LEASED and self.owner[i] == c:
                return i
        return None

    def task_read(self, c, now):
        if not self.started:
            return WAIT
        if self.finished:
            return END
        h = self.held(c)
        if h is not None:                                  # step 3: abandon
            self.state[h] = self.PENDING
            self.epoch[h] = (self.epoch[h] + 1) & 0xFF
            self.ev["abandons"] += 1
        if self.suspect[c]:                                # step 4
            self.suspect[c] = False
            self.ev["false_suspicions"] += 1
        n = len(self.state)
        pick = None
        for i in range(c, n, 4):                           # own lowest PENDING home task
            if self.state[i] == self.PENDING:
                pick = i
                break
        if pick is None:                                   # steal
            best, bestcnt = None, 0
            for d in (1, 2, 3):
                v = (c + d) & 3
                cnt = sum(1 for i in range(v, n, 4) if self.state[i] == self.PENDING)
                if cnt > bestcnt:
                    best, bestcnt = v, cnt
            if best is None:
                return WAIT
            pick = max(i for i in range(best, n, 4) if self.state[i] == self.PENDING)
            self.ev["steals"][c] += 1
        self.state[pick] = self.LEASED
        self.owner[pick] = c
        self.deadline[pick] = now + self.lease
        self.ev["grants"][c] += 1
        return (self.phase << 16) | (self.epoch[pick] << 8) | pick   # mode = COMMIT

    def done_write(self, c, t, now):
        """Returns True if accepted."""
        idx, ep, ph = t & 0xFF, (t >> 8) & 0xFF, (t >> 16) & 3
        ok = (self.started and not self.finished and (t >> 20) == 0 and (t >> 18) & 3 == 0
              and ph == self.phase and idx < len(self.state)
              and self.state[idx] == self.LEASED and self.owner[idx] == c
              and self.epoch[idx] == ep)
        if not ok:
            self.ev["done_stale"][c] += 1
            return False
        self.state[idx] = self.DONE
        self.ev["done_ok"][c] += 1
        if all(s == self.DONE for s in self.state):
            k = self.phase + 1
            if k < 4 and self.ntasks[k]:
                self._begin_phase(k, now)
            else:
                self.finished = True
                self.ev["job_end"] = now
        return True

    def heartbeat(self, c, now):
        h = self.held(c)
        if h is not None:
            self.deadline[h] = now + self.lease

    def watchdog(self, now):
        if not self.started or self.finished:
            return
        for i, s in enumerate(self.state):
            if s == self.LEASED and now > self.deadline[i]:
                self.state[i] = self.PENDING
                self.epoch[i] = (self.epoch[i] + 1) & 0xFF
                self.suspect[self.owner[i]] = True
                self.ev["expiries"] += 1

    def force_expire(self, rng):
        """Expire one random LEASED task now (models a false suspicion)."""
        if not self.started or self.finished:
            return False
        leased = [i for i, s in enumerate(self.state) if s == self.LEASED]
        if leased:
            i = rng.choice(leased)
            self.state[i] = self.PENDING
            self.epoch[i] = (self.epoch[i] + 1) & 0xFF
            self.suspect[self.owner[i]] = True
            self.ev["expiries"] += 1
            return True
        return False

    def slot_of(self, ram_addr):
        """(phase, index) of the slot that holds ram_addr, or None."""
        for k in range(4):
            n = self.ntasks[k]
            if not n:
                break
            off = ram_addr - self.outbase[k]
            if 0 <= off < (n << self.slotlog2[k]):
                return k, off >> self.slotlog2[k]
        return None


# ======================================================================
# Core
# ======================================================================
class Core:
    def __init__(self, cid):
        self.cid = cid
        self.regs = [0] * 32
        self.pc = 0
        self.instret = 0
        self.halted = False       # ebreak
        self.crashed = False
        self.trap = None
        self.crash_at = None
        self.slo = SCRATCH_BASE + cid * SCRATCH_SIZE
        self.shi = self.slo + SCRATCH_SIZE
        self.task = None          # token of the current task (or None)
        self.slot = None          # (lo, hi) RAM range of the current slot
        self.task_start = 0
        self.slot_written = set()
        self.last_beat = 0        # instret position after the last grant/heartbeat
        self.max_gap = 0
        self.beats = 0
        self.config = {}
        self.started_config = False
        self.got_end = False


class System:
    def __init__(self, program, input_words, golden, ncores, sched, seed,
                 lease=10 ** 12, crash=None, rules=True, max_steps=50_000_000, expire=()):
        self.rng = random.Random(seed)
        self.prog = [decode(w) for w in (program + [0] * IMEM_WORDS)[:IMEM_WORDS]]
        self.mem = [0] * DMEM_WORDS
        for i, w in enumerate(program[:IMAGE_END // 4]):
            self.mem[i] = w
        for i in range(SCRATCH_BASE // 4, INPUT_BASE // 4):
            self.mem[i] = self.rng.getrandbits(32)
        for i, w in enumerate(input_words[:(INPUT_END - INPUT_BASE) // 4]):
            self.mem[INPUT_BASE // 4 + i] = w
        for i in range(OUT_BASE // 4, OUT_END // 4):
            self.mem[i] = POISON
        self.golden = golden or {}
        self.cores = [Core(c) for c in range(ncores)]
        self.sch = Scheduler(ncores, lease)
        self.sched = sched
        self.rules = rules
        self.max_steps = max_steps
        self.now = 0
        self.errors = []
        self.task_log = []        # (phase, index, core, instructions, accepted, epoch, start instret)
        self.wait_reads = [0] * ncores
        if crash:
            c, n = crash
            self.cores[c].crash_at = n
        self.first_config = None
        self.expire = sorted(expire)

    def tnow(self, cnt=0):
        return (self.now + cnt) // len(self.cores)

    # ------------------------------------------------------------------
    def err(self, c, msg):
        text = "core %d pc %08x: %s" % (c.cid, c.pc, msg)
        if len(self.errors) < 50:
            self.errors.append(text)
        if self.rules:
            raise Violation(text)

    # ---- MMIO ----
    def mmio_load(self, c, a, cnt):
        off = a & 0xFF
        if a & 0x3FFFFF00:
            self.err(c, "MMIO address %08x outside the 256-byte window" % a)
        if off == 0x00:
            return c.cid
        if off == 0x04:
            now = self.tnow(cnt)
            if c.task is not None:
                self.err(c, "TASK read while holding task %08x (abandon)" % c.task)
            t = self.sch.task_read(c.cid, now)
            if t == END:
                c.got_end = True
                c.task = None
            elif t == WAIT:
                self.wait_reads[c.cid] += 1
            else:
                self.grant(c, t, cnt)
            return t
        if off == 0x44:
            return self.sch.phase
        if off == 0x48:
            return self.tnow(cnt) & M32
        if off in (0x08, 0x0C, 0x40) or 0x10 <= off < 0x40:
            return 0                              # write-only register
        self.err(c, "read of undefined MMIO offset %02x" % off)
        return 0

    def mmio_store(self, c, a, v, cnt):
        off = a & 0xFF
        now = self.tnow(cnt)
        if a & 0x3FFFFF00:
            self.err(c, "MMIO address %08x outside the 256-byte window" % a)
        if off == 0x08:
            ok = self.sch.done_write(c.cid, v, now)
            if c.task is None or v != c.task:
                self.err(c, "DONE %08x does not match the current task %s" % (v, c.task))
            else:
                n = c.instret + cnt - c.task_start
                ph, idx = (v >> 16) & 3, v & 0xFF
                pos = c.instret + cnt
                c.max_gap = max(c.max_gap, pos - c.last_beat)
                self.task_log.append((ph, idx, c.cid, n, ok, (v >> 8) & 0xFF, c.task_start,
                                      c.max_gap, c.beats))
                self.check_r5(c, ph, idx)
            c.task = None
            c.slot = None
        elif off == 0x0C:
            if c.task is None:
                self.err(c, "HEARTBEAT outside a task")
            else:
                pos = c.instret + cnt
                c.max_gap = max(c.max_gap, pos - c.last_beat)
                c.last_beat = pos + 1
                c.beats += 1
            self.sch.heartbeat(c.cid, now)
        elif 0x10 <= off < 0x40:
            c.config[off] = v
            self.sch.config_write(off, v)
        elif off == 0x40:
            if len(c.config) != 12:
                self.err(c, "START before all 12 configuration registers were written")
            self.sch.start(now)
            if self.first_config is None:
                self.first_config = dict(c.config)
            elif c.config != self.first_config:
                self.err(c, "configuration differs from the first core's configuration")
            c.started_config = True
        else:
            self.err(c, "write to read-only or undefined MMIO offset %02x" % off)

    def grant(self, c, t, cnt):
        ph, idx = (t >> 16) & 3, t & 0xFF
        lo = self.sch.outbase[ph] + (idx << self.sch.slotlog2[ph])
        c.task = t
        c.slot = (lo, lo + (1 << self.sch.slotlog2[ph]))
        c.task_start = c.instret + cnt + 1      # count from the instruction after the TASK lw
        c.slot_written = set()
        c.last_beat = c.task_start
        c.max_gap = 0
        c.beats = 0
        # Poison the dead stack: [scratch base, sp)
        sp = c.regs[2]
        if c.slo <= sp <= c.shi:
            rb = self.rng.getrandbits
            for i in range(c.slo >> 2, sp >> 2):
                self.mem[i] = rb(32)

    def check_r5(self, c, ph, idx):
        lo, hi = c.slot
        missing = [a for a in range(lo, hi, 4) if a in self.golden and a not in c.slot_written]
        if missing:
            self.err(c, "R5: task %d/%d did not write %d checked slot words (first %05x)"
                     % (ph, idx, len(missing), missing[0]))

    # ---- RAM access rules ----
    def classify(self, c, a, store, size):
        """Check the rules. Returns the RAM byte address (bit 31 stripped)."""
        unc = a >> 31
        ra = a & 0x3FFFF
        if a & 0x7FFC0000:
            self.err(c, "wild address %08x" % a)
        if a & (size - 1):
            self.err(c, "misaligned %s of %d bytes at %08x" % ("store" if store else "load", size, a))
        if store and unc and size != 4:
            self.err(c, "uncached sub-word store (size %d) at %08x" % (size, a))
        if ra < IMAGE_END:
            if store:
                self.err(c, "store into the program image at %08x" % a)
        elif ra < INPUT_BASE:
            owner = (ra - SCRATCH_BASE) >> 13
            if owner != c.cid:
                self.err(c, "%s of core %d scratch at %08x" % ("store to" if store else "read",
                                                                 owner, a))
            elif unc:
                self.err(c, "uncached access to own scratch at %08x" % a)
        elif ra < INPUT_END:
            if store:
                self.err(c, "store into the input region at %08x" % a)
        else:
            if not unc:
                self.err(c, "cached %s of the output region at %08x (R3/R6)"
                         % ("store" if store else "read", a))
            if c.task is None:
                self.err(c, "output-region access outside a task at %08x" % a)
                return ra
            if store:
                lo, hi = c.slot
                if not lo <= ra < hi:
                    self.err(c, "store outside the current slot at %08x (R2)" % a)
                c.slot_written.add(ra)
            else:
                s = self.sch.slot_of(ra)
                tph = (c.task >> 16) & 3
                if s is None:
                    self.err(c, "read of the output region outside all slots at %08x" % a)
                elif s[0] >= tph:
                    own = s == (tph, c.task & 0xFF)
                    self.err(c, "read of %s slot %d/%d at %08x (R1/R4)"
                             % ("its OWN" if own else "a same/later-phase", s[0], s[1], a))
        return ra

    def load(self, c, a, size, signed, cnt):
        if (a >> 30) == 3:
            if size != 4 or a & 3:
                self.err(c, "sub-word or misaligned MMIO load at %08x" % a)
            return self.mmio_load(c, a, cnt)
        ra = self.classify(c, a, False, size)
        w = self.mem[(ra >> 2) & 0xFFFF]
        if size == 4:
            return w
        sh = (ra & 3) * 8
        if size == 1:
            v = (w >> sh) & 0xFF
            return (v - 0x100) & M32 if signed and v & 0x80 else v
        v = (w >> (sh & 16)) & 0xFFFF
        return (v - 0x10000) & M32 if signed and v & 0x8000 else v

    def store(self, c, a, v, size, cnt):
        if (a >> 30) == 3:
            if size != 4 or a & 3:
                self.err(c, "sub-word or misaligned MMIO store at %08x" % a)
            return self.mmio_store(c, a, v, cnt)
        ra = self.classify(c, a, True, size)
        i = (ra >> 2) & 0xFFFF
        if size == 4:
            self.mem[i] = v
        elif size == 1:
            sh = (ra & 3) * 8
            self.mem[i] = (self.mem[i] & ~(0xFF << sh) & M32) | ((v & 0xFF) << sh)
        else:
            sh = (ra & 2) * 8
            self.mem[i] = (self.mem[i] & ~(0xFFFF << sh) & M32) | ((v & 0xFFFF) << sh)

    # ------------------------------------------------------------------
    def run_core(self, c, n):
        """Execute up to n instructions on core c. Returns the number executed."""
        regs = c.regs
        pc = c.pc
        prog = self.prog
        mem = self.mem
        slo, shi = c.slo, c.shi
        cnt = 0
        try:
            while cnt < n:
                if pc & 3 or pc >= IMAGE_END:
                    c.trap = "instruction fetch at %08x" % pc
                    break
                k, rd, rs1, rs2, imm = prog[pc >> 2]
                cnt += 1
                if k == ADDI:
                    regs[rd] = (regs[rs1] + imm) & M32
                    pc += 4
                elif k == LW:
                    a = (regs[rs1] + imm) & M32
                    if slo <= a < shi and not a & 3:
                        v = mem[a >> 2]
                    else:
                        c.pc = pc
                        v = self.load(c, a, 4, False, cnt - 1)
                    if rd:
                        regs[rd] = v
                    pc += 4
                elif k == BNE:
                    pc = (pc + imm) & M32 if regs[rs1] != regs[rs2] else pc + 4
                elif k == SW:
                    a = (regs[rs1] + imm) & M32
                    if slo <= a < shi and not a & 3:
                        mem[a >> 2] = regs[rs2]
                    else:
                        c.pc = pc
                        self.store(c, a, regs[rs2], 4, cnt - 1)
                    pc += 4
                elif k == ADD:
                    regs[rd] = (regs[rs1] + regs[rs2]) & M32
                    pc += 4
                elif k == BEQ:
                    pc = (pc + imm) & M32 if regs[rs1] == regs[rs2] else pc + 4
                elif k == SLLI:
                    regs[rd] = (regs[rs1] << imm) & M32
                    pc += 4
                elif k == SRLI:
                    regs[rd] = regs[rs1] >> imm
                    pc += 4
                elif k == BLTU:
                    pc = (pc + imm) & M32 if regs[rs1] < regs[rs2] else pc + 4
                elif k == BGEU:
                    pc = (pc + imm) & M32 if regs[rs1] >= regs[rs2] else pc + 4
                elif k == LBU:
                    a = (regs[rs1] + imm) & M32
                    if INPUT_BASE <= a < INPUT_END or slo <= a < shi:
                        v = (mem[a >> 2] >> ((a & 3) << 3)) & 0xFF
                    else:
                        c.pc = pc
                        v = self.load(c, a, 1, False, cnt - 1)
                    if rd:
                        regs[rd] = v
                    pc += 4
                elif k == XOR:
                    regs[rd] = regs[rs1] ^ regs[rs2]
                    pc += 4
                elif k == ANDI:
                    regs[rd] = regs[rs1] & imm & M32
                    pc += 4
                elif k == OR:
                    regs[rd] = regs[rs1] | regs[rs2]
                    pc += 4
                elif k == AND:
                    regs[rd] = regs[rs1] & regs[rs2]
                    pc += 4
                elif k == SUB:
                    regs[rd] = (regs[rs1] - regs[rs2]) & M32
                    pc += 4
                elif k == SLL:
                    regs[rd] = (regs[rs1] << (regs[rs2] & 31)) & M32
                    pc += 4
                elif k == SRL:
                    regs[rd] = regs[rs1] >> (regs[rs2] & 31)
                    pc += 4
                elif k == SRA:
                    regs[rd] = (sext(regs[rs1], 32) >> (regs[rs2] & 31)) & M32
                    pc += 4
                elif k == SRAI:
                    regs[rd] = (sext(regs[rs1], 32) >> imm) & M32
                    pc += 4
                elif k == LUI:
                    regs[rd] = imm
                    pc += 4
                elif k == AUIPC:
                    regs[rd] = (pc + imm) & M32
                    pc += 4
                elif k == JAL:
                    t = (pc + imm) & M32
                    if rd:
                        regs[rd] = pc + 4
                    if t & 3:
                        c.trap = "misaligned jal target %08x" % t
                        break
                    pc = t
                elif k == JALR:
                    t = (regs[rs1] + imm) & 0xFFFFFFFE
                    if rd:
                        regs[rd] = pc + 4
                    if t & 3:
                        c.trap = "misaligned jalr target %08x" % t
                        break
                    pc = t
                elif k == BLT:
                    pc = (pc + imm) & M32 if (regs[rs1] ^ SIGN) < (regs[rs2] ^ SIGN) else pc + 4
                elif k == BGE:
                    pc = (pc + imm) & M32 if (regs[rs1] ^ SIGN) >= (regs[rs2] ^ SIGN) else pc + 4
                elif k == SLTU:
                    regs[rd] = 1 if regs[rs1] < regs[rs2] else 0
                    pc += 4
                elif k == SLT:
                    regs[rd] = 1 if (regs[rs1] ^ SIGN) < (regs[rs2] ^ SIGN) else 0
                    pc += 4
                elif k == SLTIU:
                    regs[rd] = 1 if regs[rs1] < (imm & M32) else 0
                    pc += 4
                elif k == SLTI:
                    regs[rd] = 1 if (regs[rs1] ^ SIGN) < ((imm & M32) ^ SIGN) else 0
                    pc += 4
                elif k == XORI:
                    regs[rd] = (regs[rs1] ^ imm) & M32
                    pc += 4
                elif k == ORI:
                    regs[rd] = (regs[rs1] | imm) & M32
                    pc += 4
                elif k == NOP:
                    pc += 4
                elif k in (LB, LH, LHU):
                    a = (regs[rs1] + imm) & M32
                    c.pc = pc
                    v = self.load(c, a, 1 if k == LB else 2, k != LHU, cnt - 1)
                    if rd:
                        regs[rd] = v
                    pc += 4
                elif k in (SB, SH):
                    a = (regs[rs1] + imm) & M32
                    c.pc = pc
                    self.store(c, a, regs[rs2], 1 if k == SB else 2, cnt - 1)
                    pc += 4
                elif k == EBREAK:
                    c.halted = True
                    break
                else:
                    c.trap = "illegal instruction %08x" % imm
                    break
        except Violation:
            c.pc = pc
            c.instret += cnt
            raise
        c.pc = pc
        c.instret += cnt
        if c.trap:
            self.errors.append("core %d pc %08x: TRAP %s" % (c.cid, pc, c.trap))
        return cnt

    # ------------------------------------------------------------------
    def run(self):
        mode, _, arg = self.sched.partition(":")
        arg = int(arg or 1)
        rr_next = 0
        next_wd = 0
        try:
            while True:
                live = [c for c in self.cores if not (c.halted or c.crashed or c.trap)]
                if not live:
                    break
                if self.now >= self.max_steps:
                    self.errors.append("step limit %d reached (deadlock or livelock?)"
                                       % self.max_steps)
                    break
                if mode == "rr":
                    c = self.cores[rr_next % len(self.cores)]
                    rr_next += 1
                    if c not in live:
                        continue
                    n = arg
                else:
                    c = self.rng.choice(live)
                    n = self.rng.randint(1, arg)
                if c.crash_at is not None:
                    n = min(n, c.crash_at - c.instret)
                    if n <= 0:
                        c.crashed = True
                        continue
                self.now += self.run_core(c, n)
                if self.now >= next_wd:
                    self.sch.watchdog(self.tnow())
                    next_wd = self.now + 64
                    if self.expire and self.now >= self.expire[0]:
                        if self.sch.force_expire(self.rng):
                            self.expire.pop(0)
        except Violation:
            pass
        return self.finish()

    def finish(self):
        for c in self.cores:
            if c.crashed:
                continue
            if c.halted and not c.got_end:
                self.errors.append("core %d reached ebreak without END" % c.cid)
            if not c.halted and not c.trap and not self.errors:
                self.errors.append("core %d did not halt" % c.cid)
        if not self.sch.finished and not any("step limit" in e for e in self.errors):
            self.errors.append("scheduler did not reach job end")
        mism = []
        for a, v in sorted(self.golden.items()):
            got = self.mem[(a >> 2) & 0xFFFF]
            if got != v:
                mism.append((a, v, got))
        self.mismatches = mism
        return not self.errors and not mism

    # ------------------------------------------------------------------
    def task_stats(self):
        """min/mean/max instructions per accepted task run, per phase."""
        out = {}
        for ph in sorted({t[0] for t in self.task_log}):
            ns = [t[3] for t in self.task_log if t[0] == ph and t[4]]
            gs = [t[7] for t in self.task_log if t[0] == ph and t[4]]
            if ns:
                out[ph] = dict(n=len(ns), min=min(ns), mean=sum(ns) / len(ns), max=max(ns),
                               gap_min=min(gs), gap_mean=sum(gs) / len(gs), gap_max=max(gs))
        return out


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[1])
    ap.add_argument("--program", required=True)
    ap.add_argument("--input", required=True)
    ap.add_argument("--golden", required=True)
    ap.add_argument("--cores", type=int, default=4)
    ap.add_argument("--sched", default="rr:1", help="rr:Q or rand:MAXLEN")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--crash", default=None, help="C:N, core C stops after N instructions")
    ap.add_argument("--lease", type=int, default=10 ** 12,
                    help="lease length in global instructions")
    ap.add_argument("--max-steps", type=int, default=50_000_000)
    ap.add_argument("--expire", default="",
                    help="comma list of global instruction counts; at each, revoke one lease")
    ap.add_argument("--json", default=None)
    ap.add_argument("--tasks", action="store_true", help="print every task run")
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args(argv)
    if not 1 <= a.cores <= 4:
        ap.error("--cores must be 1..4")
    crash = tuple(int(x) for x in a.crash.split(":")) if a.crash else None

    s = System(read_mem(a.program), read_mem(a.input), read_golden(a.golden),
               a.cores, a.sched, a.seed, lease=a.lease, crash=crash, max_steps=a.max_steps,
               expire=[int(x) for x in a.expire.split(",") if x])
    ok = s.run()
    ev = s.sch.ev
    stats = s.task_stats()
    label = "cores=%d sched=%s seed=%d%s%s" % (a.cores, a.sched, a.seed,
                                              " crash=%s" % a.crash if a.crash else "",
                                              " expire=%s" % a.expire if a.expire else "")
    if not a.quiet or not ok:
        print("%s %s  instr=%d per-core=%s grants=%s steals=%s stale=%s expiries=%d "
              "mismatches=%d/%d" % ("PASS" if ok else "FAIL", label, s.now,
                                    [c.instret for c in s.cores], ev["grants"][:a.cores],
                                    ev["steals"][:a.cores], ev["done_stale"][:a.cores],
                                    ev["expiries"], len(s.mismatches), len(s.golden)))
        for ph, st in stats.items():
            print("    phase %d: %3d runs, instr/task min %6d mean %8.1f max %6d;"
                  " max heartbeat gap min %5d mean %7.1f max %5d"
                  % (ph, st["n"], st["min"], st["mean"], st["max"],
                     st["gap_min"], st["gap_mean"], st["gap_max"]))
    for e in s.errors[:20]:
        print("  ERROR " + e)
    for addr, exp, got in s.mismatches[:10]:
        print("  MISMATCH %05x expected %08x got %08x" % (addr, exp, got))
    if a.tasks:
        for t in s.task_log:
            print("  task phase %d idx %2d core %d instr %6d %s epoch %d gap %d beats %d"
                  % (t[0], t[1], t[2], t[3], "ok" if t[4] else "stale", t[5], t[7], t[8]))
    if a.json:
        json.dump(dict(ok=ok, label=label, cores=a.cores, sched=a.sched, seed=a.seed,
                       crash=a.crash, total_instr=s.now,
                       per_core_instr=[c.instret for c in s.cores],
                       wait_reads=s.wait_reads, events=ev, task_stats=stats,
                       task_log=s.task_log, errors=s.errors,
                       mismatches=len(s.mismatches)), open(a.json, "w"), indent=1)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
