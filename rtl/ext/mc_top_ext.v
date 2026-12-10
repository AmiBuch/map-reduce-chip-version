`default_nettype none

// mc_top_ext: UNFINISHED, UNVERIFIED. mc_top with mc_sched_ext, which drives the store-hook allow.
module mc_top_ext #(
    parameter NCORES        = 4,
    parameter MEM_LATENCY   = 4,
    parameter MEM_INTERVAL  = 1,
    // Reference only; the lease length comes from i_lease_cfg
    parameter LEASE_DEFAULT = 32'd20000,
    // Extension parameters
    parameter VPOL          = 0,
    parameter FENCE_EN      = 0,
    parameter SAMPLE_S      = 0,
    parameter Q             = 2,
    parameter STEAL_EN      = 1
) (
    input  wire                 i_clk,
    input  wire                 i_rst,
    // Sim-only fault injection: per-core clock enable (keep all ones during reset)
    input  wire [NCORES-1:0]    i_ce,
    // Lease length in cycles, static during a run
    input  wire [31:0]          i_lease_cfg,
    output wire                 o_job_done,
    // Per-core retire information
    output wire [NCORES-1:0]    o_retire_valid,
    output wire [NCORES-1:0]    o_retire_halt,
    output wire [NCORES-1:0]    o_retire_trap,
    output wire [(NCORES << 5)-1:0] o_retire_pc,
    output wire [(NCORES << 5)-1:0] o_retire_inst
);
    // I-side wires
    wire [NCORES-1:0]        i_ready, i_ren, i_valid;
    wire [(NCORES << 5)-1:0] i_addr, i_rdata;

    // D-side wires
    wire [NCORES-1:0]        d_ready, d_ren, d_wen, d_valid;
    wire [(NCORES << 5)-1:0] d_addr, d_wdata, d_rdata;
    wire [(NCORES << 2)-1:0] d_mask;

    // Cores
    genvar c;
    generate for (c = 0; c < NCORES; c = c + 1) begin : g_core
        wire gclk;
        // Sim-only clock gate
        mc_clkgate u_gate (.i_clk(i_clk), .i_ce(i_ce[c]), .o_gclk(gclk));

        hart #(
            .RESET_ADDR (32'h0000_0000),
            .UNCACHED_EN(1)
        ) u_hart (
            .i_clk             (gclk),
            .i_rst             (i_rst),
            .i_imem_ready      (i_ready[c]),
            .o_imem_raddr      (i_addr[(c << 5) +: 32]),
            .o_imem_ren        (i_ren[c]),
            .i_imem_valid      (i_valid[c]),
            .i_imem_rdata      (i_rdata[(c << 5) +: 32]),
            .i_dmem_ready      (d_ready[c]),
            .o_dmem_addr       (d_addr[(c << 5) +: 32]),
            .o_dmem_ren        (d_ren[c]),
            .o_dmem_wen        (d_wen[c]),
            .o_dmem_wdata      (d_wdata[(c << 5) +: 32]),
            .o_dmem_mask       (d_mask[(c << 2) +: 4]),
            .i_dmem_valid      (d_valid[c]),
            .i_dmem_rdata      (d_rdata[(c << 5) +: 32]),
            .o_retire_valid    (o_retire_valid[c]),
            .o_retire_inst     (o_retire_inst[(c << 5) +: 32]),
            .o_retire_trap     (o_retire_trap[c]),
            .o_retire_halt     (o_retire_halt[c]),
            .o_retire_rs1_raddr(),
            .o_retire_rs2_raddr(),
            .o_retire_rs1_rdata(),
            .o_retire_rs2_rdata(),
            .o_retire_rd_waddr (),
            .o_retire_rd_wdata (),
            .o_retire_dmem_addr(),
            .o_retire_dmem_mask(),
            .o_retire_dmem_ren (),
            .o_retire_dmem_wen (),
            .o_retire_dmem_rdata(),
            .o_retire_dmem_wdata(),
            .o_retire_pc       (o_retire_pc[(c << 5) +: 32]),
            .o_retire_next_pc  ()
        );
    end endgenerate

    // I-side memsys (read only, 32 KB, no MMIO)
    mc_memsys #(
        .NCORES      (NCORES),
        .ABITS       (13),
        .MEM_LATENCY (MEM_LATENCY),
        .MEM_INTERVAL(MEM_INTERVAL),
        .HAS_MMIO    (0),
        .SIDE        (1)
    ) u_imem (
        .i_clk       (i_clk),
        .i_rst       (i_rst),
        .i_ce        (i_ce),
        .o_ready     (i_ready),
        .i_addr      (i_addr),
        .i_ren       (i_ren),
        .i_wen       ({NCORES{1'b0}}),
        .i_wdata     ({(NCORES << 5){1'b0}}),
        .i_mask      ({(NCORES << 2){1'b1}}),
        .o_valid     (i_valid),
        .o_rdata     (i_rdata),
        .o_mmio_req  (),
        .o_mmio_wen  (),
        .o_mmio_core (),
        .o_mmio_addr (),
        .o_mmio_wdata(),
        .i_mmio_rdata(32'd0),
        .o_hook_valid(),
        .o_hook_core (),
        .o_hook_addr (),
        .o_hook_wdata(),
        .i_hook_allow(1'b1),
        .o_wild      (),
        .o_drops     (),
        .o_grant     (),
        .o_grant_core()
    );

    // D-side memsys (256 KB + scheduler MMIO)
    wire        mmio_req, mmio_wen;
    wire [ 1:0] mmio_core;
    wire [ 7:0] mmio_addr;
    wire [31:0] mmio_wdata, mmio_rdata;
    wire        hook_valid, hook_allow;
    wire [ 1:0] hook_core;
    wire [31:0] hook_addr, hook_wdata;

    mc_memsys #(
        .NCORES      (NCORES),
        .ABITS       (16),
        .MEM_LATENCY (MEM_LATENCY),
        .MEM_INTERVAL(MEM_INTERVAL),
        .HAS_MMIO    (1),
        .SIDE        (0)
    ) u_dmem (
        .i_clk       (i_clk),
        .i_rst       (i_rst),
        .i_ce        (i_ce),
        .o_ready     (d_ready),
        .i_addr      (d_addr),
        .i_ren       (d_ren),
        .i_wen       (d_wen),
        .i_wdata     (d_wdata),
        .i_mask      (d_mask),
        .o_valid     (d_valid),
        .o_rdata     (d_rdata),
        .o_mmio_req  (mmio_req),
        .o_mmio_wen  (mmio_wen),
        .o_mmio_core (mmio_core),
        .o_mmio_addr (mmio_addr),
        .o_mmio_wdata(mmio_wdata),
        .i_mmio_rdata(mmio_rdata),
        .o_hook_valid(hook_valid),
        .o_hook_core (hook_core),
        .o_hook_addr (hook_addr),
        .o_hook_wdata(hook_wdata),
        .i_hook_allow(hook_allow),
        .o_wild      (),
        .o_drops     (),
        .o_grant     (),
        .o_grant_core()
    );

    // Scheduler
    mc_sched_ext #(
        .VPOL(VPOL), .FENCE_EN(FENCE_EN), .SAMPLE_S(SAMPLE_S), .Q(Q), .STEAL_EN(STEAL_EN)
    ) u_sched (
        .i_clk           (i_clk),
        .i_rst           (i_rst),
        .i_lease_cfg     (i_lease_cfg),
        .i_req           (mmio_req),
        .i_wen           (mmio_wen),
        .i_core          (mmio_core),
        .i_addr          (mmio_addr),
        .i_wdata         (mmio_wdata),
        .o_rdata         (mmio_rdata),
        .i_hook_valid    (hook_valid),
        .i_hook_core     (hook_core),
        .i_hook_addr     (hook_addr),
        .i_hook_wdata    (hook_wdata),
        .o_hook_allow    (hook_allow),
        .o_job_done      (o_job_done),
        .o_started       (),
        .o_phase         (),
        .o_suspect       (),
        .o_now           (),
        .o_cnt_grants    (),
        .o_cnt_steals    (),
        .o_cnt_done_ok   (),
        .o_cnt_done_stale(),
        .o_cnt_expiries  (),
        .o_cnt_false_susp(),
        .o_cnt_abandons  (),
        .o_ph_cycle      (),
        .o_end_cycle     (),
        .o_start_cycle   (),
        // Extension counters (read hierarchically by the testbench)
        .o_cnt_vgrants    (),
        .o_cnt_vote_grants(),
        .o_cnt_verified   (),
        .o_cnt_mismatch   (),
        .o_cnt_votes      (),
        .o_cnt_outv_comm  (),
        .o_cnt_outv_ver   (),
        .o_cnt_unresolved (),
        .o_cnt_recommit   (),
        .o_cnt_vexpiries  (),
        .o_cnt_fence      (),
        .o_strikes        (),
        .o_quarantined    (),
        .o_verified       (),
        .o_disputed       ()
    );
endmodule

`default_nettype wire
