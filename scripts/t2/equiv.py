#!/usr/bin/env python3
"""Faithful-copy check: tb_t2 with SCHED_KIND = 0 must print the same RESULT
fields (all fields of tb_mc) as tb/mc/tb_mc.v, on the same runs.

Runs (lease 15000, L = 4, I = 1):
  wc_ff    wordcount uniform, fault-free
  wc_kill  wordcount uniform, core 2 crash at cycle 60000
  sort_ff  sort uniform, fault-free

tb_mc is compiled here from the read-only tier 1 files (same command as
scripts/rtl/run_system.py). At most --jobs simulations run in parallel.
Exit 0 only if every run is PASS, matches golden, and all common RESULT
fields are identical.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import run_t2  # noqa: E402

ROOT = run_t2.ROOT
RUNS = [
    ("wc_ff", "wordcount", "uniform", []),
    ("wc_kill", "wordcount", "uniform", ["2:60000"]),
    ("sort_ff", "sort", "uniform", []),
]


def compile_mc(exe):
    srcs = [os.path.join(ROOT, "tb", "mc", "tb_mc.v")]
    for d in ("rtl/mc", "rtl/core"):
        p = os.path.join(ROOT, d)
        srcs += sorted(os.path.join(p, f) for f in os.listdir(p) if f.endswith(".v"))
    cmd = ["iverilog", "-g2012", "-s", "tb_mc", "-Ptb_mc.MEM_LATENCY=4",
           "-Ptb_mc.MEM_INTERVAL=1", "-Ptb_mc.NCORES=4", "-o", exe] + srcs
    subprocess.run(cmd, check=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--lease", type=int, default=15000)
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="t2eq_")
    exe_mc = os.path.join(tmp, "tb_mc.out")
    exe_t2 = os.path.join(tmp, "tb_t2_k0.out")
    compile_mc(exe_mc)
    run_t2.compile_tb(exe_t2, 0)

    jobs = []
    for name, job, inp, kills in RUNS:
        prog = os.path.join(ROOT, "sw", "build", job, "program.mem")
        data = os.path.join(ROOT, "ref", "data", job, inp)
        for kind, exe in (("mc", exe_mc), ("t2k0", exe_t2)):
            wd = os.path.join(tmp, f"{name}_{kind}")
            os.makedirs(wd)
            jobs.append((name, kind, exe, prog, data, kills, wd))

    def go(j):
        name, kind, exe, prog, data, kills, wd = j
        return (name, kind) + run_t2.run(exe, prog, data, a.lease, 5000000, kills, (), (), workdir=wd)

    with ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(go, jobs))
    by = {(r[0], r[1]): r for r in res}
    all_ok = True
    for name, _, _, _ in RUNS:
        _, _, ok1, r1, c1, _ = by[(name, "mc")]
        _, _, ok2, r2, c2, _ = by[(name, "t2k0")]
        d1, d2 = run_t2.parse_result(r1), run_t2.parse_result(r2)
        diff = [k for k in d1 if d1.get(k) != d2.get(k)]
        same = ok1 and ok2 and not diff
        all_ok &= same
        print(f"[{'SAME' if same else 'DIFF'}] {name}: tb_mc cycles={d1.get('cycles')} "
              f"tb_t2(k0) cycles={d2.get('cycles')} fields_compared={len(d1)} "
              f"differing={diff} golden: {c1} / {c2}")
        if not same:
            print("  tb_mc :", r1)
            print("  tb_t2 :", r2)
    shutil.rmtree(tmp, ignore_errors=True)
    print("EQUIV PASS" if all_ok else "EQUIV FAIL")
    sys.exit(0 if all_ok else 1)


if __name__ == "__main__":
    main()
