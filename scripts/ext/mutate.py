#!/usr/bin/env python3
"""Mutation self-check: plant one-line bugs in a scratch copy of
rtl/ext/mc_sched_ext.v and show that the tests catch each one.
The scratch copy is deleted at the end.

  python3 scripts/ext/mutate.py [-j 6]
"""
import argparse, os, shutil, subprocess, sys, tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
SRC = os.path.join(ROOT, "rtl", "ext", "mc_sched_ext.v")

# (id, description, old text, new text, checker: "unit" or "vec")
MUTS = [
    ("M1", "fingerprint fold skipped",
     "wire        fold       = h_out && h_lv && h_in;", "wire        fold       = 1'b0;", "unit"),
    ("M2", "VERIFY store allowed to RAM",
     "assign o_hook_allow = !(fence_drop || (fold && h_vm));", "assign o_hook_allow = !fence_drop;", "unit"),
    ("M3", "strike to the committer instead of the outvoted verifier",
     "wire strike = (ev_outv_ver && (ver_w[vg_cur] == cid)) ||",
     "wire strike = (ev_outv_ver && (comm_w[vg_cur] == cid)) ||", "unit"),
    ("M4", "vote compares the wrong fingerprint",
     "wire        m_v      = (fp_cur == fpv_w[vg_cur]);",
     "wire        m_v      = (fp_cur == fpc_w[vg_cur]);", "unit"),
    ("M5", "quarantine of the last healthy core",
     "assign q_cand[cc]  = (strikes[cc] >= Q_U) && !quar[cc] && (others != 4'd0);",
     "assign q_cand[cc]  = (strikes[cc] >= Q_U) && !quar[cc];", "unit"),
    ("M6", "OPP_WAIT barrier ignores in-flight VERIFY",
     "(VPOL == 2) ? (((inver_nx | disputed_nx) & cur_m) == 64'd0) :",
     "(VPOL == 2) ? ((disputed_nx & cur_m) == 64'd0) :", "unit"),
    ("M7", "VERIFY granted to the committer",
     "~comm_is_c & pol_m;", "pol_m;", "unit"),
    ("M8", "job end does not wait for in-flight VERIFY",
     "wire       end_ok      = ((VPOL == 1) || (VPOL == 2)) ? (vv_next == 4'd0) : 1'b1;",
     "wire       end_ok      = 1'b1;", "unit"),
    ("M9", "fence ignores a missing lease",
     "wire        fence_drop = h_out && (FENCE_EN != 0) && (!h_lv || !h_in);",
     "wire        fence_drop = h_out && (FENCE_EN != 0) && !h_in;", "unit"),
    ("M10", "re-commit does not skip the old committer",
     "wire [63:0] rc_vec = pend_eff & recommit_v & ~(comm_is_c & {64{others_live}});",
     "wire [63:0] rc_vec = pend_eff & recommit_v;", "unit"),
    ("M11", "forced sample on the wrong grant",
     "(samp_ctr == 16'd0) && v_any;", "(samp_ctr == 16'd1) && v_any;", "unit"),
    ("M12", "FULL barrier ignores verification",
     "(VPOL == 3) ? ((cur_m & ~verified_nx) == 64'd0) : 1'b1;", "1'b1;", "unit"),
    ("M13", "tier 1 path: DONE accepted without a valid COMMIT lease",
     "assign done_ok  = done_wr && cval[i_core] &&", "assign done_ok  = done_wr &&", "vec"),
    ("M14", "tier 1 path: steal tie goes to the wrong core",
     "wire [1:0] b12  = (n2 > n1) ? c2 : c1;", "wire [1:0] b12  = (n2 >= n1) ? c2 : c1;", "vec"),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-j", type=int, default=6)
    a = ap.parse_args()
    src = open(SRC).read()
    tmp = tempfile.mkdtemp(prefix="extmut_")
    allcaught = True
    try:
        for mid, desc, old, new, chk in MUTS:
            if src.count(old) != 1:
                print(f"{mid} SETUP-ERROR: text found {src.count(old)} times")
                allcaught = False
                continue
            f = os.path.join(tmp, "mc_sched_ext.v")
            open(f, "w").write(src.replace(old, new))
            if chk == "unit":
                cmd = [sys.executable, os.path.join(ROOT, "scripts", "ext", "run_tests.py"),
                       "--sched", f, "-q", "-j", str(a.j)]
            else:
                cmd = [sys.executable, os.path.join(ROOT, "scripts", "ext", "run_vec_ext.py"),
                       "--rtl", f, "-j", str(a.j)]
            p = subprocess.run(cmd, capture_output=True, text=True)
            fails = [l.split()[1] for l in p.stdout.splitlines() if l.startswith("FAIL")]
            caught = p.returncode != 0
            allcaught &= caught
            summ = [l for l in p.stdout.splitlines() if l.startswith("SUMMARY")]
            print(f"{mid} {'CAUGHT' if caught else 'MISSED'} ({chk}) {desc}: "
                  f"{summ[0] if summ else p.stdout[-200:]} first_fails={fails[:3]}", flush=True)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print("MUTATION", "ALL CAUGHT" if allcaught else "SOME MISSED")
    return 0 if allcaught else 1


if __name__ == "__main__":
    sys.exit(main())
