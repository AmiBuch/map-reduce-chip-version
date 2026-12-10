#!/usr/bin/env python3
"""WP-T2-RTL unit-test runner.

Runs:
  1. the course validator on the synthesizable tier 2 RTL
     (rtl/t2/mc_ring.v, rtl/t2/mc_top_t2.v; t2_simonly.v and mc_simonly.v
     are replaced by port stubs);
  2. tb_ring directed tests (steal along the ring, ring-empty return, steal
     timeout, takeover + DEAD propagation + skip link, lost hand-off and
     sweep, R-T1 window, own_dirty after a steal, phase advance with adopted
     home tasks, core-only crash, single survivor, two adjacent tile crashes);
  3. tb_ring random tests: rand_ff (no crash, bogus DONEs and abandons),
     rand_slow (tasks without HEARTBEAT that outlive the lease), rand_crash
     (random core and tile crashes, one survivor);
  4. regression: rand_slow seed 482 (steal ping-pong livelock, issue I23);
  5. T-L2 demonstration: lost_handoff with the sweep turned off must NOT
     finish (shows that the sweep is needed);
  6. I23 demonstration: rand_slow seed 482 with HOLD = 0 (SPEC_T2 0.1
     literal) must NOT finish (livelock).

Exit status 0 only if everything passes.

Usage: python3 scripts/t2/run_tests.py [--quick] [--rtl-dir DIR] [--no-validate]
       [--jobs 4] [--seeds N]
  --rtl-dir lets the mutation self-check run the tests on a scratch copy.
"""
import argparse
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
VALIDATOR = os.path.expanduser("~/.local/bin/ece552")

DIRECTED = ["steal_ring", "ring_empty", "steal_timeout", "takeover", "lost_handoff",
            "rt1_window", "steal_dirty", "grant_give", "long_task", "long_task_crash", "phase_adopt", "core_crash", "survivor", "adjacent2"]


def run(cmd, timeout=1800):
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, timeout=timeout)
    return p.returncode, p.stdout


def validate(rtl):
    files = [os.path.join(rtl, "mc_ring.v"), os.path.join(rtl, "mc_top_t2.v"),
             os.path.join(ROOT, "scripts", "t2", "validate_stubs_t2.v"),
             os.path.join(ROOT, "scripts", "rtl", "validate_stubs.v")]
    for f in ("mc_port.v", "mc_memsys.v", "mc_sched.v"):
        files.append(os.path.join(ROOT, "rtl", "mc", f))
    core = os.path.join(ROOT, "rtl", "core")
    files += sorted(os.path.join(core, f) for f in os.listdir(core) if f.endswith(".v"))
    # validate_stubs.v (tier 1) also defines mc_clkgate; my stub file only t2_clkgate.
    rc, out = run([VALIDATOR, "validate", "-w"] + files)
    ok = rc == 0
    print(f"[{'PASS' if ok else 'FAIL'}] validator (ece552 validate -w) on rtl/t2 mc_ring.v, mc_top_t2.v")
    if not ok:
        print(out[-4000:])
    return ok


def compile_ring(rtl, exe, params=()):
    cmd = ["iverilog", "-g2012", "-s", "tb_ring", "-o", exe]
    cmd += [f"-Ptb_ring.{p}" for p in params]
    cmd += [os.path.join(ROOT, "tb", "t2", "tb_ring.v"),
            os.path.join(rtl, "mc_ring.v"), os.path.join(rtl, "t2_simonly.v")]
    rc, out = run(cmd)
    if rc != 0:
        print(f"[FAIL] tb_ring compile {params}\n{out}")
        return False
    return True


