#!/usr/bin/env python3
"""Equivalence proof, part (b): system runs on tb_mc (tier 1) and on tb_ext
with VPOL=0 FENCE_EN=0 SAMPLE_S=0 STEAL_EN=1. Every RESULT counter that
tb_mc prints must be identical. Writes results/ext/equiv_system.jsonl.

  python3 scripts/ext/equiv_system.py [-j 6]
"""
import argparse, json, os, sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from run_ext import run, ROOT  # noqa: E402

CASES = [
    ("wc_ff", "wordcount", []),
    ("wc_kill2", "wordcount", ["2:60000"]),
    ("sort_ff", "sort", []),
    ("sort_kill1", "sort", ["1:40000"]),
]


def one(arg):
    name, job, kills, tb = arg
    return name, tb, run(f"sw/build/{job}/program.mem", f"ref/data/{job}/uniform", tb=tb, kills=kills)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", type=int, default=6)
    a = ap.parse_args()
    jobs = [(n, j, k, tb) for n, j, k in CASES for tb in ("mc", "ext")]
    with ThreadPoolExecutor(a.j) as ex:
        res = list(ex.map(one, jobs))
    by = {(n, tb): r for n, tb, r in res}
    allok = True
    out = open(os.path.join(ROOT, "results", "ext", "equiv_system.jsonl"), "w")
    for n, _, _ in CASES:
        m, e = by[(n, "mc")], by[(n, "ext")]
        keys = [k for k in m if not k.startswith("_") and not k.startswith("golden")]
        diff = [k for k in keys if m.get(k) != e.get(k)]
        ok = not diff and m["ok"] and e["ok"]
        allok &= ok
        print(f"EQUIV {n}: {'IDENTICAL' if not diff else 'DIFF ' + str(diff[:6])} "
              f"keys={len(keys)} end_cycle={m.get('end_cycle')}/{e.get('end_cycle')} "
              f"golden_mm={m['golden_mismatches']}/{e['golden_mismatches']} status={m.get('status')}/{e.get('status')}")
        out.write(json.dumps({"case": n, "identical": not diff, "keys_compared": len(keys),
                              "diff": diff, "mc": m["_line"], "ext": e["_line"],
                              "golden_mm": [m["golden_mismatches"], e["golden_mismatches"]]}) + "\n")
    print("EQUIV_SYSTEM", "PASS" if allok else "FAIL")
    return 0 if allok else 1


if __name__ == "__main__":
    sys.exit(main())
