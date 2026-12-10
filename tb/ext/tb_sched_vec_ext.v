`timescale 1ns/1ps
`default_nettype none

// tb_sched_vec_ext: copy of ver/tb_sched_vec.v on mc_sched_ext (all features off). WP-VER vector testbench (SPEC 6, 7, 13).
//
// Plusargs: +VEC=<base> (reads <base>.vec and <base>.final), +LEASE=<n>,
//           +MAXPRINT=<n> (mismatch lines printed, default 4).
// Format: see ver/vecfmt.py.  One MMIO access per cycle, presented in its
// grant cycle.  Cycle 0 = the first cycle after reset (SPEC C1).
// Every cycle: compare o_rdata (chk 1 and 2), o_phase, o_job_done and o_now
// with the expected values.  After the last cycle: compare the internal state
// through hierarchical names (wp_rtl_report.md section 9), only the fields
// with meaning (SPEC C32).
// Last line of output: "RESULT <PASS|FAIL> cycles=<n> mism=<m> first=<cycle>".
module tb_sched_vec_ext;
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

    mc_sched_ext #(.VPOL(0), .FENCE_EN(0), .SAMPLE_S(0), .Q(2), .STEAL_EN(1)) dut (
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

    // Hierarchical view of the task table (global id).
    wire [1:0]  t_st  [0:63];
    wire [7:0]  t_ep  [0:63];
    wire [1:0]  t_own [0:63];
    wire [31:0] t_dl  [0:63];
    genvar gg;
    generate for (gg = 0; gg < 64; gg = gg + 1) begin : g_view
        assign t_st[gg]  = dut.g_task[gg].st;
        assign t_ep[gg]  = dut.g_task[gg].ep;
        assign t_own[gg] = dut.g_task[gg].own;
        assign t_dl[gg]  = dut.g_task[gg].dl;
    end endgenerate

    integer fd, rc, n, mism, first, maxprint, i, c;
    reg [31:0] v, vcore, vwe, voff, vwd, chk, exp, phb, jdb;
    reg [31:0] f0, f1, f2, f3, f4, f5;
    reg [31:0] e_now, e_ph, e_st, e_fin, e_susp, e_nlive;
    reg [31:0] e_g, e_s, e_e, e_o, e_d;
    reg [31:0] e_gr, e_sl, e_ok, e_stl;
    reg [31:0] e_exp, e_fs, e_ab;
    reg [31:0] e_sc, e_ec, e_p1, e_p2, e_p3;
    reg [8*1024-1:0] base;
    reg [31:0] rd_s, now_s;
    reg [1:0]  ph_s;
    reg        jd_s;

    task miss(input [8*160-1:0] what, input [31:0] got, input [31:0] expv);
        begin
            if (mism == 0) first = n;
            mism = mism + 1;
            if (mism <= maxprint)
                $display("MISMATCH cycle=%0d acc=[v=%0d c=%0d we=%0d off=%02h wd=%08h] %0s got=%08h exp=%08h",
                         n, v, vcore, vwe, voff[7:0], vwd, what, got, expv);
        end
    endtask

    task fmiss(input [8*160-1:0] what, input [31:0] idx, input [31:0] got, input [31:0] expv);
        begin
            if (mism == 0) first = n;
            mism = mism + 1;
            if (mism <= maxprint)
                $display("MISMATCH final %0s[%0d] got=%08h exp=%08h", what, idx, got, expv);
        end
    endtask

    initial begin
        if (!$value$plusargs("VEC=%s", base)) begin
            $display("RESULT FAIL need +VEC=<base>");
            $finish;
        end
        if (!$value$plusargs("LEASE=%d", lease_cfg)) lease_cfg = 32'd100;
        if (!$value$plusargs("MAXPRINT=%d", maxprint)) maxprint = 4;
        fd = $fopen({base, ".vec"}, "r");
        if (fd == 0) begin
            $display("RESULT FAIL cannot open %0s.vec", base);
            $finish;
        end
        n = 0; mism = 0; first = -1;

        // Reset: cycle 0 starts after the last reset edge.
        rst = 1;
        repeat (3) @(posedge clk);
        #1 rst = 0;

        while (!$feof(fd)) begin
            rc = $fscanf(fd, "%h %h %h %h %h %h %h %h %h\n",
                         v, vcore, vwe, voff, vwd, chk, exp, phb, jdb);
            if (rc == 9) begin
                req = v[0]; wen = vwe[0]; core = vcore[1:0]; addr = voff[7:0]; wdata = vwd;
                #3;
                rd_s = rdata; ph_s = phase; jd_s = job_done; now_s = now;
                if (now_s !== n) miss("o_now", now_s, n);
                if (ph_s !== phb[1:0]) miss("phase(start of cycle)", {30'd0, ph_s}, phb);
                if (jd_s !== jdb[0]) miss("o_job_done(start of cycle)", {31'd0, jd_s}, jdb);
                if (chk != 0 && rd_s !== exp) miss(chk == 2 ? "rdata(CYCLE)" : "rdata", rd_s, exp);
                @(posedge clk); #1;
                req = 0; wen = 0;
                n = n + 1;
            end
        end
        $fclose(fd);

        // Final state.
        fd = $fopen({base, ".final"}, "r");
        if (fd == 0) begin
            $display("RESULT FAIL cannot open %0s.final", base);
            $finish;
        end
        rc = $fscanf(fd, "%h %h %h %h %h %h\n", e_now, e_ph, e_st, e_fin, e_susp, e_nlive);
        if (dut.now !== e_now) fmiss("now", 0, dut.now, e_now);
        if (dut.cur_phase !== e_ph[1:0]) fmiss("phase", 0, dut.cur_phase, e_ph);
        if (dut.started !== e_st[0]) fmiss("started", 0, dut.started, e_st);
        if (dut.finished !== e_fin[0]) fmiss("finished", 0, dut.finished, e_fin);
        if (dut.suspect !== e_susp[3:0]) fmiss("suspect", 0, dut.suspect, e_susp);
        for (i = 0; i < 64; i = i + 1) begin
            rc = $fscanf(fd, "%h %h %h %h %h\n", e_g, e_s, e_e, e_o, e_d);
            if (i < e_nlive) begin
                if (t_st[i] !== e_s[1:0]) fmiss("task.state", i, t_st[i], e_s);
                if (t_ep[i] !== e_e[7:0]) fmiss("task.epoch", i, t_ep[i], e_e);
                if (e_s == 1 && t_own[i] !== e_o[1:0]) fmiss("task.owner", i, t_own[i], e_o);
                if (e_s == 1 && t_dl[i] !== e_d) fmiss("task.deadline", i, t_dl[i], e_d);
            end
        end
        for (c = 0; c < 4; c = c + 1) begin
            rc = $fscanf(fd, "%h %h %h %h\n", e_gr, e_sl, e_ok, e_stl);
            if (c_grants[32*c +: 32] !== e_gr) fmiss("cnt_grants", c, c_grants[32*c +: 32], e_gr);
            if (c_steals[32*c +: 32] !== e_sl) fmiss("cnt_steals", c, c_steals[32*c +: 32], e_sl);
            if (c_dok[32*c +: 32] !== e_ok) fmiss("cnt_done_ok", c, c_dok[32*c +: 32], e_ok);
            if (c_dstale[32*c +: 32] !== e_stl) fmiss("cnt_done_stale", c, c_dstale[32*c +: 32], e_stl);
        end
        rc = $fscanf(fd, "%h %h %h\n", e_exp, e_fs, e_ab);
        if (c_exp !== e_exp) fmiss("cnt_expiries", 0, c_exp, e_exp);
        if (c_fs !== e_fs) fmiss("cnt_false_susp", 0, c_fs, e_fs);
        if (c_ab !== e_ab) fmiss("cnt_abandons", 0, c_ab, e_ab);
        rc = $fscanf(fd, "%h %h %h %h %h\n", e_sc, e_ec, e_p1, e_p2, e_p3);
        if (rc == 5) begin
            if (e_st[0] && start_cycle !== e_sc) fmiss("start_cycle", 0, start_cycle, e_sc);
            if (e_fin[0] && end_cycle !== e_ec) fmiss("end_cycle", 0, end_cycle, e_ec);
            if (e_ph >= 1 && ph_cycle[63:32] !== e_p1) fmiss("ph_cycle", 1, ph_cycle[63:32], e_p1);
            if (e_ph >= 2 && ph_cycle[95:64] !== e_p2) fmiss("ph_cycle", 2, ph_cycle[95:64], e_p2);
            if (e_ph >= 3 && ph_cycle[127:96] !== e_p3) fmiss("ph_cycle", 3, ph_cycle[127:96], e_p3);
        end
        $fclose(fd);

        if (mism == 0) $display("RESULT PASS cycles=%0d mism=0 first=-1", n);
        else           $display("RESULT FAIL cycles=%0d mism=%0d first=%0d", n, mism, first);
        $finish;
    end
endmodule

`default_nettype wire
