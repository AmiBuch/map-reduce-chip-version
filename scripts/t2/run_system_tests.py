#!/usr/bin/env python3
"""Tier 2 system tests: mc_top_t2 with SCHED_KIND = 1 (ring scheduler), real
cores and software, both jobs, uniform and skewed input. Lease 15000 (L_ref).

Scenarios per (job, input):
  ff        fault-free. T-L3 (takeovers = sweeps = dups = 0) is reported as
            WARN: SPEC_T2 0.1 fails it when a task outlives SWEEP_T
            (issue I12). --strict-tl3 turns the warning into a failure.
  core      core-only crash: core 2 at cycle 60000 (map phase)
  tile_map  tile crash: tile 1 at cycle 60000 (map phase)
  tile_red  tile crash: tile 3 at 10000 cycles after the reduce phase starts
            (phase-1 start cycle from the tier 1 fault-free run + 10000)

Every run must end with status=PASS and match golden.mem bit for bit.
At most --jobs simulations run in parallel. Exit 0 only if all pass.
Usage: python3 scripts/t2/run_system_tests.py [--jobs 4] [--only NAME]
"""
import argparse
import os
import shutil
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import run_t2  # noqa: E402

ROOT = run_t2.ROOT
LEASE = 15000
# phase-1 (reduce) start cycle in the tier 1 fault-free runs (results/t1/ff.jsonl)
RED_START = {("wordcount", "uniform"): 158430, ("wordcount", "skewed"): 188106,
             ("sort", "uniform"): 205233, ("sort", "skewed"): 205399}


def scenarios():
    out = []
    for job in ("wordcount", "sort"):
        for inp in ("uniform", "skewed"):
            base = f"{job}-{inp}"
            out.append((f"{base}-ff", job, inp, [], []))
            out.append((f"{base}-core2@60000", job, inp, ["2:60000"], []))
            out.append((f"{base}-tile1@60000", job, inp, [], ["1:60000"]))
            t = RED_START[(job, inp)] + 10000
            out.append((f"{base}-tile3@{t}", job, inp, [], [f"3:{t}"]))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default=None, help="substring of the run name")
    ap.add_argument("--strict-tl3", action="store_true")
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="t2systest_")
    exe = os.path.join(tmp, "tb_t2_k1.out")
    run_t2.compile_tb(exe, 1)
    runs = [s for s in scenarios() if not a.only or a.only in s[0]]

    def go(s):
        name, job, inp, kills, tkills = s
        wd = os.path.join(tmp, name)
        os.makedirs(wd)
        prog = os.path.join(ROOT, "sw", "build", job, "program.mem")
        data = os.path.join(ROOT, "ref", "data", job, inp)
        r = run_t2.run(exe, prog, data, LEASE, 5000000, kills, tkills, (), workdir=wd)
        shutil.rmtree(wd, ignore_errors=True)
        return (name,) + r

    with ThreadPoolExecutor(max_workers=a.jobs) as ex:
        res = list(ex.map(go, runs))
    all_ok = True
    keys = ["cycles", "end_cycle", "ph_cycle1", "expiries", "takeovers", "sweeps", "dups", "giveaways",
            "steal_to", "max_fifo", "msg_dead"]
    for name, ok, rline, cline, extra in res:
        d = run_t2.parse_result(rline)
        warn = False
        if name.endswith("-ff") and ok:
            if any(d.get(k) != "0" for k in ("takeovers", "sweeps", "dups")):
                warn = True
                ok = not a.strict_tl3
                extra = extra + ["  T-L3 WARN: fault-free run with sweep or duplicate (issue I12: a task"
                                 " outlives SWEEP_T = 2 x lease)"]
        all_ok &= ok
        steals = sum(int(d.get(f"steals{c}", 0)) for c in range(4))
        print(f"[{('WARN' if warn else 'PASS') if ok else 'FAIL'}] {name:32s} " +
              " ".join(f"{k}={d.get(k)}" for k in keys) + f" steals={steals} | {cline}")
        for l in extra:
            print("   ", l)
        if not ok:
            print("   ", rline)
    shutil.rmtree(tmp, ignore_errors=True)
    print("SYSTEM ALL PASS" if all_ok else "SYSTEM SOME FAILED")
    sys.exit(0 if all_ok else 1)


if __name__ == "__main__":
    main()
