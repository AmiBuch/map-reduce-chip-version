"""Run the WP-VER vector files against the scheduler RTL.

  python3 ver/run_vec.py [--gen N] [--seed0 S] [--dir DIR] [--rtl FILE] [-j J]

--gen N   regenerate DIR: all directed tests plus N random runs (seeds S..S+N-1).
          Each file is first replayed on a fresh Python model (self-check).
--rtl     mc_sched.v to test (default rtl/mc/mc_sched.v).  Use a scratch copy
          for the bench self-check.
Prints one line per failing file (first mismatch) and a summary.
Exit status 0 only if every file passes.
"""

import argparse
import glob
import json
import os
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

from sched_model import SchedModel                       # noqa: E402
from stim import directed_tests, run_directed, random_run, Trace  # noqa: E402
import vecfmt                                            # noqa: E402


def generate(outdir, n, seed0):
    os.makedirs(outdir, exist_ok=True)
    for f in glob.glob(os.path.join(outdir, "*")):
        if f.endswith((".vec", ".final", ".meta.json")):
            os.remove(f)
    bases = []
    for seq in directed_tests():
        tr = Trace(seq.name, seq.lease, {"desc": seq.desc})
        errs = run_directed(seq, SchedModel(seq.lease), None, tr)
        assert not errs, (seq.name, errs)
        bases.append(vecfmt.write_trace(tr, outdir))
    for seed in range(seed0, seed0 + n):
        tr, _, _, _ = random_run(seed, lambda L: SchedModel(L))
        bases.append(vecfmt.write_trace(tr, outdir))
    bad = [b for b in bases if vecfmt.replay(b, vecfmt.model_for(b))]
    if bad:
        raise SystemExit(f"model replay self-check failed: {bad[:5]}")
    return bases


def compile_tb(rtl, tmp):
    exe = os.path.join(tmp, "tb.vvp")
    cmd = ["iverilog", "-g2005", "-o", exe, "-s", "tb_sched_vec",
           os.path.join(HERE, "tb_sched_vec.v"), rtl]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        raise SystemExit("compile failed:\n" + p.stdout + p.stderr)
    return exe


def run_one(exe, base):
    with open(base + ".meta.json") as f:
        L = json.load(f)["LEASE"]
    p = subprocess.run(["vvp", "-n", exe, f"+VEC={base}", f"+LEASE={L}", "+MAXPRINT=3"],
                       capture_output=True, text=True, timeout=600)
    lines = p.stdout.splitlines()
    res = [ln for ln in lines if ln.startswith("RESULT")]
    mm = [ln for ln in lines if ln.startswith("MISMATCH")]
    ok = bool(res) and res[-1].startswith("RESULT PASS")
    cyc = 0
    if res:
        for tok in res[-1].split():
            if tok.startswith("cycles="):
                cyc = int(tok[7:])
    return os.path.basename(base), ok, cyc, mm, (res[-1] if res else p.stdout[-300:])


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gen", type=int, default=None)
    ap.add_argument("--seed0", type=int, default=0)
    ap.add_argument("--dir", default=os.path.join(HERE, "vectors"))
    ap.add_argument("--rtl", default=os.path.join(ROOT, "rtl", "mc", "mc_sched.v"))
    ap.add_argument("-j", type=int, default=os.cpu_count() or 4)
    ap.add_argument("--quiet", action="store_true")
    a = ap.parse_args()

    if a.gen is not None:
        bases = generate(a.dir, a.gen, a.seed0)
        print(f"generated {len(bases)} vector sets in {a.dir} (model replay self-check PASS)")
    bases = sorted(f[:-4] for f in glob.glob(os.path.join(a.dir, "*.vec")))
    tmp = tempfile.mkdtemp(prefix="wpver_")
    try:
        exe = compile_tb(a.rtl, tmp)
        with ThreadPoolExecutor(a.j) as ex:
            results = list(ex.map(lambda b: run_one(exe, b), bases))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    nfail = 0
    total = 0
    for name, ok, cyc, mm, res in results:
        total += cyc
        if not ok:
            nfail += 1
            if not a.quiet or nfail <= 20:
                print(f"FAIL {name}: {res}")
                for m in mm[:3]:
                    print("     ", m)
    print(f"SUMMARY rtl={os.path.relpath(a.rtl, ROOT) if a.rtl.startswith(ROOT) else a.rtl} "
          f"files={len(results)} pass={len(results) - nfail} fail={nfail} cycles={total}")
    return 0 if nfail == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
