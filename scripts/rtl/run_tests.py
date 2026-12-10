#!/usr/bin/env python3
"""WP-RTL unit-test runner.

Runs:
  1. the course validator on the synthesizable RTL in rtl/mc/
     (mc_simonly.v is simulation-only and is replaced by validate_stubs.v);
  2. tb_memsys over several (latency, interval) configurations and seeds;
  3. tb_sched (directed scheduler tests).

Exit status 0 only if everything passes.

Usage: python3 scripts/rtl/run_tests.py [--quick] [--rtl-dir DIR] [--no-validate]
  --rtl-dir lets the mutation self-check run the tests on a scratch copy.
"""
import argparse
import os
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
VALIDATOR = os.path.expanduser("~/.local/bin/ece552")

MEMSYS_CFGS = [(4, 1), (1, 1), (2, 3), (6, 2), (40, 1)]
MEMSYS_SEEDS = [1, 2, 3, 7, 11]


def run(cmd, timeout=900):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, timeout=timeout)
    return p.returncode, p.stdout


def validate(rtl):
    files = [os.path.join(rtl, f) for f in
             ("mc_port.v", "mc_memsys.v", "mc_sched.v", "mc_top.v")]
    files.append(os.path.join(ROOT, "scripts", "rtl", "validate_stubs.v"))
    core = os.path.join(ROOT, "rtl", "core")
    if os.path.isdir(core):  # mc_top instantiates hart
        files += sorted(os.path.join(core, f) for f in os.listdir(core) if f.endswith(".v"))
    rc, out = run([VALIDATOR, "validate", "-w"] + files)
    ok = rc == 0
    print(f"[{'PASS' if ok else 'FAIL'}] validator (ece552 validate -w) on rtl/mc/*.v")
    if not ok:
        print(out[-4000:])
    return ok


def memsys(rtl, tmp, quick):
    ok_all = True
    # quick mode keeps one config of each kind: base, interval > 1, deep pipeline
    cfgs = [(4, 1), (2, 3), (40, 1)] if quick else MEMSYS_CFGS
    seeds = MEMSYS_SEEDS[:2] if quick else MEMSYS_SEEDS
    srcs = [os.path.join(ROOT, "tb", "mc", "tb_memsys.v")] + \
           [os.path.join(rtl, f) for f in ("mc_port.v", "mc_memsys.v", "mc_simonly.v")]
    for lat, intv in cfgs:
        exe = os.path.join(tmp, f"tbm_{lat}_{intv}.out")
        rc, out = run(["iverilog", "-g2012", f"-Ptb_memsys.LAT={lat}",
                       f"-Ptb_memsys.INTV={intv}", "-o", exe] + srcs)
        if rc != 0:
            print(f"[FAIL] tb_memsys compile LAT={lat} INTV={intv}\n{out}")
            ok_all = False
            continue
        for seed in seeds:
            rc, out = run(["vvp", "-n", exe, f"+seed={seed}"])
            ok = "TB_MEMSYS PASS" in out
            info = [l for l in out.splitlines() if l.startswith("INFO: crashed")]
            print(f"[{'PASS' if ok else 'FAIL'}] tb_memsys LAT={lat} INTV={intv} seed={seed}"
                  + (f"  ({info[0][6:]})" if info else ""))
            if not ok:
                ok_all = False
                errs = [l for l in out.splitlines() if "ERROR" in l and "wild address" not in l]
                print("\n".join(errs[:10]))
    return ok_all


def sched(rtl, tmp):
    exe = os.path.join(tmp, "tbs.out")
    rc, out = run(["iverilog", "-g2012", "-o", exe,
                   os.path.join(ROOT, "tb", "mc", "tb_sched.v"),
                   os.path.join(rtl, "mc_sched.v")])
    if rc != 0:
        print(f"[FAIL] tb_sched compile\n{out}")
        return False
    rc, out = run(["vvp", "-n", exe])
    ok = "TB_SCHED PASS" in out
    line = [l for l in out.splitlines() if l.startswith("TB_SCHED")]
    print(f"[{'PASS' if ok else 'FAIL'}] tb_sched: {line[0] if line else 'no result line'}")
    if not ok:
        errs = [l for l in out.splitlines() if "ERROR" in l]
        print("\n".join(errs[:15]))
    return ok


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--rtl-dir", default=os.path.join(ROOT, "rtl", "mc"))
    ap.add_argument("--no-validate", action="store_true")
    ap.add_argument("--only", choices=["memsys", "sched"], default=None)
    a = ap.parse_args()
    rtl = os.path.abspath(a.rtl_dir)
    ok = True
    with tempfile.TemporaryDirectory() as tmp:
        if not a.no_validate and a.only is None:
            ok &= validate(rtl)
        if a.only in (None, "memsys"):
            ok &= memsys(rtl, tmp, a.quick)
        if a.only in (None, "sched"):
            ok &= sched(rtl, tmp)
    print("ALL PASS" if ok else "SOME TESTS FAILED")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
