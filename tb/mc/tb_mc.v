`timescale 1ns/1ps
`default_nettype none

// tb_mc: system testbench for mc_top (4 cores + memsys + scheduler).
//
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
module tb_mc;
    parameter NCORES        = 4;
    parameter MEM_LATENCY   = 4;
    parameter MEM_INTERVAL  = 1;
    parameter LEASE_DEFAULT = 20000;

    reg clk = 0;
    always #5 clk = ~clk;
    reg rst = 1;

    reg  [NCORES-1:0] ce;
    reg  [31:0]       lease_cfg;
    wire              job_done;
    wire [NCORES-1:0] rv, rhalt, rtrap;
    wire [32*NCORES-1:0] rpc, rinst;

    mc_top #(
        .NCORES(NCORES), .MEM_LATENCY(MEM_LATENCY), .MEM_INTERVAL(MEM_INTERVAL),
        .LEASE_DEFAULT(LEASE_DEFAULT)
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

    // ---------------- SDC injection (RESERVED; not used in tier 1) ---------
    // A later work package adds silent-data-corruption injection here:
    //   - a shadow ALU (rtl/core/alu.v) fed from the inputs of
    //     dut.g_core[SDC_CORE].u_hart.alu;
    //   - when the chosen condition holds, `force` the real ALU output
    //     dut.g_core[SDC_CORE].u_hart.alu.o_result = shadow ^ (1 << SDC_BIT);
    //     otherwise `release` it.
    // The skeleton below compiles with -DSDC_INJECT but is UNTESTED.
`ifdef SDC_INJECT
    parameter SDC_CORE = 0;
    parameter SDC_BIT  = 0;
    wire [31:0] sdc_shadow;
    wire        sdc_cond = 1'b0;     // TODO: injection condition
    alu u_sdc_shadow (
        .i_opsel   (dut.g_core[SDC_CORE].u_hart.alu.i_opsel),
        .i_sub     (dut.g_core[SDC_CORE].u_hart.alu.i_sub),
        .i_unsigned(dut.g_core[SDC_CORE].u_hart.alu.i_unsigned),
        .i_arith   (dut.g_core[SDC_CORE].u_hart.alu.i_arith),
        .i_op1     (dut.g_core[SDC_CORE].u_hart.alu.i_op1),
        .i_op2     (dut.g_core[SDC_CORE].u_hart.alu.i_op2),
        .o_result  (sdc_shadow),
        .o_eq      (),
        .o_slt     ()
    );
    always @(sdc_cond or sdc_shadow) begin
        if (sdc_cond)
            force dut.g_core[SDC_CORE].u_hart.alu.o_result = sdc_shadow ^ (32'd1 << SDC_BIT);
        else
            release dut.g_core[SDC_CORE].u_hart.alu.o_result;
    end
`endif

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
                    if (rtrap[c] && !trapped) begin
                        trapped   = 1;
                        trap_core = c;
                        trap_pc   = rpc[32*c +: 32];
                        trap_inst = rinst[32*c +: 32];
                    end
                    if (rhalt[c]) halted[c] = 1'b1;
                end
            end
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
    initial begin
        @(negedge rst);
        forever begin
            @(posedge clk); #1;
            live_ok = 1;
            for (c = 0; c < NCORES; c = c + 1)
                if (!(kill_at[c] >= 0 && cycle >= kill_at[c]) && !halted[c]) live_ok = 0;
            if (trapped) begin
                status = "TRAP"; finish_run;
            end else if (job_done && live_ok) begin
                status = "PASS"; finish_run;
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
            $write("\n");
            $finish;
        end
    endtask
endmodule

`default_nettype wire
