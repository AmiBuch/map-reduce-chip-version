`timescale 1ns / 1ps
// WP-CORE directed testbench for the D-cache uncached alias (SPEC section 4).
//
// - Instruction memory: course memory model, program from +prog=<file>.
// - Data memory: course memory model, 256 KB. The port address is decoded
//   with addr[17:0] only, so bit 31 has no effect (0x8000_0000 + a == a).
//   Every word is preset to 0xD000_0000 | <byte address>.
// - Backdoor: a store accepted at RAM address 0x3FF00 with data T changes the
//   RAM word at byte address T to 0xBD00_0000 | T[15:0] at once. The store
//   itself also writes 0x3FF00 normally.
// - Monitors: port protocol, count of bit-31 reads and writes, "no cache line
//   ever holds a bit-31 tag", and "the cache arrays do not change while the
//   D-cache handles an uncached request".
// - At the end it prints one RESULT line and dumps RAM bytes 0..0x7FFF to
//   +dump=<file> (default dmem_dump.mem).
module uc_tb #(
    parameter MEM_LATENCY = 4,
    parameter MEM_INTERVAL = 2,
    parameter UNCACHED_EN = 1
) ();
    reg clk, rst;
    reg [1023:0] prog_file, dump_file;

    wire [31:0] imem_rdata, dmem_rdata, imem_raddr, dmem_addr, dmem_wdata;
    wire        dmem_ren, dmem_wen;
    wire [ 3:0] dmem_mask;
    wire        valid, trap, halt;
    wire [31:0] inst, pc;
    wire [ 4:0] rd_waddr;
    wire [31:0] rd_wdata;

    wire imem_ready, imem_ren, imem_valid;
    memory #(.SIZE(4096), .LATENCY(MEM_LATENCY), .INTERVAL(MEM_INTERVAL)) imem (
        .i_clk(clk), .i_rst(rst), .o_ready(imem_ready), .i_addr(imem_raddr),
        .i_ren(imem_ren), .i_wen(1'b0), .i_mask(4'b1111), .i_wdata(32'h0),
        .o_valid(imem_valid), .o_rdata(imem_rdata), .o_addr(), .o_wdone()
    );

    // Decode ignores bit 31 (and all bits above 17), as the SPEC memsys does.
    wire [31:0] dmem_ram_addr = {14'b0, dmem_addr[17:0]};
    wire dmem_ready, dmem_valid;
    memory #(.SIZE(262144), .LATENCY(MEM_LATENCY), .INTERVAL(MEM_INTERVAL)) dmem (
        .i_clk(clk), .i_rst(rst), .o_ready(dmem_ready), .i_addr(dmem_ram_addr),
        .i_ren(dmem_ren), .i_wen(dmem_wen), .i_mask(dmem_mask), .i_wdata(dmem_wdata),
        .o_valid(dmem_valid), .o_rdata(dmem_rdata), .o_addr(), .o_wdone()
    );

    hart #(.RESET_ADDR(32'h0), .UNCACHED_EN(UNCACHED_EN)) dut (
        .i_clk(clk), .i_rst(rst),
        .i_imem_ready(imem_ready), .o_imem_raddr(imem_raddr), .o_imem_ren(imem_ren),
        .i_imem_valid(imem_valid), .i_imem_rdata(imem_rdata),
        .i_dmem_ready(dmem_ready), .o_dmem_addr(dmem_addr), .o_dmem_ren(dmem_ren),
        .o_dmem_wen(dmem_wen), .o_dmem_wdata(dmem_wdata), .o_dmem_mask(dmem_mask),
        .i_dmem_valid(dmem_valid), .i_dmem_rdata(dmem_rdata),
        .o_retire_valid(valid), .o_retire_inst(inst), .o_retire_trap(trap),
        .o_retire_halt(halt), .o_retire_rs1_raddr(), .o_retire_rs1_rdata(),
        .o_retire_rs2_raddr(), .o_retire_rs2_rdata(), .o_retire_rd_waddr(rd_waddr),
        .o_retire_rd_wdata(rd_wdata), .o_retire_dmem_addr(), .o_retire_dmem_ren(),
        .o_retire_dmem_wen(), .o_retire_dmem_mask(), .o_retire_dmem_wdata(),
        .o_retire_dmem_rdata(), .o_retire_pc(pc), .o_retire_next_pc()
    );

    // ---------------- register shadow (from the retire interface) ----------
    reg [31:0] regs [0:31];
    integer i;
    always @(posedge clk)
        if (!rst && valid && rd_waddr != 0)
            regs[rd_waddr] <= rd_wdata;

    // ---------------- port monitors ----------------------------------------
    integer uc_reads, uc_writes, c_reads, c_writes, errors;
    always @(posedge clk) begin
        if (!rst) begin
            if (dmem_ren && dmem_wen) begin
                $display("ERROR: dmem ren and wen in the same cycle at %0t", $time);
                errors = errors + 1;
            end
            if ((dmem_ren || dmem_wen) && !dmem_ready) begin
                $display("ERROR: dmem request while not ready at %0t", $time);
                errors = errors + 1;
            end
            if (dmem_ren && dmem_ready) begin
                if (dmem_addr[31]) begin
                    uc_reads = uc_reads + 1;
                    $display("PORT uc-read  %08h", dmem_addr);
                end else
                    c_reads = c_reads + 1;
            end
            if (dmem_wen && dmem_ready) begin
                if (dmem_addr[31]) begin
                    uc_writes = uc_writes + 1;
                    $display("PORT uc-write %08h <= %08h", dmem_addr, dmem_wdata);
                end else
                    c_writes = c_writes + 1;
                if (dmem_addr[17:0] == 18'h3FF00) begin
                    // Backdoor change of one RAM word.
                    {dmem.mem[dmem_wdata[17:0] + 3], dmem.mem[dmem_wdata[17:0] + 2],
                     dmem.mem[dmem_wdata[17:0] + 1], dmem.mem[dmem_wdata[17:0] + 0]}
                        <= 32'hBD000000 | {16'b0, dmem_wdata[15:0]};
                    $display("BACKDOOR mem[%05h] <= %08h", dmem_wdata[17:0],
                             32'hBD000000 | {16'b0, dmem_wdata[15:0]});
                end
            end
        end
    end

    // ---------------- cache-array invariants -------------------------------
    // Checksum of all D-cache state: data, tags, valid and NMRU.
    function [31:0] cache_sum;
        input dummy;
        integer s, w;
        reg [31:0] acc;
        begin
            acc = 32'h0;
            for (s = 0; s < 32; s = s + 1) begin
                for (w = 0; w < 4; w = w + 1) begin
                    acc = {acc[30:0], acc[31]} ^ dut.dcache.datas0[s][w];
                    acc = {acc[30:0], acc[31]} ^ dut.dcache.datas1[s][w];
                end
                acc = {acc[30:0], acc[31]} ^ {9'b0, dut.dcache.tags0[s]};
                acc = {acc[30:0], acc[31]} ^ {9'b0, dut.dcache.tags1[s]};
                acc = {acc[30:0], acc[31]} ^ {29'b0, dut.dcache.nmru[s],
                       dut.dcache.valid[1][s], dut.dcache.valid[0][s]};
            end
            cache_sum = acc;
        end
    endfunction

    // The D-cache handles an uncached request in this cycle.
    wire uc_active = (dut.dcache.uc && (dut.dcache.i_req_ren || dut.dcache.i_req_wen)) ||
                     (dut.dcache.state == 2'd3) ||
                     (dut.dcache.state == 2'd2 && dut.dcache.uc);
    reg        prev_active;
    reg [31:0] prev_sum, now_sum;
    integer s2;
    always @(negedge clk) begin
        if (rst) begin
            prev_active = 1'b0;
        end else begin
            now_sum = cache_sum(1'b0);
            if (prev_active && now_sum !== prev_sum) begin
                $display("ERROR: D-cache arrays changed during an uncached request at %0t", $time);
                errors = errors + 1;
            end
            for (s2 = 0; s2 < 32; s2 = s2 + 1) begin
                if ((dut.dcache.valid[0][s2] && dut.dcache.tags0[s2][22]) ||
                    (dut.dcache.valid[1][s2] && dut.dcache.tags1[s2][22])) begin
                    $display("ERROR: a cache line holds a bit-31 tag (set %0d) at %0t", s2, $time);
                    errors = errors + 1;
                end
            end
            prev_active = uc_active;
            prev_sum = now_sum;
        end
    end

    // ---------------- coverage (cycles in each uncached corner case) -------
    integer cov_st_full, cov_ld_drain, cov_ld_notready, cov_ld_wait;
    always @(posedge clk) begin
        if (!rst) begin
            // Uncached store waits in MEM_WRITE because the write FIFO is full.
            if (dut.dcache.state == 2'd2 && dut.dcache.uc)
                cov_st_full = cov_st_full + 1;
            // Uncached load waits for older stores to drain.
            if (dut.dcache.uc && dut.dcache.o_busy && dut.dcache.has_pending &&
                (dut.dcache.state == 2'd3 || (dut.dcache.state == 2'd0 && dut.dcache.uc_load)))
                cov_ld_drain = cov_ld_drain + 1;
            // Uncached load waits because the port is not ready.
            if (dut.dcache.state == 2'd3 && !dut.dcache.uc_issued &&
                !dut.dcache.has_pending && !dut.dcache.port_ready)
                cov_ld_notready = cov_ld_notready + 1;
            // Uncached load waits for its response.
            if (dut.dcache.state == 2'd3 && dut.dcache.uc_issued)
                cov_ld_wait = cov_ld_wait + 1;
        end
    end

    // ---------------- run --------------------------------------------------
    integer cycles, run, ninst, k;
    reg trace_en;
    initial begin
        clk = 1; rst = 0;
        uc_reads = 0; uc_writes = 0; c_reads = 0; c_writes = 0; errors = 0;
        cov_st_full = 0; cov_ld_drain = 0; cov_ld_notready = 0; cov_ld_wait = 0;
        for (i = 0; i < 32; i = i + 1) regs[i] = 32'h0;
        if (!$value$plusargs("prog=%s", prog_file)) prog_file = "program.mem";
        if (!$value$plusargs("dump=%s", dump_file)) dump_file = "dmem_dump.mem";
        trace_en = $test$plusargs("trace");
        $readmemh(prog_file, imem.mem);
        for (k = 0; k < 262144; k = k + 4)
            {dmem.mem[k + 3], dmem.mem[k + 2], dmem.mem[k + 1], dmem.mem[k]} = 32'hD0000000 | k;

        @(negedge clk); rst = 1;
        @(negedge clk);
        @(negedge clk);
        @(negedge clk); rst = 0;
        cycles = 0; run = 1; ninst = 0;
        while (run) begin
            @(posedge clk);
            cycles = cycles + 1;
            if (valid) begin
                ninst = ninst + 1;
                if (trace_en)
                    $display("TRACE [%08h] %08h w[%0d]=%08h", pc, inst, rd_waddr, rd_wdata);
                if (trap) begin
                    $display("ERROR: trap at pc %08h", pc);
                    errors = errors + 1;
                end
                if (halt) run = 0;
            end
            if (cycles > 40000) begin
                $display("ERROR: no halt after 40000 cycles");
                errors = errors + 1;
                run = 0;
            end
        end
        // Let the write FIFO and the memory pipeline drain.
        repeat (200) @(posedge clk);
        $writememh(dump_file, dmem.mem, 0, 32'h7FFF);
        $display("RESULT a0=%08h gp=%08h cycles=%0d insts=%0d uc_reads=%0d uc_writes=%0d c_reads=%0d c_writes=%0d errors=%0d",
                 regs[10], regs[3], cycles, ninst, uc_reads, uc_writes, c_reads, c_writes, errors);
        $display("COVER st_fifo_full=%0d ld_drain=%0d ld_port_notready=%0d ld_wait_resp=%0d",
                 cov_st_full, cov_ld_drain, cov_ld_notready, cov_ld_wait);
        $finish;
    end

    always #5 clk = ~clk;
endmodule
