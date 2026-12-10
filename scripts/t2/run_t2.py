#!/usr/bin/env python3
"""Run the tier 2 system testbench (tb/t2/tb_t2.v) on one job and check the
output region against golden.mem. Same flow and RESULT format as
scripts/rtl/run_system.py, plus:

  --sched 0|1          0 = tier 1 mc_sched, 1 = tier 2 mc_ring (default 1)
  --tilekill C:CYCLE   tile crash (core C and its queue unit stop)
  --exe FILE           reuse a compiled simulator (compiled if missing)

Usage:
  python3 scripts/t2/run_t2.py --program sw/build/wordcount/program.mem \
      --data ref/data/wordcount/uniform --lease 15000 [--sched 1] \
      [--kill C:CYCLE ...] [--tilekill C:CYCLE ...] [--slow C:D ...]

Prints the RESULT line and a CHECK line. Exit 0 only if status=PASS and
every golden word matches. out.mem is deleted after the check (disk space)
unless --keep is given.
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OUT_BASE = 0x20000


def sources(rtl_t2=None):
    rtl_t2 = rtl_t2 or os.path.join(ROOT, "rtl", "t2")
    srcs = [os.path.join(ROOT, "tb", "t2", "tb_t2.v")]
    for d in (rtl_t2, os.path.join(ROOT, "rtl", "mc"), os.path.join(ROOT, "rtl", "core")):
        srcs += sorted(os.path.join(d, f) for f in os.listdir(d) if f.endswith(".v"))
    return srcs


def compile_tb(exe, sched, lat=4, intv=1, ncores=4, rtl_t2=None, extra=()):
    cmd = ["iverilog", "-g2012", "-s", "tb_t2", f"-Ptb_t2.SCHED_KIND={sched}",
           f"-Ptb_t2.MEM_LATENCY={lat}", f"-Ptb_t2.MEM_INTERVAL={intv}",
           f"-Ptb_t2.NCORES={ncores}", "-o", exe] + list(extra) + sources(rtl_t2)
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.returncode != 0:
        print(p.stdout)
        sys.exit(2)


def check_golden(out_path, golden_path):
    words = [int(l, 16) for l in open(out_path) if l.strip()]
    bad = total = 0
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


def run(exe, program, data, lease=None, maxcycles=5000000, kills=(), tilekills=(),
        slows=(), workdir=None, keep=False):
    """Run one simulation. Returns (ok, result_line, check_line, extra_lines)."""
    tmp = workdir or tempfile.mkdtemp(prefix="t2run_")
    out = os.path.join(tmp, "out.mem")
    args = ["vvp", "-n", exe, f"+program={program}",
            f"+input={os.path.join(data, 'input.mem')}", f"+out={out}",
            f"+maxcycles={maxcycles}"]
    if lease is not None:
        args.append(f"+lease={lease}")
    for k in kills:
        c, cyc = k.split(":")
        args.append(f"+kill{int(c)}={int(cyc)}")
    for k in tilekills:
        c, cyc = k.split(":")
        args.append(f"+tilekill{int(c)}={int(cyc)}")
    for s in slows:
        c, d = s.split(":")
        args.append(f"+slow{int(c)}={int(d)}")
    p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    res = [l for l in p.stdout.splitlines() if l.startswith("RESULT")]
    extra = [l for l in p.stdout.splitlines() if l.startswith("TRAP") or l.startswith("ERROR")]
    rline = res[0] if res else "RESULT status=NONE"
    ok = bool(res) and "status=PASS" in rline
    if os.path.exists(out):
        total, bad, first = check_golden(out, os.path.join(data, "golden.mem"))
        cline = f"CHECK golden_words={total} mismatches={bad}"
        extra += ["  " + f for f in first]
        ok = ok and bad == 0 and total > 0
        if not keep:
            os.remove(out)
    else:
        cline = "CHECK no out.mem"
        ok = False
    if workdir is None and not keep:
        shutil.rmtree(tmp, ignore_errors=True)
    return ok, rline, cline, extra


def parse_result(line):
    d = {}
    for tok in line.split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            d[k] = v
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--program", required=True)
    ap.add_argument("--data", required=True, help="dir with input.mem and golden.mem")
    ap.add_argument("--sched", type=int, default=1, choices=[0, 1])
    ap.add_argument("--lease", type=int, default=None)
    ap.add_argument("--maxcycles", type=int, default=5000000)
    ap.add_argument("--kill", action="append", default=[])
    ap.add_argument("--tilekill", action="append", default=[])
    ap.add_argument("--slow", action="append", default=[])
    ap.add_argument("--lat", type=int, default=4)
    ap.add_argument("--intv", type=int, default=1)
    ap.add_argument("--ncores", type=int, default=4)
    ap.add_argument("--exe", default=None)
    ap.add_argument("--keep", default=None, help="keep out.mem in this directory")
    a = ap.parse_args()

    tmpd = tempfile.mkdtemp(prefix="t2sys_")
    exe = a.exe or os.path.join(tmpd, "tb_t2.out")
    if not os.path.exists(exe):
        compile_tb(exe, a.sched, a.lat, a.intv, a.ncores)
    ok, rline, cline, extra = run(exe, a.program, a.data, a.lease, a.maxcycles, a.kill,
                                  a.tilekill, a.slow, workdir=a.keep, keep=bool(a.keep))
    for l in extra:
        print(l)
    print(rline)
    print(cline)
    shutil.rmtree(tmpd, ignore_errors=True)
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
