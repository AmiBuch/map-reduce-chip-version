"""Stimulus / expected-response file format for the scheduler RTL testbench.

Three files per test, base name <name>:

<name>.vec   One line per clock cycle, cycle 0 first (cycle 0 = first cycle
             after reset is released).  Nine hexadecimal fields, separated by
             one space, no comments, no header, so that Verilog can read the
             file with
               $fscanf(fd, "%h %h %h %h %h %h %h %h %h\n",
                       v, core, we, off, wdata, chk, exp, ph_b, jd_b);
               field  width  meaning
               v      1      1 = an access is granted to the scheduler in this cycle
               core   1      requesting core 0..3              (0 when v = 0)
               we     1      1 = write, 0 = read               (0 when v = 0)
               off    2      MMIO offset addr[7:0]             (00 when v = 0)
               wdata  8      write data                        (0 for reads)
               chk    1      0 = do not compare read data
                             1 = compare read data with exp exactly
                             2 = CYCLE read: (rdata - exp) must be the same
                                 constant for every chk=2 line of the file
               exp    8      expected read data (0 when chk = 0)
               ph_b   1      expected current phase at the START of the cycle
               jd_b   1      expected o_job_done at the START of the cycle
             The read data belongs to the access of the same line.  The
             testbench aligns it with the read latency of the RTL.

<name>.final Expected observable state after the last cycle of .vec:
             line 1:   now phase started finished suspect[3:0] nlive
             lines 2..65 (gid 0..63):  gid state epoch owner deadline
                       state 0 = PENDING, 1 = LEASED, 2 = DONE.
                       nlive = number of entries of phases 0..phase
                       (the entries with meaning, SPEC C32).
                       Compare state and epoch only for gid < nlive.  Compare owner and
                       deadline only when state = 1.  deadline uses the
                       same time base as `now` (cycle 0 = 0); a testbench
                       that has a constant offset applies the chk=2 offset.
             lines 66..69 (core 0..3): grants steals done_ok done_stale
             line 70:  expiries false_susp abandons
             line 71:  start_cycle end_cycle ph_cycle[1] ph_cycle[2] ph_cycle[3]
                       (SPEC C33; 0 = has no meaning: not started, not
                       finished, or phase k not reached)
             All fields hexadecimal.

<name>.meta.json  LEASE (the LEASE_DEFAULT parameter to use), semantics
             options, test description, seed, phase-change and end cycles.
"""

import json
import os

from sched_model import (Access, OFF_CYCLE, NTASKS_MAX, NCORES, LEASED, SchedModel,
                         Semantics)


def write_trace(trace, outdir, sem=None):
    os.makedirs(outdir, exist_ok=True)
    base = os.path.join(outdir, trace.name)
    with open(base + ".vec", "w") as f:
        for acc, rd, ph, jd in trace.rows:
            if acc is None:
                f.write(f"0 0 0 00 00000000 0 00000000 {ph:x} {int(jd)}\n")
                continue
            if acc.we:
                chk, exp = 0, 0
            else:
                chk = 2 if (acc.off & 0xFC) == OFF_CYCLE else 1
                exp = rd
            f.write(f"1 {acc.core:x} {int(acc.we)} {acc.off:02x} {acc.wdata:08x} "
                    f"{chk} {exp:08x} {ph:x} {int(jd)}\n")
    S = trace.final
    ntotal = _nlive(S)
    with open(base + ".final", "w") as f:
        susp = sum(b << i for i, b in enumerate(S["suspect"]))
        f.write(f"{S['now']:x} {S['phase']:x} {int(S['started'])} {int(S['finished'])} "
                f"{susp:x} {ntotal:x}\n")
        for g, (st, ep, ow, dl) in enumerate(S["tasks"]):
            if st != LEASED:
                ow, dl = 0, 0
            f.write(f"{g:02x} {st:x} {ep:02x} {ow:x} {dl:08x}\n")
        C = S["cnt"]
        for c in range(NCORES):
            f.write(f"{C['grants'][c]:x} {C['steals'][c]:x} {C['done_ok'][c]:x} "
                    f"{C['done_stale'][c]:x}\n")
        f.write(f"{C['expiries']:x} {C['false_susp']:x} {C['abandons']:x}\n")
        pc = list(C["phase_cycles"]) + [0] * 3
        f.write(f"{C['start_cycle'] or 0:x} {C['end_cycle'] or 0:x} {pc[0]:x} {pc[1]:x} {pc[2]:x}\n")
    meta = dict(trace.meta)
    meta.update({"name": trace.name, "LEASE": trace.lease, "cycles": len(trace.rows),
                 "semantics": vars(sem or Semantics()),
                 "start_cycle": S["cnt"]["start_cycle"],
                 "phase_cycles": list(S["cnt"]["phase_cycles"]),
                 "end_cycle": S["cnt"]["end_cycle"]})
    with open(base + ".meta.json", "w") as f:
        json.dump(meta, f, indent=1, default=str)
    return base


