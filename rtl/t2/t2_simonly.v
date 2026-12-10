`default_nettype none

// SIMULATION-ONLY. t2_clkgate: clock gate of one queue unit (tile crash).
module t2_clkgate (
    input  wire i_clk,
    input  wire i_ce,
    output wire o_gclk
);
    assign o_gclk = i_clk & i_ce;
endmodule

`default_nettype wire
