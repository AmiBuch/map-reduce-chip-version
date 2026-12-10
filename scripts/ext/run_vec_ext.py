#!/usr/bin/env python3
"""Equivalence proof, part (a): replay the 416 WP-VER vector files on
rtl/ext/mc_sched_ext.v with VPOL=0, FENCE_EN=0, SAMPLE_S=0, STEAL_EN=1.

  python3 scripts/ext/run_vec_ext.py [--rtl FILE] [-j 6]

The bench tb/ext/tb_sched_vec_ext.v is a copy of ver/tb_sched_vec.v with only
the DUT module name changed. ver/ is read only; run_one() is reused from it.
Exit status 0 only if every file passes.
"""
import argparse, glob, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "ver"))
from run_vec import run_one  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rtl", default=os.path.join(ROOT, "rtl", "ext", "mc_sched_ext.v"))
    ap.add_argument("--dir", default=os.path.join(ROOT, "ver", "vectors"))
    ap.add_argument("-j", type=int, default=6)
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="extvec_")
    try:
        exe = os.path.join(tmp, "tb.vvp")
        cmd = ["iverilog", "-g2005", "-o", exe, "-s", "tb_sched_vec_ext",
               os.path.join(ROOT, "tb", "ext", "tb_sched_vec_ext.v"), a.rtl,
               os.path.join(ROOT, "rtl", "mc", "mc_sched.v")]
        p = subprocess.run(cmd, capture_output=True, text=True)
        if p.returncode != 0:
            print(p.stdout + p.stderr)
            return 2
        bases = sorted(f[:-4] for f in glob.glob(os.path.join(a.dir, "*.vec")))
        with ThreadPoolExecutor(a.j) as ex:
            results = list(ex.map(lambda b: run_one(exe, b), bases))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    nfail = 0
    for name, ok, cyc, mm, res in results:
        if not ok:
            nfail += 1
            if nfail <= 10:
                print(f"FAIL {name}: {res}")
                for m in mm[:3]:
                    print("     ", m)
    print(f"SUMMARY rtl={os.path.relpath(a.rtl, ROOT)} files={len(results)} "
          f"pass={len(results) - nfail} fail={nfail} cycles={sum(r[2] for r in results)}")
    return 0 if nfail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
