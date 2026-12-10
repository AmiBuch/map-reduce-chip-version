`default_nettype none

// The arithmetic logic unit (ALU) is responsible for performing the core
// calculations of the processor. It takes two 32-bit operands and outputs
// a 32 bit result based on the selection operation - addition, comparison,
// shift, or logical operation. This ALU is a purely combinational block, so
// you should not attempt to add any registers or pipeline it.
module alu (
    input  wire [ 2:0] i_opsel,

    input  wire        i_sub,

    // When asserted, comparison operations should be treated as unsigned.
    // This is used for branch comparisons and set less than unsigned. For
    // b ranch operations, the ALU result is not used, only the comparison
    // results.
    input  wire        i_unsigned,
    // When asserted, right shifts should be treated as arithmetic instead of
    // logical. This is only used for `i_opsel == 3'b101` (shift right).
    input  wire        i_arith,
    input  wire [31:0] i_op1,
    input  wire [31:0] i_op2,
    output wire [31:0] o_result,

    //Equality result. This is used externally to determine if a branch should be taken.
    output wire        o_eq,

    //Set less than result. This is used externally to determine if a branch should be taken.
    output wire        o_slt
);

    reg [31:0] result;

    wire signed_lt, unsigned_lt;

    assign o_eq = i_op1 == i_op2;

    assign unsigned_lt = i_op1 < i_op2;
    assign signed_lt = (i_op1[31] ^ i_op2[31]) ? i_op1[31] : unsigned_lt;
    assign o_slt = i_unsigned ? unsigned_lt : signed_lt;

    assign o_result = result;

    always@(*)begin
        case(i_opsel)
            //ADD/SUB
            3'b000 : begin
                result = i_sub ? (i_op1 - i_op2) : (i_op1 + i_op2);
            end
            //SLL
            3'b001 : begin
                //shifts selected by the five shift amount bits
                result = i_op2[0] ? {i_op1[30:0], 1'b0} : i_op1;
                result = i_op2[1] ? {result[29:0], 2'b0} : result;
                result = i_op2[2] ? {result[27:0], 4'b0} : result;
                result = i_op2[3] ? {result[23:0], 8'b0} : result;
                result = i_op2[4] ? {result[15:0], 16'b0} : result;
            end
            //SLT
            3'b010, 3'b011 :
                result = {31'b0, o_slt};
            //XOR
            3'b100 :
                result = (i_op1 ^ i_op2);
            //SRA/SRL
            3'b101 : begin
                // Each stage shifts by a fixed 1, 2, 4, 8, or 16 bits
                result = i_op2[0] ? {(i_arith & i_op1[31]), i_op1[31:1]} : i_op1;
                result = i_op2[1] ? {{2{i_arith & i_op1[31]}}, result[31:2]} : result;
                result = i_op2[2] ? {{4{i_arith & i_op1[31]}}, result[31:4]} : result;
                result = i_op2[3] ? {{8{i_arith & i_op1[31]}}, result[31:8]} : result;
                result = i_op2[4] ? {{16{i_arith & i_op1[31]}}, result[31:16]} : result;
            end
            //OR
            3'b110 :
                result = (i_op1 | i_op2);
            //AND
            3'b111 :
                result = (i_op1 & i_op2);
            default:
                result = 32'b0;
        endcase
    end
endmodule

`default_nettype wire
