#!/usr/bin/env python3
"""WP-CORE differential regression.

Runs every course test (and the WP-CORE cached-only stress tests in
tb/core/tests/stress, on a larger preset data memory) on three cores under
several memory timings:
  orig : the original Project 7 core (read only, from ece552-rv32i-core)
  uc0  : rtl/core copy with UNCACHED_EN=0
  uc1  : rtl/core copy with UNCACHED_EN=1
For each (test, timing) it compares the FULL simulator output (retire trace,
cycle count, instruction count, CPI) of uc0 and uc1 against orig.
Prints a table and exits non-zero on any mismatch or simulator problem.

Usage: regress.py [--orig DIR] [--core DIR] [--tests DIR] [--timings 4/2,2/1,...]
                  [--work DIR] [--keep]
"""
import argparse
import concurrent.futures as cf
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
ORIG = "/home/amiabuch/CS552/ece552-rv32i-core/Project7"
CORE_FILES = ["hart.v", "cache.v", "alu.v", "rf.v", "imm.v", "inst_decode.v",
              "hazard_detection.v"]
DEFAULT_TIMINGS = "4/2,2/1,3/1,6/3,8/4,5/1,3/2"


def sh(cmd, cwd=None):
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError("command failed: %s\n%s%s" % (" ".join(cmd), r.stdout, r.stderr))
    return r.stdout


# Testbench parameters per test group. "course" keeps the course defaults.
GROUP_PARAMS = {
    "course": [],
    "stress": ["-Phart_tb.IMEM_SIZE=4096", "-Phart_tb.DMEM_SIZE=65536",
               "-Phart_tb.DMEM_INIT=1", "-Phart_tb.MAX_CYCLES=200000"],
}


def compile_variant(work, group, name, core_dir, lat, itv, uc):
    out = os.path.join(work, "%s_%s_L%d_I%d.vvp" % (group, name, lat, itv))
    cmd = ["iverilog", "-g2012", "-s", "hart_tb", "-o", out,
           "-Phart_tb.MEM_LATENCY=%d" % lat, "-Phart_tb.MEM_INTERVAL=%d" % itv]
    cmd += GROUP_PARAMS[group]
    if uc is not None:
        cmd += ["-DHAS_UNCACHED_EN", "-Phart_tb.UNCACHED_EN=%d" % uc]
    cmd += [os.path.join(ROOT, "tb/core/tb.v"), os.path.join(ROOT, "tb/core/tb_memory.v")]
    cmd += [os.path.join(core_dir, f) for f in CORE_FILES]
    sh(cmd)
    return out


def run(vvp, mem):
    r = subprocess.run(["vvp", "-n", vvp, "+prog=" + mem], capture_output=True, text=True,
                       timeout=600)
    # Drop the VCD/Icarus status line ("... $finish called ...") that holds a path.
    lines = [l for l in r.stdout.splitlines() if "$finish called" not in l]
    return "\n".join(lines) + "\n"


def summary(out):
    m = re.search(r"Program halted after\s+(\d+) cycles", out)
    cyc = int(m.group(1)) if m else -1
    m = re.search(r"Total instructions retired:\s+(\d+)", out)
    ins = int(m.group(1)) if m else -1
    a0 = re.findall(r"w\[\s*10\]=([0-9a-f]{8})", out)
    halted = "did not halt" not in out and cyc >= 0
    return cyc, ins, (a0[-1] if a0 else "--------"), halted


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--orig", default=ORIG)
    ap.add_argument("--core", default=os.path.join(ROOT, "rtl/core"))
    ap.add_argument("--tests", default=os.path.join(ROOT, "tb/core/tests/course"))
    ap.add_argument("--stress", default=os.path.join(ROOT, "tb/core/tests/stress"),
                    help="cached-only stress tests; empty string to skip")
    ap.add_argument("--timings", default=DEFAULT_TIMINGS)
    ap.add_argument("--work", default=None)
    ap.add_argument("--keep", action="store_true")
    a = ap.parse_args()

    timings = [tuple(int(x) for x in t.split("/")) for t in a.timings.split(",")]
    tests = [("course", a.tests, f[:-4]) for f in sorted(os.listdir(a.tests))
             if f.endswith(".mem")]
    if a.stress:
        tests += [("stress", a.stress, f[:-4]) for f in sorted(os.listdir(a.stress))
                  if f.endswith(".mem")]
    groups = sorted(set(g for g, _, _ in tests))
    if not tests:
        print("no .mem files in %s (run scripts/core/build_tests.sh first)" % a.tests)
        return 2
    work = a.work or tempfile.mkdtemp(prefix="wpcore_regress_")
    os.makedirs(work, exist_ok=True)

    variants = [("orig", a.orig, None), ("uc0", a.core, 0), ("uc1", a.core, 1)]
    vvps = {}
    with cf.ThreadPoolExecutor(os.cpu_count() or 4) as ex:
        futs = {ex.submit(compile_variant, work, g, n, d, L, I, u): (g, n, L, I)
                for g in groups for (L, I) in timings for (n, d, u) in variants}
        for f, k in futs.items():
            vvps[k] = f.result()

        jobs = {}
        for (L, I) in timings:
            for (g, d, t) in tests:
                mem = os.path.join(d, t + ".mem")
                for (n, _, _) in variants:
                    jobs[(t, L, I, n)] = ex.submit(run, vvps[(g, n, L, I)], mem)
        outs = {k: f.result() for k, f in jobs.items()}

    if a.keep:
        for (t, L, I, n), o in outs.items():
            with open(os.path.join(work, "%s_L%d_I%d_%s.log" % (t, L, I, n)), "w") as fh:
                fh.write(o)

    hdr = "%-22s %-6s %8s %6s %-8s %-6s %-6s %s" % (
        "test", "L/I", "cycles", "insts", "a0", "uc0", "uc1", "halted")
    print(hdr)
    print("-" * len(hdr))
    same = diff = 0
    bad_runs = 0
    for (L, I) in timings:
        for (_, _, t) in tests:
            o = outs[(t, L, I, "orig")]
            cyc, ins, a0, halted = summary(o)
            res = []
            for n in ("uc0", "uc1"):
                if outs[(t, L, I, n)] == o:
                    same += 1
                    res.append("SAME")
                else:
                    diff += 1
                    res.append("DIFF")
            if not halted:
                bad_runs += 1
            print("%-22s %-6s %8d %6d %-8s %-6s %-6s %s" % (
                t, "%d/%d" % (L, I), cyc, ins, a0, res[0], res[1], "yes" if halted else "NO"))
    total = same + diff
    print("-" * len(hdr))
    print("comparisons: %d  identical: %d  different: %d  runs-not-halted(orig): %d"
          % (total, same, diff, bad_runs))
    if not a.keep and a.work is None:
        shutil.rmtree(work, ignore_errors=True)
    else:
        print("work dir: %s" % work)
    if diff or bad_runs:
        print("RESULT: FAIL")
        return 1
    print("RESULT: PASS")
    return 0


if __name__ == "__main__":
    sys.exit(main())
