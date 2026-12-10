`default_nettype none

module hart #(
    // After reset, the program counter (PC) should be initialized to this
    // address and start executing instructions from there.
    parameter RESET_ADDR = 32'h00000000,
    // D-cache bypass for addresses with bit 31 set (I-cache always 0)
    parameter UNCACHED_EN = 0
) (
    // Global clock.
    input  wire        i_clk,
    // Synchronous active-high reset.
    input  wire        i_rst,
    // Instruction fetch goes through a read only instruction memory (imem)
    // port. The port accepts a 32-bit address (e.g. from the program counter)
    // per cycle and sequentially returns a 32-bit instruction word. For
    // projects 6 and 7, this memory has been updated to be more realistic
    // - reads are no longer combinational, and both read and write accesses
    // take multiple cycles to complete.
    //
    // The testbench memory models a fixed, multi cycle memory with partial
    // pipelining. The memory will accept a new request every N cycles by
    // asserting `mem_ready`, and if a request is made, the memory perform
    // the request (read or write) after M cycles, asserting mem_valid to
    // indicate the read data is ready (or the write is complete). Requests
    // are completed in order. The values of N and M are deterministic, but
    // may change between test cases - you must design your CPU to work
    // correctly by looking at `mem_ready` and `mem_valid` rather than
    // hardcoding a latency assumption.
    //
    // Indicates that the memory is ready to accept a new read request.
    input  wire        i_imem_ready,
    // 32-bit read address for the instruction memory. This is expected to be
    // 4 byte aligned - that is, the two LSBs should be zero.
    output wire [31:0] o_imem_raddr,
    // Issue a read request to the memory on this cycle. This should not be
    // asserted if `i_imem_ready` is not asserted.
    output wire        o_imem_ren,
    // Indicates that a valid instruction word is being returned from memory.
    input  wire        i_imem_valid,
    // Instruction word fetched from memory, available sequentially some
    // M cycles after a request (imem_ren) is issued.
    input  wire [31:0] i_imem_rdata,

    // Data memory accesses go through a separate read/write data memory (dmem)
    // that is shared between read (load) and write (stored). The port accepts
    // a 32-bit address, read or write enable, and mask (explained below) each
    // cycle.
    //
    // The timing of the dmem interface is the same as the imem interface. See
    // the documentation above.
    //
    // Indicates that the memory is ready to accept a new read or write request.
    input  wire        i_dmem_ready,
    // Read/write address for the data memory. This should be 32-bit aligned
    // (i.e. the two LSB should be zero). See `o_dmem_mask` for how to perform
    // half-word and byte accesses at unaligned addresses.
    output wire [31:0] o_dmem_addr,
    // When asserted, the memory will perform a read at the aligned address
    // specified by `i_addr` and return the 32-bit word at that address
    // immediately (i.e. combinationally). It is illegal to assert this and
    // `o_dmem_wen` on the same cycle.
    output wire        o_dmem_ren,
    // When asserted, the memory will perform a write to the aligned address
    // `o_dmem_addr`. When asserted, the memory will write the bytes in
    // `o_dmem_wdata` (specified by the mask) to memory at the specified
    // address. It is illegal to assert this and `o_dmem_ren` on the same
    // cycle.
    output wire        o_dmem_wen,
    // The 32-bit word to write to memory when `o_dmem_wen` is asserted. When
    // write enable is asserted, the byte lanes specified by the mask will be
    // written to the memory word at the aligned address at the next rising
    // clock edge. The other byte lanes of the word will be unaffected.
    output wire [31:0] o_dmem_wdata,
    // The dmem interface expects word (32 bit) aligned addresses. However,
    // the processor supports byte and half-word loads and stores at unaligned
    // and 16-bit aligned addresses, respectively. To support this, the access
    // mask specifies which bytes within the 32-bit word are actually read
    // from or written to memory.
    //
    // To perform a half-word read at address 0x00001002, align `o_dmem_addr`
    // to 0x00001000, assert `o_dmem_ren`, and set the mask to 0b1100 to
    // indicate that only the upper two bytes should be read. Only the upper
    // two bytes of `i_dmem_rdata` can be assumed to have valid data; to
    // calculate the final value of the `lh[u]` instruction, shift the rdata
    // word right by 16 bits and sign/zero extend as appropriate.
    //
    // To perform a byte write at address 0x00002003, align `o_dmem_addr` to
    // `0x00002000`, assert `o_dmem_wen`, and set the mask to 0b1000 to
    // indicate that only the upper byte should be written. On the next clock
    // cycle, the upper byte of `o_dmem_wdata` will be written to memory, with
    // the other three bytes of the aligned word unaffected. Remember to shift
    // the value of the `sb` instruction left by 24 bits to place it in the
    // appropriate byte lane.
    output wire [ 3:0] o_dmem_mask,
    // Indicates that a valid data word is being returned from memory.
    input  wire        i_dmem_valid,
    // The 32-bit word read from data memory. When `o_dmem_ren` is asserted,
    // this will immediately reflect the contents of memory at the specified
    // address, for the bytes enabled by the mask. When read enable is not
    // asserted, or for bytes not set in the mask, the value is undefined.
    input  wire [31:0] i_dmem_rdata,
    // The output `retire` interface is used to signal to the testbench that
    // the CPU has completed and retired an instruction. A single cycle
    // implementation will assert this every cycle; however, a pipelined
    // implementation that needs to stall (due to internal hazards or waiting
    // on memory accesses) will not assert the signal on cycles where the
    // instruction in the writeback stage is not retiring.
    //
    // Asserted when an instruction is being retired this cycle. If this is
    // not asserted, the other retire signals are ignored and may be left invalid.
    output wire        o_retire_valid,
    // The 32 bit instruction word of the instrution being retired. This
    // should be the unmodified instruction word fetched from instruction
    // memory.
    output wire [31:0] o_retire_inst,
    // Asserted if the instruction produced a trap, due to an illegal
    // instruction, unaligned data memory access, or unaligned instruction
    // address on a taken branch or jump.
    output wire        o_retire_trap,
    // Asserted if the instruction is an `ebreak` instruction used to halt the
    // processor. This is used for debugging and testing purposes to end
    // a program.
    output wire        o_retire_halt,
    // The first register address read by the instruction being retired. If
    // the instruction does not read from a register (like `lui`), this is
    // don't-care -- the grading testbench doesn't look at it in that case.
    output wire [ 4:0] o_retire_rs1_raddr,
    // The second register address read by the instruction being retired. If
    // the instruction does not read from a second register (like `addi`),
    // this is don't-care -- the grading testbench doesn't look at it in that
    // case.
    output wire [ 4:0] o_retire_rs2_raddr,
    // The first source register data read from the register file (in the
    // decode stage) for the instruction being retired. If rs1 is 5'd0, this
    // should also be 32'd0.
    output wire [31:0] o_retire_rs1_rdata,
    // The second source register data read from the register file (in the
    // decode stage) for the instruction being retired. If rs2 is 5'd0, this
    // should also be 32'd0.
    output wire [31:0] o_retire_rs2_rdata,
    // The destination register address written by the instruction being
    // retired. If the instruction does not write to a register (like `sw`),
    // this should be 5'd0.
    output wire [ 4:0] o_retire_rd_waddr,
    // The destination register data written to the register file in the
    // writeback stage by this instruction. If rd is 5'd0, this field is
    // ignored and can be treated as a don't care.
    output wire [31:0] o_retire_rd_wdata,
    output wire [31:0] o_retire_dmem_addr,
    output wire [ 3:0] o_retire_dmem_mask,
    output wire        o_retire_dmem_ren,
    output wire        o_retire_dmem_wen,
    output wire [31:0] o_retire_dmem_rdata,
    output wire [31:0] o_retire_dmem_wdata,
    // The current program counter of the instruction being retired - i.e.
    // the instruction memory address that the instruction was fetched from.
    output wire [31:0] o_retire_pc,
    // the next program counter after the instruction is retired. For most
    // instructions, this is `o_retire_pc + 4`, but must be the branch or jump
    // target for *taken* branches and jumps.
    output wire [31:0] o_retire_next_pc
);

    // IF: fetch PC and the IF/ID pipeline register
    reg  [31:0] pc;
    reg         if_id_valid;
    reg  [31:0] if_id_pc;
    reg  [31:0] if_id_inst;

    // Keep the allocate address stable even if EX redirects the fetch PC
    reg         if_pending;
    reg  [31:0] if_pending_pc;
    wire [31:0] fetch_pc;
    wire        icache_ren;
    wire        icache_busy;
    wire [31:0] icache_addr;
    wire [31:0] icache_word;
    wire        if_available;

    // ID: combinational decoder and register-file read signals
    wire sub;
    wire arith;
    wire uns;
    wire alu_imm;
    wire [2:0] op_sel;
    wire mem_read;
    wire mem_write;
    wire mem_src;
    wire u_type;
    wire wen;
    wire jmp_r;
    wire jmp;
    wire add_pc;
    wire illegal_inst;
    wire [5:0] instfmt;
    wire [4:0] rd;
    wire [4:0] rs1;
    wire [4:0] rs2;
    wire [2:0] funct3;

    wire [31:0] rs1_rdata;
    wire [31:0] rs2_rdata;
    wire [31:0] immediate;

    // Operand use and pipeline stalls
    wire        id_reads_rs1;
    wire        id_reads_rs2;
    wire        mem_stall;

    wire        ex_stop;
    wire        stop_fetch;
    reg         halted;

    // ID/EX: decoded operands and controls plus retirement
    reg         id_ex_valid;
    reg  [31:0] id_ex_pc;
    reg  [31:0] id_ex_inst;
    reg  [4:0]  id_ex_rs1;
    reg  [4:0]  id_ex_rs2;
    reg  [4:0]  id_ex_rd;
    reg  [31:0] id_ex_rs1_rdata;
    reg  [31:0] id_ex_rs2_rdata;
    reg  [31:0] id_ex_immediate;
    reg         id_ex_sub;
    reg         id_ex_arith;
    reg         id_ex_uns;
    reg         id_ex_alu_imm;
    reg  [2:0]  id_ex_op_sel;
    reg         id_ex_mem_read;
    reg         id_ex_mem_write;
    reg         id_ex_mem_src;
    reg         id_ex_u_type;
    reg         id_ex_wen;
    reg         id_ex_jmp_r;
    reg         id_ex_jmp;
    reg         id_ex_add_pc;
    reg         id_ex_is_branch;
    reg  [2:0]  id_ex_funct3;
    reg         id_ex_illegal_inst;
    // Whether this instruction really reads each source register, Needed in EX
    // because U and J format instructions carry immediate bits in the rs1 and
    // rs2 fields, which must not be allowed to match a forwarding producer
    reg         id_ex_reads_rs1;
    reg         id_ex_reads_rs2;

    // EX: ALU, branch/jump decision, and trap checks
    wire        ex_lt;
    wire        ex_eq;
    wire [31:0] ex_alu_op2;
    wire [31:0] ex_alu_result;
    wire        ex_branch_taken;
    wire        ex_pc_src;
    wire [31:0] ex_pc_plus4;
    wire [31:0] ex_pc_relative;
    wire [31:0] ex_next_pc;
    wire [31:0] ex_result;
    wire        ex_data_misaligned;
    wire        ex_target_misaligned;
    wire        ex_trap;
    wire        ex_halt;
    wire        ex_redirect;

    // EX: forwarding; A consumer in EX takes each operand from the
    // youngest producer still in the pipeline, one slot ahead is in MEM (EX-EX), two
    // slots ahead is in WB (MEM-EX), three or more has already been covered by
    // the register file write port bypass back in ID
    wire        ex_mem_fwd_valid;
    wire [31:0] ex_mem_fwd_data;
    wire        mem_wb_fwd_valid;
    wire        ex_ex_fwd_rs1;
    wire        ex_ex_fwd_rs2;
    wire        mem_ex_fwd_rs1;
    wire        mem_ex_fwd_rs2;
    wire [31:0] ex_rs1_fwd;
    wire [31:0] ex_rs2_fwd;

    // EX/MEM: address, store operand, result, and memory/writeback controls
    reg         ex_mem_valid;
    reg  [31:0] ex_mem_pc;
    reg  [31:0] ex_mem_inst;
    reg  [31:0] ex_mem_next_pc;
    reg  [4:0]  ex_mem_rs1;
    reg  [4:0]  ex_mem_rs2;
    reg  [4:0]  ex_mem_rd;
    reg  [31:0] ex_mem_rs1_rdata;
    reg  [31:0] ex_mem_rs2_rdata;
    reg  [31:0] ex_mem_alu_result;
    reg  [31:0] ex_mem_result;
    reg  [2:0]  ex_mem_funct3;
    reg         ex_mem_mem_read;
    reg         ex_mem_mem_write;
    reg         ex_mem_mem_src;
    reg         ex_mem_wen;
    reg         ex_mem_trap;
    reg         ex_mem_halt;

    // MEM: byte lane selection and load/store alignment
    wire        mem_execution_ok;
    wire        mem_load;
    wire        mem_store;

    reg         dcache_pending;
    wire [31:0] mem_addr;
    wire [3:0]  mem_mask;
    wire [31:0] mem_wdata;
    wire [31:0] mem_rdata;

    wire        shift_8;
    wire        shift_16;
    wire [31:0] store_data;
    wire [31:0] store_stage1;
    wire [31:0] load_stage1;
    wire [31:0] shifted_load;
    wire [31:0] read_data;

    // MEM/WB: final result choices and the instruction's retirement record
    reg         mem_wb_valid;
    reg  [31:0] mem_wb_pc;
    reg  [31:0] mem_wb_inst;
    reg  [31:0] mem_wb_next_pc;
    reg  [4:0]  mem_wb_rs1;
    reg  [4:0]  mem_wb_rs2;
    reg  [4:0]  mem_wb_rd;
    reg  [31:0] mem_wb_rs1_rdata;
    reg  [31:0] mem_wb_rs2_rdata;
    reg  [31:0] mem_wb_result;
    reg  [31:0] mem_wb_read_data;
    reg         mem_wb_mem_src;
    reg         mem_wb_wen;
    reg         mem_wb_trap;
    reg         mem_wb_halt;
    reg  [31:0] mem_wb_dmem_addr;
    reg         mem_wb_dmem_ren;
    reg         mem_wb_dmem_wen;
    reg  [3:0]  mem_wb_dmem_mask;
    reg  [31:0] mem_wb_dmem_wdata;
    reg  [31:0] mem_wb_dmem_rdata;
    wire [31:0] rd_wdata;
    wire        rd_write_enable;

    // Fetch the EX target immediately. An older refill retains its own address
    assign fetch_pc = ex_redirect ? ex_next_pc : pc;
    assign icache_addr = if_pending ? if_pending_pc : fetch_pc;
    assign icache_ren = ~if_pending && ~mem_stall && ~stop_fetch && ~i_rst;
    assign if_available = ~icache_busy &&
                          (icache_ren || (if_pending && (if_pending_pc == fetch_pc)));

    cache #(.UNCACHED_EN(0)) icache (  // I-cache never bypasses
        .i_clk(i_clk), .i_rst(i_rst),
        .i_req_addr(icache_addr), .i_req_ren(icache_ren), .i_req_wen(1'b0),
        .i_req_mask(4'b1111), .i_req_wdata(32'b0),
        .o_busy(icache_busy), .o_res_rdata(icache_word),
        .i_mem_ready(i_imem_ready), .i_mem_valid(i_imem_valid),
        .i_mem_rdata(i_imem_rdata), .o_mem_ren(o_imem_ren),
        .o_mem_addr(o_imem_raddr), .o_mem_wen(), .o_mem_wdata()
    );

    always @(posedge i_clk) begin
        if (i_rst)
            pc <= RESET_ADDR;
        else if (~mem_stall && ~stop_fetch && if_available)
            pc <= fetch_pc + 32'd4;
        else if (ex_redirect)
            pc <= ex_next_pc;
    end

    always @(posedge i_clk) begin
        if (i_rst)
            if_pending <= 1'b0;
        else if (icache_ren && icache_busy) begin
            if_pending <= 1'b1;
            if_pending_pc <= fetch_pc;
        end
        else if (!icache_busy)
            if_pending <= 1'b0;
    end

    // Stop accepting younger instructions when EBREAK reaches EX Older
    // instructions and EBREAK itself still advance to WB before retirement
    always @(posedge i_clk) begin
        if (i_rst)
            halted <= 1'b0;
        else if (ex_stop)
            halted <= 1'b1;
    end

///////////////////Pipeline register 1: IF/ID///////////////////////////
    always @(posedge i_clk) begin
        if (i_rst || stop_fetch) begin
            if_id_valid <= 1'b0;
            if_id_pc    <= 32'b0;
            if_id_inst  <= 32'h00000013;
        end
        else if (~mem_stall) begin
            if_id_valid <= if_available;
            if (if_available) begin
                if_id_pc   <= fetch_pc;
                if_id_inst <= icache_word;
            end
        end
    end

    // ID decodes controls only. Branch comparisons and PC redirection use
    // the older instruction's forwarded operands in EX.

    inst_decode decode(
        .i_inst(if_id_inst),
        .sub(sub),
        .arith(arith),
        .uns(uns),
        .alu_imm(alu_imm),
        .op_sel(op_sel),
        .mem_read(mem_read),
        .mem_write(mem_write),
        .mem_src(mem_src),
        .u_type(u_type),
        .wen(wen),
        .jmp_r(jmp_r),
        .jmp(jmp),
        .add_pc(add_pc),
        .instfmt(instfmt),
        .rd(rd),
        .rs1(rs1),
        .rs2(rs2),
        .funct3(funct3),
        .illegal_inst(illegal_inst)
    );

    rf #(.BYPASS_EN(1)) regfile(
        .i_clk(i_clk),
        .i_rst(i_rst),
        .i_rs1_raddr(rs1),
        .o_rs1_rdata(rs1_rdata),
        .i_rs2_raddr(rs2),
        .o_rs2_rdata(rs2_rdata),
        .i_rd_waddr(mem_wb_rd),
        .i_rd_wdata(rd_wdata),
        .i_rd_wen(rd_write_enable)
    );

    imm imm_gen(
        .i_inst(if_id_inst),
        .i_format(instfmt),
        .o_immediate(immediate)
    );

    // R/I/S/B instructions read rs1; only R/S/B read rs2 and U/J formats
    // do not read either register. Invalid encodings do not need operands
    assign id_reads_rs1 = !illegal_inst &&
                         (instfmt[0] || instfmt[1] || instfmt[2] || instfmt[3]);
    assign id_reads_rs2 = !illegal_inst &&
                         (instfmt[0] || instfmt[2] || instfmt[3]);

 ////////////////////////////// Pipeline register 2: ID/EX/////////////////////////

    // On a redirect, squash the instruction in ID. IF may already have its replacement.
    always @(posedge i_clk) begin
        if (i_rst || ex_redirect || stop_fetch) begin
            id_ex_valid        <= 1'b0;
            id_ex_pc           <= 32'b0;
            id_ex_inst         <= 32'h00000013;
            id_ex_rs1          <= 5'b0;
            id_ex_rs2          <= 5'b0;
            id_ex_rd           <= 5'b0;
            id_ex_rs1_rdata    <= 32'b0;
            id_ex_rs2_rdata    <= 32'b0;
            id_ex_immediate    <= 32'b0;
            id_ex_sub          <= 1'b0;
            id_ex_arith        <= 1'b0;
            id_ex_uns          <= 1'b0;
            id_ex_alu_imm      <= 1'b0;
            id_ex_op_sel       <= 3'b0;
            id_ex_mem_read     <= 1'b0;
            id_ex_mem_write    <= 1'b0;
            id_ex_mem_src      <= 1'b0;
            id_ex_u_type       <= 1'b0;
            id_ex_wen          <= 1'b0;
            id_ex_jmp_r        <= 1'b0;
            id_ex_jmp          <= 1'b0;
            id_ex_add_pc       <= 1'b0;
            id_ex_is_branch    <= 1'b0;
            id_ex_funct3       <= 3'b0;
            id_ex_illegal_inst <= 1'b0;
            id_ex_reads_rs1    <= 1'b0;
            id_ex_reads_rs2    <= 1'b0;
        end
        else if(mem_stall) begin
            //wb retires while ex is held, save any forwarded operands
            id_ex_rs1_rdata <= ex_rs1_fwd;
            id_ex_rs2_rdata <= ex_rs2_fwd;

        end
        else begin
            id_ex_valid        <= if_id_valid;
            id_ex_pc           <= if_id_pc;
            id_ex_inst         <= if_id_inst;
            id_ex_rs1          <= rs1;
            id_ex_rs2          <= rs2;
            id_ex_rd           <= rd;
            id_ex_rs1_rdata    <= rs1_rdata;
            id_ex_rs2_rdata    <= rs2_rdata;
            id_ex_immediate    <= immediate;
            id_ex_sub          <= sub;
            id_ex_arith        <= arith;
            id_ex_uns          <= uns;
            id_ex_alu_imm      <= alu_imm;
            id_ex_op_sel       <= op_sel;
            id_ex_mem_read     <= mem_read;
            id_ex_mem_write    <= mem_write;
            id_ex_mem_src      <= mem_src;
            id_ex_u_type       <= u_type;
            id_ex_wen          <= wen;
            id_ex_jmp_r        <= jmp_r;
            id_ex_jmp          <= jmp;
            id_ex_add_pc       <= add_pc;
            id_ex_is_branch    <= instfmt[3];
            id_ex_funct3       <= funct3;
            id_ex_illegal_inst <= illegal_inst;
            id_ex_reads_rs1    <= id_reads_rs1;
            id_ex_reads_rs2    <= id_reads_rs2;
        end
    end

    // EX stage: controls come from ID/EX, operands come from the forwarding
    // muxes below rather than straight out of ID/EX

    // Loads forward their aligned, extended result as soon as the D-cache completes.
    assign ex_mem_fwd_data = ex_mem_mem_read ? read_data : ex_mem_result;
    assign ex_mem_fwd_valid = ex_mem_valid && ex_mem_wen &&
                              !ex_mem_trap && !ex_mem_halt &&
                              (ex_mem_rd != 5'd0) && (~ex_mem_mem_read || ~mem_stall);

    // A producer in WB can hand over its final writeback value, which already
    // selects loaded data for a load.
    assign mem_wb_fwd_valid = mem_wb_valid && mem_wb_wen &&
                              !mem_wb_trap && !mem_wb_halt &&
                              (mem_wb_rd != 5'd0);

    assign ex_ex_fwd_rs1  = ex_mem_fwd_valid && id_ex_reads_rs1 &&
                            (id_ex_rs1 == ex_mem_rd);
    assign ex_ex_fwd_rs2  = ex_mem_fwd_valid && id_ex_reads_rs2 &&
                            (id_ex_rs2 == ex_mem_rd);
    assign mem_ex_fwd_rs1 = mem_wb_fwd_valid && id_ex_reads_rs1 &&
                            (id_ex_rs1 == mem_wb_rd);
    assign mem_ex_fwd_rs2 = mem_wb_fwd_valid && id_ex_reads_rs2 &&
                            (id_ex_rs2 == mem_wb_rd);

    // EX-EX wins over MEM-EX
    assign ex_rs1_fwd = ex_ex_fwd_rs1  ? ex_mem_fwd_data :
                        mem_ex_fwd_rs1 ? rd_wdata      : id_ex_rs1_rdata;
    assign ex_rs2_fwd = ex_ex_fwd_rs2  ? ex_mem_fwd_data :
                        mem_ex_fwd_rs2 ? rd_wdata      : id_ex_rs2_rdata;

    assign ex_alu_op2 = id_ex_alu_imm ? id_ex_immediate : ex_rs2_fwd;

    alu alu(
        .i_opsel(id_ex_op_sel),
        .i_sub(id_ex_sub),
        .i_unsigned(id_ex_uns),
        .i_arith(id_ex_arith),
        .i_op1(ex_rs1_fwd),
        .i_op2(ex_alu_op2),
        .o_result(ex_alu_result),
        .o_eq(ex_eq),
        .o_slt(ex_lt)
    );

    assign ex_branch_taken = id_ex_is_branch && (
                            ((id_ex_funct3 == 3'b000) &&  ex_eq) ||
                            ((id_ex_funct3 == 3'b001) && !ex_eq) ||
                            ((id_ex_funct3 == 3'b100) &&  ex_lt) ||
                            ((id_ex_funct3 == 3'b101) && !ex_lt) ||
                            ((id_ex_funct3 == 3'b110) &&  ex_lt) ||
                            ((id_ex_funct3 == 3'b111) && !ex_lt)
                        );
    assign ex_pc_src      = id_ex_jmp || ex_branch_taken;
    assign ex_pc_plus4    = id_ex_pc + 32'd4;
    assign ex_pc_relative = id_ex_pc + id_ex_immediate;
    assign ex_next_pc     = id_ex_jmp_r ? (ex_alu_result & 32'hFFFFFFFE) :
                           ex_pc_src ? ex_pc_relative : ex_pc_plus4;

    // Non-load writeback values are ready in EX, WB selects these or a load
    assign ex_result = id_ex_add_pc ? ex_pc_relative :
                       id_ex_u_type ? id_ex_immediate :
                       id_ex_jmp ? ex_pc_plus4 : ex_alu_result;

    assign ex_halt = (id_ex_inst == 32'h00100073);
    assign ex_data_misaligned = (id_ex_mem_read || id_ex_mem_write) && (
        ((id_ex_funct3[1:0] == 2'b01) && ex_alu_result[0]) ||
        ((id_ex_funct3[1:0] == 2'b10) && (ex_alu_result[1:0] != 2'b00))
    );

    assign ex_target_misaligned = ex_pc_src && (ex_next_pc[1:0] != 2'b00);
    assign ex_trap = (id_ex_illegal_inst && !ex_halt) ||
                     ex_data_misaligned || ex_target_misaligned;
    assign ex_redirect = id_ex_valid && !mem_stall && ex_pc_src && !ex_trap && !ex_halt;
    assign ex_stop = id_ex_valid && ex_halt && !mem_stall;
    assign stop_fetch = ex_stop || halted;

  ////////////////////////////// Pipeline register 3: EX/MEM //////////////////////////////
    always @(posedge i_clk) begin
        if (i_rst) begin
            ex_mem_valid      <= 1'b0;
            ex_mem_pc         <= 32'b0;
            ex_mem_inst       <= 32'h00000013;
            ex_mem_next_pc    <= 32'b0;
            ex_mem_rs1        <= 5'b0;
            ex_mem_rs2        <= 5'b0;
            ex_mem_rd         <= 5'b0;
            ex_mem_rs1_rdata  <= 32'b0;
            ex_mem_rs2_rdata  <= 32'b0;
            ex_mem_alu_result <= 32'b0;
            ex_mem_result     <= 32'b0;
            ex_mem_funct3     <= 3'b0;
            ex_mem_mem_read   <= 1'b0;
            ex_mem_mem_write  <= 1'b0;
            ex_mem_mem_src    <= 1'b0;
            ex_mem_wen        <= 1'b0;
            ex_mem_trap       <= 1'b0;
            ex_mem_halt       <= 1'b0;
        end
        else if (!mem_stall) begin
            ex_mem_valid      <= id_ex_valid;
            ex_mem_pc         <= id_ex_pc;
            ex_mem_inst       <= id_ex_inst;
            ex_mem_next_pc    <= ex_next_pc;
            ex_mem_rs1        <= id_ex_rs1;
            ex_mem_rs2        <= id_ex_rs2;
            ex_mem_rd         <= id_ex_rd;
            // The forwarded values, not the ID read values. ex_mem_rs2_rdata is
            // what store_data builds the stored word from, and both are carried
            // down to the retire interface.
            ex_mem_rs1_rdata  <= ex_rs1_fwd;
            ex_mem_rs2_rdata  <= ex_rs2_fwd;
            ex_mem_alu_result <= ex_alu_result;
            ex_mem_result     <= ex_result;
            ex_mem_funct3     <= id_ex_funct3;
            ex_mem_mem_read   <= id_ex_mem_read;
            ex_mem_mem_write  <= id_ex_mem_write;
            ex_mem_mem_src    <= id_ex_mem_src;
            ex_mem_wen        <= id_ex_wen;
            ex_mem_trap       <= ex_trap;
            ex_mem_halt       <= ex_halt;
        end
    end

    // MEM stage: only the instruction in EX/MEM may access data memory
    assign mem_execution_ok = ex_mem_valid && !i_rst &&
                              !ex_mem_trap && !ex_mem_halt;
    assign mem_load = ex_mem_mem_read && mem_execution_ok;
    assign mem_store = ex_mem_mem_write && mem_execution_ok;

    assign mem_addr = {ex_mem_alu_result[31:2], 2'b00};
    assign o_dmem_mask = 4'b1111; // refills and merged write-throughs use whole words

    cache #(.UNCACHED_EN(UNCACHED_EN)) dcache (
        .i_clk(i_clk), .i_rst(i_rst),
        .i_req_addr(mem_addr), .i_req_ren(mem_load && !dcache_pending),
        .i_req_wen(mem_store && !dcache_pending),
        .i_req_mask(mem_mask), .i_req_wdata(mem_wdata),
        .o_busy(mem_stall), .o_res_rdata(mem_rdata),
        .i_mem_ready(i_dmem_ready), .i_mem_valid(i_dmem_valid),
        .i_mem_rdata(i_dmem_rdata), .o_mem_ren(o_dmem_ren),
        .o_mem_wen(o_dmem_wen), .o_mem_addr(o_dmem_addr), .o_mem_wdata(o_dmem_wdata)
    );

    // EX/MEM holds the request fields throughout a stall. Pulse its enable
    // only on the first cycle, so completion cannot reissue the same store.
    always @(posedge i_clk) begin
        if (i_rst)
            dcache_pending <= 1'b0;
        else
            dcache_pending <= mem_stall;
    end

    assign mem_mask = (ex_mem_funct3[1:0] == 2'b00) ?
                            ((ex_mem_alu_result[1:0] == 2'b00) ? 4'b0001 :
                             (ex_mem_alu_result[1:0] == 2'b01) ? 4'b0010 :
                             (ex_mem_alu_result[1:0] == 2'b10) ? 4'b0100 :
                             (ex_mem_alu_result[1:0] == 2'b11) ? 4'b1000 : 4'b0000) :
                        (ex_mem_funct3[1:0] == 2'b01) ?
                            ((ex_mem_alu_result[1:0] == 2'b00) ? 4'b0011 :
                             (ex_mem_alu_result[1:0] == 2'b10) ? 4'b1100 : 4'b0000) :
                        (ex_mem_funct3[1:0] == 2'b10) ?
                            ((ex_mem_alu_result[1:0] == 2'b00) ? 4'b1111 : 4'b0000) :
                        4'b0000;

    assign shift_8 = (mem_mask == 4'b0010) ||
                     (mem_mask == 4'b1000);

    assign shift_16 = (mem_mask == 4'b0100) ||
                      (mem_mask == 4'b1100) ||
                      (mem_mask == 4'b1000);

    // Store alignment: select the low bytes, then move them into position
    assign store_data = ex_mem_mem_write ?
                        (ex_mem_funct3 == 3'b000) ? {{24{ex_mem_rs2_rdata[7]}}, ex_mem_rs2_rdata[7:0]} :
                        (ex_mem_funct3 == 3'b001) ? {{16{ex_mem_rs2_rdata[15]}}, ex_mem_rs2_rdata[15:0]} :
                        (ex_mem_funct3 == 3'b010) ? ex_mem_rs2_rdata : 32'b0
                       : 32'b0;

    assign store_stage1 = shift_8 ? {store_data[23:0], 8'b0} : store_data;
    assign mem_wdata = shift_16 ? {store_stage1[15:0], 16'b0} : store_stage1;

    // Load alignment: move the selected bytes down before extending them
    assign load_stage1 = shift_8 ? {8'b0, mem_rdata[31:8]} : mem_rdata;
    assign shifted_load = shift_16 ? {16'b0, load_stage1[31:16]} : load_stage1;

    assign read_data = ex_mem_mem_read ?
                       (ex_mem_funct3 == 3'b000) ? {{24{shifted_load[7]}}, shifted_load[7:0]} :
                       (ex_mem_funct3 == 3'b001) ? {{16{shifted_load[15]}}, shifted_load[15:0]} :
                       (ex_mem_funct3 == 3'b010) ? shifted_load :
                       (ex_mem_funct3 == 3'b100) ? {24'b0, shifted_load[7:0]} :
                       (ex_mem_funct3 == 3'b101) ? {16'b0, shifted_load[15:0]} : 32'b0
                      : 32'b0;

 ///////////////////////////////// Pipeline register 4: MEM/WB////////////////////////////////
    always @(posedge i_clk) begin
        if (i_rst) begin
            mem_wb_valid     <= 1'b0;
            mem_wb_pc        <= 32'b0;
            mem_wb_inst      <= 32'h00000013;
            mem_wb_next_pc   <= 32'b0;
            mem_wb_rs1       <= 5'b0;
            mem_wb_rs2       <= 5'b0;
            mem_wb_rd        <= 5'b0;
            mem_wb_rs1_rdata <= 32'b0;
            mem_wb_rs2_rdata <= 32'b0;
            mem_wb_result    <= 32'b0;
            mem_wb_read_data <= 32'b0;
            mem_wb_mem_src   <= 1'b0;
            mem_wb_wen       <= 1'b0;
            mem_wb_trap      <= 1'b0;
            mem_wb_halt      <= 1'b0;
            mem_wb_dmem_addr  <= 32'b0;
            mem_wb_dmem_ren   <= 1'b0;
            mem_wb_dmem_wen   <= 1'b0;
            mem_wb_dmem_mask  <= 4'b0;
            mem_wb_dmem_wdata <= 32'b0;
            mem_wb_dmem_rdata <= 32'b0;
        end
        else if (mem_stall) begin
            // The previous WB instruction retires once on this edge. MEM has
            // no replacement yet, so bubble WB rather than retiring it again
            mem_wb_valid <= 1'b0;
        end
        else begin
            mem_wb_valid     <= ex_mem_valid;
            mem_wb_pc        <= ex_mem_pc;
            mem_wb_inst      <= ex_mem_inst;
            mem_wb_next_pc   <= ex_mem_next_pc;
            mem_wb_rs1       <= ex_mem_rs1;
            mem_wb_rs2       <= ex_mem_rs2;
            mem_wb_rd        <= ex_mem_rd;
            mem_wb_rs1_rdata <= ex_mem_rs1_rdata;
            mem_wb_rs2_rdata <= ex_mem_rs2_rdata;
            mem_wb_result    <= ex_mem_result;
            mem_wb_read_data <= read_data;
            mem_wb_mem_src   <= ex_mem_mem_src;
            mem_wb_wen       <= ex_mem_wen;
            mem_wb_trap      <= ex_mem_trap;
            mem_wb_halt      <= ex_mem_halt;
            mem_wb_dmem_addr  <= mem_addr;
            mem_wb_dmem_ren   <= mem_load;
            mem_wb_dmem_wen   <= mem_store;
            mem_wb_dmem_mask  <= mem_mask;
            mem_wb_dmem_wdata <= mem_wdata;
            mem_wb_dmem_rdata <= mem_rdata;
        end
    end

    // WB stage: write the register file and retire this same instruction
    assign rd_wdata = mem_wb_mem_src ? mem_wb_read_data : mem_wb_result;
    assign rd_write_enable = mem_wb_valid && mem_wb_wen && !i_rst &&
                             !mem_wb_trap && !mem_wb_halt;

    assign o_retire_valid     = mem_wb_valid && !i_rst;
    assign o_retire_inst      = mem_wb_inst;
    assign o_retire_trap      = mem_wb_trap;
    assign o_retire_halt      = mem_wb_halt;
    assign o_retire_rs1_raddr = mem_wb_rs1;
    assign o_retire_rs2_raddr = mem_wb_rs2;
    assign o_retire_rs1_rdata = mem_wb_rs1_rdata;
    assign o_retire_rs2_rdata = mem_wb_rs2_rdata;
    assign o_retire_rd_waddr  = rd_write_enable ? mem_wb_rd : 5'd0;
    assign o_retire_rd_wdata  = rd_wdata;
    assign o_retire_dmem_addr  = mem_wb_dmem_addr;
    assign o_retire_dmem_ren   = o_retire_valid && mem_wb_dmem_ren;
    assign o_retire_dmem_wen   = o_retire_valid && mem_wb_dmem_wen;
    assign o_retire_dmem_mask  = mem_wb_dmem_mask;
    assign o_retire_dmem_wdata = mem_wb_dmem_wdata;
    assign o_retire_dmem_rdata = mem_wb_dmem_rdata;
    assign o_retire_pc        = mem_wb_pc;
    assign o_retire_next_pc   = mem_wb_next_pc;

endmodule

`default_nettype wire
