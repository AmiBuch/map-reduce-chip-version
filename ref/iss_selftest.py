#!/usr/bin/env python3
"""
iss_selftest.py -- cross-check the ISS on hand-written snippets with known results.

1. sw/build/selftest/program.mem (assembled by GNU as from sw/selftest/selftest.S):
   run on one core with the rule checker off, compare every register with values
   computed by hand (see the comments in selftest.S).
2. Encodings our core must reject (ecall, fence, a CSR read, mul, an amo):
   each must stop the core with a TRAP.
3. A decode table spot check against encodings from the RISC-V spec.
Exit status 0 = all pass.
"""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import iss  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
EXPECT = {
    1: 0xFFFFFFFB, 2: 3, 3: 1, 4: 0, 5: 1, 6: 1, 7: 0xFFFFFFFF, 8: 0x1FFFFFFF,
    9: 0x18000000, 10: 0xFFFFFFFD, 11: 0x8000, 12: 0x80FF7F01, 13: 1, 14: 0x7F,
    15: 0xFFFFFFFF, 16: 0xFF, 17: 0xFFFF80FF, 18: 0x80FF, 19: 0x00037F01,
    20: 0xFB037F01, 22: 0, 23: 0, 24: 0xF0, 25: 2, 26: 8, 27: 4, 28: 0x80000000,
    29: 0, 30: 0xF, 31: 0,
}


def run_words(words):
    s = iss.System(words, [], {}, 1, "rr:1000", 1, rules=False, max_steps=100000)
    s.run()
    return s


def main():
    fails = 0
    mem = os.path.join(ROOT, "sw/build/selftest/program.mem")
    s = run_words(iss.read_mem(mem))
    c = s.cores[0]
    if not c.halted or c.trap:
        print("FAIL snippet did not reach ebreak: trap=%s" % c.trap)
        fails += 1
    for r, v in sorted(EXPECT.items()):
        if c.regs[r] != v:
            print("FAIL x%d = %08x, expected %08x" % (r, c.regs[r], v))
            fails += 1
    print("snippet: %d instructions, %d register checks, %d failures"
          % (c.instret, len(EXPECT), fails))

    illegal = {"ecall": 0x00000073, "fence": 0x0FF0000F, "csrr cycle": 0xC0002573,
               "mul": 0x02B50533, "amoadd.w": 0x00B5252F, "divu": 0x02B55533,
               "mret": 0x30200073, "jalr f3=1": 0x00009067, "zero word": 0x00000000}
    for name, w in illegal.items():
        s = run_words([0x00100093, w, 0x00100073])          # addi x1,x0,1; X; ebreak
        ok = s.cores[0].trap is not None and not s.cores[0].halted
        print("%s illegal %-11s %08x -> %s" % ("ok  " if ok else "FAIL", name, w,
                                              s.cores[0].trap or "no trap"))
        fails += not ok

    # decode spot checks: (word, expected tuple)
    table = [
        (0xFE000EE3, (iss.BEQ, 0, 0, 0, -4)),        # beq x0,x0,-4
        (0x800000EF, (iss.JAL, 1, 0, 0, -(1 << 20))),  # jal x1,-1MiB
        (0xFFF00093, (iss.ADDI, 1, 0, 0, -1)),       # addi x1,x0,-1
        (0xFE112E23, (iss.SW, 0, 2, 1, -4)),         # sw x1,-4(x2)
        (0x41F0D093, (iss.SRAI, 1, 1, 0, 31)),       # srai x1,x1,31
    ]
    for w, exp in table:
        got = iss.decode(w)
        ok = got == exp
        print("%s decode %08x -> %s" % ("ok  " if ok else "FAIL", w, got))
        fails += not ok
    print("ISS SELFTEST %s" % ("PASS" if not fails else "FAIL (%d)" % fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
