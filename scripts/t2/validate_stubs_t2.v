`default_nettype none
// Validator-only stubs for the simulation-only modules (rtl/t2/t2_simonly.v
// and rtl/mc/mc_simonly.v). Same ports; never simulated.
module t2_clkgate (
    input  wire i_clk,
    input  wire i_ce,
    output wire o_gclk
);
    assign o_gclk = i_clk & i_ce;
endmodule
`default_nettype wire
