`default_nettype none

// mc_memsys: port adapters, round-robin arbiter, word RAM, optional scheduler MMIO (grant order).
module mc_memsys #(
    parameter NCORES       = 4,
    // RAM word index width: 16 -> 256 KB (D-side), 13 -> 32 KB (I-side)
    parameter ABITS        = 16,
    parameter MEM_LATENCY  = 4,
    parameter MEM_INTERVAL = 1,
    parameter HAS_MMIO     = 1,
    // Name printed by the simulation monitor
    parameter SIDE         = 0
) (
    input  wire                   i_clk,
    input  wire                   i_rst,
    input  wire [NCORES-1:0]      i_ce,
    // Core ports, flattened (port p uses bits [p*W +: W])
    output wire [NCORES-1:0]      o_ready,
    input  wire [(NCORES << 5)-1:0]   i_addr,
    input  wire [NCORES-1:0]      i_ren,
    input  wire [NCORES-1:0]      i_wen,
    input  wire [(NCORES << 5)-1:0]   i_wdata,
    input  wire [(NCORES << 2)-1:0]    i_mask,
    output wire [NCORES-1:0]      o_valid,
    output wire [(NCORES << 5)-1:0]   o_rdata,
    // Scheduler MMIO access, in the grant cycle
    output wire                   o_mmio_req,
    output wire                   o_mmio_wen,
    output wire [ 1:0]            o_mmio_core,
    output wire [ 7:0]            o_mmio_addr,
    output wire [31:0]            o_mmio_wdata,
    input  wire [31:0]            i_mmio_rdata,
    // Store hook, in the grant cycle; i_hook_allow gates RAM stores
    output wire                   o_hook_valid,
    output wire [ 1:0]            o_hook_core,
    output wire [31:0]            o_hook_addr,
    output wire [31:0]            o_hook_wdata,
    input  wire                   i_hook_allow,
    // Simulation statistics
    output wire                   o_wild,
    output wire [(NCORES << 5)-1:0]   o_drops,
    output wire                   o_grant,
    output wire [ 1:0]            o_grant_core
);
    localparam RAMW = 1 << ABITS;
    localparam ICW  = 8;  // MEM_INTERVAL <= 256

    // Port adapters
    wire [NCORES-1:0]    req_valid;
    wire [(NCORES << 5)-1:0] req_addr;
    wire [NCORES-1:0]    req_wen;
    wire [(NCORES << 5)-1:0] req_wdata;
    wire [(NCORES << 2)-1:0]  req_mask;
    wire [NCORES-1:0]    gnt;
    wire [NCORES-1:0]    rsp_push;
    wire [31:0]          rsp_data;

    genvar p;
    generate for (p = 0; p < NCORES; p = p + 1) begin : g_port
        mc_port u_port (
            .i_clk      (i_clk),
            .i_rst      (i_rst),
            .i_ce       (i_ce[p]),
            .o_ready    (o_ready[p]),
            .i_addr     (i_addr[(p << 5) +: 32]),
            .i_ren      (i_ren[p]),
            .i_wen      (i_wen[p]),
            .i_wdata    (i_wdata[(p << 5) +: 32]),
            .i_mask     (i_mask[(p << 2) +: 4]),
            .o_valid    (o_valid[p]),
            .o_rdata    (o_rdata[(p << 5) +: 32]),
            .o_req_valid(req_valid[p]),
            .o_req_addr (req_addr[(p << 5) +: 32]),
            .o_req_wen  (req_wen[p]),
            .o_req_wdata(req_wdata[(p << 5) +: 32]),
            .o_req_mask (req_mask[(p << 2) +: 4]),
            .i_req_pop  (gnt[p]),
            .i_rsp_push (rsp_push[p]),
            .i_rsp_data (rsp_data),
            .o_drops    (o_drops[(p << 5) +: 32])
        );
    end endgenerate

    // Initiation interval
    reg  [ICW-1:0] ic;
    wire           can_grant = (ic == {ICW{1'b0}});

    // Round-robin arbiter; rr_mask = ports after the last granted one
    reg  [NCORES-1:0] rr_mask;
    wire [NCORES-1:0] masked   = req_valid & rr_mask;
    wire [NCORES-1:0] pick_m   = masked & (~masked + 1'b1);
    wire [NCORES-1:0] pick_a   = req_valid & (~req_valid + 1'b1);
    wire [NCORES-1:0] pick     = (masked != {NCORES{1'b0}}) ? pick_m : pick_a;
    assign gnt = can_grant ? pick : {NCORES{1'b0}};
    wire any_gnt = (gnt != {NCORES{1'b0}});

    always @(posedge i_clk) begin
        if (i_rst) begin
            rr_mask <= {NCORES{1'b1}};
            ic      <= {ICW{1'b0}};
        end else begin
            if (any_gnt)
                rr_mask <= ~((gnt << 1) - 1'b1);
            if (any_gnt && (MEM_INTERVAL > 1))
                ic <= MEM_INTERVAL - 1;
            else if (!can_grant)
                ic <= ic - 1'b1;
        end
    end

    // One-hot select of the granted request (AND-OR chains)
    wire [31:0] c_addr  [0:NCORES];
    wire [31:0] c_wdata [0:NCORES];
    wire [ 3:0] c_mask  [0:NCORES];
    wire        c_wen   [0:NCORES];
    wire [ 1:0] c_idx   [0:NCORES];
    assign c_addr[0]  = 32'd0;
    assign c_wdata[0] = 32'd0;
    assign c_mask[0]  = 4'd0;
    assign c_wen[0]   = 1'b0;
    assign c_idx[0]   = 2'd0;
    generate for (p = 0; p < NCORES; p = p + 1) begin : g_mux
        wire [1:0] pid = p;
        assign c_addr[p+1]  = c_addr[p]  | ({32{gnt[p]}} & req_addr[(p << 5) +: 32]);
        assign c_wdata[p+1] = c_wdata[p] | ({32{gnt[p]}} & req_wdata[(p << 5) +: 32]);
        assign c_mask[p+1]  = c_mask[p]  | ({4{gnt[p]}}  & req_mask[(p << 2) +: 4]);
        assign c_wen[p+1]   = c_wen[p]   | (gnt[p] & req_wen[p]);
        assign c_idx[p+1]   = c_idx[p]   | ({2{gnt[p]}}  & pid);
    end endgenerate

    wire [31:0] g_addr  = c_addr[NCORES];
    wire [31:0] g_wdata = c_wdata[NCORES];
    wire [ 3:0] g_mask  = c_mask[NCORES];
    wire        g_wen   = c_wen[NCORES];
    wire [ 1:0] g_idx   = c_idx[NCORES];

    // Decode: addr[31:30] == 2'b11 is MMIO, else RAM
    wire is_mmio = (HAS_MMIO != 0) && (g_addr[31:30] == 2'b11);
    wire is_ram  = !is_mmio;
    wire [ABITS-1:0] widx = g_addr[ABITS+1:2];

    assign o_mmio_req   = any_gnt && is_mmio;
    assign o_mmio_wen   = g_wen;
    assign o_mmio_core  = g_idx;
    assign o_mmio_addr  = g_addr[7:0];
    assign o_mmio_wdata = g_wdata;

    assign o_hook_valid = any_gnt && g_wen;
    assign o_hook_core  = g_idx;
    assign o_hook_addr  = g_addr;
    assign o_hook_wdata = g_wdata;

    assign o_wild = any_gnt && is_ram && (g_addr[29:ABITS+2] != 0);

    assign o_grant      = any_gnt;
    assign o_grant_core = g_idx;

    // Word RAM
    reg  [31:0] ram [0:RAMW-1];
    wire [31:0] bm  = {{8{g_mask[3]}}, {8{g_mask[2]}}, {8{g_mask[1]}}, {8{g_mask[0]}}};
    wire [31:0] ram_rd = ram[widx];
    wire        ram_we = any_gnt && is_ram && g_wen && i_hook_allow;

    always @(posedge i_clk) begin
        if (ram_we)
            ram[widx] <= (ram_rd & ~bm) | (g_wdata & bm);
    end

    // Read latency pipeline
    wire              s_v0 = any_gnt && !g_wen;
    wire [NCORES-1:0] s_p0 = gnt;
    wire [31:0]       s_d0 = is_mmio ? i_mmio_rdata : ram_rd;

    generate if (MEM_LATENCY <= 1) begin : g_lat1
        assign rsp_push = {NCORES{s_v0}} & s_p0;
        assign rsp_data = s_d0;
    end else begin : g_latn
        reg              pv [0:MEM_LATENCY-2];
        reg [NCORES-1:0] pp [0:MEM_LATENCY-2];
        reg [31:0]       pd [0:MEM_LATENCY-2];
        genvar s;
        for (s = 0; s < MEM_LATENCY - 1; s = s + 1) begin : g_stage
            always @(posedge i_clk) begin
                if (i_rst)
                    pv[s] <= 1'b0;
                else if (s == 0)
                    pv[s] <= s_v0;
                else
                    pv[s] <= pv[(s == 0) ? 0 : s - 1];
            end
            always @(posedge i_clk) begin
                if (s == 0) begin
                    pp[s] <= s_p0;
                    pd[s] <= s_d0;
                end else begin
                    pp[s] <= pp[(s == 0) ? 0 : s - 1];
                    pd[s] <= pd[(s == 0) ? 0 : s - 1];
                end
            end
        end
        assign rsp_push = {NCORES{pv[MEM_LATENCY-2]}} & pp[MEM_LATENCY-2];
        assign rsp_data = pd[MEM_LATENCY-2];
    end endgenerate

    // Simulation-only checks
    mc_wild_mon #(.SIDE(SIDE)) u_wild_mon (
        .i_clk (i_clk),
        .i_wild(o_wild),
        .i_core(g_idx),
        .i_addr(g_addr)
    );
endmodule

`default_nettype wire
