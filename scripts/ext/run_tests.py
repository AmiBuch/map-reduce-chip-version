#!/usr/bin/env python3
"""Directed tests of mc_sched_ext (tb/ext/tb_ext_unit.v).

  python3 scripts/ext/run_tests.py [--sched FILE] [-j 6] [-q]

--sched  replacement for rtl/ext/mc_sched_ext.v (mutation self-check).
Exit status is non-zero if any test fails.
"""
import argparse, os, shutil, subprocess, sys, tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))

# (test, VPOL, FENCE_EN, SAMPLE_S, Q, STEAL_EN)
TESTS = [
    ("verify_other",   1, 1, 0, 2, 1),
    ("verify_nofence", 1, 0, 0, 2, 1),
    ("fence",          1, 1, 0, 2, 1),
    ("vote_committer", 1, 1, 0, 2, 1),
    ("vote_verifier",  3, 1, 0, 2, 1),
    ("quarantine",     1, 1, 0, 2, 1),
    ("last_core",      3, 1, 0, 1, 1),
    ("barrier",        1, 1, 0, 2, 1),
    ("barrier",        2, 1, 0, 2, 1),
    ("barrier",        3, 1, 0, 2, 1),
    ("sample",         1, 1, 2, 2, 1),
    ("nosteal",        0, 0, 0, 2, 0),
    ("off",            0, 0, 0, 2, 1),
]


def one(t, sched, tmp):
    name, vp, fe, ss, q, se = t
    tag = f"{name}_v{vp}f{fe}s{ss}q{q}st{se}"
    exe = os.path.join(tmp, tag + ".vvp")
    cmd = ["iverilog", "-g2012", "-s", "tb_ext_unit", "-o", exe,
           f"-Ptb_ext_unit.VPOL={vp}", f"-Ptb_ext_unit.FENCE_EN={fe}",
           f"-Ptb_ext_unit.SAMPLE_S={ss}", f"-Ptb_ext_unit.Q={q}", f"-Ptb_ext_unit.STEAL_EN={se}",
           os.path.join(ROOT, "tb", "ext", "tb_ext_unit.v"), sched,
           os.path.join(ROOT, "rtl", "mc", "mc_sched.v")]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        return tag, False, "compile: " + (p.stdout + p.stderr)[:400]
    p = subprocess.run(["vvp", "-n", exe, f"+test={name}"], capture_output=True, text=True, timeout=300)
    lines = p.stdout.splitlines()
    ok = any(l.startswith("UNIT") and l.endswith("PASS") for l in lines)
    errs = [l for l in lines if l.startswith("ERROR")][:4]
    return tag, ok, "\n    ".join(errs) if errs else ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--sched", default=os.path.join(ROOT, "rtl", "ext", "mc_sched_ext.v"))
    ap.add_argument("-j", type=int, default=6)
    ap.add_argument("-q", action="store_true")
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="extunit_")
    try:
        with ThreadPoolExecutor(a.j) as ex:
            res = list(ex.map(lambda t: one(t, a.sched, tmp), TESTS))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    nf = 0
    for tag, ok, msg in res:
        nf += not ok
        if not a.q or not ok:
            print(f"{'PASS' if ok else 'FAIL'} {tag}" + (f"\n    {msg}" if msg and not ok else ""))
    print(f"SUMMARY tests={len(res)} pass={len(res) - nf} fail={nf}")
    return 1 if nf else 0


if __name__ == "__main__":
    sys.exit(main())
