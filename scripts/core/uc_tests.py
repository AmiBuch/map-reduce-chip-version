#!/usr/bin/env python3
"""WP-CORE directed uncached tests.

Runs every tb/core/tests/uc/*.mem program on tb/core/tb_uc.v with the
rtl/core copy, for several memory timings, and checks automatically:
  - the program self-check passed (a0 == 1; gp names the failing check),
  - the testbench found no error (protocol, bit-31 tag, arrays changed
    during an uncached request, trap, timeout),
  - the counts of bit-31 reads and writes at the memory port equal the
    "# EXPECT uc_reads=N uc_writes=M" line in the .asm file,
  - every "# EXPECT_MEM <addr> <word>" line holds in the final RAM dump.

--uncached-en 0 runs the same tests as a negative control (they must fail).
Usage: uc_tests.py [--timings 4/2,2/1,6/3] [--uncached-en 1] [--core DIR]
Exit code: 0 if every run passes (or, with --expect-fail, if every run fails).
"""
import argparse
import concurrent.futures as cf
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
CORE_FILES = ["hart.v", "cache.v", "alu.v", "rf.v", "imm.v", "inst_decode.v",
              "hazard_detection.v"]


def parse_expect(asm):
    exp = {"mem": []}
    for line in open(asm):
        m = re.match(r"#\s*EXPECT\s+uc_reads=(\d+)\s+uc_writes=(\d+)", line)
        if m:
            exp["uc_reads"], exp["uc_writes"] = int(m.group(1)), int(m.group(2))
        m = re.match(r"#\s*EXPECT_MEM\s+(0x[0-9a-fA-F]+)\s+(0x[0-9a-fA-F]+)", line)
        if m:
            exp["mem"].append((int(m.group(1), 16), int(m.group(2), 16)))
    return exp


def read_dump(path):
    data = []
    addr = 0
    mem = {}
    for line in open(path):
        line = line.split("//")[0].strip()
        if not line:
            continue
        for tok in line.split():
            if tok.startswith("@"):
                addr = int(tok[1:], 16)
            else:
                mem[addr] = int(tok, 16)
                addr += 1
    return mem


def word(mem, a):
    return sum(mem.get(a + i, 0) << (8 * i) for i in range(4))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--core", default=os.path.join(ROOT, "rtl/core"))
    ap.add_argument("--tests", default=os.path.join(ROOT, "tb/core/tests/uc"))
    ap.add_argument("--timings", default="4/2,2/1,3/1,6/3,8/4,12/6")
    ap.add_argument("--uncached-en", type=int, default=1)
    ap.add_argument("--expect-fail", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()

    timings = [tuple(int(x) for x in t.split("/")) for t in a.timings.split(",")]
    tests = sorted(f[:-4] for f in os.listdir(a.tests) if f.endswith(".mem"))
    work = tempfile.mkdtemp(prefix="wpcore_uc_")

    def build(L, I):
        out = os.path.join(work, "uc_L%d_I%d.vvp" % (L, I))
        cmd = ["iverilog", "-g2012", "-s", "uc_tb", "-o", out,
               "-Puc_tb.MEM_LATENCY=%d" % L, "-Puc_tb.MEM_INTERVAL=%d" % I,
               "-Puc_tb.UNCACHED_EN=%d" % a.uncached_en,
               os.path.join(ROOT, "tb/core/tb_uc.v"), os.path.join(ROOT, "tb/core/tb_memory.v")]
        cmd += [os.path.join(a.core, f) for f in CORE_FILES]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode:
            raise RuntimeError(r.stdout + r.stderr)
        return out

    def runone(t, L, I, vvp):
        dump = os.path.join(work, "%s_L%d_I%d.dump" % (t, L, I))
        r = subprocess.run(["vvp", "-n", vvp, "+prog=" + os.path.join(a.tests, t + ".mem"),
                            "+dump=" + dump], capture_output=True, text=True, timeout=600)
        return r.stdout, dump

    with cf.ThreadPoolExecutor(os.cpu_count() or 4) as ex:
        vvps = {k: ex.submit(build, *k) for k in timings}
        vvps = {k: f.result() for k, f in vvps.items()}
        futs = {(t, L, I): ex.submit(runone, t, L, I, vvps[(L, I)])
                for (L, I) in timings for t in tests}
        res = {k: f.result() for k, f in futs.items()}

    print("%-14s %-5s %7s %5s %-8s %-4s %-9s %-9s %-7s %-6s %s" % (
        "test", "L/I", "cycles", "a0", "gp", "err", "uc_reads", "uc_writes", "mem", "result",
        "notes"))
    npass = nfail = 0
    for (L, I) in timings:
        for t in tests:
            out, dump = res[(t, L, I)]
            exp = parse_expect(os.path.join(a.tests, t + ".asm"))
            m = re.search(r"RESULT a0=(\w+) gp=(\w+) cycles=(\d+) insts=(\d+) uc_reads=(\d+) "
                          r"uc_writes=(\d+) c_reads=(\d+) c_writes=(\d+) errors=(\d+)", out)
            notes = []
            if not m:
                notes.append("no RESULT line")
                ok = False
                a0 = gp = "-"
                cyc = ur = uw = err = -1
                memok = "-"
            else:
                a0, gp = m.group(1), m.group(2)
                cyc, ur, uw, err = int(m.group(3)), int(m.group(5)), int(m.group(6)), int(m.group(9))
                ok = True
                if a0 != "00000001":
                    ok = False
                    notes.append("self-check failed at gp=%d" % int(gp, 16))
                if err:
                    ok = False
                    notes += [l for l in out.splitlines() if l.startswith("ERROR")][:3]
                if ur != exp.get("uc_reads") or uw != exp.get("uc_writes"):
                    ok = False
                    notes.append("expected uc_reads=%s uc_writes=%s" % (
                        exp.get("uc_reads"), exp.get("uc_writes")))
                mem = read_dump(dump) if os.path.exists(dump) else {}
                bad = [(ad, v, word(mem, ad)) for ad, v in exp["mem"] if word(mem, ad) != v]
                memok = "%d/%d" % (len(exp["mem"]) - len(bad), len(exp["mem"]))
                if bad:
                    ok = False
                    notes += ["mem[%05x]=%08x want %08x" % (ad, got, v) for ad, v, got in bad[:3]]
            c = re.search(r"COVER (.*)", out)
            if c:
                notes.append(c.group(1))
            if ok:
                npass += 1
            else:
                nfail += 1
            print("%-14s %-5s %7d %5s %-8s %-4d %-9d %-9d %-7s %-6s %s" % (
                t, "%d/%d" % (L, I), cyc, a0[-4:], gp, err, ur, uw, memok,
                "PASS" if ok else "FAIL", "; ".join(notes)))
            if a.verbose:
                print(out)
    print("runs: %d  pass: %d  fail: %d  (UNCACHED_EN=%d)" % (npass + nfail, npass, nfail,
                                                             a.uncached_en))
    if a.expect_fail:
        good = npass == 0
        print("RESULT: %s (negative control: every run must fail)" % ("PASS" if good else "FAIL"))
        return 0 if good else 1
    print("RESULT: %s" % ("PASS" if nfail == 0 else "FAIL"))
    return 0 if nfail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
