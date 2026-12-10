`timescale 1ns/1ps
`default_nettype none

// tb_ring: unit test of rtl/t2/mc_ring.v with four behavioural cores.
//
// The cores drive MMIO accesses into mc_ring, one access per cycle in total
// (round robin, as the D-side memsys does). A core configures the job,
// writes START, then loops: TASK -> run the task for some cycles with
// HEARTBEATs -> DONE. After WAIT it waits a few cycles and asks again.
//
// Plusargs:
//   +test=<name>   rand_ff | rand_slow | rand_crash | steal_ring | ring_empty |
//                  steal_timeout | takeover | lost_handoff | rt1_window |
//                  steal_dirty | phase_adopt | core_crash | survivor | adjacent2
//   +seed=<n>      random seed (random tests)
//
// Checks on every cycle, from outside (MMIO stream, o_done_vec, o_job_done):
//   T-S1  END / o_job_done only when every task of every phase is DONE and
//         was run to completion by some core.
//   T-S2  a granted task of phase p: every task of phases < p is DONE.
//   T-S3  the DONE table gains a bit only from a DONE write that matches the
//         current lease of its QU (a lease model kept by this testbench from
//         the MMIO stream: grant, abandon, DONE, HEARTBEAT, expiry). A
//         matching DONE sets its bit.
//   T-S4  a granted task has DONE = 0 in the grant cycle.
//   LIVE  the job ends within a bound (at least one tile with a working core
//         survives in every test).
//   LEASE the lease_v flag of every live QU equals the testbench model.
//   UNIQ  before any takeover or sweep, no task is leased by two QUs at
//         once, and no DONE is a duplicate.
//   T-L3  runs with no crash and no slow task: no takeover, no sweep, no
//         duplicate DONE, no steal timeout.
// Directed tests add their own checks (see "directed checks").
// Output: "TB_RING PASS ..." or "TB_RING FAIL ..." and ERROR lines.
module tb_ring;
    parameter NLINK    = 2;
    parameter SWEEP_EN = 1;
    parameter HOLD     = 1024;

    reg clk = 1'b0;
    always #5 clk = ~clk;
    reg rst = 1'b1;

    reg  [3:0]  qu_ce = 4'hF;
    reg  [31:0] lease_cfg;
    reg         req = 1'b0, wen = 1'b0;
    reg  [1:0]  core = 2'd0;
    reg  [7:0]  addr = 8'd0;
    reg  [31:0] wdata = 32'd0;
    wire [31:0] rdata;
    wire        job_done, started;
    wire [1:0]  phase;
    wire [3:0]  susp;
    wire [31:0] now;
    wire [127:0] c_gr, c_st, c_dok, c_dst, phc;
    wire [31:0] c_exp, c_fs, c_ab, endc, startc;
    wire [31:0] c_take, c_sweep, c_dup, c_give, c_sto, c_maxf;
    wire [159:0] c_msg;
    wire [63:0] donev;

    mc_ring #(.H(16), .W(64), .STEAL_TIMEOUT(256), .SWEEP_EN(SWEEP_EN), .NLINK(NLINK), .HOLD(HOLD)) dut (
        .i_clk(clk), .i_rst(rst), .i_lease_cfg(lease_cfg),
        .i_req(req), .i_wen(wen), .i_core(core), .i_addr(addr), .i_wdata(wdata), .o_rdata(rdata),
        .i_hook_valid(1'b0), .i_hook_core(2'd0), .i_hook_addr(32'd0), .i_hook_wdata(32'd0),
        .o_hook_allow(),
        .o_job_done(job_done), .o_started(started), .o_phase(phase), .o_suspect(susp), .o_now(now),
        .o_cnt_grants(c_gr), .o_cnt_steals(c_st), .o_cnt_done_ok(c_dok), .o_cnt_done_stale(c_dst),
        .o_cnt_expiries(c_exp), .o_cnt_false_susp(c_fs), .o_cnt_abandons(c_ab),
        .o_ph_cycle(phc), .o_end_cycle(endc), .o_start_cycle(startc),
        .i_qu_ce(qu_ce), .o_cnt_takeovers(c_take), .o_cnt_sweeps(c_sweep), .o_cnt_dups(c_dup),
        .o_cnt_giveaways(c_give), .o_cnt_steal_to(c_sto), .o_cnt_msgs(c_msg),
        .o_max_fifo(c_maxf), .o_done_vec(donev)
    );

    // ---------------- internal probes (directed tests and LEASE check) -------
    wire [3:0] q_lv     = {dut.g_qu[3].u_qu.lease_v, dut.g_qu[2].u_qu.lease_v,
                           dut.g_qu[1].u_qu.lease_v, dut.g_qu[0].u_qu.lease_v};
    wire [3:0] q_srx    = {dut.g_qu[3].u_qu.o_ev_stealrx, dut.g_qu[2].u_qu.o_ev_stealrx,
                           dut.g_qu[1].u_qu.o_ev_stealrx, dut.g_qu[0].u_qu.o_ev_stealrx} & qu_ce;
    wire [3:0] q_give   = {dut.g_qu[3].u_qu.o_ev_give, dut.g_qu[2].u_qu.o_ev_give,
                           dut.g_qu[1].u_qu.o_ev_give, dut.g_qu[0].u_qu.o_ev_give} & qu_ce;
    wire [3:0] q_take   = {dut.g_qu[3].u_qu.declare, dut.g_qu[2].u_qu.declare,
                           dut.g_qu[1].u_qu.declare, dut.g_qu[0].u_qu.declare} & qu_ce;
    wire [3:0] q_sto    = {dut.g_qu[3].u_qu.steal_to, dut.g_qu[2].u_qu.steal_to,
                           dut.g_qu[1].u_qu.steal_to, dut.g_qu[0].u_qu.steal_to} & qu_ce;
    wire [3:0] q_rhome  = {dut.g_qu[3].u_qu.req_home, dut.g_qu[2].u_qu.req_home,
                           dut.g_qu[1].u_qu.req_home, dut.g_qu[0].u_qu.req_home} & qu_ce;
    wire [3:0] q_sstart = {dut.g_qu[3].u_qu.start_steal, dut.g_qu[2].u_qu.start_steal,
                           dut.g_qu[1].u_qu.start_steal, dut.g_qu[0].u_qu.start_steal} & qu_ce;
    wire [5:0] q1_mg    = dut.g_qu[1].u_qu.m_g;
    wire [5:0] q_hi0 = dut.g_qu[0].u_qu.spare_hi, q_hi1 = dut.g_qu[1].u_qu.spare_hi,
               q_hi2 = dut.g_qu[2].u_qu.spare_hi, q_hi3 = dut.g_qu[3].u_qu.spare_hi;
    wire [63:0] own0 = dut.g_qu[0].u_qu.own, own3 = dut.g_qu[3].u_qu.own;

    // ---------------- configuration ----------------
    reg [8*32-1:0] test;
    integer seed;
    integer nph;
    integer ntask [0:3];
    integer base  [0:4];
    integer total;
    integer task_lo, task_hi, hb_int, wait_max;
    integer p_bogus, p_abandon, p_nohb;     // per mille
    integer paused [0:3];
    integer kill_core_at [0:3];
    integer kill_tile_at [0:3];
    integer fixed_len [0:3];                // >0: fixed task length of core c
    integer faultfree;                      // assert T-L3
    integer bound;                          // liveness bound in cycles
    integer i, k, c;

    // ---------------- core model ----------------
    localparam S_CFG = 0, S_ASK = 1, S_WDLY = 2, S_RUN = 3, S_END = 4, S_DEAD = 5;
    localparam P_NONE = 0, P_CFG = 1, P_TASK = 2, P_DONE = 3, P_HB = 4, P_BOGUS = 5;
    integer cst [0:3];
    integer pk  [0:3];
    integer cfg_i [0:3];
    integer run_rem [0:3];
    integer hb_ctr [0:3];
    integer hb_on [0:3];
    integer wait_rem [0:3];
    reg [31:0] mytok [0:3];
    reg [31:0] lasttok [0:3];
    integer onbus;                          // core on the bus this cycle, -1 none
    integer rr;
    integer cyc;
    integer start_dly [0:3];

    // ---------------- reference (lease model, DONE expectation) -------------
    reg         lv [0:3];
    reg  [31:0] ltok [0:3];
    reg  [31:0] ldl [0:3];
    integer     lg [0:3];
    reg  [63:0] ran;
    reg  [63:0] prev_done;
    reg  [63:0] exp_set;
    integer errors;
    integer ts1_checked;

    // directed bookkeeping
    integer steal_seq [0:15];
    integer giver_seq [0:15];
    integer nsteal;
    integer arm, arm_c;
    integer t_sstart, t_first_home, t_first_sto, nhome;
    integer t_take, t_take_c, t_q1succ3;
    integer skip_pushes;
    integer seen_phase1;
    reg [63:0] own0_ph1;
    integer kills_done;
    integer force_c;                        // grant_give: force this core on the bus next
    integer gg_hits;

    function [31:0] rnd(input integer lo, input integer hi);
        begin
            rnd = lo + ({$random(seed)} % (hi - lo + 1));
        end
    endfunction

    task err(input [8*96-1:0] msg);
        begin
            errors = errors + 1;
            if (errors <= 20)
                $display("ERROR t=%0d %0s", cyc, msg);
        end
    endtask

    function integer task_len(input integer cc);
        begin
            if (fixed_len[cc] > 0)
                task_len = fixed_len[cc];
            else
                task_len = rnd(task_lo, task_hi);
        end
    endfunction

    // ---------------- setup per test ----------------
    initial begin
        if (!$value$plusargs("test=%s", test)) test = "rand_ff";
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        errors = 0; ts1_checked = 0;
        lease_cfg = 300;
        task_lo = 10; task_hi = 150; hb_int = 40; wait_max = 8;
        p_bogus = 0; p_abandon = 0; p_nohb = 0;
        faultfree = 1;
        for (c = 0; c < 4; c = c + 1) begin
            paused[c] = 0; kill_core_at[c] = -1; kill_tile_at[c] = -1; fixed_len[c] = 0;
            start_dly[c] = c;
        end
        nsteal = 0; arm = 0; arm_c = -1; t_sstart = -1; t_first_home = -1; t_first_sto = -1;
        nhome = 0; t_take = -1; t_take_c = -1; t_q1succ3 = -1; skip_pushes = 0;
        seen_phase1 = 0; own0_ph1 = 64'd0; kills_done = 0; force_c = -1; gg_hits = 0;
        nph = 1; ntask[0] = 16; ntask[1] = 0; ntask[2] = 0; ntask[3] = 0;

        if (test == "rand_ff" || test == "rand_slow" || test == "rand_crash") begin
            nph = rnd(1, 4);
            total = 0;
            for (k = 0; k < 4; k = k + 1) ntask[k] = 0;
            for (k = 0; k < nph; k = k + 1) begin
                ntask[k] = rnd(1, 20);
                if (total + ntask[k] > 64) ntask[k] = 64 - total;
                total = total + ntask[k];
            end
            for (c = 0; c < 4; c = c + 1) start_dly[c] = rnd(0, 20);
            wait_max = rnd(2, 12);
            p_bogus = 20; p_abandon = 3;
            if (test == "rand_slow") begin p_nohb = 100; faultfree = 0; end
            if (test == "rand_crash") begin
                faultfree = 0;
                p_nohb = rnd(0, 1) ? 50 : 0;
                k = rnd(0, 3);                          // the survivor: never crashes
                i = 40 + (total * (task_lo + task_hi)) / 6;   // about the fault-free job length
                for (c = 0; c < 4; c = c + 1)
                    if (c != k && rnd(0, 99) < 75) begin
                        if (rnd(0, 1)) kill_tile_at[c] = rnd(20, i);
                        else           kill_core_at[c] = rnd(20, i);
                    end
            end
        end else if (test == "steal_ring") begin
            nph = 1; ntask[0] = 16; lease_cfg = 2000;
            paused[0] = 1; paused[2] = 1; paused[3] = 1; fixed_len[1] = 30;
        end else if (test == "ring_empty") begin
            nph = 1; ntask[0] = 4; lease_cfg = 2000;
            fixed_len[0] = 400; fixed_len[1] = 10; fixed_len[2] = 400; fixed_len[3] = 400;
        end else if (test == "steal_timeout") begin
            nph = 1; ntask[0] = 4; lease_cfg = 2000; faultfree = 0;
            fixed_len[0] = 1500; fixed_len[1] = 10; fixed_len[2] = 1500; fixed_len[3] = 1500;
        end else if (test == "takeover") begin
            nph = 1; ntask[0] = 16; lease_cfg = 2000; faultfree = 0;
            fixed_len[0] = 50; fixed_len[1] = 50; fixed_len[2] = 600; fixed_len[3] = 50;
            kill_tile_at[2] = 100;
        end else if (test == "lost_handoff" || test == "rt1_window" || test == "steal_dirty") begin
            nph = 1; ntask[0] = 8; lease_cfg = 2000; faultfree = 0;
            paused[2] = 1;
            fixed_len[0] = 800; fixed_len[1] = 20; fixed_len[3] = 800;
        end else if (test == "grant_give") begin
            // QU2 has one spare task (2). Its core reads TASK in the cycle in
            // which QU2 handles a STEAL_REQ. The task must go to one place.
            nph = 1; ntask[0] = 4; lease_cfg = 2000;
            paused[2] = 1;
            fixed_len[0] = 600; fixed_len[1] = 10; fixed_len[2] = 50; fixed_len[3] = 600;
        end else if (test == "long_task") begin
            // fault-free; one task (with HEARTBEATs) outlives SWEEP_T many times
            nph = 2; ntask[0] = 4; ntask[1] = 4; lease_cfg = 300;
            fixed_len[0] = 3000; fixed_len[1] = 20; fixed_len[2] = 20; fixed_len[3] = 20;
        end else if (test == "long_task_crash") begin
            // a tile crash arms the sweep; core 0 runs a long task with
            // HEARTBEATs; the sweep must not copy it (F10)
            nph = 1; ntask[0] = 4; lease_cfg = 300; faultfree = 0;
            fixed_len[0] = 4000; fixed_len[1] = 20; fixed_len[2] = 20; fixed_len[3] = 2000;
            kill_tile_at[3] = 60;
        end else if (test == "phase_adopt") begin
            nph = 2; ntask[0] = 8; ntask[1] = 8; lease_cfg = 2000; faultfree = 0;
            fixed_len[0] = 100; fixed_len[1] = 100; fixed_len[2] = 100; fixed_len[3] = 300;
            kill_tile_at[3] = 60;
        end else if (test == "core_crash") begin
            nph = 1; ntask[0] = 8; lease_cfg = 400; faultfree = 0;
            fixed_len[0] = 50; fixed_len[1] = 50; fixed_len[2] = 200; fixed_len[3] = 50;
            kill_core_at[2] = 100;
        end else if (test == "survivor") begin
            nph = 2; ntask[0] = 12; ntask[1] = 10; lease_cfg = 300; faultfree = 0;
            kill_tile_at[1] = 100; kill_tile_at[2] = 150; kill_tile_at[3] = 200;
        end else if (test == "adjacent2") begin
            nph = 2; ntask[0] = 12; ntask[1] = 10; lease_cfg = 300; faultfree = 0;
            kill_tile_at[2] = 100; kill_tile_at[3] = 300;
        end else begin
            $display("ERROR unknown test %0s", test);
            errors = errors + 1;
        end

        base[0] = 0;
        for (k = 0; k < 4; k = k + 1) base[k + 1] = base[k] + ntask[k];
        total = base[4];
        // Liveness bound: one core could do all the work, plus recovery time
        // (lease expiry, watch, sweep) for every crash.
        bound = 6000 + 3 * total * (task_hi + 3 * wait_max + 20) + 8 * lease_cfg;
        if (fixed_len[0] + fixed_len[1] + fixed_len[2] + fixed_len[3] > 0)
            bound = bound + 4 * total * 2000;
        $display("INFO test=%0s seed=%0d phases=%0d n=%0d,%0d,%0d,%0d lease=%0d kills_core=%0d,%0d,%0d,%0d kills_tile=%0d,%0d,%0d,%0d",
                 test, seed, nph, ntask[0], ntask[1], ntask[2], ntask[3], lease_cfg,
                 kill_core_at[0], kill_core_at[1], kill_core_at[2], kill_core_at[3],
                 kill_tile_at[0], kill_tile_at[1], kill_tile_at[2], kill_tile_at[3]);

        for (c = 0; c < 4; c = c + 1) begin
            cst[c] = S_CFG; pk[c] = P_NONE; cfg_i[c] = 0; run_rem[c] = 0; hb_ctr[c] = 0;
            hb_on[c] = 1; wait_rem[c] = 0; mytok[c] = 0; lasttok[c] = 0;
            lv[c] = 0; ltok[c] = 0; ldl[c] = 0; lg[c] = 0;
        end
        ran = 64'd0; prev_done = 64'd0; exp_set = 64'd0;
        onbus = -1; rr = 0; cyc = 0;
        repeat (4) @(posedge clk);
        @(negedge clk) rst = 1'b0;
    end

    // ---------------- tile crash: QU ce changes only at the negative edge ----
    reg [3:0] tile_kill_req = 4'd0;
    always @(negedge clk) qu_ce <= qu_ce & ~tile_kill_req;

    task kill(input integer cc, input integer tile);
        begin
            if (cst[cc] != S_DEAD) begin
                cst[cc] = S_DEAD;
                pk[cc]  = P_NONE;
                kills_done = kills_done + 1;
                $display("INFO t=%0d kill %0s %0d", cyc, tile ? "tile" : "core", cc);
            end
            if (tile) tile_kill_req[cc] = 1'b1;
        end
    endtask

    // ---------------- per-cycle checks and core model ----------------
    reg [31:0] tok;
    integer g, ph, idx, match, okall, p;
    reg [63:0] newbits;
    integer finished_run;
    integer nxt, cand;

    task check_all_done(input [8*16-1:0] where);
        begin
            okall = 1;
            for (g = 0; g < total; g = g + 1)
                if (!donev[g] || !ran[g]) okall = 0;
            if (!okall) begin
                err({"T-S1: job end while a task is not DONE/run (", where, ")"});
                $display("  done=%016h ran=%016h total=%0d", donev, ran, total);
            end
        end
    endtask

    always @(posedge clk) begin
        if (!rst) begin
            // ======== 1. DONE table change (T-S3) ========
            newbits = donev & ~prev_done;
            if ((prev_done & ~donev) != 64'd0) err("DONE bit cleared");
            if (newbits != exp_set) begin
                err("T-S3: DONE table change does not match a lease-matching DONE");
                $display("  new=%016h expected=%016h", newbits, exp_set);
            end
            prev_done = donev;
            exp_set = 64'd0;

            // ======== 2. LEASE model check (live QUs) ========
            for (c = 0; c < 4; c = c + 1)
                if (qu_ce[c] && (q_lv[c] !== lv[c])) begin
                    err("LEASE: lease_v of a QU differs from the model");
                    $display("  qu=%0d rtl=%0d model=%0d", c, q_lv[c], lv[c]);
                end

            // ======== 3. T-S1 on o_job_done ========
            if (job_done && !ts1_checked) begin
                check_all_done("job_done");
                ts1_checked = 1;
            end

            // ======== 4. the access on the bus ========
            if (req) begin
                c = core;
                if (!wen && addr == 8'h04) begin
                    if (started && !job_done && lv[c]) lv[c] = 0;            // abandon
                    if (rdata == 32'hFFFF_FFFF) begin
                        check_all_done("END");
                        cst[c] = S_END;
                    end else if (rdata == 32'hFFFF_FFFE) begin
                        if (cst[c] != S_DEAD) begin
                            cst[c] = S_WDLY; wait_rem[c] = rnd(1, wait_max);
                        end
                    end else begin
                        tok = rdata;
                        ph = tok[17:16]; idx = tok[7:0]; g = base[ph] + idx;
                        if (tok[31:18] != 0 || ph != phase || idx >= ntask[ph])
                            err("token format / phase");
                        if (donev[g]) err("T-S4: grant of a task whose DONE bit is 1");
                        for (p = 0; p < ph; p = p + 1)
                            for (i = base[p]; i < base[p + 1]; i = i + 1)
                                if (!donev[i]) err("T-S2: grant of phase p+1 before phase p is DONE");
                        lv[c] = 1; ltok[c] = tok; ldl[c] = now + lease_cfg; lg[c] = g;
                        lasttok[c] = tok;
                        if (cst[c] != S_DEAD) begin
                            mytok[c] = tok; cst[c] = S_RUN; run_rem[c] = task_len(c); hb_ctr[c] = 0;
                            hb_on[c] = (rnd(0, 999) < p_nohb) ? 0 : 1;
                            if (!hb_on[c]) run_rem[c] = lease_cfg + rnd(20, 150);
                        end
                    end
                    if (pk[c] == P_TASK) pk[c] = P_NONE;
                end else if (wen && addr == 8'h08) begin
                    match = lv[c] && (wdata == ltok[c]) && started && !job_done;
                    if (match) begin
                        exp_set[lg[c]] = !donev[lg[c]];
                        lv[c] = 0;
                    end
                    if (pk[c] == P_DONE) begin
                        ran[base[wdata[17:16]] + wdata[7:0]] = 1'b1;
                        if (cst[c] != S_DEAD) cst[c] = S_ASK;
                    end
                    pk[c] = P_NONE;
                end else if (wen && addr == 8'h0C) begin
                    if (lv[c]) ldl[c] = now + lease_cfg;
                    pk[c] = P_NONE;
                end else begin
                    if (pk[c] == P_CFG) begin
                        cfg_i[c] = cfg_i[c] + 1;
                        if (cfg_i[c] >= 5 && cst[c] != S_DEAD) cst[c] = S_ASK;
                    end
                    pk[c] = P_NONE;
                end
            end
            // watchdog of the model (the access acted first, C4)
            for (c = 0; c < 4; c = c + 1)
                if (qu_ce[c] && lv[c] && (now > ldl[c]) && started && !job_done) lv[c] = 0;   // F11
            // UNIQ: before any takeover or sweep, a task is in one OWN only,
            // so two live leases never name the same task.
            if (c_take == 0 && c_sweep == 0)
                for (c = 0; c < 4; c = c + 1)
                    for (i = c + 1; i < 4; i = i + 1)
                        if (lv[c] && lv[i] && lg[c] == lg[i] && qu_ce[c] && qu_ce[i]) begin
                            err("UNIQ: one task leased by two QUs with no takeover or sweep");
                            $display("  qu%0d and qu%0d lease g=%0d", c, i, lg[c]);
                        end

            // ======== 5. fault injection (scheduled and event-triggered) ========
            for (c = 0; c < 4; c = c + 1) begin
                if (kill_core_at[c] == cyc) kill(c, 0);
                if (kill_tile_at[c] == cyc) kill(c, 1);
            end
            directed_events;

            // ======== 6. core timers ========
            for (c = 0; c < 4; c = c + 1) begin
                case (cst[c])
                    S_CFG: if (pk[c] == P_NONE && cyc >= start_dly[c]) pk[c] = P_CFG;
                    S_ASK: if (pk[c] == P_NONE && !paused[c]) pk[c] = P_TASK;
                    S_WDLY: begin
                        wait_rem[c] = wait_rem[c] - 1;
                        if (wait_rem[c] <= 0) cst[c] = S_ASK;
                    end
                    S_RUN: begin
                        if (run_rem[c] > 0) run_rem[c] = run_rem[c] - 1;
                        hb_ctr[c] = hb_ctr[c] + 1;
                        if (run_rem[c] == 0) begin
                            if (onbus != c) pk[c] = P_DONE;
                        end else if (pk[c] == P_NONE) begin
                            if (hb_on[c] && hb_ctr[c] >= hb_int) begin
                                pk[c] = P_HB; hb_ctr[c] = 0;
                            end else if (rnd(0, 999) < p_bogus) begin
                                pk[c] = P_BOGUS;
                            end else if (rnd(0, 9999) < p_abandon) begin
                                pk[c] = P_TASK;          // software bug: abandon
                            end
                        end
                    end
                    default: ;
                endcase
            end

            // ======== 7. next access (one per cycle, round robin) ========
            nxt = -1;
            if (force_c >= 0) begin
                nxt = force_c; pk[force_c] = P_TASK; force_c = -1;
            end
            for (i = 1; i <= 4; i = i + 1) begin
                cand = (rr + i) & 3;
                if (nxt < 0 && pk[cand] != P_NONE && cst[cand] != S_DEAD) nxt = cand;
            end
            onbus = nxt;
            if (nxt >= 0) begin
                rr = nxt;
                req  <= 1'b1;
                core <= nxt;
                case (pk[nxt])
                    P_CFG: begin
                        wen <= 1'b1;
                        if (cfg_i[nxt] < 4) begin
                            addr <= 8'h10 + (cfg_i[nxt] << 2); wdata <= ntask[cfg_i[nxt]];
                        end else begin
                            addr <= 8'h40; wdata <= 32'd1;
                        end
                    end
                    P_TASK: begin wen <= 1'b0; addr <= 8'h04; wdata <= 32'd0; end
                    P_DONE: begin wen <= 1'b1; addr <= 8'h08; wdata <= mytok[nxt]; end
                    P_HB:   begin wen <= 1'b1; addr <= 8'h0C; wdata <= 32'd0; end
                    default: begin   // P_BOGUS: a DONE that must not be accepted
                        wen <= 1'b1; addr <= 8'h08;
                        case (rnd(0, 3))
                            0: tok = mytok[nxt] ^ 32'h0000_0100;          // wrong epoch
                            1: tok = lasttok[(nxt + rnd(1, 3)) & 3];       // another core's token
                            2: tok = mytok[nxt] | 32'h0004_0000;           // mode bit set
                            default: tok = $random(seed);
                        endcase
                        if (lv[nxt] && tok == ltok[nxt]) tok = tok ^ 32'h0000_0100;
                        wdata <= tok;
                    end
                endcase
            end else begin
                req <= 1'b0; wen <= 1'b0;
            end

            // ======== 8. end of test ========
            finished_run = job_done;
            for (c = 0; c < 4; c = c + 1)
                if (cst[c] != S_DEAD && !paused[c] && cst[c] != S_END) finished_run = 0;
            if (finished_run) finish_test;
            else if (cyc >= bound) begin
                err("LIVENESS: the job did not end within the bound");
                finish_test;
            end
            cyc = cyc + 1;
        end
    end

    // ---------------- directed events (kill at a protocol event) -------------
    task directed_events;
        begin
            if (test == "steal_ring") begin
                if (q_srx[1]) begin
                    if (nsteal < 16) steal_seq[nsteal] = q1_mg;
                    nsteal = nsteal + 1;
                end
                if (q_give != 4'd0 && nsteal < 16)
                    giver_seq[nsteal] = q_give[0] ? 0 : q_give[1] ? 1 : q_give[2] ? 2 : 3;
            end
            if (test == "ring_empty") begin
                if (q_sstart[1] && t_sstart < 0) t_sstart = cyc;
                if (q_rhome[1]) begin
                    nhome = nhome + 1;
                    if (t_first_home < 0) t_first_home = cyc;
                end
            end
            if (test == "steal_timeout") begin
                if (q_sstart[1] && t_sstart < 0) begin
                    t_sstart = cyc;
                    kill(2, 1);         // the request goes to a dead successor
                end
                if (q_sto[1] && t_first_sto < 0) t_first_sto = cyc;
            end
            if (test == "takeover") begin
                if (q_take != 4'd0 && t_take < 0) begin
                    t_take = cyc; t_take_c = q_take[3] ? 3 : q_take[0] ? 0 : q_take[1] ? 1 : 2;
                end
                if (t_take >= 0 && t_q1succ3 < 0 && dut.g_qu[1].u_qu.succ == 2'd3)
                    t_q1succ3 = cyc;
                if (dut.g_qu[3].u_qu.i_rx_v[1] && qu_ce[3]) skip_pushes = skip_pushes + 1;
            end
            if (test == "lost_handoff" && q_srx[1] && kills_done == 0)
                kill(1, 1);             // crash the thief before its SNAPSHOT leaves
            if (test == "rt1_window") begin
                if (arm == 1) begin arm = 2; kill(2, 1); end   // one more active cycle
                if (q_give[2] && arm == 0) arm = 1;
            end
            if (test == "steal_dirty") begin
                if (arm > 0) begin
                    arm = arm + 1;
                    if (arm == 12) kill(1, 1);   // after the SNAPSHOT left
                end
                if (q_srx[1] && arm == 0) arm = 1;
            end
            if (test == "grant_give" && paused[2] && cst[2] == S_ASK && pk[2] == P_NONE &&
                dut.g_qu[2].u_qu.i_rx_v[0] && (dut.g_qu[2].u_qu.i_rx_msg0[72:70] == 3'd3) &&
                !dut.g_qu[2].u_qu.hv[0] && !dut.g_qu[2].u_qu.fw_v) begin
                // the STEAL_REQ enters an empty FIFO now: QU2 handles it next cycle
                paused[2] = 0; force_c = 2; gg_hits = gg_hits + 1;
            end
            if (test == "phase_adopt" && phase == 2'd1 && !seen_phase1) begin
                seen_phase1 = 1;
                own0_ph1 = own0;
            end
        end
    endtask

    // ---------------- directed checks and result ----------------
    task finish_test;
        begin
            if (!ts1_checked && job_done) check_all_done("end");
            if (c_take == 0 && c_sweep == 0 && c_dup != 0)
                err("UNIQ: duplicate DONE with no takeover and no sweep");
            if (faultfree) begin
                if (c_take != 0)  err("T-L3: takeover in a run with no crash");
                if (c_sweep != 0) err("T-L3: sweep in a run with no crash");
                if (c_dup != 0)   err("T-L3: duplicate DONE in a run with no crash");
                if (c_sto != 0)   err("T-L3: steal timeout in a run with no crash");
            end
            if (test == "steal_ring") begin
                // QU1 steals along the ring: the first tile after the thief
                // with a spare task gives its highest global id.
                if (nsteal != 12) err("steal_ring: QU1 did not steal 12 tasks");
                for (i = 0; i < 12 && i < nsteal; i = i + 1) begin
                    k = (i < 4) ? (14 - 4 * i) : (i < 8) ? (15 - 4 * (i - 4)) : (12 - 4 * (i - 8));
                    if (steal_seq[i] != k) begin
                        err("steal_ring: wrong stolen task (victim order or highest id)");
                        $display("  steal %0d: got %0d expected %0d", i, steal_seq[i], k);
                    end
                end
                if (c_give != 12) err("steal_ring: giveaway count");
                if (c_st[63:32] != 12) err("steal_ring: steals1 counter");
            end
            if (test == "ring_empty") begin
                if (nhome < 1 || t_sstart < 0) err("ring_empty: own request never came back");
                else if (t_first_home - t_sstart > 40)
                    err("ring_empty: request took too long to come back");
                if (c_sto != 0) err("ring_empty: steal timeout");
                if (!dut.g_qu[1].u_qu.steal_fail) err("ring_empty: steal_fail not recorded");
                $display("INFO ring_empty: request back after %0d cycles, %0d returns",
                         t_first_home - t_sstart, nhome);
            end
            if (test == "steal_timeout") begin
                if (t_first_sto < 0) err("steal_timeout: no timeout");
                else if (t_first_sto - t_sstart < 250 || t_first_sto - t_sstart > 260)
                    err("steal_timeout: timeout not at STEAL_TIMEOUT");
                $display("INFO steal_timeout: timeout %0d cycles after the request", t_first_sto - t_sstart);
            end
            if (test == "takeover") begin
                if (c_take != 1) err("takeover: takeover count is not 1");
                if (t_take_c != 3) err("takeover: QU3 must take over tile 2");
                if (dut.g_qu[3].u_qu.adopted != 4'b0100) err("takeover: QU3 adopted");
                if (dut.g_qu[3].u_qu.pred != 2'd1) err("takeover: QU3 pred is not 1");
                if (t_q1succ3 < 0 || t_q1succ3 - t_take > 40) err("DEAD: QU1 succ not 3 soon");
                if (!dut.g_qu[0].u_qu.dead_known[2] || !dut.g_qu[1].u_qu.dead_known[2])
                    err("DEAD: notice did not reach QU0 and QU1");
                if (skip_pushes == 0) err("skip link 1->3 never used");
                if (c_msg[159:128] == 0) err("DEAD: no DEAD message sent");
                if (c_sweep != 0) err("takeover: a sweep was needed");
                $display("INFO takeover at t=%0d by QU%0d, QU1 succ=3 at t=%0d, skip-link messages=%0d",
                         t_take, t_take_c, t_q1succ3, skip_pushes);
            end
            if (test == "lost_handoff") begin
                if (c_sweep == 0) err("lost_handoff: no sweep (the lost task needs one)");
            end
            if (test == "rt1_window" || test == "steal_dirty") begin
                if (kills_done != 1) err("window test: kill not triggered");
                if (c_sweep != 0) err("R-T1/own_dirty: a sweep was needed (a task was lost)");
                if (c_take != 1) err("window test: takeover count");
            end
            // DEAD traffic is finite: a notice must not circle for ever (F6).
            if (c_msg[159:128] > 8 * (kills_done + 1))
                err("DEAD: too many DEAD messages (a notice circles)");
            if (test == "long_task_crash") begin
                if (c_take != 1) err("long_task_crash: takeover count");
                if (c_sweep != 0 || c_dup != 0) err("long_task_crash: sweep copied a running task (F10)");
            end
            if (test == "grant_give") begin
                if (gg_hits != 1) err("grant_give: trigger not hit");
                if (c_dup != 0 || c_gr[95:64] != 1) err("grant_give: task 2 granted and given away");
            end
            if (test == "phase_adopt") begin
                // phase 1 = global 8..15; home(0) = 8,12; home(3) = 11,15
                if (own0_ph1 != 64'h0000_0000_0000_9900) begin
                    err("phase_adopt: QU0 OWN at phase 1 is not home(0) + home(3)");
                    $display("  own0=%016h", own0_ph1);
                end
                if (c_sweep != 0) err("phase_adopt: sweep needed");
            end
            if (test == "core_crash") begin
                if (c_exp < 1) err("core_crash: no expiry");
                if (c_take != 0) err("core_crash: takeover of a live QU");
                if (c_sweep != 0) err("core_crash: sweep needed");
            end
            if (test == "survivor") begin
                if (c_take != 3) err("survivor: QU0 must declare three tiles dead");
            end
            $display("TB_RING %0s test=%0s seed=%0d cycles=%0d end_cycle=%0d phases=%0d tasks=%0d grants=%0d,%0d,%0d,%0d steals=%0d,%0d,%0d,%0d expiries=%0d stale=%0d takeovers=%0d sweeps=%0d dups=%0d giveaways=%0d steal_to=%0d max_fifo=%0d msgs=%0d,%0d,%0d,%0d,%0d errors=%0d",
                     (errors == 0) ? "PASS" : "FAIL", test, seed, cyc, endc, nph, total,
                     c_gr[31:0], c_gr[63:32], c_gr[95:64], c_gr[127:96],
                     c_st[31:0], c_st[63:32], c_st[95:64], c_st[127:96],
                     c_exp, c_dst[31:0] + c_dst[63:32] + c_dst[95:64] + c_dst[127:96],
                     c_take, c_sweep, c_dup, c_give, c_sto, c_maxf,
                     c_msg[31:0], c_msg[63:32], c_msg[95:64], c_msg[127:96], c_msg[159:128], errors);
            $finish;
        end
    endtask
endmodule

`default_nettype wire
