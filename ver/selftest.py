"""Self-test of the reference model, the invariants and the stimulus.

  python3 ver/selftest.py [--seeds N] [--mutant-seeds M] [--vectors DIR]

1. Directed tests (hand-written expectations) on the clean model, with the
   invariant checker on every cycle.
2. N random closed-loop runs on the clean model with the checker and the
   liveness check (INV-22).  Coverage of corner events is summed.
3. For each deliberate bug in sched_model.BUGS: the directed tests and M
   random runs.  A bug is caught if a directed expectation fails or an
   invariant fires.
4. Vector files: write directed tests and a few random runs, replay them
   open-loop on a fresh model (must pass) and on one mutant (must fail).
"""

import argparse
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from sched_model import SchedModel, BUGS, ConfigError          # noqa: E402
from invariants import InvariantChecker, Violation, INVARIANTS  # noqa: E402
from stim import directed_tests, run_directed, random_run, Trace  # noqa: E402
import vecfmt                                                   # noqa: E402


def directed_suite(bugs=(), checker=True):
    res = {}
    for seq in directed_tests():
        m = SchedModel(seq.lease, bugs=bugs)
        ck = InvariantChecker(seq.lease) if checker else None
        try:
            errs = run_directed(seq, m, ck)
        except Violation as v:
            errs = [f"invariant: {v}"]
        except Exception as e:       # noqa: BLE001
            errs = [f"exception: {type(e).__name__}: {e}"]
        res[seq.name] = errs
    return res


def random_suite(seeds, bugs=(), stop_at_first_fail=False):
    stats = {"runs": 0, "cycles": 0, "complete_expected": 0, "fails": [], "cov": {},
             "nph": {}, "events": {}}
    for seed in seeds:
        ck_holder = []

        def mk_ck(L):
            ck = InvariantChecker(L)
            ck_holder.append(ck)
            return ck
        try:
            tr, m, ck, exp = random_run(seed, lambda L: SchedModel(L, bugs=bugs), mk_ck,
                                        record=False)
            ck.final(m.snapshot(), exp)
            stats["complete_expected"] += int(exp)
            S = m.snapshot()
            stats["cycles"] += S["now"]
            for k, v in ck.cov.items():
                stats["cov"][k] = stats["cov"].get(k, 0) + v
            nph = 0
            while nph < 4 and S["cfg_ntasks"][nph]:
                nph += 1
            stats["nph"][nph] = stats["nph"].get(nph, 0) + 1
            C = S["cnt"]
            for k in ("expiries", "false_susp", "abandons"):
                stats["events"][k] = stats["events"].get(k, 0) + C[k]
            for k in ("grants", "steals", "done_ok", "done_stale"):
                stats["events"][k] = stats["events"].get(k, 0) + sum(C[k])
        except Violation as v:
            stats["fails"].append((seed, str(v)))
        except ConfigError as e:
            stats["fails"].append((seed, f"ConfigError {e}"))
        except Exception as e:        # noqa: BLE001
            stats["fails"].append((seed, f"exception {type(e).__name__}: {e}"))
        stats["runs"] += 1
        if stop_at_first_fail and stats["fails"]:
            break
    return stats


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--seeds", type=int, default=1000)
    ap.add_argument("--mutant-seeds", type=int, default=200)
    ap.add_argument("--vectors", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "vectors"))
    ap.add_argument("--nvec-random", type=int, default=6)
    a = ap.parse_args()
    ok = True
    t0 = time.time()

    print("== 1. directed tests on the clean model (with invariants)")
    res = directed_suite()
    for name, errs in res.items():
        print(f"  {'PASS' if not errs else 'FAIL'} {name}")
        for e in errs[:5]:
            print("      ", e)
        ok &= not errs

    print(f"== 2. {a.seeds} random runs on the clean model (invariants + liveness)")
    st = random_suite(range(a.seeds))
    print(f"  runs {st['runs']}, cycles {st['cycles']}, liveness-checked runs "
          f"{st['complete_expected']}, failures {len(st['fails'])}")
    for s, v in st["fails"][:10]:
        print(f"    seed {s}: {v}")
    ok &= not st["fails"]
    print("  phases per run:", dict(sorted(st["nph"].items())))
    print("  events:", st["events"])
    print("  coverage:")
    for k in sorted(st["cov"]):
        print(f"    {k:40s} {st['cov'][k]}")

    print(f"== 3. mutants ({a.mutant_seeds} random seeds each; invariants only, no model comparison)")
    rows = []
    for bug, desc in BUGS.items():
        dres = directed_suite(bugs=(bug,), checker=False)
        dfail = [n for n, e in dres.items() if e]
        dres_inv = directed_suite(bugs=(bug,), checker=True)
        dinv = sorted({e[0].split()[1] for e in dres_inv.values() if e and e[0].startswith("invariant")})
        rst = random_suite(range(10000, 10000 + a.mutant_seeds), bugs=(bug,))
        rfirst = rst["fails"][0] if rst["fails"] else None
        invs = {}
        for _, v in rst["fails"]:
            invs[v.split()[0]] = invs.get(v.split()[0], 0) + 1
        caught = bool(dfail) or bool(rfirst)
        rows.append((bug, desc, dfail, dinv, rst["runs"], rfirst))
        print(f"  {'CAUGHT' if caught else 'MISSED'} {bug:20s} directed:{len(dfail):2d}/"
              f"{len(dres)} random:{len(rst['fails'])}/{rst['runs']} seeds {invs}")
        if dfail:
            print(f"      directed tests failing: {', '.join(dfail)}")
        if dinv:
            print(f"      invariants firing in directed runs: {', '.join(dinv)}")
        if rfirst:
            print(f"      first random failure: {rfirst[1][:150]}")
        ok &= caught

    print("== 4. vector files")
    os.makedirs(a.vectors, exist_ok=True)
    bases = []
    for seq in directed_tests():
        m = SchedModel(seq.lease)
        tr = Trace(seq.name, seq.lease, {"desc": seq.desc})
        errs = run_directed(seq, m, None, tr)
        assert not errs
        bases.append(vecfmt.write_trace(tr, a.vectors))
    for seed in range(a.nvec_random):
        tr, m, _, _ = random_run(seed, lambda L: SchedModel(L))
        bases.append(vecfmt.write_trace(tr, a.vectors))
    nbad = 0
    for b in bases:
        errs = vecfmt.replay(b, vecfmt.model_for(b))
        if errs:
            nbad += 1
            print("  replay FAIL", b, errs[:3])
    print(f"  wrote {len(bases)} tests to {a.vectors}; clean replay failures: {nbad}")
    ok &= nbad == 0
    caught = 0
    for b in bases:
        L = vecfmt.model_for(b).L
        if vecfmt.replay(b, SchedModel(L, bugs=("steal_tie_low",))):
            caught += 1
    print(f"  replay with mutant steal_tie_low: {caught}/{len(bases)} files flag a mismatch")

    print(f"== {'ALL PASS' if ok else 'SOME FAIL'} ({time.time() - t0:.1f} s)")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
