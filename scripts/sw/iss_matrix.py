#!/usr/bin/env python3
"""
iss_matrix.py -- run the ISS over jobs x variants x cores x interleavings x seeds,
plus crash and forced-expiry cases. Writes one JSON per run to ref/out/ and prints
the per-task instruction table. Exit 1 if any run fails.

Options: --quick (fewer runs), --jobs N (parallel processes, default = CPU count)
"""
import argparse
import json
import os
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "ref", "out")
JOBS = ["wordcount", "sort"]
VARIANTS = ["uniform", "skewed", "edge"]
LEASE = 600000          # long lease: longer than the longest task (~410K instructions)
# short lease (SPEC C36): SHORT_FACTOR x the largest heartbeat gap measured in the
# fault-free runs of the job. Before C36 such a lease livelocked the job.
SHORT_FACTOR = 1.1
# forced expiries: at 20 %, 45 % and 70 % of the fault-free run (same sched/seed)
EXPIRE_AT = (0.20, 0.45, 0.70)
# crash cases: (sched, seed, phase, core). The crash point is the middle of the first
# task of that phase that the core ran in the fault-free run with the same sched/seed.
# The same sched/seed gives the same execution prefix, so the crash hits that task.
CRASH = [("rr:1", 1, 0, 1), ("rr:1", 1, 1, 2), ("rand:40", 7, 1, 2), ("rand:40", 7, 0, 3)]


def cases(quick):
    out = []
    for j in JOBS:
        for v in VARIANTS:
            out.append((j, v, 1, "rr:1", 1, []))
            seeds = [1] if quick else [1, 2]
            for s in seeds:
                out.append((j, v, 2, "rand:50", s, []))
            out.append((j, v, 2, "rr:1", 1, []))
            out.append((j, v, 4, "rr:1", 1, []))
            out.append((j, v, 4, "rand:40", 7, []))
            if not quick:
                out.append((j, v, 4, "rr:7", 1, []))
                out.append((j, v, 4, "rand:500", 4, []))
            for s in ([1] if quick else [1, 2, 3]):
                out.append((j, v, 4, "rand:50", s, []))
    return out


def short_lease(base, j):
    g = max(st["gap_max"] for k, r in base.items() if k[0] == j
            for st in r["task_stats"].values())
    return int(g * SHORT_FACTOR) + 1


def fault_cases(quick, base):
    """base: {(job, variant, cores, sched, seed): result json} of fault-free runs."""
    out = []
    for j in JOBS:
        short = short_lease(base, j)
        for v in (["skewed"] if quick else VARIANTS):
            # fault-free with the short lease
            for n, sch, seed in ((4, "rr:1", 1), (2, "rr:1", 1), (4, "rand:40", 7),
                                 (4, "rand:50", 2)):
                out.append((j, v, n, sch, seed, ["--lease", str(short)]))
            for sch, seed, ph, core in CRASH:
                r = base[(j, v, 4, sch, seed)]
                runs = [t for t in r["task_log"] if t[0] == ph and t[2] == core]
                if not runs:
                    continue          # this core ran no task of that phase
                t = runs[0]
                at = t[6] + t[3] // 2
                for lease in (LEASE, short):
                    out.append((j, v, 4, sch, seed, ["--crash", "%d:%d" % (core, at),
                                                      "--lease", str(lease)]))
            for n, sch, seed in ((4, "rand:40", 7), (2, "rr:1", 1)):
                tot = base[(j, v, n, sch, seed)]["total_instr"]
                ts = ",".join(str(int(f * tot)) for f in EXPIRE_AT)
                out.append((j, v, n, sch, seed, ["--expire", ts]))
    return out


