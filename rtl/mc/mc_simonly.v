`default_nettype none

// SIMULATION-ONLY modules (use $display); not for a hardware build.

// mc_clkgate: fault-injection clock gate; i_ce changes only on the falling edge, so no glitches.
module mc_clkgate (
    input  wire i_clk,
    input  wire i_ce,
    output wire o_gclk
);
    assign o_gclk = i_clk & i_ce;
endmodule

// mc_wild_mon: prints "ERROR: wild address" for a RAM access beyond the RAM size.
module mc_wild_mon #(
    parameter SIDE = 0  // 0 = D-side, 1 = I-side
) (
    input  wire        i_clk,
    input  wire        i_wild,
    input  wire [ 1:0] i_core,
    input  wire [31:0] i_addr
);
    always @(posedge i_clk) begin
        if (i_wild)
            $display("ERROR: wild address %s core=%0d addr=%08h time=%0t",
                     (SIDE == 0) ? "D" : "I", i_core, i_addr, $time);
    end
endmodule

`default_nettype wire
