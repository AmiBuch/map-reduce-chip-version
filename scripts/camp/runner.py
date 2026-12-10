#!/usr/bin/env python3
"""WP-CAMP tier 1 campaign runner.

Builds tb_mc (+ the passive monitor tb/camp/camp_mon.v as a second top-level
module) once per configuration (MEM_LATENCY, MEM_INTERVAL, monitor on/off),
runs many vvp jobs in parallel, checks each out.mem against golden.mem,
deletes out.mem, and appends one JSON line per run to
results/t1/<experiment>.jsonl.

Usage:
  python3 scripts/camp/runner.py <stage> [<stage> ...] [--jobs 8]
Stages (in dependency order):
  g          fault-free runs with lease 2^31 (uniform, skewed; both jobs) -> G
  params     compute G and L_ref = ceil(2G / 1000) * 1000 -> results/t1/params.json
  ff         fault-free reference runs with lease L_ref (4 cells)
  e5 e2 e6   overhead, scaling, tail slack
  e1pilot e1 E1 crash campaign (pilot = first 5 reps per cell)
  e3pilot e3 E3 lease sweep (pilot = leases 0.5, 1, 4 x G)
  e7         stragglers
  selfcheck  golden-check detection, determinism, monitor invariance
  pilot      = g params ff e5 e2 e6 e1pilot e3pilot selfcheck
  full       = e1 e3 e7
Resumable: a run whose key is already in its experiment file is skipped.
Identical configurations already run in another experiment file are copied
(field "reused_from"); the simulation is deterministic (see selfcheck).
"""
import argparse
import hashlib
import json
import math
import os
import random
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
RES = os.path.join(ROOT, "results", "t1")
BUILD = os.environ.get("CAMP_BUILD", os.path.join(ROOT, "scripts", "camp", "build"))
OUT_BASE = 0x20000
LEASE_INF = 2 ** 31
E1_SEED = 552
JOBS = ("wordcount", "sort")
LOCK = threading.Lock()


def prog(job, nohb=False):
    return f"sw/build/{job}{'_nohb' if nohb else ''}/program.mem"


def data(job, inp):
    return f"ref/data/{job}/{inp}"


def sha(path, n=12):
    h = hashlib.sha256()
    with open(os.path.join(ROOT, path), "rb") as f:
        h.update(f.read())
    return h.hexdigest()[:n]


# ---------------------------------------------------------------- build
def sources():
    s = [os.path.join(ROOT, "tb", "mc", "tb_mc.v")]
    for d in ("rtl/mc", "rtl/core"):
        s += sorted(os.path.join(ROOT, d, f) for f in os.listdir(os.path.join(ROOT, d)) if f.endswith(".v"))
    return s


def build_id():
    h = hashlib.sha256()
    for p in sources() + [os.path.join(ROOT, "tb", "camp", "camp_mon.v")]:
        h.update(open(p, "rb").read())
    return h.hexdigest()[:12]


_built = {}


def exe_for(lat, intv, mon):
    key = (lat, intv, mon)
    with LOCK:
        if key in _built:
            return _built[key]
        os.makedirs(BUILD, exist_ok=True)
        exe = os.path.join(BUILD, f"tb_l{lat}_i{intv}_m{int(mon)}_{build_id()}.vvp")
        if not os.path.exists(exe):
            cmd = ["iverilog", "-g2012", "-s", "tb_mc"] + (["-s", "camp_mon"] if mon else []) + [
                f"-Ptb_mc.MEM_LATENCY={lat}", f"-Ptb_mc.MEM_INTERVAL={intv}", "-Ptb_mc.NCORES=4",
                "-o", exe] + sources() + ([os.path.join(ROOT, "tb", "camp", "camp_mon.v")] if mon else [])
            p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            if p.returncode != 0:
                print(p.stdout)
                sys.exit(2)
        _built[key] = exe
        return exe


# ---------------------------------------------------------------- one run
def spec(exp, key, job, inp, lease, kills=None, slows=None, maxcycles=5_000_000,
         lat=4, intv=1, mon=True, nohb=False, meta=None, golden_dir=None):
    return dict(exp=exp, key=key, job=job, input=inp, nohb=nohb,
                program=prog(job, nohb), data=data(job, inp), golden_dir=golden_dir,
                lease=int(lease), kills={str(c): int(v) for c, v in sorted((kills or {}).items())},
                slows={str(c): int(v) for c, v in sorted((slows or {}).items())},
                maxcycles=int(maxcycles), lat=lat, intv=intv, mon=bool(mon), meta=meta or {})


