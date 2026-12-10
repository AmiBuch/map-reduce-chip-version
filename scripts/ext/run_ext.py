#!/usr/bin/env python3
"""Run the extension system testbench (tb/ext/tb_ext.v) on one job and check
the output region against golden.mem. Mirrors scripts/rtl/run_system.py.

  python3 scripts/ext/run_ext.py --program sw/build/wordcount/program.mem \
      --data ref/data/wordcount/uniform [--vpol 1] [--fence 1] [--sample 0] \
      [--q 2] [--steal 1] [--lease N] [--kill C:CYC ...] [--slow C:D ...] \
      [--sdc CORE:RATE:BIT:SEED] [--trap-crash] [--tb mc] [--json]

--tb mc runs the tier 1 bench tb/mc/tb_mc.v instead (for the equivalence check).
Prints the RESULT line and a CHECK line. out.mem is deleted after the check.
Exit status 0 only if status=PASS and every golden word matches.
"""
import argparse, glob, hashlib, json, os, subprocess, sys, tempfile, threading

_LOCK = threading.Lock()

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
OUT_BASE = 0x20000
BUILD = os.environ.get("EXT_BUILD", os.path.join(tempfile.gettempdir(), "ext_build"))


def srcs(tb):
    s = sorted(glob.glob(os.path.join(ROOT, "rtl", "mc", "*.v")))
    s += sorted(glob.glob(os.path.join(ROOT, "rtl", "core", "*.v")))
    if tb == "mc":
        return [os.path.join(ROOT, "tb", "mc", "tb_mc.v")] + s
    s += sorted(glob.glob(os.path.join(ROOT, "rtl", "ext", "*.v")))
    return [os.path.join(ROOT, "tb", "ext", "tb_ext.v")] + s


def build(tb, params, lat=4, intv=1, sched=None):
    """Compile once per parameter set. sched: optional replacement for
    rtl/ext/mc_sched_ext.v (mutation tests)."""
    s = srcs(tb)
    if sched:
        s = [sched if os.path.basename(f) == "mc_sched_ext.v" else f for f in s]
    top = "tb_mc" if tb == "mc" else "tb_ext"
    ps = dict(MEM_LATENCY=lat, MEM_INTERVAL=intv, NCORES=4)
    if tb != "mc":
        ps.update(params)
    h = hashlib.sha1()
    for f in s:
        h.update(open(f, "rb").read())
    h.update(repr(sorted(ps.items())).encode())
    os.makedirs(BUILD, exist_ok=True)
    exe = os.path.join(BUILD, f"{top}_{h.hexdigest()[:12]}.vvp")
    with _LOCK:
        _compile(exe, top, ps, s)
    return exe


def _compile(exe, top, ps, s):
    if not os.path.exists(exe):
        cmd = ["iverilog", "-g2012", "-s", top, "-o", exe + ".tmp"] + \
              [f"-P{top}.{k}={v}" for k, v in sorted(ps.items())] + s
        p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        if p.returncode != 0:
            print(p.stdout)
            sys.exit(2)
        os.replace(exe + ".tmp", exe)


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
            if len(first) < 3:
                first.append(f"{addr:08x}: got {got:08x} exp {val:08x}")
    return total, bad, first


def parse_kv(line):
    d = {}
    for tok in line.split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            try:
                d[k] = int(v)
            except ValueError:
                d[k] = v
    return d


def run(program, data, tb="ext", vpol=0, fence=0, sample=0, q=2, steal=1, lease=None,
        kills=(), slows=(), sdc=None, trap_crash=False, maxcycles=5000000, sched=None,
        golden_dir=None):
    params = dict(VPOL=vpol, FENCE_EN=fence, SAMPLE_S=sample, Q=q, STEAL_EN=steal)
    exe = build(tb, params, sched=sched)
    fd, out = tempfile.mkstemp(suffix=".out.mem", dir=BUILD)
    os.close(fd)
    args = ["vvp", "-n", exe, f"+program={os.path.join(ROOT, program)}",
            f"+input={os.path.join(ROOT, data, 'input.mem')}", f"+out={out}",
            f"+maxcycles={maxcycles}"]
    if lease is not None:
        args.append(f"+lease={lease}")
    for k in kills:
        c, cyc = str(k).split(":")
        args.append(f"+kill{int(c)}={int(cyc)}")
    for s_ in slows:
        c, d = str(s_).split(":")
        args.append(f"+slow{int(c)}={int(d)}")
    if sdc:
        c, r, b, sd = str(sdc).split(":")
        args += [f"+sdc_core={c}", f"+sdc_rate={r}", f"+sdc_bit={b}", f"+sdc_seed={sd}"]
    if trap_crash:
        args.append("+trap_is_crash=1")
    p = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    lines = p.stdout.splitlines()
    res = [l for l in lines if l.startswith("RESULT")]
    r = parse_kv(res[0]) if res else {"status": "NONE"}
    r["_line"] = res[0] if res else "RESULT status=NONE"
    r["_notes"] = [l for l in lines if l.startswith(("TRAP", "ERROR"))][:5]
    gd = golden_dir or os.path.join(ROOT, data)
    if os.path.exists(out) and os.path.getsize(out) > 0:
        total, bad, first = check_golden(out, os.path.join(gd, "golden.mem"))
    else:
        total, bad, first = 0, -1, ["no out.mem"]
    if os.path.exists(out):
        os.remove(out)
    r["golden_words"], r["golden_mismatches"], r["golden_first"] = total, bad, first
    r["ok"] = r.get("status") == "PASS" and bad == 0
    return r


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--program", required=True)
    ap.add_argument("--data", required=True)
    ap.add_argument("--golden-dir", default=None)
    ap.add_argument("--tb", default="ext", choices=["ext", "mc"])
    ap.add_argument("--vpol", type=int, default=0)
    ap.add_argument("--fence", type=int, default=0)
    ap.add_argument("--sample", type=int, default=0)
    ap.add_argument("--q", type=int, default=2)
    ap.add_argument("--steal", type=int, default=1)
    ap.add_argument("--lease", type=int, default=None)
    ap.add_argument("--maxcycles", type=int, default=5000000)
    ap.add_argument("--kill", action="append", default=[])
    ap.add_argument("--slow", action="append", default=[])
    ap.add_argument("--sdc", default=None, help="CORE:RATE_PER_MILLE:BIT:SEED")
    ap.add_argument("--trap-crash", action="store_true")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    r = run(a.program, a.data, a.tb, a.vpol, a.fence, a.sample, a.q, a.steal, a.lease,
            a.kill, a.slow, a.sdc, a.trap_crash, a.maxcycles, golden_dir=a.golden_dir)
    for n in r["_notes"]:
        print(n)
    print(r["_line"])
    print(f"CHECK golden_words={r['golden_words']} mismatches={r['golden_mismatches']}")
    for f in r["golden_first"]:
        print("  " + f)
    if a.json:
        print("JSON " + json.dumps({k: v for k, v in r.items() if not k.startswith("_")}))
    sys.exit(0 if r["ok"] else 1)


if __name__ == "__main__":
    main()
