#!/usr/bin/env python3
"""Mutation self-check for the tier 2 ring scheduler tests.

Each mutant copies rtl/t2/ to a scratch directory, plants one deliberate bug
(a single text substitution in mc_ring.v), and runs scripts/t2/run_tests.py
--rtl-dir <copy>. A mutant is "killed" if the tests fail. The scratch copy is
deleted afterwards. The real rtl/t2/ is never modified.

Exit status 0 only if every mutant that is not marked equivalent is killed.
Usage: python3 scripts/t2/mutate.py [--list] [--only NAME] [--jobs 4]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
RUNNER = os.path.join(ROOT, "scripts", "t2", "run_tests.py")

# (name, rule, old, new, equivalent?)
MUTANTS = [
    ("rt1_order_broken", "R-T1: SNAPSHOT leaves before STEAL_RESP",
     "wire s_fwhi  = c_resp || c_freq;",
     "wire s_fwhi  = (c_resp || c_freq) && !own_dirty;", False),
    ("no_dirty_after_steal", "§7: thief does not set own_dirty",
     "| resp_add        // §7 thief", "| 1'b0            // §7 thief", False),
    ("no_done_check_before_grant", "§6.1 step 5/6: grant ignores DONE",
     "t2_lowest64 u_lo (.i_v(own_ph), .o_pos(sel_g));",
     "t2_lowest64 u_lo (.i_v(own & i_pmask), .o_pos(sel_g));", False),
    ("takeover_ignores_done", "§9.1: takeover does not mask SHADOW with DONE",
     "({64{declare}} & shadow & ~i_done & i_pmask)",
     "({64{declare}} & shadow & i_pmask)", True),
    ("takeover_ignores_shadow", "§9.1: takeover adds nothing from SHADOW",
     "({64{declare}} & shadow & ~i_done & i_pmask)", "64'd0", False),
    ("watch_beat_only", "R-T2: only a BEAT resets the watch timer",
     "wire [2:0] arr = i_rx_v | hv;",
     "wire [2:0] arr = {i_rx_v[2] && (i_rx_msg2[72:70] == M_BEAT), "
     "i_rx_v[1] && (i_rx_msg1[72:70] == M_BEAT), i_rx_v[0] && (i_rx_msg0[72:70] == M_BEAT)};", False),
    ("sweep_disabled", "§9.2: no sweep",
     "wire        sweep      = sweep_cond && (sweep_timer >= sweep_t);",
     "wire        sweep      = 1'b0;", False),
    ("phase_ignores_adopted", "§8: phase start ignores adopted tiles",
     "wire [3:0]  own_tiles = adopted_nx | self_oh;", "wire [3:0]  own_tiles = self_oh;", False),
    ("done_no_token_check", "§6.2: DONE accepted without the token check",
     "(i_wdata == {14'd0, lease_tok})", "1'b1", False),
    ("steal_gives_lowest", "§7: victim gives its lowest spare task",
     "t2_highest64 u_hi (.i_v(spare), .o_pos(spare_hi));",
     "t2_lowest64 u_hi (.i_v(spare), .o_pos(spare_hi));", False),
    ("dead_not_forwarded", "§9.1: DEAD notice not forwarded",
     "wire       dead_fwd     = is_dead && !dead_is_succ",
     "wire       dead_fwd     = 1'b0 && is_dead && !dead_is_succ", False),
    ("grant_and_give_same_task", "RTL: same-cycle grant and give-away",
     "t2_onehot64 u_goh (.i_v(grant), .i_idx(sel_g), .o_oh(grant_oh));",
     "t2_onehot64 u_goh (.i_v(1'b0), .i_idx(sel_g), .o_oh(grant_oh));", False),
    ("expiry_non_strict", "§6.5 / C2: expiry at now >= deadline",
     "(i_now > lease_dl)", "(i_now >= lease_dl)", False),
    ("snapshot_ignored", "§5: SNAPSHOT does not update SHADOW",
     "else if (snap_ok)", "else if (1'b0)", False),
    ("abandon_keeps_lease", "§6.1 step 3: no revoke on a new TASK read",
     "end else if (abandon || done_ok || expiry) begin",
     "end else if (done_ok || expiry) begin", True),
    ("hold_disabled", "[I23]: a stolen task is spare at once (SPEC 0.1)",
     "wire [63:0] spare     = own_ph & ~lease_oh & ~grant_oh & ~held_oh;",
     "wire [63:0] spare     = own_ph & ~lease_oh & ~grant_oh;", False),
    ("undo_orch_F1", "[ORCH F1]: older-phase SNAPSHOT overwrites SHADOW",
     "(m_src == pred) && (m_aux == i_phase);", "(m_src == pred);", False),
    ("undo_orch_F4", "[ORCH F4]: sweep armed without a known dead tile",
     "steal_fail && (dead_known != 4'd0);", "steal_fail;", False),
    ("undo_orch_F6", "[ORCH F6]: DEAD for a known-dead tile still forwarded",
     "(m_org != C) &&  // else: came back to its sender\n                              !dead_known[m_aux];",
     "(m_org != C);", False),
    ("undo_orch_F10", "[ORCH F10]: activity pulse does not reset the sweep timer",
     "if (i_phase_go || !sweep_cond || sweep || i_activity)", "if (i_phase_go || !sweep_cond || sweep)", False),
    ("undo_orch_F11", "[ORCH F11]: expiry also after the job end",
     "!task_act && !done_ok && !hb && job_act;", "!task_act && !done_ok && !hb;", False),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--only", default=None)
    ap.add_argument("--jobs", type=int, default=4)
    a = ap.parse_args()
    if a.list:
        for m in MUTANTS:
            print(f"{m[0]:28s} {m[1]}{'  (expected equivalent)' if m[4] else ''}")
        return
    src = os.path.join(ROOT, "rtl", "t2")
    killed = survived = equiv_ok = 0
    bad = []
    for name, rule, old, new, equiv in MUTANTS:
        if a.only and name != a.only:
            continue
        tmp = tempfile.mkdtemp(prefix="t2mut_")
        try:
            dst = os.path.join(tmp, "t2")
            shutil.copytree(src, dst)
            f = os.path.join(dst, "mc_ring.v")
            text = open(f).read()
            n = text.count(old)
            if n != 1:
                print(f"[ERROR] {name}: pattern found {n} times")
                bad.append(name)
                continue
            open(f, "w").write(text.replace(old, new))
            p = subprocess.run([sys.executable, RUNNER, "--quick", "--no-validate",
                                "--rtl-dir", dst, "--jobs", str(a.jobs)],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            fails = [l for l in p.stdout.splitlines() if l.startswith("[FAIL]")]
            dead = p.returncode != 0
            if dead:
                killed += 1
                first = fails[0][7:110] if fails else "compile/other"
                print(f"[KILLED]   {name:28s} {rule}\n           by: {first}"
                      + (f" (+{len(fails) - 1} more)" if len(fails) > 1 else ""))
                if equiv:
                    print("           (marked equivalent but killed)")
            else:
                if equiv:
                    equiv_ok += 1
                    print(f"[SURVIVED] {name:28s} {rule}  -- expected: equivalent mutant")
                else:
                    survived += 1
                    bad.append(name)
                    print(f"[SURVIVED] {name:28s} {rule}")
        finally:
            shutil.rmtree(tmp, ignore_errors=True)
    print(f"MUTATION killed={killed} survived={survived} equivalent_survivors={equiv_ok}")
    sys.exit(0 if not bad else 1)


if __name__ == "__main__":
    main()