def cfg_sig(s):
    """Everything that determines the simulation (not the golden check)."""
    return json.dumps([s["program"], s["data"], s["lease"], s["kills"], s["slows"],
                       s["maxcycles"], s["lat"], s["intv"], bool(s["mon"])], sort_keys=True)
    # Note: in a record, "mon" holds the monitor summary (a non-empty dict) or False.


def plusargs(s, out):
    a = [f"+program={s['program']}", f"+input={s['data']}/input.mem", f"+out={out}",
         f"+lease={s['lease']}", f"+maxcycles={s['maxcycles']}"]
    a += [f"+kill{c}={v}" for c, v in s["kills"].items()]
    a += [f"+slow{c}={v}" for c, v in s["slows"].items()]
    return a


def parse_kv(line):
    d = {}
    for tok in line.split()[1:]:
        if "=" in tok:
            k, v = tok.split("=", 1)
            d[k] = int(v) if re.fullmatch(r"-?\d+", v) else v
    return d


def parse_mon(lines):
    m = {"phases": [], "cores": [], "hist": {}, "gapmax": []}
    for l in lines:
        if not l.startswith("MON "):
            continue
        kind = l.split()[1]
        d = parse_kv("x " + " ".join(l.split()[2:]))
        if kind == "phase":
            m["phases"].append(d)
        elif kind == "core":
            m["cores"].append(d)
        elif kind == "hist":
            k = d.pop("k")
            m["hist"][str(k)] = d
        elif kind == "gapmax":
            m["gapmax"].append(d)
    return m


def check_golden(out_path, golden_path):
    words = [int(l, 16) for l in open(out_path) if l.strip()]
    bad, total, first = 0, 0, []
    for line in open(golden_path):
        parts = line.split()
        if len(parts) != 2:
            continue
        addr, val = int(parts[0], 16), int(parts[1], 16)
        total += 1
        got = words[(addr - OUT_BASE) >> 2]
        if got != val:
            bad += 1
            if len(first) < 5:
                first.append(f"{addr:08x}: got {got:08x} exp {val:08x}")
    return total, bad, first


