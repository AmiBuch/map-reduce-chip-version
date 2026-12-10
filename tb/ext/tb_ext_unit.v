`timescale 1ns/1ps
`default_nettype none

// tb_ext_unit: directed tests of mc_sched_ext (SPEC_EXT 4-6). SIMULATION ONLY.
// A behavioural MMIO master and a store-hook driver replace the cores. A
// small RAM model applies the stores that the hook allows.
// Select the test with +test=<name>; set the parameters with -P.
// Output: "UNIT <name> PASS" or "UNIT <name> FAIL n=<errors>".
module tb_ext_unit;
    parameter VPOL     = 1;
    parameter FENCE_EN = 1;
    parameter SAMPLE_S = 0;
    parameter Q        = 2;
    parameter STEAL_EN = 1;

    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1;

    reg  [31:0] lease_cfg = 32'd200;
    reg         req = 0, wen = 0;
    reg  [ 1:0] core = 0;
    reg  [ 7:0] addr = 0;
    reg  [31:0] wdata = 0;
    wire [31:0] rdata;
    reg         hv = 0;
    reg  [ 1:0] hcore = 0;
    reg  [31:0] haddr = 0, hdata = 0;
    wire        allow;
    wire        job_done;
    wire [ 1:0] phase;
    wire [ 3:0] suspect;
    wire [127:0] c_grants, c_steals, c_dok, c_dstale, c_fence;
    wire [31:0] c_vg, c_vog, c_ver, c_mm, c_votes, c_oc, c_ov, c_unres, c_rc, c_vexp;
    wire [15:0] strikes;
    wire [ 3:0] quar;
    wire [63:0] verified, disputed;

    mc_sched_ext #(.VPOL(VPOL), .FENCE_EN(FENCE_EN), .SAMPLE_S(SAMPLE_S), .Q(Q),
                   .STEAL_EN(STEAL_EN)) dut (
        .i_clk(clk), .i_rst(rst), .i_lease_cfg(lease_cfg),
        .i_req(req), .i_wen(wen), .i_core(core), .i_addr(addr), .i_wdata(wdata),
        .o_rdata(rdata),
        .i_hook_valid(hv), .i_hook_core(hcore), .i_hook_addr(haddr), .i_hook_wdata(hdata),
        .o_hook_allow(allow),
        .o_job_done(job_done), .o_started(), .o_phase(phase), .o_suspect(suspect), .o_now(),
        .o_cnt_grants(c_grants), .o_cnt_steals(c_steals), .o_cnt_done_ok(c_dok),
        .o_cnt_done_stale(c_dstale), .o_cnt_expiries(), .o_cnt_false_susp(),
        .o_cnt_abandons(), .o_ph_cycle(), .o_end_cycle(), .o_start_cycle(),
        .o_cnt_vgrants(c_vg), .o_cnt_vote_grants(c_vog), .o_cnt_verified(c_ver),
        .o_cnt_mismatch(c_mm), .o_cnt_votes(c_votes), .o_cnt_outv_comm(c_oc),
        .o_cnt_outv_ver(c_ov), .o_cnt_unresolved(c_unres), .o_cnt_recommit(c_rc),
        .o_cnt_vexpiries(c_vexp), .o_cnt_fence(c_fence), .o_strikes(strikes),
        .o_quarantined(quar), .o_verified(verified), .o_disputed(disputed)
    );

    // ---------------- RAM model of the output region ----------------
    // Word index = (byte address - 0x2_0000) >> 2, 32 K words.
    reg [31:0] ram [0:32767];
    integer errors = 0;
    integer i;
    reg [8*32-1:0] test;

    localparam [31:0] WAIT = 32'hFFFF_FFFE;
    localparam [31:0] ENDT = 32'hFFFF_FFFF;
    localparam integer W = 4;                     // words per slot (slotlog2 = 4)

    task fail(input [8*80-1:0] msg);
        begin
            errors = errors + 1;
            $display("ERROR t=%0t %0s", $time, msg);
        end
    endtask

    task check(input cond, input [8*80-1:0] msg);
        begin
            if (!cond) fail(msg);
        end
    endtask

    task tick(input integer n);
        integer k;
        begin
            for (k = 0; k < n; k = k + 1) @(posedge clk);
            #1;
        end
    endtask

    // One MMIO access in one cycle. Returns the read data of that cycle.
    reg [31:0] rd_val;
    task mmio(input [1:0] c, input w, input [7:0] off, input [31:0] d);
        begin
            @(negedge clk);
            req = 1; wen = w; core = c; addr = off; wdata = d;
            #1 rd_val = rdata;
            @(posedge clk); #1;
            req = 0; wen = 0;
        end
    endtask

    task task_rd(input [1:0] c, output [31:0] tok);
        begin
            mmio(c, 1'b0, 8'h04, 32'd0);
            tok = rd_val;
        end
    endtask

    task done(input [1:0] c, input [31:0] tok);
        begin
            mmio(c, 1'b1, 8'h08, tok);
        end
    endtask

    // One store at the hook. Returns allow; updates the RAM model.
    reg st_allow;
    task hstore(input [1:0] c, input [31:0] a, input [31:0] d);
        begin
            @(negedge clk);
            hv = 1; hcore = c; haddr = a; hdata = d;
            #1 st_allow = allow;
            @(posedge clk); #1;
            if (st_allow && a[30:17] == 14'd1) ram[(a[16:0]) >> 2] = d;
            hv = 0;
        end
    endtask

    function [31:0] slot_addr(input [1:0] ph, input [7:0] idx, input integer w);
        slot_addr = (ph == 2'd0 ? 32'h0002_0000 : 32'h0003_0000) + (idx << 4) + (w << 2);
    endfunction

    function [31:0] good(input [1:0] ph, input [7:0] idx, input integer w);
        good = 32'hA000_0000 | (ph << 16) | (idx << 8) | w;
    endfunction

    // Run a task: W slot stores with data good ^ bad, then DONE.
    // expect_allow: 1 = all stores must be allowed, 0 = all must be blocked.
    task run(input [1:0] c, input [31:0] tok, input [31:0] bad, input expect_allow);
        integer w;
        begin
            for (w = 0; w < W; w = w + 1) begin
                hstore(c, slot_addr(tok[17:16], tok[7:0], w), good(tok[17:16], tok[7:0], w) ^ bad);
                if (st_allow !== expect_allow) fail("slot store allow differs from expectation");
            end
            done(c, tok);
        end
    endtask

    function slot_ok(input [1:0] ph, input [7:0] idx);
        integer w;
        begin
            slot_ok = 1;
            for (w = 0; w < W; w = w + 1)
                if (ram[(slot_addr(ph, idx, w) - 32'h2_0000) >> 2] !== good(ph, idx, w)) slot_ok = 0;
        end
    endfunction

    function [31:0] w4(input [127:0] v, input integer k);
        w4 = v[32*k +: 32];
    endfunction
    function [3:0] stk(input integer k);
        stk = strikes[4*k +: 4];
    endfunction

    // Configure phase 0 (n0 tasks, 0x2_0000) and phase 1 (n1, 0x3_0000), START.
    task setup(input [6:0] n0, input [6:0] n1);
        begin
            mmio(0, 1, 8'h10, n0);
            mmio(0, 1, 8'h14, n1);
            mmio(0, 1, 8'h20, 32'h0002_0000);
            mmio(0, 1, 8'h24, 32'h0003_0000);
            mmio(0, 1, 8'h30, 32'd4);
            mmio(0, 1, 8'h34, 32'd4);
            mmio(0, 1, 8'h40, 32'd0);
        end
    endtask

    function [1:0] tmode(input [31:0] t);
        tmode = t[19:18];
    endfunction

    reg [31:0] t0, t1, t2, t3, t4, t5, t6, t7, tv, tw;
    integer k, n;

    initial begin
        if (!$value$plusargs("test=%s", test)) test = "none";
        for (i = 0; i < 32768; i = i + 1) ram[i] = 32'hDEAD_BEEF;
        // The lease length is sampled at reset.
        if (test == "fence") lease_cfg = 32'd40;
        else if (test == "quarantine") lease_cfg = 32'd100000;
        else lease_cfg = 32'd200;
        repeat (3) @(posedge clk);
        @(negedge clk) rst = 0;

        // ------------------------------------------------------------------
        if (test == "verify_other") begin
            // VERIFY grant only to a core that is not the committer; VERIFY
            // stores never reach RAM; equal fp -> verified.
            setup(4, 4);
            task_rd(0, t0); task_rd(1, t1); task_rd(2, t2); task_rd(3, t3);
            check(tmode(t0) == 0 && t0[7:0] == 0, "core 0 gets COMMIT task 0");
            run(0, t0, 0, 1);
            task_rd(0, tv);
            check(tv == WAIT, "committer must not verify its own task (WAIT expected)");
            run(1, t1, 0, 1);
            task_rd(1, tv);
            check(tmode(tv) == 1 && tv[7:0] == 0, "core 1 gets VERIFY of task 0");
            task_rd(0, tw);
            check(tmode(tw) == 1 && tw[7:0] == 1, "core 0 gets VERIFY of task 1");
            run(1, tv, 0, 0);        // VERIFY stores are blocked
            run(0, tw, 0, 0);
            check(c_ver == 2 && verified[0] && verified[1], "tasks 0 and 1 verified");
            check(c_vg == 2 && c_mm == 0, "2 verify grants, 0 mismatches");
            check(slot_ok(0, 0) && slot_ok(0, 1), "COMMIT data in RAM");
            check(w4(c_dok, 0) == 1 && w4(c_dok, 1) == 1, "VERIFY DONE does not count as COMMIT DONE");
            check(dut.g_task[0].st == 2, "VERIFY DONE keeps the task DONE");
            // A VERIFY DONE with a wrong mode bit is stale.
            done(2, t2 | 32'h0004_0000);
            check(w4(c_dstale, 2) == 1, "mode-1 DONE on a COMMIT lease is stale");
        end

        // ------------------------------------------------------------------
        else if (test == "verify_nofence") begin
            // FENCE_EN = 0: VERIFY stores never reach RAM; stores without a
            // lease or outside the slot are allowed (tier 1 behaviour).
            setup(4, 4);
            task_rd(0, t0); task_rd(1, t1); task_rd(2, t2); task_rd(3, t3);
            run(0, t0, 0, 1);
            run(1, t1, 0, 1);
            task_rd(1, tv);
            check(tmode(tv) == 1 && tv[7:0] == 0, "core 1 gets VERIFY of task 0");
            run(1, tv, 32'h55, 0);                // wrong data, blocked
            check(slot_ok(0, 0), "VERIFY store must not change RAM");
            check(c_mm == 1 && disputed[0], "mismatch detected");
            hstore(3, 32'h0002_0400, 32'h1234);   // core 3 has no lease
            check(st_allow == 1, "no-lease store allowed with FENCE_EN=0");
            hstore(2, slot_addr(0, 3, 0), 32'h1);  // outside its slot
            check(st_allow == 1, "out-of-slot store allowed with FENCE_EN=0");
            check(w4(c_fence, 2) == 0 && w4(c_fence, 3) == 0, "no fence drops with FENCE_EN=0");
        end

        // ------------------------------------------------------------------
        else if (test == "fence") begin
            // FENCE_EN = 1: drops for no lease, wrong slot, revoked lease.
            setup(8, 4);
            hstore(3, 32'h0002_0000, 32'h1);
            check(st_allow == 0, "store with no lease dropped");
            hstore(3, 32'h0001_0000, 32'h1);
            check(st_allow == 1, "store outside the output region allowed");
            hstore(3, 32'hC000_000C, 32'h1);
            check(st_allow == 1, "MMIO-region store allowed");
            task_rd(0, t0);                        // task 0
            hstore(0, slot_addr(0, 1, 0), 32'h1);
            check(st_allow == 0, "store into another slot dropped");
            hstore(0, slot_addr(0, 0, 3), 32'h7);
            check(st_allow == 1, "store into own slot allowed");
            hstore(0, slot_addr(0, 0, 0) | 32'h8000_0000, good(0, 0, 0));
            check(st_allow == 1, "bit 31 ignored");
            // Zombie: core 1's lease expires; its later store is dropped.
            task_rd(1, t1);
            tick(60);
            check(dut.g_task[1].st == 0, "lease of task 1 expired");
            hstore(1, slot_addr(0, 1, 0), 32'hBAD);
            check(st_allow == 0, "zombie store dropped");
            // Abandon: core 2 reads TASK again and gets the same task (C20).
            task_rd(2, t2);
            task_rd(2, t3);
            check(t3[7:0] == t2[7:0], "abandoned task granted again (C20)");
            check(t3[15:8] == t2[15:8] + 1, "with a new epoch");
            hstore(2, slot_addr(0, t2[7:0], 0), 32'h1);
            check(st_allow == 1, "same slot under the new lease allowed");
            check(w4(c_fence, 3) == 1 && w4(c_fence, 0) == 1 && w4(c_fence, 1) == 1,
                  "fence drops per core");
            // Fenced stores are not folded: fp of core 0 has 2 folds only.
            check(dut.fp[0] !== 32'h811C_9DC5, "fp folded");
        end

        // ------------------------------------------------------------------
        else if (test == "vote_committer") begin
            // Committer outvoted: strike to committer, re-commit on another
            // core (old committer skipped), slot then holds correct data.
            setup(4, 4);
            task_rd(0, t0); task_rd(1, t1); task_rd(2, t2); task_rd(3, t3);
            run(0, t0, 32'h0100, 1);              // bad commit of task 0
            check(!slot_ok(0, 0), "bad data in slot 0");
            run(1, t1, 0, 1);
            task_rd(1, tv);                        // VERIFY task 0 (good)
            check(tmode(tv) == 1 && tv[7:0] == 0, "verify of task 0 to core 1");
            run(1, tv, 0, 0);
            check(c_mm == 1 && disputed[0], "mismatch");
            task_rd(0, tw);                        // core 0 may not vote its own task
            check(tmode(tw) == 1 && tw[7:0] == 1, "core 0 gets plain VERIFY of task 1 (no vote)");
            run(2, t2, 0, 1);
            task_rd(2, t4);                        // vote of task 0 to core 2
            check(tmode(t4) == 1 && t4[7:0] == 0 && c_vog == 1, "VOTE of task 0 to core 2");
            run(2, t4, 0, 0);                      // good vote = fp_verify
            check(c_oc == 1 && c_votes == 1 && c_rc == 1, "committer outvoted, re-commit");
            check(stk(0) == 1 && stk(1) == 0 && stk(2) == 0, "strike to committer only");
            check(!disputed[0] && !verified[0], "task 0 not disputed, not verified");
            check(dut.g_task[0].st == 0 && dut.g_task[0].ep == 1, "task 0 PENDING, epoch 1");
            check(phase == 0, "phase waits for the re-commit");
            run(0, tw, 0, 0);                      // core 0 finishes its VERIFY
            task_rd(0, t5);
            check(tmode(t5) != 0, "old committer skipped for the re-commit");
            run(3, t3, 0, 1);
            task_rd(3, t6);
            check(tmode(t6) == 0 && t6[7:0] == 0 && t6[15:8] == 1, "core 3 re-commits task 0, epoch 1");
            run(3, t6, 0, 1);
            check(slot_ok(0, 0), "slot 0 holds correct data after the re-commit");
            check(dut.g_task[0].committer == 3, "new committer");
            check(phase == 1, "phase advanced after the re-commit");
        end

        // ------------------------------------------------------------------
        else if (test == "vote_verifier") begin
            // Verifier outvoted: strike to verifier, task verified.
            setup(4, 4);
            task_rd(0, t0); task_rd(1, t1); task_rd(2, t2); task_rd(3, t3);
            run(0, t0, 0, 1);
            run(1, t1, 0, 1);
            task_rd(1, tv);
            run(1, tv, 32'h2, 0);                  // bad verify
            check(c_mm == 1, "mismatch");
            run(2, t2, 0, 1);
            task_rd(2, t4);
            check(tmode(t4) == 1 && t4[7:0] == 0, "vote to core 2");
            run(2, t4, 0, 0);
            check(c_ov == 1 && c_oc == 0 && c_votes == 1, "verifier outvoted");
            check(stk(1) == 1 && stk(0) == 0 && stk(2) == 0, "strike to verifier only");
            check(verified[0] && !disputed[0], "task 0 verified");
            check(slot_ok(0, 0), "slot 0 unchanged");
            // Unresolved: three different fingerprints, no strike.
            run(3, t3, 32'h10, 1);                 // bad commit of task 3
            for (k = 0; k < 3; k = k + 1) begin
                task_rd(0, t5);                    // core 0 verifies until task 3
                check(tmode(t5) == 1, "core 0 gets a VERIFY");
                if (t5[7:0] != 3) run(0, t5, 0, 0);
                else k = 9;
            end
            if (t5[7:0] == 3) begin
                run(0, t5, 32'h20, 0);             // third value
                task_rd(2, t6);
                check(tmode(t6) == 1 && t6[7:0] == 3, "vote of task 3 to core 2");
                run(2, t6, 32'h40, 0);
                check(c_unres == 1 && !disputed[3] && !verified[3], "unresolved");
                check(stk(0) == 0 && stk(3) == 0 && stk(2) == 0 && stk(1) == 1, "no new strike");
            end else fail("expected VERIFY of task 3");
        end

        // ------------------------------------------------------------------
        else if (test == "quarantine") begin
            // Q = 2, VPOL 1: quarantine after the second strike; END on TASK.
            // Core 3 holds task 3, so the phase stays open for verification.
            setup(16, 0);
            task_rd(3, t3);
            for (k = 0; k < 2; k = k + 1) begin
                task_rd(0, t0);
                run(0, t0, 32'h1, 1);              // bad commit by core 0
                task_rd(1, tv);
                check(tmode(tv) == 0, "COMMIT first while COMMIT work is PENDING");
                run(1, tv, 0, 1);
                task_rd(2, tw);
                run(2, tw, 0, 1);
            end
            n = 0;
            while (n < 12) begin                   // core 1 commits the rest
                task_rd(1, t1);
                if (tmode(t1) == 0) run(1, t1, 0, 1);
                else n = 100;
                n = n + 1;
            end
            n = 0;
            while (c_mm < 2 && n < 8) begin        // core 1 verifies until both bad tasks fail
                task_rd(1, tv);
                check(tmode(tv) == 1, "core 1 gets a VERIFY");
                run(1, tv, 0, 0);
                n = n + 1;
            end
            check(c_mm == 2, "two mismatches (core 0 bad)");
            task_rd(2, tw);
            check(tmode(tw) == 1 && c_vog == 1, "vote 1 to core 2");
            run(2, tw, 0, 0);
            tick(1);
            check(stk(0) == 1 && quar[0] == 0, "1 strike: not yet quarantined");
            task_rd(2, t2);
            check(tmode(t2) == 0 && t2[15:8] == 1, "re-commit 1 to core 2, epoch 1");
            run(2, t2, 0, 1);
            task_rd(2, tw);
            check(tmode(tw) == 1 && c_vog == 2, "vote 2 to core 2");
            run(2, tw, 0, 0);
            tick(1);
            check(stk(0) == 2 && quar[0] == 1, "2 strikes: quarantined");
            task_rd(0, t0);
            check(t0 == ENDT, "quarantined core gets END");
            check(c_rc == 2, "two re-commits");
            task_rd(2, t2);
            check(tmode(t2) == 0 && t2[15:8] == 1, "re-commit 2 to core 2");
        end

        // ------------------------------------------------------------------
        else if (test == "last_core") begin
            // VPOL 3, Q = 1. Core 2 is quarantined while it holds a VOTE
            // lease. Cores 1 and 3 become suspect. Core 2's vote then strikes
            // core 0, the last healthy core: no quarantine. A TASK read by
            // core 3 clears its suspect flag; then core 0 is quarantined.
            setup(8, 0);
            task_rd(0, t0); run(0, t0, 32'h1, 1);  // task 0 bad (A)
            task_rd(1, t1); run(1, t1, 0, 1);
            task_rd(2, t2); run(2, t2, 32'h1, 1);  // task 2 bad (B)
            task_rd(3, t3); run(3, t3, 0, 1);
            for (k = 0; k < 4; k = k + 1) begin
                task_rd(k, t4); run(k, t4, 0, 1);  // tasks 4..7
            end
            task_rd(1, tv);
            check(tmode(tv) == 1 && tv[7:0] == 0, "core 1 verifies A");
            run(1, tv, 0, 0);
            check(disputed[0], "A disputed");
            task_rd(2, t5);
            check(tmode(t5) == 1 && t5[7:0] == 0 && c_vog == 1, "core 2 holds the VOTE of A");
            n = 0;
            while (!disputed[2] && n < 6) begin    // core 3 verifies until B
                task_rd(3, tw);
                run(3, tw, 0, 0);
                n = n + 1;
            end
            check(disputed[2], "B disputed");
            task_rd(1, t6);
            check(tmode(t6) == 1 && t6[7:0] == 2, "core 1 votes B");
            run(1, t6, 0, 0);
            tick(1);
            check(stk(2) == 1 && quar[2] == 1, "core 2 quarantined (holds a VOTE lease)");
            // Cores 3 and 1 take the re-commit of B and let it expire.
            task_rd(3, t7);
            check(tmode(t7) == 0 && t7[7:0] == 2, "core 3 re-commits B");
            for (k = 0; k < 3; k = k + 1) begin tick(90); mmio(2, 1, 8'h0C, 0); end
            check(suspect[3], "core 3 suspect");
            task_rd(1, t7);
            check(tmode(t7) == 0 && t7[7:0] == 2, "core 1 re-commits B");
            for (k = 0; k < 3; k = k + 1) begin tick(90); mmio(2, 1, 8'h0C, 0); end
            check(suspect[1] && suspect[3] && !suspect[0], "cores 1 and 3 suspect");
            run(2, t5, 0, 0);                      // quarantined core 2 ends the vote of A
            tick(2);
            check(c_oc == 2 && stk(0) == 1, "committer 0 outvoted");
            check(quar[0] == 0, "last healthy core 0 is not quarantined");
            task_rd(3, tw);                        // clears suspect[3]
            tick(2);
            check(quar[0] == 1, "core 0 quarantined once core 3 is healthy again");
        end

        // ------------------------------------------------------------------
        else if (test == "barrier") begin
            // VPOL-specific barrier rules on a 2-phase job (4 + 4 tasks).
            setup(4, 4);
            task_rd(0, t0); task_rd(1, t1); task_rd(2, t2); task_rd(3, t3);
            run(0, t0, 0, 1);
            run(1, t1, 0, 1);
            task_rd(1, tv);                          // VERIFY of task 0 in flight
            check(tmode(tv) == 1 && tv[7:0] == 0, "verify of task 0");
            run(2, t2, 0, 1);
            run(3, t3, 0, 1);                        // last COMMIT DONE of phase 0                        // last COMMIT DONE of phase 0
            if (VPOL == 1) begin
                check(phase == 1, "OPP: phase advances at the last COMMIT DONE");
                run(1, tv, 0, 0);                    // old-phase VERIFY continues
                check(verified[0], "old-phase verify accepted in phase 1");
                // Finish phase 1 while core 2 verifies task 1 of phase 0.
                task_rd(0, t4); task_rd(1, t5); task_rd(3, t7);
                task_rd(2, t6);
                check(tmode(t6) == 0, "core 2 commits in phase 1");
                run(0, t4, 0, 1); run(1, t5, 0, 1); run(3, t7, 0, 1);
                task_rd(0, tw);
                check(tmode(tw) == 1, "core 0 verifies (phase-1 commits pending)");
                run(2, t6, 0, 1);                    // last COMMIT DONE of the job
                check(!job_done, "OPP: job end waits for the in-flight VERIFY");
                task_rd(3, t3);
                check(t3 == WAIT, "OPP: no new plain VERIFY during the drain");
                run(0, tw, 0, 0);
                tick(1);
                check(job_done, "job ends when the VERIFY is DONE");
            end else if (VPOL == 2) begin
                check(phase == 0, "OPP_WAIT: phase waits for the in-flight VERIFY");
                task_rd(0, tw);
                check(tw == WAIT, "OPP_WAIT: no new plain VERIFY after the last COMMIT DONE");
                run(1, tv, 32'h8, 0);                // mismatch -> disputed
                check(phase == 0 && disputed[0], "OPP_WAIT: phase waits for the dispute");
                task_rd(2, t4);
                check(tmode(t4) == 1 && t4[7:0] == 0, "vote to core 2");
                run(2, t4, 0, 0);                    // verifier outvoted
                tick(1);
                check(phase == 1 && verified[0], "phase advances after the vote");
                // Last phase: job end waits for in-flight VERIFY.
                task_rd(0, t4); task_rd(1, t5); task_rd(2, t6); task_rd(3, t7);
                run(0, t4, 0, 1); run(1, t5, 0, 1);
                task_rd(0, tw);
                check(tmode(tw) == 1, "verify in phase 1");
                run(2, t6, 0, 1); run(3, t7, 0, 1);
                check(!job_done, "OPP_WAIT: job end waits");
                run(0, tw, 0, 0);
                tick(1);
                check(job_done, "job ends");
            end else if (VPOL == 3) begin
                check(phase == 0, "FULL: phase waits for verification");
                run(1, tv, 0, 0);
                check(phase == 0, "FULL: 1 of 4 verified, phase waits");
                for (k = 0; k < 3; k = k + 1) begin
                    task_rd(k, tw);                  // core k verifies a task of another core
                    check(tmode(tw) == 1, "FULL: VERIFY granted after the commits");
                    run(k, tw, 0, 0);
                end
                tick(1);
                check(phase == 1 && verified[3:0] == 4'hF, "FULL: phase advances when all verified");
                task_rd(0, t4); task_rd(1, t5); task_rd(2, t6); task_rd(3, t7);
                run(0, t4, 0, 1); run(1, t5, 0, 1); run(2, t6, 0, 1); run(3, t7, 0, 1);
                check(!job_done, "FULL: job waits for verification");
                for (k = 0; k < 4; k = k + 1) begin
                    task_rd(k, tw);
                    check(tmode(tw) == 1, "FULL: VERIFY in the last phase");
                    run(k, tw, 0, 0);
                end
                tick(1);
                check(job_done && verified[7:4] == 4'hF, "FULL: job ends when all verified");
            end
        end

        // ------------------------------------------------------------------
        else if (test == "sample") begin
            // SAMPLE_S = 2: grant counter multiple of 2 and a candidate
            // exists -> VERIFY, although COMMIT work is PENDING.
            setup(8, 0);
            task_rd(0, t0);                          // grant 0 (no candidate): COMMIT
            check(tmode(t0) == 0, "first grant is COMMIT");
            run(0, t0, 0, 1);
            task_rd(1, t1);                          // grant 1: COMMIT
            check(tmode(t1) == 0, "grant 1 is COMMIT");
            task_rd(2, t2);                          // grant 2: multiple of 2, candidate task 0
            check(tmode(t2) == 1 && t2[7:0] == 0, "grant 2 is a forced VERIFY");
            task_rd(3, t3);                          // grant 3: COMMIT
            check(tmode(t3) == 0, "grant 3 is COMMIT");
            check(c_vg == 1, "one sampled verify");
        end

        // ------------------------------------------------------------------
        else if (test == "nosteal") begin
            // STEAL_EN = 0: a core takes only home tasks.
            setup(8, 0);
            task_rd(0, t0); run(0, t0, 0, 1);
            task_rd(0, t0); run(0, t0, 0, 1);        // tasks 0 and 4
            task_rd(0, t1);
            check(t1 == WAIT || tmode(t1) == 1, "core 0 does not steal");
            if (VPOL == 0) check(t1 == WAIT, "WAIT with VPOL 0");
            task_rd(1, t2);
            check(tmode(t2) == 0 && t2[1:0] == 2'd1, "core 1 takes a home task");
            check(w4(c_steals, 0) == 0, "no steals");
        end

        // ------------------------------------------------------------------
        else if (test == "off") begin
            // VPOL = 0, FENCE_EN = 0: never VERIFY, allow always.
            setup(4, 0);
            task_rd(0, t0); run(0, t0, 0, 1);
            task_rd(0, t1);
            check(tmode(t1) == 0 && t1[7:0] == 1, "tier 1 steal (tie goes to core 1)");
            run(0, t1, 0, 1);
            task_rd(0, t2); run(0, t2, 0, 1);
            task_rd(0, t3); run(0, t3, 0, 1);
            check(job_done, "job done");
            hstore(1, 32'h0002_0000, 32'h1);
            check(st_allow == 1, "allow always with all features off");
            check(c_vg == 0 && c_vog == 0, "no VERIFY grants");
        end

        else begin
            fail("unknown test");
        end

        tick(2);
        if (errors == 0) $display("UNIT %0s PASS", test);
        else             $display("UNIT %0s FAIL n=%0d", test, errors);
        $finish;
    end

    initial begin
        #2000000;
        $display("UNIT %0s FAIL timeout", test);
        $finish;
    end
endmodule

`default_nettype wire
