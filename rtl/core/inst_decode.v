`default_nettype none

module inst_decode (
    input  wire [31:0] i_inst, //instruction

    output wire sub,
    output wire arith,
    output wire uns,
    output wire alu_imm,
    output wire [2:0] op_sel,
    output wire mem_read,
    output wire mem_write,
    output wire mem_src,
    output wire u_type,
    output wire wen,
    output wire jmp_r,
    output wire jmp,
    output wire add_pc,
    output wire [5:0] instfmt,
    output wire [4:0] rd,
    output wire [4:0] rs1,
    output wire [4:0] rs2,
    //For store and load allignment
    output wire [2:0] funct3,
    output reg illegal_inst
);


    wire [6:0] funct7;
    wire [6:0] opcode;

    wire is_imm_alu;
    wire is_store;
    wire is_load;
    wire is_branch;
    wire is_lui;
    wire is_auipc;

    //decode
    assign opcode = i_inst[6:0];
    assign funct3 = i_inst[14:12];
    assign funct7 = i_inst[31:25];

    assign is_imm_alu = (opcode == 7'b001_0011);
    assign is_store   = (opcode == 7'b010_0011);
    assign is_load    = (opcode == 7'b000_0011);
    assign is_branch  = (opcode == 7'b110_0011);
    assign is_lui     = (opcode == 7'b011_0111);
    assign is_auipc   = (opcode == 7'b001_0111);

    // Validate the complete encoding of each supported instruction group.
    always @(*) begin
        illegal_inst = 1'b1;
        case (opcode)
            7'b0110011: begin // Register arithmetic
                illegal_inst = !(
                    (funct7 == 7'b0000000) ||
                    ((funct7 == 7'b0100000) &&
                    ((funct3 == 3'b000) || (funct3 == 3'b101)))
                );
            end
            7'b0010011: begin // Immediate arithmetic
                case (funct3)
                    3'b001: illegal_inst = (funct7 != 7'b0000000); // SLLI
                    3'b101: illegal_inst = (funct7 != 7'b0000000) &&
                                        (funct7 != 7'b0100000); // SRLI/SRAI
                    default: illegal_inst = 1'b0; // All 12 immediate bits are data.
                endcase
            end
            7'b0000011: begin // Loads
                illegal_inst = !(
                    (funct3 == 3'b000) || (funct3 == 3'b001) ||
                    (funct3 == 3'b010) || (funct3 == 3'b100) ||
                    (funct3 == 3'b101)
                );
            end
            7'b0100011: begin // Stores
                illegal_inst = !(
                    (funct3 == 3'b000) || (funct3 == 3'b001) ||
                    (funct3 == 3'b010)
                );
            end
            7'b1100011: begin // Conditional branches
                illegal_inst = !(
                    (funct3 == 3'b000) || (funct3 == 3'b001) ||
                    (funct3 == 3'b100) || (funct3 == 3'b101) ||
                    (funct3 == 3'b110) || (funct3 == 3'b111)
                );
            end
            7'b1100111: illegal_inst = (funct3 != 3'b000); // JALR
            7'b0110111, // LUI
            7'b0010111, // AUIPC
            7'b1101111: illegal_inst = 1'b0; // JAL
            7'b1110011: illegal_inst = (i_inst != 32'h00100073); // Standard EBREAK
            default: illegal_inst = 1'b1;
        endcase
    end

    //R-type: arithmetic, logical, shifts, comparisons
    assign instfmt[0] = (opcode == 7'b011_0011);

    // I-type: immediate arithmetic, loads, JALR instructions
    assign instfmt[1] = (opcode == 7'b001_0011) ||
                        (opcode == 7'b000_0011) ||
                        (opcode == 7'b110_0111);
    // S-type: stores
    assign instfmt[2] = is_store;
    // B-type: branches
    assign instfmt[3] = is_branch;
    // U-type: LUI/AUIPC
    assign instfmt[4] = is_lui || is_auipc;
    // J-type: JAL
    assign instfmt[5] = (opcode == 7'b110_1111);

    /////////////CONTROL SIGNALS////////////////////

    //alu control signals
    assign sub = funct7[5] && instfmt[0]; //only R-type instructions can subtract
    assign arith = funct7[5];
    assign uns = ((instfmt[0] | is_imm_alu) & funct3[0]) || (is_branch & ( (funct3 == 3'b111) || (funct3 == 3'b110) ));
    assign op_sel = (instfmt[0] | is_imm_alu) ? funct3 : 3'b000;
    assign alu_imm = instfmt[1] | instfmt[2];

    //register file addresses
    assign rs1  = i_inst[19:15];
    assign rs2  = i_inst[24:20];
    assign rd   = i_inst[11:7];

    //write enable. Only R-type, I-type, U-type, and J-type instructions write to DR.
    assign wen = (instfmt[0] | instfmt[1] | instfmt[4] | instfmt[5]) ? 1'b1 : 1'b0;

    //memory control signals
    assign mem_src = is_load;
    assign mem_read = is_load;
    assign mem_write = is_store;

    assign jmp_r = (opcode == 7'b110_0111); //jalr
    assign jmp = jmp_r | instfmt[5]; //jalr or jal

    assign u_type = instfmt[4];
    assign add_pc = is_auipc;

    // Branch comparisons and PC redirection are handled in the hart's EX
    // stage using the decoded format/funct3 and the forwarded operands.
endmodule

`default_nettype wire
