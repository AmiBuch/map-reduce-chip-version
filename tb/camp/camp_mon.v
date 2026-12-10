`timescale 1ns/1ps
`default_nettype none

// camp_mon: passive measurement monitor for the tier 1 campaign (WP-CAMP).
//
// Compile as a SECOND top-level module next to tb_mc:
//   iverilog -g2012 -s tb_mc -s camp_mon ... tb/mc/tb_mc.v tb/camp/camp_mon.v ...
// It only READS signals of tb_mc and tb_mc.dut.u_sched by hierarchical name.
// It drives nothing and changes no design or testbench state.
//
// Sampling: at each posedge of tb_mc.clk (active region), before the
// non-blocking updates of that edge. So it sees the same values as the
// scheduler in that cycle. `n` = dut.u_sched.now = the cycle number (C1).
//
// Definitions (per core c):
//   hold[c]      the scheduler view: c owns a LEASED task. Set by a grant.
//                Cleared by an accepted DONE of c, by expiry of that task, or
//                by an abandon (TASK read by c while it holds a lease).
//   sign of life a grant to c, a HEARTBEAT write by c while hold[c], or an
//                accepted DONE of c.
//   gap          cycles between two consecutive signs of life of one lease.
//                A lease can expire only if a gap exceeds LEASE.
//   idle         per phase: cycles in [phase start, phase end) in which c is
//                not killed and holds no lease (ANALYSIS A1, tail slack S).
//   tail         per phase: phase end minus the end of c's last lease in that
//                phase (or minus the phase start if c got no lease), for a
//                core that is alive at the phase end.
//
// Output (always, at the end of the run, from a final block):
//   MON phase k=<k> start=<n> end=<n> ndone=<n> dsum=<n> dmin=<n> dmax=<n>
//   MON core c=<c> k=<k> alive_end=<0|1> idle=<n> tail=<n> busy=<n> ntask=<n>
//       gn=<n> gsum=<n> gmax=<n> exp=<n>
//   MON hist k=<k> b<i>=<n> ...      (log2 histogram of gaps, all cores)
//   MON gapmax c=<c> gmax=<n> open_at_exp=<n>
//   MON end
// With +events also: EV GRANT/DONE/EXPIRE/ABANDON/PHASE/END lines.
module camp_mon;
    integer events;
    initial events = $test$plusargs("events");

    integer n, c, k, b, gap;
    integer cur_k;              // open phase, -1 if none
    integer ph_start [0:3];
    integer ph_end   [0:3];
    integer ph_ndone [0:3];
    integer ph_dsum  [0:3];
    integer ph_dmin  [0:3];
    integer ph_dmax  [0:3];
    integer ph_seen  [0:3];

    integer hold     [0:3];
    integer task_g   [0:3];
    integer last_sol [0:3];
    integer grant_at [0:3];
    integer last_rel [0:3];     // end of last lease in the open phase (-1: none)

    integer idle   [0:15];      // index 4*k + c
    integer tail   [0:15];
    integer busy   [0:15];
    integer ntask  [0:15];
    integer gn     [0:15];
    integer gsum   [0:15];
    integer gmax   [0:15];
    integer nexp   [0:15];
    integer aliveE [0:15];
    integer hist   [0:4*32-1];  // index 32*k + bin
    integer gmax_all [0:3];
    integer open_exp [0:3];     // largest open gap at an expiry

    function integer log2b(input integer v);
        integer t;
        begin
            log2b = 0; t = v;
            while (t > 1) begin t = t >> 1; log2b = log2b + 1; end
        end
    endfunction

    function integer alive(input integer cc);
        alive = !(tb_mc.kill_at[cc] >= 0 && tb_mc.cycle >= tb_mc.kill_at[cc]);
    endfunction

    task rec_gap(input integer cc, input integer g);
        integer ix;
        begin
            ix = 4*cur_k + cc;
            if (cur_k >= 0) begin
                gn[ix] = gn[ix] + 1;
                gsum[ix] = gsum[ix] + g;
                if (g > gmax[ix]) gmax[ix] = g;
                hist[32*cur_k + log2b(g)] = hist[32*cur_k + log2b(g)] + 1;
            end
            if (g > gmax_all[cc]) gmax_all[cc] = g;
        end
    endtask

    task close_phase(input integer endc);
        integer cc, ix;
        begin
            if (cur_k >= 0) begin
                ph_end[cur_k] = endc;
                for (cc = 0; cc < 4; cc = cc + 1) begin
                    ix = 4*cur_k + cc;
                    aliveE[ix] = alive(cc);
                    tail[ix] = endc - ((last_rel[cc] >= 0) ? last_rel[cc] : ph_start[cur_k]);
                end
            end
        end
    endtask

    initial begin
        cur_k = -1;
        for (k = 0; k < 4; k = k + 1) begin
            ph_start[k] = -1; ph_end[k] = -1; ph_ndone[k] = 0; ph_dsum[k] = 0;
            ph_dmin[k] = 0; ph_dmax[k] = 0; ph_seen[k] = 0;
        end
        for (c = 0; c < 4; c = c + 1) begin
            hold[c] = 0; task_g[c] = -1; last_sol[c] = 0; grant_at[c] = 0;
            last_rel[c] = -1; gmax_all[c] = 0; open_exp[c] = 0;
        end
        for (k = 0; k < 16; k = k + 1) begin
            idle[k] = 0; tail[k] = 0; busy[k] = 0; ntask[k] = 0; gn[k] = 0;
            gsum[k] = 0; gmax[k] = 0; nexp[k] = 0; aliveE[k] = 0;
        end
        for (k = 0; k < 128; k = k + 1) hist[k] = 0;
    end

    always @(posedge tb_mc.clk) begin
        if (!tb_mc.rst) begin
            n = tb_mc.dut.u_sched.now;

            // 1. Per-cycle accounting with the state at the start of the cycle.
            if (cur_k >= 0)
                for (c = 0; c < 4; c = c + 1)
                    if (hold[c]) busy[4*cur_k + c] = busy[4*cur_k + c] + 1;
                    else if (alive(c)) idle[4*cur_k + c] = idle[4*cur_k + c] + 1;

            // 2. Watchdog expiries (exp_g already excludes DONE/HB/abandon wins).
            if (tb_mc.dut.u_sched.exp_g != 64'd0)
                for (c = 0; c < 4; c = c + 1)
                    if (hold[c] && tb_mc.dut.u_sched.exp_g[task_g[c]]) begin
                        if (cur_k >= 0) nexp[4*cur_k + c] = nexp[4*cur_k + c] + 1;
                        if (n - last_sol[c] > open_exp[c]) open_exp[c] = n - last_sol[c];
                        if (events) $display("EV EXPIRE t=%0d c=%0d g=%0d", n, c, task_g[c]);
                        hold[c] = 0;
                        if (cur_k >= 0) last_rel[c] = n;
                    end

            // 3. The MMIO access of this cycle.
            c = tb_mc.dut.u_sched.i_core;
            if (tb_mc.dut.u_sched.task_act && hold[c]) begin
                if (events) $display("EV ABANDON t=%0d c=%0d g=%0d", n, c, task_g[c]);
                hold[c] = 0;
                last_rel[c] = n;
            end
            if (tb_mc.dut.u_sched.grant) begin
                hold[c] = 1;
                task_g[c] = tb_mc.dut.u_sched.sel_g;
                last_sol[c] = n;
                grant_at[c] = n;
                if (events) $display("EV GRANT t=%0d c=%0d g=%0d idx=%0d steal=%0d",
                                     n, c, tb_mc.dut.u_sched.sel_g,
                                     tb_mc.dut.u_sched.sel_idx, tb_mc.dut.u_sched.is_steal);
            end
            if (tb_mc.dut.u_sched.hb_wr && hold[c]) begin
                rec_gap(c, n - last_sol[c]);
                last_sol[c] = n;
            end
            if (tb_mc.dut.u_sched.done_ok) begin
                if (hold[c]) begin
                    rec_gap(c, n - last_sol[c]);
                    gap = n - grant_at[c];
                    if (cur_k >= 0) begin
                        ntask[4*cur_k + c] = ntask[4*cur_k + c] + 1;
                        if (ph_ndone[cur_k] == 0 || gap < ph_dmin[cur_k]) ph_dmin[cur_k] = gap;
                        if (gap > ph_dmax[cur_k]) ph_dmax[cur_k] = gap;
                        ph_ndone[cur_k] = ph_ndone[cur_k] + 1;
                        ph_dsum[cur_k] = ph_dsum[cur_k] + gap;
                    end
                end
                if (events) $display("EV DONE t=%0d c=%0d g=%0d dur=%0d", n, c,
                                     tb_mc.dut.u_sched.t_g, n - grant_at[c]);
                hold[c] = 0;
                last_rel[c] = n;
            end

            // 4. Phase change and job end (both take effect at the end of cycle n).
            if (tb_mc.dut.u_sched.phase_go) begin
                close_phase(n);
                cur_k = tb_mc.dut.u_sched.start_go ? 0 : cur_k + 1;
                ph_start[cur_k] = n;
                ph_seen[cur_k] = 1;
                for (c = 0; c < 4; c = c + 1) last_rel[c] = -1;
                if (events) $display("EV PHASE t=%0d k=%0d", n, cur_k);
            end
            if (tb_mc.dut.u_sched.finish_now) begin
                close_phase(n);
                if (events) $display("EV END t=%0d", n);
                cur_k = -1;
            end
        end
    end

    final begin
        // The job did not end (TIMEOUT or TRAP): close the open phase here.
        // (A final block cannot call a task, so this repeats close_phase.)
        if (cur_k >= 0) begin
            ph_end[cur_k] = n;
            for (c = 0; c < 4; c = c + 1) begin
                aliveE[4*cur_k + c] = alive(c);
                tail[4*cur_k + c] = n - ((last_rel[c] >= 0) ? last_rel[c] : ph_start[cur_k]);
            end
        end
        for (k = 0; k < 4; k = k + 1) if (ph_seen[k]) begin
            $display("MON phase k=%0d start=%0d end=%0d ndone=%0d dsum=%0d dmin=%0d dmax=%0d",
                     k, ph_start[k], ph_end[k], ph_ndone[k], ph_dsum[k], ph_dmin[k], ph_dmax[k]);
            for (c = 0; c < 4; c = c + 1)
                $display("MON core c=%0d k=%0d alive_end=%0d idle=%0d tail=%0d busy=%0d ntask=%0d gn=%0d gsum=%0d gmax=%0d exp=%0d",
                         c, k, aliveE[4*k+c], idle[4*k+c], tail[4*k+c], busy[4*k+c], ntask[4*k+c],
                         gn[4*k+c], gsum[4*k+c], gmax[4*k+c], nexp[4*k+c]);
            $write("MON hist k=%0d", k);
            for (b = 0; b < 32; b = b + 1) if (hist[32*k+b] != 0) $write(" b%0d=%0d", b, hist[32*k+b]);
            $write("\n");
        end
        for (c = 0; c < 4; c = c + 1)
            $display("MON gapmax c=%0d gmax=%0d open_at_exp=%0d", c, gmax_all[c], open_exp[c]);
        $display("MON end");
    end
endmodule

`default_nettype wire
