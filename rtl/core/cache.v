`default_nettype none

module cache #(
    // 1: addresses with bit 31 set bypass the cache; 0: identical to Project 7
    parameter UNCACHED_EN = 0
) (
    // Global clock.
    input  wire        i_clk,
    // Synchronous active-high reset.
    input  wire        i_rst,
    // External memory interface. See hart interface for details. This
    // interface is nearly identical to the phase 5 memory interface, with the
    // exception that the byte mask (`o_mem_mask`) has been removed. This is
    // no longer needed as the cache will only access the memory at word
    // granularity, and implement masking internally.
    input  wire        i_mem_ready,
    output reg  [31:0] o_mem_addr,
    output reg         o_mem_ren,
    output reg         o_mem_wen,
    output wire [31:0] o_mem_wdata,
    input  wire [31:0] i_mem_rdata,
    input  wire        i_mem_valid,
    // Interface to CPU hart. This is nearly identical to the phase 5 hart memory
    // interface, but includes a stall signal (`o_busy`), and the input/output
    // polarities are swapped for obvious reasons.
    //
    // The CPU should use this as a stall signal for both instruction fetch
    // (IF) and memory (MEM) stages, from the instruction or data cache
    // respectively. If a memory request is made (`i_req_ren` for instruction
    // cache, or either `i_req_ren` or `i_req_wen` for data cache), this
    // should be asserted *combinationally* if the request results in a cache
    // miss.
    //
    // In case of a cache miss, the CPU must stall the respective pipeline
    // stage and deassert ren/wen on subsequent cycles, until the cache
    // deasserts `o_busy` to indicate it has serviced the cache miss. However,
    // the CPU must keep the other request lines constant. For example, the
    // CPU should not change the request address while stalling.
    output reg         o_busy,
    // 32-bit read/write address to access from the cache. This should be
    // 32-bit aligned (i.e. the two LSBs should be zero). See `i_req_mask` for
    // how to perform half-word and byte accesses to unaligned addresses.
    input  wire [31:0] i_req_addr,
    // When asserted, the cache should perform a read at the aligned address
    // specified by `i_req_addr` and return the 32-bit word at that address,
    // either immediately (i.e. combinationally) on a cache hit, or
    // synchronously on a cache miss. It is illegal to assert this and
    // `i_dmem_wen` on the same cycle.
    input  wire        i_req_ren,
    // When asserted, the cache should perform a write at the aligned address
    // specified by `i_req_addr` with the 32-bit word provided in
    // `o_req_wdata` (specified by the mask). This is necessarily synchronous,
    // but may either happen on the next clock edge (on a cache hit) or after
    // multiple cycles of latency (cache miss). As the cache is write-through
    // and write-allocate, writes must be applied to both the cache and
    // underlying memory.
    // It is illegal to assert this and `i_dmem_ren` on the same cycle.
    input  wire        i_req_wen,
    // The memory interface expects word (32 bit) aligned addresses. However,
    // the processor supports byte and half-word loads and stores at unaligned and
    // 16-bit aligned addresses, respectively. To support this, the access
    // mask specifies which bytes within the 32-bit word are actually read
    // from or written to memory.
    input  wire [ 3:0] i_req_mask,
    // The 32-bit word to write to memory, if the request is a write
    // (i_req_wen is asserted). Only the bytes corresponding to set bits in
    // the mask should be written into the cache (and to backing memory).
    input  wire [31:0] i_req_wdata,
    // THe 32-bit data word read from memory on a read request.
    output wire [31:0] o_res_rdata
);
    // These parameters are equivalent to those provided in the project
    // 6 specification. Feel free to use them, but hardcoding these numbers
    // rather than using the localparams is also permitted, as long as the
    // same values are used (and consistent with the project specification).
    //
    // 32 sets * 2 ways per set * 16 bytes per way = 1K cache
    localparam O = 4;            // 4 bit offset => 16 byte cache line
    localparam S = 5;            // 5 bit set index => 32 sets
    // ** and / are course-rules-banned (real hardware power/divide
    // operators synthesize poorly); O and S are fixed per the note above,
    // so these are equivalent shift-based constant expressions, not a
    // behavior change.
    localparam DEPTH = 1 << S;   // 32 sets
    localparam W = 2;            // 2 way set associative, NMRU
    localparam T = 32 - O - S;   // 23 bit tag
    localparam D = (1 << O) >> 2; // 16 bytes per line / 4 bytes per word = 4 words per line

    // The following memory arrays model the cache structure. As this is
    // an internal implementation detail, you are *free* to modify these
    // arrays as you please.

    // Backing memory, modeled as two separate ways.
    reg [   31:0] datas0 [DEPTH - 1:0][D - 1:0];  //data[set][word] : divided into ways 1 and 0 (tag also same)
    reg [   31:0] datas1 [DEPTH - 1:0][D - 1:0];
    reg [T - 1:0] tags0  [DEPTH - 1:0];           //tag[set]
    reg [T - 1:0] tags1  [DEPTH - 1:0];
    reg [DEPTH - 1:0] valid [1:0];                //valid[way][set]
    reg       nmru   [DEPTH - 1:0];                //nmru[set]

//////////////////////////////////////////////////////////

    wire [T-1:0] req_tag  = i_req_addr[31:9];
    wire [S-1:0] req_set  = i_req_addr[8:4];
    wire [1:0]   req_word = i_req_addr[3:2];

    //determine hit and cached word
    wire hit0 = valid[0][req_set] && (tags0[req_set] == req_tag);
    wire hit1 = valid[1][req_set] && (tags1[req_set] == req_tag);
    wire hit  = hit0 || hit1;

    // Uncached request; constant 0 when UNCACHED_EN == 0
    wire uc = (UNCACHED_EN != 0) && i_req_addr[31];
    wire uc_load  = uc && i_req_ren;
    wire uc_store = uc && i_req_wen;
    reg         uc_issued;  // uncached read sent
    reg         uc_hold;  // return uc_rdata as busy falls
    reg  [31:0] uc_rdata;  // held uncached read data

    //gens value even on a miss, depends on o_busy to invalidate that value
    wire [31:0] cached_word = hit0 ? datas0[req_set][req_word]
                                : datas1[req_set][req_word];

    //way to evict: first invalid then nmru
    wire victim_way = !valid[0][req_set] ? 1'b0 :
                        !valid[1][req_set] ? 1'b1 : nmru[req_set];

    //allocate cache on r/w miss
    reg all_way;
    reg [1:0] all_word;
    // Memory may accept another word before the previous response returns.
    reg [2:0] issued_words;       // requests accepted, from 0 through 4
    reg write_allocate;
    wire miss = (i_req_ren || i_req_wen) && !hit && !uc;  // no allocate when uncached
    wire refill_done = i_mem_valid && all_word == 2'd3;

    // The CPU holds address, byte mask and write data stable throughout a stall

    //expand mask
    wire [31:0] byte_mask = {{8{i_req_mask[3]}}, {8{i_req_mask[2]}},
                             {8{i_req_mask[1]}}, {8{i_req_mask[0]}}};

    //update appropriate word depending on mask
    wire [31:0] merged_word = (cached_word & ~byte_mask) | (i_req_wdata & byte_mask);
    // An uncached store writes the full word, no merge
    wire [31:0] store_word = uc ? i_req_wdata : merged_word;

    // After an uncached load, return the held word
    assign o_res_rdata = uc_hold ? uc_rdata : cached_word; // read for hart

/////////////////////////////////FSM///////////////////////////////////
    reg [1:0] state, nextState;
    localparam [1:0] IDLE=2'd0, FETCH=2'd1, MEM_WRITE=2'd2;
    localparam [1:0] UC_READ=2'd3;  // uncached load in flight

    wire write_hit = (state == IDLE) && i_req_wen && hit;

    // Two entry FIFO for write throughs
    //head-> to be dequeued
    //tail-> got enqueued
    reg [31:0] pending_addr [0:1];
    reg [31:0] pending_wdata [0:1];
    reg head, tail;
    reg [1:0] pending_count;
    wire has_pending = (pending_count != 0);

    wire port_ready = i_mem_ready && !i_rst;
    wire dequeue = has_pending && port_ready;
    wire store_ready = (pending_count < 2) || dequeue;

    // During MEM_WRITE the hart holds the store data stable with wen low
    // An uncached store in IDLE also uses the write FIFO
    wire accept_store = (write_hit || (state == IDLE && uc_store) ||
                         state == MEM_WRITE) && store_ready;
    wire direct_write = accept_store && !has_pending && port_ready;
    wire enqueue = accept_store && !direct_write;

    assign o_mem_wdata = has_pending ? pending_wdata[head] : store_word;

    always @(posedge i_clk) begin
        if(i_rst) begin
            head <= 0;
            tail <= 0;
            pending_count <= 0;
        end else begin
            if(enqueue) begin
                pending_addr[tail] <= i_req_addr;
                pending_wdata[tail] <= store_word;
                tail <= ~tail;
            end
            if(dequeue)
                head <= ~head;
            case ({enqueue, dequeue})
                2'b10: pending_count <= pending_count + 2'd1;
                2'b01: pending_count <= pending_count - 2'd1;
                default: ;
            endcase
        end
    end

     //state register
    always@(posedge i_clk) begin
        if(i_rst)
            state <= IDLE;
        else
            state <= nextState;
    end

    //next state and output logic
    always@(*) begin

        //default vals
        nextState = state;
        o_busy = 0;
        o_mem_addr = has_pending ? pending_addr[head] : i_req_addr;
        o_mem_ren = 0;
        o_mem_wen = dequeue || direct_write;

        case(state)
        //**Read hit satisfies combinationally through defaults

            IDLE: begin
                // Uncached load always stalls; uncached store stalls only on a full write FIFO
                o_busy = miss || uc_load || ((write_hit || uc_store) && !store_ready);
                // Start at word zero on the miss cycle if no older store owns the port.
                // An uncached load sends its single-word read here
                o_mem_ren = (miss || uc_load) && ~has_pending && port_ready;
                o_mem_addr = has_pending ? pending_addr[head] :
                             miss ? {i_req_addr[31:4], 4'b0000} : i_req_addr;
                nextState = miss ? FETCH : uc_load ? UC_READ :
                            o_busy ? MEM_WRITE : IDLE;
            end

            FETCH: begin
                //get req data from mem
                o_busy = 1;

                // Older stores share this port and must precede the refill
                o_mem_addr = has_pending ? pending_addr[head]
                         : {i_req_addr[31:4], issued_words[1:0], 2'b00};

                o_mem_ren = ~has_pending && (issued_words < 3'd4) && port_ready;

                nextState = refill_done ? (write_allocate ? MEM_WRITE : IDLE) : FETCH;
            end

            MEM_WRITE: begin
                o_busy = 1;
                nextState = accept_store ? IDLE : MEM_WRITE;
            end

            // Uncached load: drain older stores, send one word read, wait for the response
            UC_READ: begin
                o_busy = 1;
                o_mem_ren = ~has_pending && ~uc_issued && port_ready;
                nextState = i_mem_valid ? IDLE : UC_READ;
            end
            default: nextState = IDLE;
        endcase
    end

    //clocked updates to the cache and allocate registers
    always@(posedge i_clk) begin

        //clear all valid bits on reset
        if(i_rst) begin
            valid[0] <= {DEPTH{1'b0}};
            valid[1] <= {DEPTH{1'b0}};
        end

        else begin
            // A hit updates the cache on the request edge, even if memory is busy
            // A write miss applies the store after the line has been reallocated
            if(accept_store && !uc) begin  // uncached store leaves the arrays alone
                if(hit0)
                    datas0[req_set][req_word] <= merged_word;
                else
                    datas1[req_set][req_word] <= merged_word;

                nmru[req_set] <= hit0;
            end

            case(state)
                IDLE: begin
                    //read hit update nmru
                    if(i_req_ren && hit)
                        nmru[req_set] <= hit0; //if hit0 then mark way 1 as nmru

                    //miss
                    else if(nextState == FETCH) begin
                        all_way <= victim_way;
                        all_word <= 2'b00;
                        issued_words <= {2'b00, o_mem_ren};
                        write_allocate <= i_req_wen;
                        valid[victim_way][req_set] <= 0; //partially overwritten line cannot hit
                    end
                end

                FETCH: begin
                    // Count each accepted request independently of returned words.
                    if(o_mem_ren)
                        issued_words <= issued_words + 3'd1;

                    // Responses arrive in order, so all_word selects their destination.
                    if(i_mem_valid) begin
                        //allocate way word by word
                        if(all_way)
                            datas1[req_set][all_word] <= i_mem_rdata;
                        else
                            datas0[req_set][all_word] <= i_mem_rdata;

                        //update tag, valid and nmru when all data words are allocated
                        if(all_word == 2'd3) begin
                            if(all_way)
                                tags1[req_set] <= req_tag;
                            else
                                tags0[req_set] <= req_tag;
                            valid[all_way][req_set] <= 1;
                            nmru[req_set] <= ~all_way;
                        end
                        else
                            all_word <= all_word + 1'b1; //move on to next word
                    end
                end
                default: ;
            endcase
        end
    end

    // Uncached load bookkeeping (never touches the cache arrays)
    always@(posedge i_clk) begin
        if(i_rst) begin
            uc_issued <= 1'b0;
            uc_hold <= 1'b0;
        end else begin
            uc_hold <= (state == UC_READ) && i_mem_valid;
            if(state == IDLE)
                uc_issued <= o_mem_ren && uc_load;
            else if(state == UC_READ && o_mem_ren)
                uc_issued <= 1'b1;
            if((state == UC_READ) && i_mem_valid)
                uc_rdata <= i_mem_rdata;
        end
    end

endmodule

`default_nettype wire
