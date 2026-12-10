#!/usr/bin/env python3
"""Run the full system testbench (tb/mc/tb_mc.v) on one job and check the
output region against golden.mem.

Usage:
  python3 scripts/rtl/run_system.py --program sw/build/wordcount/program.mem \
      --data ref/data/wordcount/uniform [--lease N] [--maxcycles N] \
      [--kill C:CYCLE ...] [--slow C:D ...] [--lat 4 --intv 1] [--keep DIR]

Prints the RESULT line from the testbench and a CHECK line.
Exit status 0 only if status=PASS and every golden word matches.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OUT_BASE = 0x20000


def compile_tb(exe, lat, intv, ncores, extra=()):
    srcs = [os.path.join(ROOT, "tb", "mc", "tb_mc.v")]
    srcs += sorted(os.path.join(ROOT, "rtl", "mc", f)
                   for f in os.listdir(os.path.join(ROOT, "rtl", "mc")) if f.endswith(".v"))
    srcs += sorted(os.path.join(ROOT, "rtl", "core", f)
                   for f in os.listdir(os.path.join(ROOT, "rtl", "core")) if f.endswith(".v"))
    cmd = ["iverilog", "-g2012", "-s", "tb_mc", f"-Ptb_mc.MEM_LATENCY={lat}",
           f"-Ptb_mc.MEM_INTERVAL={intv}", f"-Ptb_mc.NCORES={ncores}", "-o", exe] + list(extra) + srcs
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.returncode != 0:
        print(p.stdout)
        sys.exit(2)


def check_golden(out_path, golden_path):
    words = [int(l, 16) for l in open(out_path) if l.strip()]
    bad = 0
    total = 0
    first = []
    for line in open(golden_path):
        parts = line.split()
        if len(parts) != 2:
            continue
        addr, val = int(parts[0], 16), int(parts[1], 16)
        total += 1
        got = words[(addr - OUT_BASE) >> 2]
        if got != val:
            bad += 1
            if len(first) < 5:
                first.append(f"{addr:08x}: got {got:08x} exp {val:08x}")
    return total, bad, first


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--program", required=True)
    ap.add_argument("--data", required=True, help="dir with input.mem and golden.mem")
    ap.add_argument("--lease", type=int, default=None)
    ap.add_argument("--maxcycles", type=int, default=5000000)
    ap.add_argument("--kill", action="append", default=[])
    ap.add_argument("--slow", action="append", default=[])
    ap.add_argument("--lat", type=int, default=4)
    ap.add_argument("--intv", type=int, default=1)
    ap.add_argument("--ncores", type=int, default=4)
    ap.add_argument("--keep", default=None)
    a = ap.parse_args()

    # A temporary folder holds the compiled simulator and out.mem (about 2 MB).
    # It is deleted on every exit path unless --keep names a folder to keep.
    tmp = a.keep or tempfile.mkdtemp(prefix="t1run_")
    try:
        exe = os.path.join(tmp, "tb_mc.out")
        out = os.path.join(tmp, "out.mem")
        compile_tb(exe, a.lat, a.intv, a.ncores)
        args = ["vvp", "-n", exe, f"+program={a.program}",
                f"+input={os.path.join(a.data, 'input.mem')}", f"+out={out}",
                f"+maxcycles={a.maxcycles}"]
        if a.lease is not None:
            args.append(f"+lease={a.lease}")
        for k in a.kill:
            c, cyc = k.split(":")
            args.append(f"+kill{int(c)}={int(cyc)}")
        for s in a.slow:
            c, d = s.split(":")
            args.append(f"+slow{int(c)}={int(d)}")
        p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        res = [l for l in p.stdout.splitlines() if l.startswith("RESULT")]
        for l in p.stdout.splitlines():
            if l.startswith("TRAP") or l.startswith("ERROR"):
                print(l)
        print(res[0] if res else "RESULT status=NONE")
        ok = bool(res) and "status=PASS" in res[0]
        if os.path.exists(out):
            total, bad, first = check_golden(out, os.path.join(a.data, "golden.mem"))
            print(f"CHECK golden_words={total} mismatches={bad}")
            for f in first:
                print("  " + f)
            ok = ok and bad == 0
        else:
            ok = False
        sys.exit(0 if ok else 1)
    finally:
        if not a.keep:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
