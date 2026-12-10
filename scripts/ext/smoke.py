#!/usr/bin/env python3
"""System smoke tests of the extension with real cores (tb/ext/tb_ext.v).
Writes one JSON line per run to results/ext/smoke.jsonl (append).

  python3 scripts/ext/smoke.py [--only NAME,...] [-j 6] [--list]
"""
import argparse, json, os, sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run_ext import run, ROOT  # noqa: E402

SDC = os.environ.get("EXT_SDC", "2:1:4:7")     # core:rate per mille:bit:seed
RUNS = []
for job in ("wordcount", "sort"):
    for vp in (1, 2, 3):
        RUNS.append(dict(name=f"ff_{job[:2]}_v{vp}", job=job, vpol=vp, fence=1))
for vp in (1, 2, 3):
    RUNS.append(dict(name=f"sdc_wc_v{vp}", job="wordcount", vpol=vp, fence=1, sdc=SDC, trap_crash=True))
for fe in (0, 1):
    RUNS.append(dict(name=f"zombie_wc_f{fe}", job="wordcount", vpol=1, fence=fe, sdc=SDC,
                     slows=["2:8"], trap_crash=True))


def one(r):
    res = run(f"sw/build/{r['job']}/program.mem", f"ref/data/{r['job']}/uniform",
              vpol=r["vpol"], fence=r["fence"], sdc=r.get("sdc"), slows=r.get("slows", ()),
              kills=r.get("kills", ()), trap_crash=r.get("trap_crash", False),
              sample=r.get("sample", 0))
    return r, res


KEYS = ["status", "end_cycle", "vgrants", "vote_grants", "verified", "mismatches", "votes",
        "outv_comm", "outv_ver", "unresolved", "recommits", "vexpiries", "fence0", "fence1",
        "fence2", "fence3", "strikes2", "quar2", "sdc_flips", "trap_crashes", "expiries"]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--only", default=None)
    ap.add_argument("-j", type=int, default=6)
    ap.add_argument("--list", action="store_true")
    a = ap.parse_args()
    runs = [r for r in RUNS if not a.only or r["name"] in a.only.split(",")]
    if a.list:
        for r in runs:
            print(r)
        return 0
    out = open(os.path.join(ROOT, "results", "ext", "smoke.jsonl"), "a")
    with ThreadPoolExecutor(a.j) as ex:
        for r, res in ex.map(one, runs):
            kv = " ".join(f"{k}={res.get(k)}" for k in KEYS)
            print(f"{r['name']}: golden_mm={res['golden_mismatches']} {kv}", flush=True)
            out.write(json.dumps({"run": r, "golden_mismatches": res["golden_mismatches"],
                                  "result": res["_line"], "notes": res["_notes"]}) + "\n")
            out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main())
