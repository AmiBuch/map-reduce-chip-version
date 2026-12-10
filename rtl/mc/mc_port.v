`default_nettype none

// mc_port: per-core port adapter; FIFOs keep ready off the ren/wen path.
module mc_port (
    input  wire        i_clk,
    input  wire        i_rst,
    input  wire        i_ce,
    // Core side (Project 7 interface)
    output wire        o_ready,
    input  wire [31:0] i_addr,
    input  wire        i_ren,
    input  wire        i_wen,
    input  wire [31:0] i_wdata,
    input  wire [ 3:0] i_mask,
    output wire        o_valid,
    output wire [31:0] o_rdata,
    // Arbiter side
    output wire        o_req_valid,
    output wire [31:0] o_req_addr,
    output wire        o_req_wen,
    output wire [31:0] o_req_wdata,
    output wire [ 3:0] o_req_mask,
    input  wire        i_req_pop,
    // Read response
    input  wire        i_rsp_push,
    input  wire [31:0] i_rsp_data,
    // Dropped responses (sim statistic)
    output wire [31:0] o_drops
);
    // Request FIFO (depth 2)
    reg [31:0] q_addr  [0:1];
    reg        q_wen   [0:1];
    reg [31:0] q_wdata [0:1];
    reg [ 3:0] q_mask  [0:1];
    reg        q_head;
    reg        q_tail;
    reg [ 1:0] q_count;

    assign o_ready = (q_count != 2'd2);

    wire q_push = i_ce && o_ready && (i_ren || i_wen);
    wire q_pop  = i_req_pop && (q_count != 2'd0);

    always @(posedge i_clk) begin
        if (i_rst) begin
            q_head  <= 1'b0;
            q_tail  <= 1'b0;
            q_count <= 2'd0;
        end else begin
            if (q_push) begin
                q_addr [q_tail] <= i_addr;
                q_wen  [q_tail] <= i_wen;
                q_wdata[q_tail] <= i_wdata;
                q_mask [q_tail] <= i_mask;
                q_tail <= ~q_tail;
            end
            if (q_pop)
                q_head <= ~q_head;
            case ({q_push, q_pop})
                2'b10:   q_count <= q_count + 2'd1;
                2'b01:   q_count <= q_count - 2'd1;
                default: q_count <= q_count;
            endcase
        end
    end

    assign o_req_valid = (q_count != 2'd0);
    assign o_req_addr  = q_addr [q_head];
    assign o_req_wen   = q_wen  [q_head];
    assign o_req_wdata = q_wdata[q_head];
    assign o_req_mask  = q_mask [q_head];

    // Response FIFO (depth 8)
    reg [31:0] r_data [0:7];
    reg [ 2:0] r_head;
    reg [ 2:0] r_tail;
    reg [ 3:0] r_count;
    reg [31:0] drops;

    wire r_pop  = i_ce && (r_count != 4'd0);
    wire r_full = (r_count == 4'd8);
    wire r_push = i_rsp_push && (!r_full || r_pop);
    wire r_drop = i_rsp_push && r_full && !r_pop;

    always @(posedge i_clk) begin
        if (i_rst) begin
            r_head  <= 3'd0;
            r_tail  <= 3'd0;
            r_count <= 4'd0;
            drops   <= 32'd0;
        end else begin
            if (r_push) begin
                r_data[r_tail] <= i_rsp_data;
                r_tail <= r_tail + 3'd1;
            end
            if (r_pop)
                r_head <= r_head + 3'd1;
            case ({r_push, r_pop})
                2'b10:   r_count <= r_count + 4'd1;
                2'b01:   r_count <= r_count - 4'd1;
                default: r_count <= r_count;
            endcase
            if (r_drop)
                drops <= drops + 32'd1;
        end
    end

    assign o_valid = (r_count != 4'd0);
    assign o_rdata = r_data[r_head];
    assign o_drops = drops;
endmodule

`default_nettype wire