def run(case):
    j, v, n, sch, seed, extra = case
    name = "%s_%s_c%d_%s_s%d%s" % (j, v, n, sch.replace(":", ""), seed,
                                    "".join("_" + e.strip("-").replace(":", "-").replace(",", "-") for e in extra))
    js = os.path.join(OUT, name + ".json")
    d = os.path.join(ROOT, "ref", "data", j, v)
    cmd = [sys.executable, os.path.join(ROOT, "ref", "iss.py"),
           "--program", os.path.join(ROOT, "sw", "build", j, "program.mem"),
           "--input", os.path.join(d, "input.mem"), "--golden", os.path.join(d, "golden.mem"),
           "--cores", str(n), "--sched", sch, "--seed", str(seed), "--json", js,
           "--max-steps", "30000000"] + extra
    p = subprocess.run(cmd, capture_output=True, text=True)
    return case, name, p.returncode, p.stdout + p.stderr, js


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--jobs", type=int, default=os.cpu_count() or 4)
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    for f in os.listdir(OUT):
        if f.endswith(".json"):
            os.remove(os.path.join(OUT, f))
    fails = 0
    results = []

    def batch(cs):
        nonlocal fails
        with ThreadPoolExecutor(a.jobs) as ex:
            for case, name, rc, text, js in ex.map(run, cs):
                first = text.splitlines()[0] if text else "(no output)"
                print("%-4s %-56s %s" % ("ok" if rc == 0 else "FAIL", name, first[5:110]))
                if rc != 0:
                    fails += 1
                    print(text)
                elif os.path.exists(js):
                    results.append((case, json.load(open(js))))

    cs = cases(a.quick)
    batch(cs)
    base = {c[:5]: r for c, r in results if not c[5]}
    fc = fault_cases(a.quick, base)
    nbase = len(results)
    batch(fc)
    # every fault case must really exercise the fault path:
    #   forced expiry -> exactly len(EXPIRE_AT) expiries
    #   crash, long lease -> exactly 1 expiry
    #   crash, short lease -> at least 1 expiry (rand interleavings can add false ones)
    #   no fault, short lease, rr:1 -> 0 expiries (the heartbeats keep every lease alive)
    for case, r in results[nbase:]:
        extra = case[5]
        e = r["events"]["expiries"]
        lease = int(extra[extra.index("--lease") + 1]) if "--lease" in extra else None
        if "--expire" in extra:
            ok, want = e == len(EXPIRE_AT), "== %d" % len(EXPIRE_AT)
        elif "--crash" in extra and lease == LEASE:
            ok, want = e == 1, "== 1"
        elif "--crash" in extra:
            ok, want = e >= 1, ">= 1"
        elif case[3].startswith("rr"):
            ok, want = e == 0, "== 0"
        else:
            ok, want = True, "any"
        if not ok:
            print("FAIL %s: %d lease expiries, expected %s" % (r["label"], e, want))
            fails += 1
    print("\nshort leases: " + ", ".join("%s %d" % (j, short_lease(base, j)) for j in JOBS))
    print("false expiries in short-lease fault-free random runs: %s" % ", ".join(
        "%s=%d" % (r["label"], r["events"]["expiries"]) for c, r in results[nbase:]
        if "--crash" not in c[5] and "--expire" not in c[5] and c[3].startswith("rand")
        and r["events"]["expiries"]))
    cs = cs + fc

    print("\nPer-task instruction counts and largest heartbeat gap per task"
          " (accepted runs, fault-free, cores=1 rr:1)")
    print("%-10s %-8s %-6s %5s %8s %10s %8s | %6s %8s %6s" % (
        "job", "variant", "phase", "tasks", "min", "mean", "max", "gapmin", "gapmean", "gapmax"))
    table = {}
    for case, r in results:
        j, v, n, sch, seed, extra = case
        if n == 1 and not extra:
            for ph, st in sorted(r["task_stats"].items()):
                name = "map" if ph == "0" else "reduce"
                print("%-10s %-8s %-6s %5d %8d %10.1f %8d | %6d %8.1f %6d" % (
                    j, v, name, st["n"], st["min"], st["mean"], st["max"],
                    st["gap_min"], st["gap_mean"], st["gap_max"]))
                table["%s/%s/%s" % (j, v, name)] = st
            print("%-10s %-8s %-6s %5s %8s %10d" % (j, v, "total", "", "", r["total_instr"]))
    json.dump(table, open(os.path.join(OUT, "task_table.json"), "w"), indent=1)
    print("\n%d runs, %d failures" % (len(cs), fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