def _nlive(S):
    """Entries of phases 0..current phase (SPEC C32: the others have no meaning)."""
    if not S["started"]:
        return 0
    t = 0
    for k, v in enumerate(S["cfg_ntasks"]):
        if v == 0 or k > S["phase"]:
            break
        t += v
    return min(t, NTASKS_MAX)


def read_vec(path):
    rows = []
    with open(path) as f:
        for line in f:
            v, core, we, off, wd, chk, exp, ph, jd = (int(x, 16) for x in line.split())
            acc = Access(core, bool(we), off, wd) if v else None
            rows.append((acc, chk, exp, ph, jd))
    return rows


def read_final(path):
    with open(path) as f:
        lines = [[int(x, 16) for x in ln.split()] for ln in f]
    now, ph, started, finished, susp, ntotal = lines[0]
    tasks = [tuple(x[1:]) for x in lines[1:65]]
    cores = lines[65:69]
    glob = lines[69]
    cyc = lines[70]
    return {"cyc": cyc, "now": now, "phase": ph, "started": started, "finished": finished,
            "suspect": susp, "ntotal": ntotal, "tasks": tasks, "cores": cores, "glob": glob}


def replay(base, model):
    """Open-loop replay of <base>.vec on `model`; returns mismatch list.

    This is the same comparison the RTL testbench does in phase 2.
    """
    errs = []
    off_cycle = None
    for n, (acc, chk, exp, ph, jd) in enumerate(read_vec(base + ".vec")):
        if model.phase != ph or int(model.finished) != jd:
            errs.append(f"cycle {n}: phase/job_done {model.phase}/{int(model.finished)} "
                        f"expected {ph}/{jd}")
        rd = model.step(acc)
        if chk == 1 and rd != exp:
            errs.append(f"cycle {n}: {acc} read {rd:#x} expected {exp:#x}")
        elif chk == 2:
            d = (rd - exp) & 0xFFFFFFFF
            if off_cycle is None:
                off_cycle = d
            elif d != off_cycle:
                errs.append(f"cycle {n}: CYCLE offset changed")
        if len(errs) > 10:
            break
    F = read_final(base + ".final")
    S = model.snapshot()
    if (S["now"], S["phase"], int(S["started"]), int(S["finished"])) != \
            (F["now"], F["phase"], F["started"], F["finished"]):
        errs.append("final: global state mismatch")
    for g in range(F["ntotal"]):
        st, ep, ow, dl = S["tasks"][g]
        fst, fep, fow, fdl = F["tasks"][g]
        if st != fst or ep != fep or (st == LEASED and (ow, dl) != (fow, fdl)):
            errs.append(f"final: task {g} {S['tasks'][g]} expected {F['tasks'][g]}")
    return errs


def model_for(base):
    with open(base + ".meta.json") as f:
        meta = json.load(f)
    return SchedModel(meta["LEASE"], Semantics(**meta["semantics"]))
