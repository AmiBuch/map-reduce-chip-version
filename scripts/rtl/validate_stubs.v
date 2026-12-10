`default_nettype none
// Validator-only stubs for the simulation-only modules in rtl/mc/mc_simonly.v.
// The course validator rejects $display, so it cannot parse mc_simonly.v.
// These stubs have the same ports so that the validator can resolve the
// instances. They are never simulated.
module mc_clkgate (
    input  wire i_clk,
    input  wire i_ce,
    output wire o_gclk
);
    assign o_gclk = i_clk & i_ce;
endmodule

module mc_wild_mon #(
    parameter SIDE = 0
) (
    input  wire        i_clk,
    input  wire        i_wild,
    input  wire [ 1:0] i_core,
    input  wire [31:0] i_addr
);
endmodule
`default_nettype wire
