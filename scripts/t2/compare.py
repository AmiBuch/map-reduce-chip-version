#!/usr/bin/env python3
"""Tier 1 vs tier 2 comparison (orchestrator). Runs the SAME scenarios on the same
testbench (tb_t2) with the central scheduler (SCHED_KIND=0) and the ring (SCHED_KIND=1),
lease 15000 (L_ref), and writes one JSON line per run to results/t2/compare.jsonl.

Scenarios per (job, input), as in run_system_tests.py:
  ff         fault-free
  core2      core-only crash, core 2 at cycle 60000 (both schedulers)
  t1map      ring: tile 1 crashes at 60000 | central: core 1 crashes at 60000 (closest analogue:
             the central scheduler has no per-tile unit to lose)
  t3red      ring: tile 3 crashes 10000 cycles into the reduce phase | central: core 3 at the same cycle
Resumable: a run already in the file is skipped. Usage: compare.py [--jobs N]
"""
import argparse, json, os, shutil, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import run_t2  # noqa: E402

ROOT = run_t2.ROOT
LEASE = 15000
RED_START = {("wordcount", "uniform"): 158430, ("wordcount", "skewed"): 188106,
             ("sort", "uniform"): 205233, ("sort", "skewed"): 205399}
OUT = os.path.join(ROOT, "results", "t2", "compare.jsonl")


def scenarios():
    out = []
    for job in ("wordcount", "sort"):
        for inp in ("uniform", "skewed"):
            t = RED_START[(job, inp)] + 10000
            for sched in (0, 1):
                k = "ring" if sched else "central"
                out.append((f"{job}-{inp}-ff-{k}", sched, job, inp, [], []))
                out.append((f"{job}-{inp}-core2-{k}", sched, job, inp, ["2:60000"], []))
                if sched:
                    out.append((f"{job}-{inp}-t1map-{k}", sched, job, inp, [], ["1:60000"]))
                    out.append((f"{job}-{inp}-t3red-{k}", sched, job, inp, [], [f"3:{t}"]))
                else:
                    out.append((f"{job}-{inp}-t1map-{k}", sched, job, inp, ["1:60000"], []))
                    out.append((f"{job}-{inp}-t3red-{k}", sched, job, inp, [f"3:{t}"], []))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=6)
    a = ap.parse_args()
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    done = set()
    if os.path.exists(OUT):
        done = {json.loads(l)["name"] for l in open(OUT) if l.strip()}
    todo = [s for s in scenarios() if s[0] not in done]
    tmp = tempfile.mkdtemp(prefix="t2cmp_")
    exes = {}
    for sched in (0, 1):
        exes[sched] = os.path.join(tmp, f"tb_t2_k{sched}.out")
        run_t2.compile_tb(exes[sched], sched)

    def go(s):
        name, sched, job, inp, kills, tkills = s
        wd = os.path.join(tmp, name)
        os.makedirs(wd)
        t0 = time.time()
        ok, rline, cline, extra = run_t2.run(exes[sched], os.path.join(ROOT, "sw", "build", job, "program.mem"),
                                             os.path.join(ROOT, "ref", "data", job, inp), LEASE, 5000000,
                                             kills, tkills, (), workdir=wd)
        shutil.rmtree(wd, ignore_errors=True)
        rec = {"name": name, "sched": "ring" if sched else "central", "job": job, "input": inp,
               "kills": kills, "tilekills": tkills, "lease": LEASE, "ok": ok,
               "result": run_t2.parse_result(rline), "check": cline, "wall_s": round(time.time() - t0, 1)}
        with open(OUT, "a") as f:
            f.write(json.dumps(rec) + "\n")
        return name, ok

    with ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(go, todo))
    shutil.rmtree(tmp, ignore_errors=True)
    bad = [n for n, ok in res if not ok]
    print(f"runs={len(res)} failed={len(bad)} {bad}")
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
