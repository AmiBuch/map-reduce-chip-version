#!/usr/bin/env python3
"""Mutation self-check for the WP-RTL unit testbenches.

Each mutant copies rtl/mc/ to a scratch directory, applies one deliberate bug
(a single text substitution), and runs the matching testbench on the copy
through run_tests.py --rtl-dir. A mutant is "killed" if the testbench fails.
The real rtl/mc/ is never modified.

Exit status 0 only if every mutant is killed.
Usage: python3 scripts/rtl/mutate.py [--list] [--only NAME]
"""
import argparse
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
RUNNER = os.path.join(ROOT, "scripts", "rtl", "run_tests.py")

# (name, file, old, new, testbench)
MUTANTS = [
    ("steal_tiebreak_swap", "mc_sched.v",
     "wire [1:0] b12  = (n2 > n1) ? c2 : c1;", "wire [1:0] b12  = (n2 >= n1) ? c2 : c1;", "sched"),
    ("steal_lowest_index", "mc_sched.v",
     "wire [3:0] vic_pos = ~vic_lo_rev;", "wire [3:0] vic_pos = vic_lo_rev;", "sched"),
    ("own_highest_index", "mc_sched.v",
     "mc_lowest16 u_own (.i_v(own_v), .o_pos(own_pos));",
     "wire [15:0] own_rev = {own_v[0],own_v[1],own_v[2],own_v[3],own_v[4],own_v[5],own_v[6],own_v[7],"
     "own_v[8],own_v[9],own_v[10],own_v[11],own_v[12],own_v[13],own_v[14],own_v[15]};\n"
     "    wire [3:0] own_pos_r; mc_lowest16 u_own (.i_v(own_rev), .o_pos(own_pos_r));\n"
     "    assign own_pos = ~own_pos_r;", "sched"),
    ("drop_epoch_check", "mc_sched.v",
     "(ep_w[t_g] == i_wdata[15:8]);", "1'b1;", "sched"),
    ("drop_owner_check", "mc_sched.v",
     "(own_w[t_g] == i_core) &&", "", "sched"),
    ("drop_phase_check", "mc_sched.v",
     "(i_wdata[17:16] == cur_phase) &&", "", "sched"),
    ("drop_bitexact_check", "mc_sched.v",
     "(i_wdata[31:18] == 14'd0) &&", "", "sched"),
    ("expiry_beats_done", "mc_sched.v",
     "!done_g[g] && !abandon_g[g] && !hb_g[g];", "!abandon_g[g] && !hb_g[g];", "sched"),
    ("expiry_non_strict", "mc_sched.v",
     "(now > dl)", "(now >= dl)", "sched"),
    ("no_epoch_inc_on_expiry", "mc_sched.v",
     "ep  <= ep + 8'd1;", "ep  <= ep;", "sched"),
    ("abandon_no_epoch_on_regrant", "mc_sched.v",
     "ep  <= ep + {7'd0, abandon_g[g]};", "ep  <= ep;", "sched"),
    ("suspect_not_cleared", "mc_sched.v",
     "suspect <= (suspect & ~({4{task_act}}", "suspect <= (suspect & ~({4{1'b0}}", "sched"),
    ("config_after_start", "mc_sched.v",
     "wire cfg_wr   = wr && !started;", "wire cfg_wr   = wr;", "sched"),
    ("heartbeat_ignored", "mc_sched.v",
     "assign hb_g[g]      = hb_wr && held[g];", "assign hb_g[g]      = 1'b0;", "sched"),
    ("phase_advance_late", "mc_sched.v",
     "wire       adv         = started && !finished && done_ok && all_done;",
     "reg adv_q; always @(posedge i_clk) adv_q <= started && !finished && done_ok && all_done && !i_rst;\n"
     "    wire       adv         = adv_q;", "sched"),
    ("ntasks_saturate", "mc_sched.v",
     "wire [6:0] n_wr = i_wdata[6:0];", "wire [6:0] n_wr = (i_wdata > 32'd64) ? 7'd64 : i_wdata[6:0];", "sched"),
    ("no_phase_base_rotation", "mc_sched.v",
     ".i_sh(base_cur[5:0])", ".i_sh(6'd0)", "sched"),
    ("grant_ignores_base", "mc_sched.v",
     "assign     sel_g    = sel_idx + base_cur[5:0];", "assign     sel_g    = sel_idx;", "sched"),
    ("drop_index_below_n_check", "mc_sched.v",
     "(i_wdata[7:0] < {1'b0, n_cur}) &&", "(i_wdata[7:6] == 2'b00) &&", "sched"),
    # ---- memsys / port ----
    ("port_samples_when_ce0", "mc_port.v",
     "wire q_push = i_ce && o_ready", "wire q_push = o_ready", "memsys"),
    ("port_pops_when_ce0", "mc_port.v",
     "wire r_pop  = i_ce && (r_count != 4'd0);", "wire r_pop  = (r_count != 4'd0);", "memsys"),
    ("rsp_fifo_depth7", "mc_port.v",
     "wire r_full = (r_count == 4'd8);", "wire r_full = (r_count == 4'd7);", "memsys"),
    ("req_fifo_depth1", "mc_port.v",
     "assign o_ready = (q_count != 2'd2);", "assign o_ready = (q_count == 2'd0);", "memsys"),
    ("rr_fixed_priority", "mc_memsys.v",
     "rr_mask <= ~((gnt << 1) - 1'b1);", "rr_mask <= rr_mask;", "memsys"),
    ("ignore_byte_mask", "mc_memsys.v",
     "ram[widx] <= (ram_rd & ~bm) | (g_wdata & bm);", "ram[widx] <= g_wdata;", "memsys"),
    ("ignore_hook_allow", "mc_memsys.v",
     "&& g_wen && i_hook_allow;", "&& g_wen;", "memsys"),
    ("mmio_data_lost", "mc_memsys.v",
     "wire [31:0]       s_d0 = is_mmio ? i_mmio_rdata : ram_rd;", "wire [31:0]       s_d0 = ram_rd;", "memsys"),
    ("mmio_writes_ram", "mc_memsys.v",
     "wire        ram_we = any_gnt && is_ram && g_wen", "wire        ram_we = any_gnt && g_wen", "memsys"),
    ("ignore_interval", "mc_memsys.v",
     "assign gnt = can_grant ? pick", "assign gnt = 1'b1 ? pick", "memsys"),
    ("alias_bit31_in_index", "mc_memsys.v",
     "wire [ABITS-1:0] widx = g_addr[ABITS+1:2];",
     "wire [ABITS-1:0] widx = g_addr[ABITS+1:2] ^ {g_addr[31], {(ABITS-1){1'b0}}};", "memsys"),
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--only", default=None)
    a = ap.parse_args()
    if a.list:
        for m in MUTANTS:
            print(m[0])
        return
    src = os.path.join(ROOT, "rtl", "mc")
    survived = []
    for name, fname, old, new, tb in MUTANTS:
        if a.only and name != a.only:
            continue
        with tempfile.TemporaryDirectory() as tmp:
            dst = os.path.join(tmp, "mc")
            shutil.copytree(src, dst)
            path = os.path.join(dst, fname)
            text = open(path).read()
            if text.count(old) != 1:
                print(f"[SKIP] {name}: pattern not found exactly once")
                survived.append(name)
                continue
            open(path, "w").write(text.replace(old, new))
            p = subprocess.run([sys.executable, RUNNER, "--rtl-dir", dst, "--only", tb, "--quick"],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            killed = p.returncode != 0
            first = [l for l in p.stdout.splitlines() if "ERROR" in l or "FAIL" in l]
            print(f"[{'KILLED ' if killed else 'SURVIVED'}] {name} ({tb})"
                  + (f": {first[0].strip()[:110]}" if killed and first else ""))
            if not killed:
                survived.append(name)
    print(f"MUTANTS survived: {len(survived)} {survived}")
    sys.exit(0 if not survived else 1)


if __name__ == "__main__":
    main()
