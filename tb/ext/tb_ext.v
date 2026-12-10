`timescale 1ns/1ps
`default_nettype none

// tb_ext: copy of tb/mc/tb_mc.v for mc_top_ext (SPEC_EXT). SIMULATION ONLY.
// Additions: extension parameters (VPOL, FENCE_EN, SAMPLE_S, Q, STEAL_EN),
// SDC injection (SPEC_EXT 7, shadow ALU + force), +trap_is_crash, and the
// extension counters in the RESULT line.
//
// Extra plusargs:
//   +sdc_core=<c> +sdc_rate=<per-mille> +sdc_bit=<b> +sdc_seed=<s>
//   +hang_grace=<n>      after o_job_done, end with status HUNG if a live core
//                        has not halted after n cycles (default 100000; -1 = off)
//   +trap_is_crash=1     a core that retires a trap is stopped (ce = 0);
//                        the run continues (no TRAP status).
//
// tb_mc header:
// Plusargs:
//   +program=<file>      program image (hex words), loaded into I-RAM and D-RAM at 0
//   +input=<file>        input image, loaded at D-RAM word index 0x4000 (byte 0x1_0000)
//   +out=<file>          dump of D-RAM bytes 0x2_0000..0x3_FFFF, one hex word per line
//   +lease=<cycles>      lease length (default LEASE_DEFAULT)
//   +maxcycles=<n>       timeout (default 5,000,000)
//   +kill=<core>:<cycle> crash core at cycle (single form)
//   +kill<c>=<cycle>     crash core c at cycle (per-core form, c = 0..3; repeatable)
//   +slow=<core>:<D>     straggler: core gets 1 enabled cycle in D (single form)
//   +slow<c>=<D>         per-core form
//   +trace               print each scheduler MMIO access
//
// End: PASS when o_job_done = 1 and every live core has retired an ebreak.
//      TRAP as soon as any core retires a trap.
//      TIMEOUT at maxcycles.
// Output: one line
//   RESULT status=<PASS|TIMEOUT|TRAP> cycles=<n> key=value ...
module tb_ext;
    parameter NCORES        = 4;
    parameter MEM_LATENCY   = 4;
    parameter MEM_INTERVAL  = 1;
    parameter LEASE_DEFAULT = 20000;
    parameter VPOL          = 0;
    parameter FENCE_EN      = 0;
    parameter SAMPLE_S      = 0;
    parameter Q             = 2;
    parameter STEAL_EN      = 1;

    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1;

    reg  [NCORES-1:0] ce;
    reg  [31:0]       lease_cfg;
    wire              job_done;
    wire [NCORES-1:0] rv, rhalt, rtrap;
    wire [32*NCORES-1:0] rpc, rinst;

    mc_top_ext #(
        .NCORES(NCORES), .MEM_LATENCY(MEM_LATENCY), .MEM_INTERVAL(MEM_INTERVAL),
        .LEASE_DEFAULT(LEASE_DEFAULT), .VPOL(VPOL), .FENCE_EN(FENCE_EN),
        .SAMPLE_S(SAMPLE_S), .Q(Q), .STEAL_EN(STEAL_EN)
    ) dut (
        .i_clk(clk), .i_rst(rst), .i_ce(ce), .i_lease_cfg(lease_cfg),
        .o_job_done(job_done),
        .o_retire_valid(rv), .o_retire_halt(rhalt), .o_retire_trap(rtrap),
        .o_retire_pc(rpc), .o_retire_inst(rinst)
    );

    // ---------------- configuration from plusargs ----------------
    reg [8*256-1:0] f_prog, f_input, f_out, sarg;
    integer has_prog, has_input, has_out;
    integer maxcycles;
    integer kill_at [0:3];
    integer slow_d  [0:3];
    integer trace;
    integer a, b, i, fd;

    initial begin
        for (i = 0; i < 4; i = i + 1) begin kill_at[i] = -1; slow_d[i] = 1; end
        has_prog  = $value$plusargs("program=%s", f_prog);
        has_input = $value$plusargs("input=%s", f_input);
        has_out   = $value$plusargs("out=%s", f_out);
        if (!$value$plusargs("lease=%d", lease_cfg)) lease_cfg = LEASE_DEFAULT;
        if (!$value$plusargs("maxcycles=%d", maxcycles)) maxcycles = 5000000;
        trace = $test$plusargs("trace");
        if ($value$plusargs("kill=%s", sarg)) begin
            if ($sscanf(sarg, "%d:%d", a, b) == 2 && a >= 0 && a < 4) kill_at[a] = b;
        end
        if ($value$plusargs("kill0=%d", a)) kill_at[0] = a;
        if ($value$plusargs("kill1=%d", a)) kill_at[1] = a;
        if ($value$plusargs("kill2=%d", a)) kill_at[2] = a;
        if ($value$plusargs("kill3=%d", a)) kill_at[3] = a;
        if ($value$plusargs("slow=%s", sarg)) begin
            if ($sscanf(sarg, "%d:%d", a, b) == 2 && a >= 0 && a < 4 && b >= 1) slow_d[a] = b;
        end
        if ($value$plusargs("slow0=%d", a)) slow_d[0] = a;
        if ($value$plusargs("slow1=%d", a)) slow_d[1] = a;
        if ($value$plusargs("slow2=%d", a)) slow_d[2] = a;
        if ($value$plusargs("slow3=%d", a)) slow_d[3] = a;

        for (i = 0; i < 8192; i = i + 1)  dut.u_imem.ram[i] = 32'h0;
        for (i = 0; i < 65536; i = i + 1) dut.u_dmem.ram[i] = 32'h0;
        if (has_prog) begin
            $readmemh(f_prog, dut.u_imem.ram);
            $readmemh(f_prog, dut.u_dmem.ram);
        end else
            $display("WARNING: no +program given");
        if (has_input)
            $readmemh(f_input, dut.u_dmem.ram, 32'h4000);
    end

    // ---------------- reset and fault injection (ce at negedge only) -------
    integer cycle = 0;
    integer sctr [0:3];
    integer c;
    initial begin
        ce = {NCORES{1'b1}};
        for (i = 0; i < 4; i = i + 1) sctr[i] = 0;
        repeat (5) @(posedge clk);
        @(negedge clk) rst = 0;
    end
    always @(posedge clk) if (!rst) cycle <= cycle + 1;

    always @(negedge clk) begin
        if (!rst) begin
            for (c = 0; c < NCORES; c = c + 1) begin
                sctr[c] = (sctr[c] + 1 >= slow_d[c]) ? 0 : sctr[c] + 1;
                if (kill_at[c] >= 0 && cycle >= kill_at[c])
                    ce[c] <= 1'b0;                               // crash: for ever
                else
                    ce[c] <= (slow_d[c] <= 1) ? 1'b1 : (sctr[c] == 0);
            end
        end
    end

    // ---------------- SDC injection (SPEC_EXT 7; SIMULATION ONLY) ---------
    // One shadow ALU per core recomputes the ALU result from the same
    // inputs. For the chosen core, when a deterministic hash of (operands,
    // opsel, seed) mod 1000 is below sdc_rate, a force on the real ALU output
    // gives shadow ^ (1 << sdc_bit). Else the force is released. The core
    // RTL does not change. The force is re-applied on each change of the
    // shadow value (Icarus has no force with a changing right side).
    integer sdc_core, sdc_rate, sdc_bit, sdc_seed, trap_is_crash;
    integer sdc_flips;          // enabled core cycles with an active flip
    integer trap_crashes;
    initial begin
        if (!$value$plusargs("sdc_core=%d", sdc_core)) sdc_core = -1;
        if (!$value$plusargs("sdc_rate=%d", sdc_rate)) sdc_rate = 0;
        if (!$value$plusargs("sdc_bit=%d", sdc_bit)) sdc_bit = 0;
        if (!$value$plusargs("sdc_seed=%d", sdc_seed)) sdc_seed = 1;
        if (!$value$plusargs("trap_is_crash=%d", trap_is_crash)) trap_is_crash = 0;
        sdc_flips = 0; trap_crashes = 0;
    end

    function [31:0] sdc_hash(input [31:0] x, input [31:0] y, input [2:0] op, input [31:0] sd);
        reg [31:0] h;
        begin
            h = x ^ (y * 32'h9E37_79B1) ^ ({29'd0, op} * 32'h85EB_CA6B) ^ (sd * 32'hC2B2_AE35);
            h = h ^ (h >> 16);
            h = h * 32'h7FEB_352D;
            h = h ^ (h >> 15);
            h = h * 32'h846C_A68B;
            h = h ^ (h >> 16);
            sdc_hash = h;
        end
    endfunction

    wire [NCORES-1:0] sdc_on;
    genvar gc;
    generate for (gc = 0; gc < NCORES; gc = gc + 1) begin : g_sdc
        wire [31:0] shadow;
        alu u_shadow (
            .i_opsel   (dut.g_core[gc].u_hart.alu.i_opsel),
            .i_sub     (dut.g_core[gc].u_hart.alu.i_sub),
            .i_unsigned(dut.g_core[gc].u_hart.alu.i_unsigned),
            .i_arith   (dut.g_core[gc].u_hart.alu.i_arith),
            .i_op1     (dut.g_core[gc].u_hart.alu.i_op1),
            .i_op2     (dut.g_core[gc].u_hart.alu.i_op2),
            .o_result  (shadow),
            .o_eq      (),
            .o_slt     ()
        );
        wire [31:0] hv = sdc_hash(dut.g_core[gc].u_hart.alu.i_op1,
                                  dut.g_core[gc].u_hart.alu.i_op2,
                                  dut.g_core[gc].u_hart.alu.i_opsel, sdc_seed);
        wire cond = (sdc_core == gc) && (sdc_rate > 0) && ((hv % 1000) < sdc_rate);
        assign sdc_on[gc] = cond;
        always @(cond or shadow) begin
            if (cond)
                force dut.g_core[gc].u_hart.alu.o_result = shadow ^ (32'd1 << sdc_bit);
            else
                release dut.g_core[gc].u_hart.alu.o_result;
        end
    end endgenerate

    // ---------------- retire monitoring ----------------
    integer retired [0:3];
    reg [3:0] halted;
    reg       trapped;
    integer   trap_core;
    reg [31:0] trap_pc, trap_inst;
    integer   wild_d = 0, wild_i = 0;
    initial begin
        for (i = 0; i < 4; i = i + 1) retired[i] = 0;
        halted = 4'b0; trapped = 0; trap_core = -1;
    end

    always @(posedge clk) begin
        if (!rst) begin
            for (c = 0; c < NCORES; c = c + 1) begin
                // A retire happens on a core clock edge, i.e. when ce[c] = 1.
                if (ce[c] && rv[c]) begin
                    retired[c] = retired[c] + 1;
                    if (rtrap[c] && trap_is_crash != 0) begin
                        // SPEC_EXT 7: stop the core; the run continues.
                        if (!(kill_at[c] >= 0 && kill_at[c] <= cycle)) begin
                            kill_at[c] = cycle;
                            trap_crashes = trap_crashes + 1;
                            $display("TRAPCRASH core=%0d pc=%08h inst=%08h cycle=%0d",
                                     c, rpc[32*c +: 32], rinst[32*c +: 32], cycle);
                        end
                    end else if (rtrap[c] && !trapped) begin
                        trapped   = 1;
                        trap_core = c;
                        trap_pc   = rpc[32*c +: 32];
                        trap_inst = rinst[32*c +: 32];
                    end
                    if (rhalt[c]) halted[c] = 1'b1;
                end
            end
            for (c = 0; c < NCORES; c = c + 1)
                if (ce[c] && sdc_on[c]) sdc_flips = sdc_flips + 1;
            if (dut.u_dmem.o_wild) wild_d = wild_d + 1;
            if (dut.u_imem.o_wild) wild_i = wild_i + 1;
            if (trace && dut.u_sched.i_req)
                $display("MMIO t=%0d core=%0d %s off=%02h wdata=%08h rdata=%08h",
                         cycle, dut.u_sched.i_core, dut.u_sched.i_wen ? "W" : "R",
                         dut.u_sched.i_addr, dut.u_sched.i_wdata, dut.u_sched.o_rdata);
        end
    end

    // ---------------- end of run ----------------
    reg [8*8-1:0] status;
    integer live_ok;
    integer pb, nk, nv, k, nprev;
    integer hang_grace, done_at;
    initial begin
        done_at = -1;
        if (!$value$plusargs("hang_grace=%d", hang_grace)) hang_grace = 100000;
    end
    initial begin
        @(negedge rst);
        forever begin
            @(posedge clk); #1;
            live_ok = 1;
            for (c = 0; c < NCORES; c = c + 1)
                if (!(kill_at[c] >= 0 && cycle >= kill_at[c]) && !halted[c]) live_ok = 0;
            if (job_done && done_at < 0) done_at = cycle;
            if (trapped) begin
                status = "TRAP"; finish_run;
            end else if (job_done && live_ok) begin
                status = "PASS"; finish_run;
            end else if (job_done && hang_grace >= 0 && done_at >= 0 &&
                         cycle >= done_at + hang_grace) begin
                // SPEC_EXT 9: an SDC can hang a core. The job is done; a
                // live core did not halt within hang_grace cycles.
                status = "HUNG"; finish_run;
            end else if (cycle >= maxcycles) begin
                status = "TIMEOUT"; finish_run;
            end
        end
    end

    function [31:0] w4(input [127:0] v, input integer k);
        w4 = v[32*k +: 32];
    endfunction

    task finish_run;
        begin
            if (has_out) begin
                fd = $fopen(f_out, "w");
                for (i = 32'h8000; i < 32'h10000; i = i + 1)
                    $fwrite(fd, "%08x\n", dut.u_dmem.ram[i]);
                $fclose(fd);
            end
            if (trapped)
                $display("TRAP core=%0d pc=%08h inst=%08h", trap_core, trap_pc, trap_inst);
            $write("RESULT status=%0s cycles=%0d job_done=%0d end_cycle=%0d lease=%0d ncores=%0d",
                   status, cycle, job_done, dut.u_sched.o_end_cycle, lease_cfg, NCORES);
            $write(" lat=%0d intv=%0d", MEM_LATENCY, MEM_INTERVAL);
            for (c = 0; c < 4; c = c + 1)
                $write(" grants%0d=%0d", c, w4(dut.u_sched.o_cnt_grants, c));
            for (c = 0; c < 4; c = c + 1)
                $write(" steals%0d=%0d", c, w4(dut.u_sched.o_cnt_steals, c));
            for (c = 0; c < 4; c = c + 1)
                $write(" done_ok%0d=%0d", c, w4(dut.u_sched.o_cnt_done_ok, c));
            for (c = 0; c < 4; c = c + 1)
                $write(" done_stale%0d=%0d", c, w4(dut.u_sched.o_cnt_done_stale, c));
            $write(" start_cycle=%0d", dut.u_sched.o_start_cycle);
            $write(" expiries=%0d false_susp=%0d abandons=%0d",
                   dut.u_sched.o_cnt_expiries, dut.u_sched.o_cnt_false_susp,
                   dut.u_sched.o_cnt_abandons);
            for (c = 0; c < 4; c = c + 1)
                $write(" ph_cycle%0d=%0d", c, w4(dut.u_sched.o_ph_cycle, c));
            for (c = 0; c < NCORES; c = c + 1)
                $write(" retired%0d=%0d", c, retired[c]);
            for (c = 0; c < NCORES; c = c + 1)
                $write(" halted%0d=%0d", c, halted[c]);
            for (c = 0; c < NCORES; c = c + 1)
                $write(" kill%0d=%0d slow%0d=%0d", c, kill_at[c], c, slow_d[c]);
            $write(" wild_d=%0d wild_i=%0d", wild_d, wild_i);
            for (c = 0; c < NCORES; c = c + 1)
                $write(" ddrops%0d=%0d", c, dut.u_dmem.o_drops[32*c +: 32]);
            // Extension fields (SPEC_EXT 5, 7).
            $write(" vpol=%0d fence_en=%0d sample_s=%0d q=%0d steal_en=%0d",
                   VPOL, FENCE_EN, SAMPLE_S, Q, STEAL_EN);
            $write(" vgrants=%0d vote_grants=%0d verified=%0d mismatches=%0d votes=%0d",
                   dut.u_sched.o_cnt_vgrants, dut.u_sched.o_cnt_vote_grants,
                   dut.u_sched.o_cnt_verified, dut.u_sched.o_cnt_mismatch,
                   dut.u_sched.o_cnt_votes);
            $write(" outv_comm=%0d outv_ver=%0d unresolved=%0d recommits=%0d vexpiries=%0d",
                   dut.u_sched.o_cnt_outv_comm, dut.u_sched.o_cnt_outv_ver,
                   dut.u_sched.o_cnt_unresolved, dut.u_sched.o_cnt_recommit,
                   dut.u_sched.o_cnt_vexpiries);
            for (c = 0; c < 4; c = c + 1)
                $write(" fence%0d=%0d", c, w4(dut.u_sched.o_cnt_fence, c));
            for (c = 0; c < 4; c = c + 1)
                $write(" strikes%0d=%0d", c, dut.u_sched.o_strikes[4*c +: 4]);
            for (c = 0; c < 4; c = c + 1)
                $write(" quar%0d=%0d", c, dut.u_sched.o_quarantined[c]);
            // Coverage per phase: verified tasks / tasks (SPEC_EXT 8, X1, X2).
            pb = 0; nprev = 1;
            for (k = 0; k < 4; k = k + 1) begin
                nk = (nprev == 0) ? 0 : dut.u_sched.cfg_n[k];
                nprev = nk;
                nv = 0;
                for (i = 0; i < 64; i = i + 1)
                    if (i >= pb && i < pb + nk && dut.u_sched.o_verified[i]) nv = nv + 1;
                $write(" ntasks_ph%0d=%0d verified_ph%0d=%0d", k, nk, k, nv);
                pb = pb + nk;
            end
            $write(" sdc_core=%0d sdc_rate=%0d sdc_bit=%0d sdc_seed=%0d sdc_flips=%0d",
                   sdc_core, sdc_rate, sdc_bit, sdc_seed, sdc_flips);
            $write(" trap_is_crash=%0d trap_crashes=%0d hang_grace=%0d", trap_is_crash, trap_crashes,
                   hang_grace);
            $write("\n");
            $finish;
        end
    endtask
endmodule

`default_nettype wire