def run_one(s):
    exe = exe_for(s["lat"], s["intv"], bool(s["mon"]))
    work = os.path.join(BUILD, "work")
    os.makedirs(work, exist_ok=True)
    out = os.path.join(work, re.sub(r"[^A-Za-z0-9_.-]", "_", f"{s['exp']}__{s['key']}") + ".out.mem")
    args = ["vvp", "-n", exe] + plusargs(s, out)
    t0 = time.time()
    p = subprocess.run(args, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    wall = time.time() - t0
    lines = p.stdout.splitlines()
    res = [l for l in lines if l.startswith("RESULT")]
    result = parse_kv(res[0]) if res else {"status": "NONE"}
    gdir = s["golden_dir"] or os.path.join(ROOT, s["data"])
    if os.path.exists(out):
        total, bad, first = check_golden(out, os.path.join(gdir, "golden.mem"))
        os.remove(out)
    else:
        total, bad, first = 0, -1, ["no out.mem"]
    rec = dict(s)
    rec.update(
        plusargs=plusargs(s, "<tmp>"), result=result,
        golden={"words": total, "mismatches": bad, "first": first},
        ok=(result.get("status") == "PASS" and bad == 0),
        verdict=("PASS" if result.get("status") == "PASS" and bad == 0 else
                 "TIMEOUT" if result.get("status") == "TIMEOUT" else "FAIL"),
        wall_s=round(wall, 1), build=build_id(),
        prog_sha=sha(s["program"]), input_sha=sha(s["data"] + "/input.mem"),
        other=[l for l in lines if l.startswith(("TRAP", "ERROR"))][:5],
        when=time.strftime("%Y-%m-%dT%H:%M:%S"))
    if s["mon"]:
        rec["mon"] = parse_mon(lines)
    return rec


# ---------------------------------------------------------------- records
def load(exp):
    path = os.path.join(RES, f"{exp}.jsonl")
    if not os.path.exists(path):
        return []
    return [json.loads(l) for l in open(path) if l.strip()]


def append(exp, rec):
    os.makedirs(RES, exist_ok=True)
    with LOCK:
        with open(os.path.join(RES, f"{exp}.jsonl"), "a") as f:
            f.write(json.dumps(rec, sort_keys=True) + "\n")


def all_records():
    out = {}
    if not os.path.isdir(RES):
        return out
    for fn in sorted(os.listdir(RES)):
        if fn.endswith(".jsonl") and fn != "selfcheck.jsonl":
            for r in load(fn[:-6]):
                if r.get("golden_dir") is None:
                    out.setdefault(cfg_sig(r), r)
    return out


def execute(specs, jobs, force=False):
    todo = []
    for s in specs:
        done = {r["key"] for r in load(s["exp"])}
        if s["key"] in done and not force:
            continue
        todo.append(s)
    if not todo:
        print("  nothing to do")
        return
    cache = {} if force else all_records()
    real = []
    for s in todo:
        r = cache.get(cfg_sig(s))
        if r is not None and s["golden_dir"] is None:
            rec = dict(r)
            rec.update(exp=s["exp"], key=s["key"], meta=s["meta"],
                       reused_from=f"{r['exp']}:{r['key']}")
            append(s["exp"], rec)
            print(f"  reuse {s['exp']}:{s['key']} <- {rec['reused_from']}")
        else:
            real.append(s)
    for s in real:   # build serially first
        exe_for(s["lat"], s["intv"], s["mon"])
    n = len(real)
    cnt = [0]

    def work(s):
        rec = run_one(s)
        append(s["exp"], rec)
        with LOCK:
            cnt[0] += 1
            r = rec["result"]
            print(f"  [{cnt[0]}/{n}] {s['exp']}:{s['key']} {rec['verdict']} cycles={r.get('cycles')} "
                  f"exp={r.get('expiries')} mism={rec['golden']['mismatches']} {rec['wall_s']}s", flush=True)
        return rec

    with ThreadPoolExecutor(max_workers=jobs) as ex:
        return list(ex.map(work, real))


# ---------------------------------------------------------------- context
def params():
    p = os.path.join(RES, "params.json")
    if not os.path.exists(p):
        sys.exit("params.json missing: run stage 'g' and 'params' first")
    return json.load(open(p))


def ff_ref(job, inp):
    for r in load("ff"):
        if r["job"] == job and r["input"] == inp and r["ok"]:
            return r
    sys.exit(f"no fault-free reference for {job}/{inp}: run stage 'ff'")


CELLS = [(j, i) for j in JOBS for i in ("uniform", "skewed")]


# ---------------------------------------------------------------- stages
def st_g():
    return [spec("g", f"{j}-{i}-inf", j, i, LEASE_INF) for j, i in CELLS]


def st_params():
    recs = [r for r in load("g") if r["ok"]]
    if len(recs) < 4:
        sys.exit("stage g incomplete")
    best = max(((max(x["gmax"] for x in r["mon"]["gapmax"]), r["key"]) for r in recs))
    G = best[0]
    L = int(math.ceil(2 * G / 1000.0) * 1000)
    per = {r["key"]: max(x["gmax"] for x in r["mon"]["gapmax"]) for r in recs}
    out = {"G": G, "G_run": best[1], "L_ref": L, "G_per_run": per,
           "rule": "L_ref = ceil(2*G/1000)*1000; G = largest sign-of-life gap (grant/HEARTBEAT/DONE) "
                   "of any core in the fault-free lease-2^31 runs of stage g",
           "when": time.strftime("%Y-%m-%dT%H:%M:%S")}
    os.makedirs(RES, exist_ok=True)
    json.dump(out, open(os.path.join(RES, "params.json"), "w"), indent=1)
    print(f"  G = {G} ({best[1]}), L_ref = {L}")
    return []


def st_ff():
    L = params()["L_ref"]
    return [spec("ff", f"{j}-{i}-Lref", j, i, L) for j, i in CELLS]


def st_e5():
    L = params()["L_ref"]
    s = []
    for j in JOBS:
        s.append(spec("e5", f"{j}-a-Lref", j, "uniform", L, meta={"variant": "a"}))
        s.append(spec("e5", f"{j}-b-inf", j, "uniform", LEASE_INF, meta={"variant": "b"}))
        s.append(spec("e5", f"{j}-c-nohb-inf", j, "uniform", LEASE_INF, nohb=True, meta={"variant": "c"}))
    return s


def kill_dead(live):
    return {c: 0 for c in range(live, 4)}


def st_e2():
    L = params()["L_ref"]
    s = []
    for j in JOBS:
        for live in (1, 2, 4):
            s.append(spec("e2", f"{j}-n{live}", j, "uniform", L, kills=kill_dead(live),
                          maxcycles=12_000_000, meta={"live": live, "intv": 1}))
        s.append(spec("e2", f"{j}-n4-intv2", j, "uniform", L, intv=2, maxcycles=12_000_000,
                      meta={"live": 4, "intv": 2}))
    return s


def st_e6():
    L = params()["L_ref"]
    s = []
    for j in JOBS:
        s.append(spec("e6", f"{j}-uniform-n3", j, "uniform", L, kills=kill_dead(3),
                      maxcycles=12_000_000, meta={"live": 3}))
        s.append(spec("e6", f"{j}-skewed-n4", j, "skewed", L, meta={"live": 4}))
        s.append(spec("e6", f"{j}-uniform-n4", j, "uniform", L, meta={"live": 4}))
    return s


def crash_meta(ref, kills):
    """Locate each kill cycle within the phases of the fault-free run.
    Before the first crash, a run is identical to its fault-free run."""
    r = ref["result"]
    b = [r["ph_cycle0"], r["ph_cycle1"] or r["end_cycle"], r["end_cycle"]]
    out = []
    for c, k in sorted(kills.items(), key=lambda x: x[1]):
        ph = 0 if k < b[1] else 1
        frac = (k - b[ph]) / float(b[ph + 1] - b[ph]) if b[ph + 1] > b[ph] else 0.0
        out.append({"core": int(c), "cycle": k, "phase": ph, "frac": round(frac, 4)})
    return out


def e1_specs(reps1, reps2, reps3, exp):
    L = params()["L_ref"]
    s = []

    def mk(j, i, nk, rep, tag):
        ref = ff_ref(j, i)
        r = ref["result"]
        rng = random.Random(f"E1|{E1_SEED}|{j}|{i}|{nk}|{rep}")
        cores = rng.sample(range(4), nk)
        kills = {c: rng.randint(r["start_cycle"], r["end_cycle"]) for c in cores}
        meta = {"ncrash": nk, "rep": rep, "seed": E1_SEED, "seed_str": f"E1|{E1_SEED}|{j}|{i}|{nk}|{rep}",
                "ff_cycles": r["cycles"], "ff_end": r["end_cycle"], "ff_key": f"ff:{ref['key']}",
                "crashes": crash_meta(ref, kills)}
        return spec(exp, f"{j}-{i}-k{nk}-r{rep:02d}", j, i, L, kills=kills,
                    maxcycles=6 * r["cycles"], meta=meta)

    for j, i in CELLS:
        for rep in range(reps1):
            s.append(mk(j, i, 1, rep, "1"))
    for rep in range(reps2):
        j, i = CELLS[rep % 4]
        s.append(mk(j, i, 2, rep, "2"))
    for rep in range(reps3):
        j, i = CELLS[rep % 4]
        s.append(mk(j, i, 3, rep, "3"))
    return s


E3_MULT = (0.5, 0.75, 1, 1.5, 2, 4, 8, 16)
E3_KILL_CORE = 2
E3_FRACS = ((0, 0.2), (0, 0.4), (0, 0.6), (0, 0.8), (1, 0.5))


def e3_specs(mults):
    P = params()
    G = P["G"]
    ref = ff_ref("wordcount", "uniform")
    r = ref["result"]
    b = [r["ph_cycle0"], r["ph_cycle1"], r["end_cycle"]]
    mc = 4 * r["cycles"]
    s = []
    for m in mults:
        L = int(round(m * G))
        base = {"mult": m, "G": G, "ff_cycles": r["cycles"], "ff_key": f"ff:{ref['key']}"}
        s.append(spec("e3", f"x{m}-ff", "wordcount", "uniform", L, maxcycles=mc, meta=dict(base, kind="ff")))
        s.append(spec("e3", f"x{m}-slow1D4", "wordcount", "uniform", L, slows={1: 4}, maxcycles=mc,
                      meta=dict(base, kind="straggler", D=4)))
        for ph, f in E3_FRACS:
            k = int(b[ph] + f * (b[ph + 1] - b[ph]))
            kills = {E3_KILL_CORE: k}
            s.append(spec("e3", f"x{m}-kill{E3_KILL_CORE}-p{ph}f{f}", "wordcount", "uniform", L, kills=kills,
                          maxcycles=mc, meta=dict(base, kind="crash", crashes=crash_meta(ref, kills))))
    return s


def st_e7():
    L = params()["L_ref"]
    r = ff_ref("wordcount", "uniform")["result"]
    return [spec("e7", f"slow1-D{D}", "wordcount", "uniform", L, slows={1: D}, maxcycles=10 * r["cycles"],
                 meta={"D": D, "ff_cycles": r["cycles"]}) for D in (2, 4, 8)]


def selfcheck(jobs):
    """(1) golden check detects a wrong output; (2) determinism; (3) monitor invariance."""
    L = params()["L_ref"]
    tmp = tempfile.mkdtemp(prefix="campsc_", dir=BUILD)
    src = os.path.join(ROOT, data("wordcount", "uniform"))
    shutil.copy(os.path.join(src, "input.mem"), tmp)
    lines = open(os.path.join(src, "golden.mem")).read().splitlines()
    # Alter one golden word (the 100th entry): flip bit 0 of its value.
    a, v = lines[100].split()
    lines[100] = f"{a} {int(v, 16) ^ 1:08x}"
    open(os.path.join(tmp, "golden.mem"), "w").write("\n".join(lines) + "\n")
    specs = [spec("selfcheck", "altered-golden", "wordcount", "uniform", L, golden_dir=tmp,
                  meta={"altered": lines[100], "expect": "FAIL"}),
             spec("selfcheck", "determinism-1", "wordcount", "uniform", L, golden_dir=src, meta={"expect": "same"}),
             spec("selfcheck", "determinism-2", "wordcount", "uniform", L, golden_dir=src, meta={"expect": "same"}),
             spec("selfcheck", "nomon", "wordcount", "uniform", L, mon=False, golden_dir=src,
                  meta={"expect": "same cycles as determinism-1"}),
             spec("selfcheck", "determinism-kill-1", "wordcount", "skewed", L, kills={2: 90000},
                  golden_dir=os.path.join(ROOT, data("wordcount", "skewed")), meta={"expect": "same"}),
             spec("selfcheck", "determinism-kill-2", "wordcount", "skewed", L, kills={2: 90000},
                  golden_dir=os.path.join(ROOT, data("wordcount", "skewed")), meta={"expect": "same"})]
    try:
        execute(specs, jobs)
    finally:
        shutil.rmtree(tmp)
    print("  altered golden copy deleted:", not os.path.exists(tmp))
    recs = {r["key"]: r for r in load("selfcheck")}
    print("  altered-golden verdict:", recs["altered-golden"]["verdict"],
          "mismatches:", recs["altered-golden"]["golden"]["mismatches"])
    c = [recs[k]["result"]["cycles"] for k in ("determinism-1", "determinism-2", "nomon")]
    print("  cycles det1/det2/nomon:", c)
    print("  cycles kill-1/kill-2:", [recs[k]["result"]["cycles"] for k in ("determinism-kill-1", "determinism-kill-2")])


STAGES = {"g": st_g, "params": st_params, "ff": st_ff, "e5": st_e5, "e2": st_e2, "e6": st_e6,
          "e1pilot": lambda: e1_specs(5, 0, 0, "e1"), "e1": lambda: e1_specs(50, 20, 10, "e1"),
          "e3pilot": lambda: e3_specs((0.5, 1, 4)), "e3": lambda: e3_specs(E3_MULT), "e7": st_e7}
GROUPS = {"pilot": ["g", "params", "ff", "e5", "e2", "e6", "e1pilot", "e3pilot", "selfcheck"],
          "full": ["fullpool"]}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("stages", nargs="+")
    ap.add_argument("--jobs", type=int, default=8)
    a = ap.parse_args()
    a.jobs = min(a.jobs, 8)
    names = []
    for s in a.stages:
        names += GROUPS.get(s, [s])
    for name in names:
        print(f"== stage {name}", flush=True)
        t0 = time.time()
        if name == "selfcheck":
            selfcheck(a.jobs)
        elif name == "fullpool":
            # E3, E7 and E1 in one pool; the longest runs first for better packing.
            specs = e3_specs(E3_MULT) + st_e7() + e1_specs(50, 20, 10, "e1")
            specs.sort(key=lambda s: -(s["maxcycles"] if s["meta"].get("mult", 1) < 1 else
                                       (3 if s["job"] == "sort" else 1) * 10 ** 6 * (1 + len(s["kills"]))))
            execute(specs, a.jobs)
        else:
            specs = STAGES[name]()
            if specs:
                execute(specs, a.jobs)
        print(f"== stage {name} done in {time.time() - t0:.0f} s", flush=True)


if __name__ == "__main__":
    main()