def one(exe, test, seed, expect_fail=False):
    rc, out = run(["vvp", "-n", exe, f"+test={test}", f"+seed={seed}"])
    line = [l for l in out.splitlines() if l.startswith("TB_RING")]
    passed = bool(line) and line[0].startswith("TB_RING PASS")
    if expect_fail:
        # the run must fail by liveness only (no safety error)
        bad = [l for l in out.splitlines() if l.startswith("ERROR")
               and "LIVENESS" not in l and "no sweep" not in l]
        ok = (not passed) and any("LIVENESS" in l for l in out.splitlines()) and not bad
    else:
        ok = passed
    errs = [l for l in out.splitlines() if l.startswith("ERROR") or l.startswith("  ")]
    return ok, test, seed, (line[0] if line else "no TB_RING line"), errs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--quick", action="store_true")
    ap.add_argument("--rtl-dir", default=os.path.join(ROOT, "rtl", "t2"))
    ap.add_argument("--no-validate", action="store_true")
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--seeds", type=int, default=None, help="seeds per random test")
    ap.add_argument("--stop-on-fail", action="store_true")
    a = ap.parse_args()
    rtl = os.path.abspath(a.rtl_dir)
    nseed = a.seeds or (8 if a.quick else 60)
    ok_all = True
    with tempfile.TemporaryDirectory() as tmp:
        if not a.no_validate:
            ok_all &= validate(rtl)
        exe = os.path.join(tmp, "tbr.out")
        exe_ns = os.path.join(tmp, "tbr_nosweep.out")
        exe_nh = os.path.join(tmp, "tbr_nohold.out")
        if not (compile_ring(rtl, exe) and compile_ring(rtl, exe_ns, ["SWEEP_EN=0"])
                and compile_ring(rtl, exe_nh, ["HOLD=0"])):
            print("SOME TESTS FAILED")
            sys.exit(1)
        jobs = [(exe, t, 1, False) for t in DIRECTED]
        jobs.append((exe, "rand_slow", 482, False))             # I23 regression
        jobs.append((exe_ns, "lost_handoff", 1, True))          # T-L2 demonstration
        jobs.append((exe_nh, "rand_slow", 482, True))           # I23 demonstration
        for t, n in (("rand_ff", nseed), ("rand_slow", max(4, nseed // 2)),
                     ("rand_crash", 2 * nseed)):
            jobs += [(exe, t, s, False) for s in range(1, n + 1)]
        with ThreadPoolExecutor(max_workers=a.jobs) as ex:
            results = list(ex.map(lambda j: one(*j), jobs))
        stats = {}
        for (ok, test, seed, line, errs), j in zip(results, jobs):
            name = test + {exe_ns: " (SWEEP_EN=0, must not finish: T-L2)",
                           exe_nh: " seed 482 (HOLD=0, must not finish: I23 livelock)"}.get(j[0], "")
            if j[0] == exe and test == "rand_slow" and seed == 482:
                name = "rand_slow seed 482 (I23 regression)"
            if test.startswith("rand") and j[0] == exe and not (test == "rand_slow" and seed == 482):
                st = stats.setdefault(test, {"n": 0, "fail": 0, "take": 0, "sweep": 0, "dup": 0,
                                             "sto": 0, "maxf": 0})
                st["n"] += 1
                d = dict(re.findall(r"(\w+)=(\d+)", line))
                st["take"] += int(d.get("takeovers", 0))
                st["sweep"] += int(d.get("sweeps", 0))
                st["dup"] += int(d.get("dups", 0))
                st["sto"] += int(d.get("steal_to", 0))
                st["maxf"] = max(st["maxf"], int(d.get("max_fifo", 0)))
                if not ok:
                    st["fail"] += 1
                    print(f"[FAIL] tb_ring {test} seed={seed}: {line}")
                    print("\n".join(errs[:10]))
            else:
                print(f"[{'PASS' if ok else 'FAIL'}] tb_ring {name}: "
                      f"{re.sub(r' seed=-?[0-9]+', '', line)[8:]}")
                if not ok:
                    print("\n".join(errs[:10]))
            ok_all &= ok
        for t, st in stats.items():
            print(f"[{'PASS' if st['fail'] == 0 else 'FAIL'}] tb_ring {t}: {st['n'] - st['fail']}/{st['n']} seeds pass;"
                  f" total takeovers={st['take']} sweeps={st['sweep']} dups={st['dup']}"
                  f" steal_timeouts={st['sto']} max_fifo={st['maxf']}")
    print("ALL PASS" if ok_all else "SOME TESTS FAILED")
    sys.exit(0 if ok_all else 1)


if __name__ == "__main__":
    main()
