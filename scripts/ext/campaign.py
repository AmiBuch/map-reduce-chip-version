#!/usr/bin/env python3
"""Experiments X1-X6 of docs/SPEC_EXT.md section 8 (not run by WP-EXT-RTL).

  python3 scripts/ext/campaign.py --exp X1 [-j 6] [--dry]
  python3 scripts/ext/campaign.py --gen-seeds 1-10      # inputs for X3/X4

Each run appends one JSON line to results/ext/<exp>.jsonl: the run spec, all
RESULT counters, the golden check and the verdict. out.mem is deleted after
the golden check. Job time = end_cycle (as in wp_camp_report.md).
Environment: EXT_BUILD = directory for compiled benches and temporary out.mem.
"""
import argparse, json, os, shutil, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run_ext import run, ROOT  # noqa: E402

JOBS = ("wordcount", "sort")
SDC_CORE = 2
SDC_BIT = 4
RATES = {"high": 3, "medium": 2, "low": 1}        # per mille (see report section 7)
SEEDS = list(range(1, 11))
LEASE = 20000


def data_dir(job, inp):
    return f"ref/data/{job}/{inp}"


def specs(exp):
    S = []
    if exp == "X1":
        for job in JOBS:
            for vp in (0, 1, 2, 3):
                S.append(dict(key=f"{job}_v{vp}", job=job, inp="uniform", vpol=vp, fence=1))
    elif exp == "X2":
        for job in JOBS:
            for inp in ("uniform", "skewed"):
                for st in (1, 0):
                    S.append(dict(key=f"{job}_{inp}_steal{st}", job=job, inp=inp, vpol=1,
                                  fence=1, steal=st))
    elif exp in ("X3", "X4"):
        # One SDC core; rates high/medium/low; a sequence of jobs with
        # different input seeds; policies VPOL 1, VPOL 1 + SAMPLE_S 4, VPOL 3.
        # X4 uses the same runs (escapes = wrong final output).
        pols = [("opp", 1, 0), ("opp_s4", 1, 4), ("full", 3, 0)]
        for job in JOBS:
            for rn, rate in RATES.items():
                for pn, vp, ss in pols:
                    for sd in SEEDS:
                        S.append(dict(key=f"{job}_{rn}_{pn}_seed{sd}", job=job, inp=f"seed{sd}",
                                      vpol=vp, fence=1, sample=ss, trap_crash=True,
                                      sdc=f"{SDC_CORE}:{rate}:{SDC_BIT}:{sd}"))
    elif exp == "X5":
        for job in JOBS:
            for fe in (0, 1):
                S.append(dict(key=f"{job}_sdc_f{fe}", job=job, inp="uniform", vpol=1, fence=fe,
                              trap_crash=True, sdc=f"{SDC_CORE}:{RATES['medium']}:{SDC_BIT}:1"))
                S.append(dict(key=f"{job}_zombie_f{fe}", job=job, inp="uniform", vpol=1, fence=fe,
                              trap_crash=True, slows=[f"{SDC_CORE}:8"],
                              sdc=f"{SDC_CORE}:{RATES['medium']}:{SDC_BIT}:1"))
    elif exp == "X6":
        for job in JOBS:
            for c in range(4):
                S.append(dict(key=f"{job}_kill{c}", job=job, inp="uniform", vpol=1, fence=1,
                              kills=[f"{c}:60000"]))
                S.append(dict(key=f"{job}_slow{c}", job=job, inp="uniform", vpol=1, fence=1,
                              slows=[f"{c}:8"]))
    else:
        raise SystemExit("unknown experiment " + exp)
    for s in S:
        s["exp"] = exp
    return S


def one(s):
    t0 = time.time()
    r = run(f"sw/build/{s['job']}/program.mem", data_dir(s["job"], s["inp"]),
            vpol=s["vpol"], fence=s["fence"], sample=s.get("sample", 0), steal=s.get("steal", 1),
            lease=LEASE, kills=s.get("kills", ()), slows=s.get("slows", ()), sdc=s.get("sdc"),
            trap_crash=s.get("trap_crash", False))
    # verdict: WRONG = output differs from golden (escape); else the bench
    # status (PASS, HUNG = job done but an SDC core did not halt, TIMEOUT, ...).
    rec = dict(spec=s, wall_s=round(time.time() - t0, 1),
               verdict="WRONG" if r["golden_mismatches"] != 0 else str(r.get("status")),
               golden={"words": r["golden_words"], "mismatches": r["golden_mismatches"],
                       "first": r["golden_first"]},
               result={k: v for k, v in r.items() if not k.startswith(("_", "golden", "ok"))},
               notes=r["_notes"])
    return rec


def gen_seeds(rng):
    a, b = (int(x) for x in rng.split("-"))
    for sd in range(a, b + 1):
        tmp = tempfile.mkdtemp(prefix="extgen_")
        try:
            subprocess.run([sys.executable, os.path.join(ROOT, "ref", "gen_inputs.py"),
                            "--seed", str(sd), "--out", tmp], check=True, capture_output=True)
            for job in JOBS:
                dst = os.path.join(ROOT, "ref", "data", job, f"seed{sd}")
                if os.path.exists(dst):
                    shutil.rmtree(dst)
                shutil.copytree(os.path.join(tmp, job, "uniform"), dst)
                print("wrote", os.path.relpath(dst, ROOT))
        finally:
            shutil.rmtree(tmp, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--exp", default=None)
    ap.add_argument("-j", type=int, default=6)
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--gen-seeds", default=None, help="e.g. 1-10")
    a = ap.parse_args()
    if a.gen_seeds:
        gen_seeds(a.gen_seeds)
        return 0
    S = specs(a.exp)
    if a.dry:
        for s in S:
            print(json.dumps(s))
        print(len(S), "runs")
        return 0
    path = os.path.join(ROOT, "results", "ext", a.exp.lower() + ".jsonl")
    with open(path, "a") as f, ThreadPoolExecutor(a.j) as ex:
        for rec in ex.map(one, S):
            f.write(json.dumps(rec) + "\n")
            f.flush()
            r = rec["result"]
            print(f"{rec['spec']['key']}: {rec['verdict']} end_cycle={r.get('end_cycle')} "
                  f"mm={r.get('mismatches')} strikes{SDC_CORE}={r.get('strikes%d' % SDC_CORE)} "
                  f"golden_mm={rec['golden']['mismatches']}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
