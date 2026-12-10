`timescale 1ns/1ps
`default_nettype none

// tb_sched: directed tests of mc_sched against SPEC sections 6 and 7.
// The testbench drives the MMIO interface directly, one access per cycle,
// exactly like the D-side memsys does in its grant cycle.
module tb_sched;
    reg clk = 0;
    always #5 clk = ~clk;

    reg         rst = 1;
    reg  [31:0] lease_cfg = 32'd100;
    reg         req = 0, wen = 0;
    reg  [ 1:0] core = 0;
    reg  [ 7:0] addr = 0;
    reg  [31:0] wdata = 0;
    wire [31:0] rdata;
    wire        job_done, started;
    wire [ 1:0] phase;
    wire [ 3:0] suspect;
    wire [31:0] now;
    wire [127:0] c_grants, c_steals, c_dok, c_dstale, ph_cycle;
    wire [31:0] c_exp, c_fs, c_ab, end_cycle, start_cycle;
    wire        hook_allow;

    mc_sched dut (
        .i_clk(clk), .i_rst(rst), .i_lease_cfg(lease_cfg),
        .i_req(req), .i_wen(wen), .i_core(core), .i_addr(addr), .i_wdata(wdata),
        .o_rdata(rdata),
        .i_hook_valid(1'b0), .i_hook_core(2'd0), .i_hook_addr(32'd0), .i_hook_wdata(32'd0),
        .o_hook_allow(hook_allow),
        .o_job_done(job_done), .o_started(started), .o_phase(phase), .o_suspect(suspect),
        .o_now(now),
        .o_cnt_grants(c_grants), .o_cnt_steals(c_steals), .o_cnt_done_ok(c_dok),
        .o_cnt_done_stale(c_dstale), .o_cnt_expiries(c_exp), .o_cnt_false_susp(c_fs),
        .o_cnt_abandons(c_ab), .o_ph_cycle(ph_cycle), .o_end_cycle(end_cycle),
        .o_start_cycle(start_cycle)
    );

    localparam [7:0] A_CORE_ID = 8'h00, A_TASK = 8'h04, A_DONE = 8'h08, A_HB = 8'h0C,
                     A_NT = 8'h10, A_OB = 8'h20, A_SL = 8'h30, A_START = 8'h40,
                     A_PHASE = 8'h44, A_CYCLE = 8'h48;
    localparam [31:0] WAIT = 32'hFFFF_FFFE, END = 32'hFFFF_FFFF;

    integer errors = 0;
    integer tests = 0;
    reg [8*48-1:0] tname;

    function [31:0] tok(input integer idx, input integer ep, input integer ph);
        tok = (ph << 16) | ((ep & 255) << 8) | (idx & 255);
    endfunction

    task chk(input cond, input [8*80-1:0] msg);
        begin
            if (!cond) begin
                $display("ERROR [%0s]: %0s (t=%0t now=%0d)", tname, msg, $time, now);
                errors = errors + 1;
            end
        end
    endtask

    // One MMIO access in one cycle. rd is sampled just before the edge.
    reg [31:0] acc_now;
    task acc(input [1:0] c, input w, input [7:0] a, input [31:0] d, output [31:0] rd);
        begin
            @(negedge clk);
            req = 1; wen = w; core = c; addr = a; wdata = d;
            #1;
            rd = rdata;
            acc_now = now;
            @(posedge clk); #1;
            req = 0; wen = 0;
        end
    endtask

    reg [31:0] r;
    task rd_task(input [1:0] c, output [31:0] t); acc(c, 1'b0, A_TASK, 32'd0, t); endtask
    task wr(input [1:0] c, input [7:0] a, input [31:0] d); acc(c, 1'b1, a, d, r); endtask
    task done(input [1:0] c, input [31:0] t); wr(c, A_DONE, t); endtask
    task hb(input [1:0] c); wr(c, A_HB, 32'h1234); endtask
    task idle(input integer n); begin repeat (n) @(posedge clk); #1; end endtask

    // Expect a TASK result.
    task expect_task(input [1:0] c, input [31:0] exp);
        reg [31:0] t;
        begin
            rd_task(c, t);
            if (t !== exp) begin
                $display("ERROR [%0s]: core %0d TASK got %h expected %h (now=%0d)", tname, c, t, exp, acc_now);
                errors = errors + 1;
            end
        end
    endtask

    task do_reset(input [31:0] lease);
        begin
            @(negedge clk);
            rst = 1; lease_cfg = lease; req = 0;
            @(posedge clk); @(posedge clk); #1;
            @(negedge clk) rst = 0;
            #1;
        end
    endtask

    // Configure phases (sizes n0..n3) from one core and START.
    task config_start(input [1:0] c, input integer n0, input integer n1, input integer n2, input integer n3);
        begin
            wr(c, A_NT + 0, n0); wr(c, A_NT + 4, n1); wr(c, A_NT + 8, n2); wr(c, A_NT + 12, n3);
            wr(c, A_OB + 0, 32'h0002_0000); wr(c, A_SL + 0, 32'd6);
            wr(c, A_START, 32'd1);
        end
    endtask

    function [31:0] cnt4(input [127:0] v, input integer c);
        cnt4 = v[32*c +: 32];
    endfunction

    function [7:0] epoch_of(input integer idx);
        epoch_of = dut.ep_w[idx];
    endfunction
    function [1:0] state_of(input integer idx);
        state_of = dut.st_w[idx];
    endfunction

    task begin_test(input [8*48-1:0] n);
        begin
            tname = n;
            tests = tests + 1;
            $display("--- test %0d: %0s", tests, n);
        end
    endtask

    // ------------------------------------------------------------------
    integer i, c, n, ph, k, tot, got_end;
    reg [31:0] t, t2, t_old, g_now;
    reg [63:0] seen;
    integer nphase;
    integer sizes [0:3];

    initial begin
        // =================================================================
        begin_test("pre-START and register map");
        do_reset(100);
        expect_task(2, WAIT);
        acc(3, 0, A_CORE_ID, 0, r); chk(r == 3, "CORE_ID core 3");
        acc(1, 0, A_CORE_ID, 0, r); chk(r == 1, "CORE_ID core 1");
        acc(0, 0, A_PHASE, 0, r);   chk(r == 0, "PHASE before start");
        acc(0, 0, A_CYCLE, 0, r);   t = r; idle(3);
        acc(0, 0, A_CYCLE, 0, r);   chk(r == t + 4, "CYCLE free-running");
        acc(0, 0, A_DONE, 0, r);    chk(r == 0, "read of DONE returns 0");
        acc(0, 0, A_NT, 0, r);      chk(r == 0, "read of PH_NTASKS returns 0");
        acc(0, 0, A_START, 0, r);   chk(r == 0, "read of START returns 0");
        done(1, tok(0, 0, 0));
        chk(cnt4(c_dstale, 1) == 1, "DONE before START is stale");
        hb(1);
        chk(job_done == 0 && started == 0, "not started");
        chk(c_ab == 0 && c_fs == 0, "no abandon/false suspicion before START");
        chk(hook_allow == 1, "tier 1 hook always allows");

        // =================================================================
        begin_test("own tasks: lowest index first, token format");
        do_reset(1000);
        config_start(0, 9, 0, 0, 0);
        chk(started == 1 && phase == 0, "started, phase 0");
        expect_task(0, tok(0, 0, 0));
        done(0, tok(0, 0, 0));
        expect_task(0, tok(4, 0, 0));
        expect_task(1, tok(1, 0, 0));
        expect_task(2, tok(2, 0, 0));
        expect_task(3, tok(3, 0, 0));
        done(0, tok(4, 0, 0));
        expect_task(0, tok(8, 0, 0));
        chk(cnt4(c_grants, 0) == 3 && cnt4(c_steals, 0) == 0, "core 0 grants 3, steals 0");
        chk(cnt4(c_dok, 0) == 2, "core 0 accepted 2");
        chk(state_of(8) == 1 && dut.own_w[8] == 0, "task 8 LEASED by core 0");

        // =================================================================
        begin_test("steal: busiest queue, highest index, ring tie-break");
        do_reset(1000);
        config_start(0, 16, 0, 0, 0);
        // core 3 drains its own queue 3,7,11,15
        for (i = 3; i < 16; i = i + 4) begin
            expect_task(3, tok(i, 0, 0));
            done(3, tok(i, 0, 0));
        end
        // queues 0,1,2 all hold 4: tie -> ring order after 3 is 0 -> index 12
        expect_task(3, tok(12, 0, 0)); done(3, tok(12, 0, 0));
        // 0:3 1:4 2:4 -> tie 1 vs 2 -> 1 first -> 13
        expect_task(3, tok(13, 0, 0)); done(3, tok(13, 0, 0));
        // 0:3 1:3 2:4 -> 2 -> 14
        expect_task(3, tok(14, 0, 0)); done(3, tok(14, 0, 0));
        // 0:3 1:3 2:3 -> 0 -> 8
        expect_task(3, tok(8, 0, 0)); done(3, tok(8, 0, 0));
        chk(cnt4(c_steals, 3) == 4 && cnt4(c_grants, 3) == 8, "core 3: 8 grants, 4 steals");
        // core 1 (ring 2,3,0): 0:2 2:3 3:0 -> core 2 queue (2,6,10) -> 10
        expect_task(1, tok(1, 0, 0)); // own first
        done(1, tok(1, 0, 0));
        expect_task(1, tok(5, 0, 0)); done(1, tok(5, 0, 0));
        expect_task(1, tok(9, 0, 0)); done(1, tok(9, 0, 0));
        expect_task(1, tok(10, 0, 0));  // 0:2(0,4) 2:3(2,6,10) -> busiest 2
        // core 0 (ring 1,2,3): own 0
        expect_task(0, tok(0, 0, 0));
        // core 2 holds nothing; own lowest 2
        expect_task(2, tok(2, 0, 0));
        // core 3: queues 0:{4} 1:{} 2:{6} -> tie 0 vs 2: ring after 3 = 0 -> 4
        expect_task(3, tok(4, 0, 0));
        // core 1 (holds 10, abandons? no: we DONE first)
        done(1, tok(10, 0, 0));
        expect_task(1, tok(6, 0, 0));    // only 6 left: steal from 2
        // core 0 still holds task 0: step 3 revokes it (epoch 1), step 5 re-grants it
        expect_task(0, tok(0, 1, 0));
        chk(c_ab == 1, "core 0 re-request counted as abandon");

        // =================================================================
        begin_test("steal tie-break from each requester");
        // Queues 1,2,3 equal (1 each) for core 0 -> pick core 1 (index 5).
        for (c = 0; c < 4; c = c + 1) begin
            do_reset(1000);
            config_start(0, 8, 0, 0, 0);
            // drain own queue of core c (c, c+4)
            expect_task(c, tok(c, 0, 0));     done(c, tok(c, 0, 0));
            expect_task(c, tok(c + 4, 0, 0)); done(c, tok(c + 4, 0, 0));
            // all others hold 2 -> pick (c+1) mod 4, highest index = 4 + ((c+1)&3)
            expect_task(c, tok(4 + ((c + 1) & 3), 0, 0)); done(c, tok(4 + ((c + 1) & 3), 0, 0));
            // now (c+1):1, (c+2):2, (c+3):2 -> pick (c+2), index 4+((c+2)&3)
            expect_task(c, tok(4 + ((c + 2) & 3), 0, 0)); done(c, tok(4 + ((c + 2) & 3), 0, 0));
            // now (c+1):1 (c+2):1 (c+3):2 -> (c+3)
            expect_task(c, tok(4 + ((c + 3) & 3), 0, 0)); done(c, tok(4 + ((c + 3) & 3), 0, 0));
            // now all 1 -> (c+1), index (c+1)&3
            expect_task(c, tok((c + 1) & 3, 0, 0));
        end

        // =================================================================
        begin_test("barrier and phase advance");
        do_reset(1000);
        config_start(2, 2, 3, 0, 0);
        expect_task(0, tok(0, 0, 0));
        expect_task(1, tok(1, 0, 0));
        done(0, tok(0, 0, 0));
        expect_task(2, WAIT);        // phase 0 not complete: no phase-1 task
        expect_task(0, WAIT);
        acc(0, 0, A_PHASE, 0, r); chk(r == 0, "still phase 0");
        done(1, tok(1, 0, 0));
        t = acc_now;
        acc(3, 0, A_PHASE, 0, r); chk(r == 1, "PHASE read in the next cycle sees phase 1 (C6)");
        chk(ph_cycle[63:32] == t, "phase-1 change cycle = cycle of completing DONE (C33)");
        expect_task(2, tok(2, 0, 1));
        // core 3 has no phase-1 task; ring after 3 is 0,1,2; counts 0:1 1:1 -> queue 0
        expect_task(3, tok(0, 0, 1));

        // =================================================================
        begin_test("lease expiry, epoch increment, suspicion, re-grant");
        do_reset(20);
        config_start(0, 1, 0, 0, 0);
        expect_task(1, tok(0, 0, 0));          // steal by core 1
        g_now = acc_now;                        // deadline = g_now + 20
        // still leased at now == deadline
        while (now < g_now + 20) idle(1);
        chk(state_of(0) == 1, "LEASED at now == deadline");
        idle(1);                                // the cycle now == deadline+1 expires it
        chk(state_of(0) == 1, "still LEASED during the expiry cycle");
        idle(1);
        chk(state_of(0) == 0 && epoch_of(0) == 1, "expired -> PENDING epoch 1");
        chk(c_exp == 1 && suspect == 4'b0010, "expiry counted, core 1 suspect");
        expect_task(2, tok(0, 1, 0));          // re-granted with epoch 1
        done(1, tok(0, 0, 0));                  // old epoch, wrong owner
        chk(cnt4(c_dstale, 1) == 1, "stale DONE from old lease");
        done(2, tok(0, 1, 0));
        chk(cnt4(c_dok, 2) == 1, "new owner DONE accepted");
        idle(1);
        chk(job_done == 1, "job done after single phase");
        expect_task(1, END);
        chk(c_fs == 0, "END path does not clear suspicion");

        // =================================================================
        begin_test("DONE at now == deadline is accepted");
        do_reset(10);
        config_start(0, 1, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        g_now = acc_now;
        @(negedge clk); while (now != g_now + 10 - 1) @(negedge clk);
        done(0, tok(0, 0, 0));
        chk(acc_now == g_now + 10, "DONE issued at deadline");
        chk(cnt4(c_dok, 0) == 1 && c_exp == 0, "accepted, no expiry");

        // =================================================================
        begin_test("DONE wins over expiry in the same cycle");
        do_reset(10);
        config_start(0, 1, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        g_now = acc_now;
        @(negedge clk); while (now != g_now + 11 - 1) @(negedge clk);
        done(0, tok(0, 0, 0));
        chk(acc_now == g_now + 11, "DONE issued in the expiry cycle");
        chk(cnt4(c_dok, 0) == 1, "DONE accepted in expiry cycle");
        chk(c_exp == 0 && suspect == 0, "no expiry, no suspicion");
        idle(2);
        chk(job_done == 1, "job done");

        // =================================================================
        begin_test("DONE one cycle after expiry is stale");
        do_reset(10);
        config_start(0, 1, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        g_now = acc_now;
        @(negedge clk); while (now != g_now + 12 - 1) @(negedge clk);
        done(0, tok(0, 0, 0));
        chk(acc_now == g_now + 12, "DONE after expiry");
        chk(cnt4(c_dstale, 0) == 1 && cnt4(c_dok, 0) == 0 && c_exp == 1, "stale, expiry counted");

        // =================================================================
        begin_test("stale DONE: owner, epoch, phase, state, index");
        do_reset(1000);
        config_start(0, 4, 4, 0, 0);
        expect_task(1, tok(1, 0, 0));
        done(2, tok(1, 0, 0));                 // wrong owner
        done(1, tok(1, 1, 0));                 // wrong epoch
        done(1, tok(1, 0, 1));                 // wrong phase
        done(1, tok(2, 0, 0));                 // task 2 is PENDING, not LEASED
        done(1, tok(1, 0, 0) | 32'h40);        // index 65 (no such task)
        chk(cnt4(c_dstale, 2) == 1 && cnt4(c_dstale, 1) == 4, "4 stale from core 1, 1 from core 2");
        chk(state_of(1) == 1, "task 1 still LEASED");
        done(1, tok(1, 0, 0));
        chk(cnt4(c_dok, 1) == 1, "correct DONE accepted");
        done(1, tok(1, 0, 0));                 // duplicate
        chk(cnt4(c_dstale, 1) == 5, "duplicate DONE is stale");
        // phase-0 token after advance
        for (c = 0; c < 4; c = c + 1) if (c != 1) begin
            rd_task(c, t); done(c, t);
        end
        idle(1);
        chk(phase == 1, "phase 1");
        expect_task(0, tok(0, 0, 1));
        done(0, tok(0, 0, 0));                 // phase-0 token for phase-1 task 0
        // phase-1 task 0 is global id 4 (phase 0 has 4 tasks)
        chk(cnt4(c_dstale, 0) == 1 && state_of(4) == 1, "old-phase token is stale");
        chk(state_of(0) == 2 && state_of(1) == 2, "phase-0 entries stay DONE (global-id table)");
        chk(dut.own_w[4] == 0, "global id 4 owned by core 0");

        // =================================================================
        begin_test("false suspicion: suspect core gets work again");
        do_reset(5);
        config_start(0, 8, 0, 0, 0);
        expect_task(1, tok(1, 0, 0));
        idle(8);
        chk(suspect == 4'b0010 && c_exp == 1, "core 1 suspect");
        expect_task(1, tok(1, 1, 0));          // readmitted, gets own task back (epoch 1)
        chk(c_fs == 1 && suspect == 0, "false suspicion counted, flag cleared");
        chk(c_ab == 0, "expired lease is not an abandon");
        expect_task(3, tok(3, 0, 0));
        chk(c_fs == 1, "no extra false suspicion");

        // =================================================================
        begin_test("three leases expire (one per cycle)");
        do_reset(30);
        config_start(0, 8, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        expect_task(1, tok(1, 0, 0));
        expect_task(2, tok(2, 0, 0));
        idle(40);
        chk(c_exp == 3 && suspect == 4'b0111, "3 expiries counted, 3 suspects");

        // =================================================================
        begin_test("abandon: TASK while holding a lease");
        do_reset(1000);
        config_start(0, 8, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        expect_task(0, tok(0, 1, 0));          // revoked (epoch 1) then re-granted
        chk(c_ab == 1, "abandon counted");
        done(0, tok(0, 0, 0));
        chk(cnt4(c_dstale, 0) == 1, "old-epoch DONE stale");
        done(0, tok(0, 1, 0));
        chk(cnt4(c_dok, 0) == 1, "new-epoch DONE accepted");
        expect_task(0, tok(4, 0, 0));
        expect_task(0, tok(4, 1, 0));          // abandon task 4, re-grant it
        chk(c_ab == 2, "second abandon counted");

        // =================================================================
        begin_test("abandon wins over expiry in the same cycle");
        do_reset(10);
        config_start(0, 4, 0, 0, 0);
        expect_task(2, tok(2, 0, 0));
        g_now = acc_now;
        @(negedge clk); while (now != g_now + 11 - 1) @(negedge clk);
        expect_task(2, tok(2, 1, 0));
        chk(acc_now == g_now + 11, "TASK in the expiry cycle");
        chk(c_ab == 1 && c_exp == 0 && suspect == 0, "abandon, no expiry, no suspicion");

        // =================================================================
        begin_test("HEARTBEAT renews the lease");
        do_reset(20);
        config_start(0, 4, 0, 0, 0);
        expect_task(3, tok(3, 0, 0));
        for (i = 0; i < 10; i = i + 1) begin
            idle(15);
            hb(3);
        end
        chk(c_exp == 0 && state_of(3) == 1, "no expiry with heartbeats");
        g_now = acc_now;
        hb(0);                                 // core 0 holds nothing: no effect
        idle(15);
        chk(c_exp == 0, "still leased 15 cycles after last heartbeat");
        idle(8);
        chk(c_exp == 1 && suspect == 4'b1000, "expires after heartbeats stop");

        // =================================================================
        begin_test("HEARTBEAT wins over expiry in the same cycle");
        do_reset(10);
        config_start(0, 4, 0, 0, 0);
        expect_task(1, tok(1, 0, 0));
        g_now = acc_now;
        @(negedge clk); while (now != g_now + 11 - 1) @(negedge clk);
        hb(1);
        chk(acc_now == g_now + 11, "HEARTBEAT in the expiry cycle");
        chk(c_exp == 0 && state_of(1) == 1, "renewed, no expiry");
        chk(dut.g_task[1].dl == g_now + 21, "deadline = now + LEASE");

        // =================================================================
        begin_test("configuration ignored after START");
        do_reset(1000);
        config_start(0, 4, 0, 0, 0);
        config_start(1, 9, 5, 5, 5);           // all ignored, START again ignored
        for (c = 0; c < 4; c = c + 1) begin
            expect_task(c, tok(c, 0, 0));
            done(c, tok(c, 0, 0));
        end
        idle(1);
        chk(job_done == 1, "job done after the 4 configured tasks");
        for (c = 0; c < 4; c = c + 1) expect_task(c, END);
        chk(phase == 0, "no second phase");
        chk(end_cycle != 0, "end cycle recorded");

        // =================================================================
        begin_test("jobs with 1 to 4 phases");
        for (nphase = 1; nphase <= 4; nphase = nphase + 1) begin
            sizes[0] = 5; sizes[1] = (nphase > 1) ? 3 : 0;
            sizes[2] = (nphase > 2) ? 7 : 0; sizes[3] = (nphase > 3) ? 1 : 0;
            do_reset(1000);
            config_start(3, sizes[0], sizes[1], sizes[2], sizes[3]);
            tot = 0; got_end = 0; k = 0;
            while (!got_end && k < 500) begin
                c = k & 3;
                rd_task(c, t);
                if (t == END) got_end = 1;
                else if (t != WAIT) begin
                    chk(t[17:16] == phase, "token phase = current phase");
                    done(c, t); tot = tot + 1;
                end
                k = k + 1;
            end
            chk(got_end, "END reached");
            chk(tot == sizes[0] + sizes[1] + sizes[2] + sizes[3], "every task done once");
            chk(cnt4(c_dok,0) + cnt4(c_dok,1) + cnt4(c_dok,2) + cnt4(c_dok,3) == tot, "DONE counters");
            chk(phase == nphase - 1, "last phase number");
            chk(job_done == 1, "o_job_done");
            for (ph = 1; ph < nphase; ph = ph + 1)
                chk(ph_cycle[32*ph +: 32] > ph_cycle[32*(ph-1) +: 32], "phase change cycles increase");
            chk(end_cycle >= ph_cycle[32*(nphase-1) +: 32], "end cycle after last phase");
        end

        // =================================================================
        begin_test("64 tasks: each granted once, own then steal");
        do_reset(100000);
        config_start(0, 64, 0, 0, 0);
        seen = 64'd0;
        // core 0 only for 16 grants: must get 0,4,...,60
        for (i = 0; i < 16; i = i + 1) begin
            expect_task(0, tok(4 * i, 0, 0));
            done(0, tok(4 * i, 0, 0));
            seen[4 * i] = 1'b1;
        end
        // then all cores in rotation
        got_end = 0; k = 0;
        while (!got_end && k < 400) begin
            c = k & 3;
            rd_task(c, t);
            if (t == END) got_end = 1;
            else if (t != WAIT) begin
                chk(seen[t[5:0]] == 0, "task granted twice");
                seen[t[5:0]] = 1'b1;
                done(c, t);
            end
            k = k + 1;
        end
        chk(seen == {64{1'b1}}, "all 64 tasks granted");
        chk(job_done == 1 && got_end, "job done");

        // =================================================================
        begin_test("global ids: phase base, epochs of old phases kept");
        do_reset(1000);
        config_start(0, 3, 5, 2, 0);
        // phase 0 (gids 0..2): task 1 abandoned once by core 1 -> epoch 1
        expect_task(1, tok(1, 0, 0)); expect_task(1, tok(1, 1, 0)); done(1, tok(1, 1, 0));
        expect_task(0, tok(0, 0, 0)); done(0, tok(0, 0, 0));
        expect_task(2, tok(2, 0, 0)); done(2, tok(2, 0, 0));
        chk(phase == 1, "phase 1");
        // phase 1 (gids 3..7): local index 4 is gid 7, home core 0
        expect_task(0, tok(0, 0, 1));
        chk(state_of(3) == 1 && dut.own_w[3] == 0, "local 0 of phase 1 = gid 3");
        expect_task(3, tok(3, 0, 1));
        chk(state_of(6) == 1, "local 3 of phase 1 = gid 6");
        done(0, tok(0, 0, 1));
        expect_task(0, tok(4, 0, 1));
        chk(state_of(7) == 1 && dut.own_w[7] == 0, "local 4 of phase 1 = gid 7");
        done(3, tok(5, 0, 1));                 // index 5 >= N1 = 5 -> stale (C24)
        chk(cnt4(c_dstale, 3) == 1, "index >= N stale");
        chk(epoch_of(1) == 1 && state_of(1) == 2, "phase-0 epoch kept after phase change");
        chk(state_of(8) == 2 && state_of(9) == 2, "phase-2 entries not started yet");
        done(3, tok(3, 0, 1)); done(0, tok(4, 0, 1));
        expect_task(1, tok(1, 0, 1)); done(1, tok(1, 0, 1));
        expect_task(2, tok(2, 0, 1)); done(2, tok(2, 0, 1));
        chk(phase == 2, "phase 2");
        expect_task(1, tok(1, 0, 2));
        chk(state_of(9) == 1 && dut.own_w[9] == 1, "local 1 of phase 2 = gid 9");
        expect_task(2, tok(0, 0, 2));          // steal: queue 0 holds local 0 (gid 8)
        chk(state_of(8) == 1, "gid 8 leased");

        // =================================================================
        begin_test("PH_NTASKS uses bits 6:0 only (C11)");
        do_reset(1000);
        config_start(0, 32'hFFFF_FF83, 0, 0, 0);   // bits 6:0 = 3
        n = 0;
        for (c = 0; c < 4; c = c + 1) begin
            rd_task(c, t);
            while (t != WAIT && t != END) begin
                n = n + 1; done(c, t); rd_task(c, t);
            end
        end
        chk(n == 3, "3 tasks");

        // =================================================================
        begin_test("PH_NTASKS[0] = 0: job ends in the START cycle (C9)");
        do_reset(1000);
        wr(0, A_NT + 0, 0); wr(0, A_NT + 4, 5);
        wr(0, A_START, 0);
        t = acc_now;
        chk(job_done == 1, "o_job_done from the cycle after START");
        chk(end_cycle == t && start_cycle == t, "end cycle = START cycle");
        expect_task(2, END);
        acc(0, 0, A_PHASE, 0, r); chk(r == 0, "PHASE stays 0");

        // =================================================================
        begin_test("first zero phase ends the job (C10)");
        do_reset(1000);
        config_start(0, 2, 0, 3, 0);
        expect_task(0, tok(0, 0, 0)); done(0, tok(0, 0, 0));
        expect_task(1, tok(1, 0, 0)); done(1, tok(1, 0, 0));
        t = acc_now;
        chk(job_done == 1 && end_cycle == t, "job ends with the phase-0 DONE");
        expect_task(2, END);

        // =================================================================
        begin_test("DONE must match the token bit for bit (C23)");
        do_reset(1000);
        config_start(0, 4, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        done(0, tok(0, 0, 0) | (32'd1 << 18));      // mode VERIFY
        done(0, tok(0, 0, 0) | (32'd1 << 20));      // zero field
        done(0, tok(0, 0, 0) | (32'd1 << 31));
        chk(cnt4(c_dstale, 0) == 3 && state_of(0) == 1, "3 stale, still LEASED");
        done(0, tok(0, 0, 0));
        chk(cnt4(c_dok, 0) == 1, "exact token accepted");

        // =================================================================
        begin_test("offset decode ignores addr[1:0] (C16), unmapped (C15)");
        do_reset(1000);
        acc(2, 0, 8'h03, 0, r); chk(r == 2, "CORE_ID at 0x03");
        acc(2, 0, 8'h80, 0, r); chk(r == 0, "unmapped read 0");
        acc(2, 0, 8'hFC, 0, r); chk(r == 0, "unmapped read 0xFC");
        wr(1, 8'h11, 4);                              // PH_NTASKS[0] via 0x11
        wr(1, 8'h00, 7); wr(1, 8'h44, 7); wr(1, 8'h80, 7);   // no effect
        wr(1, 8'h41, 0);                              // START via 0x41
        chk(started == 1, "START via 0x41");
        expect_task(3, tok(3, 0, 0));
        acc(3, 0, 8'h46, 0, r); chk(r == 0, "PHASE via 0x46");

        // =================================================================
        begin_test("TASK after END has no side effect (C19)");
        do_reset(5);
        config_start(0, 2, 0, 0, 0);
        expect_task(0, tok(0, 0, 0));
        idle(10);                                     // core 0 lease expires, suspect
        chk(suspect == 4'b0001, "core 0 suspect");
        expect_task(1, tok(1, 0, 0)); done(1, tok(1, 0, 0));
        expect_task(1, tok(0, 1, 0)); done(1, tok(0, 1, 0));
        chk(job_done == 1, "job done");
        k = cnt4(c_grants, 0);
        expect_task(0, END);
        chk(suspect == 4'b0001 && c_fs == 0 && cnt4(c_grants, 0) == k && c_ab == 0,
            "no suspect clear, no counter change after END");

        // =================================================================
        $display("TB_SCHED %0s tests=%0d errors=%0d", (errors == 0) ? "PASS" : "FAIL", tests, errors);
        $finish;
    end

    initial begin
        #20000000;
        $display("TB_SCHED FAIL timeout");
        $finish;
    end
endmodule

`default_nettype wire
