`timescale 1ns/1ps
`default_nettype none

// tb_memsys: random test of mc_port + mc_memsys with behavioural masters.
//
// Masters 0..NM-1 behave like the Project 7 cache: each is clocked by
// clk & ce[m], drives ren/wen combinationally from `ready`, and consumes one
// response per enabled edge when `valid` is high.
//
// Fault patterns (ce changes only at negedge):
//   master 0: ce always 1
//   master 1: straggler, ce = 1 on 1 cycle in SLOW_D
//   master 2: random ce (50 %)
//   master 3: greedy (up to 14 reads in flight), crashes at cycle CRASH_AT
//
// Scoreboard (independent of the DUT internals except the grant tap):
//   - every grant matches the next un-granted request of that master (FIFO
//     order, no invented requests, a crashed core is never sampled);
//   - a reference memory is updated in grant order; each read gets the value
//     of the latest earlier write (byte masks honoured, hook allow honoured);
//   - MMIO reads get the stub value computed at grant time; MMIO never
//     touches the RAM;
//   - each response matches the oldest outstanding read of that master
//     (per-port order, no lost or duplicated responses);
//   - responses never arrive earlier than LAT cycles after the grant;
//   - round robin: a waiting port sees at most NM-1 other grants;
//   - live masters finish all their operations (a crashed port never
//     blocks the others); live ports drop nothing; the crashed port's drop
//     counter equals (granted reads - consumed reads - 8) when positive.
module tb_memsys;
    parameter LAT    = 4;
    parameter INTV   = 1;
    parameter NM     = 4;
    parameter NOPS   = 3000;
    parameter SLOW_D = 3;

    reg clk = 0;
    reg rst = 1;
    always #5 clk = ~clk;

    integer seed;
    integer seed0;
    integer crash_at;
    integer cycle = 0;
    integer errors = 0;
    always @(posedge clk) cycle <= cycle + 1;

    // ---------------- DUT ----------------
    reg  [NM-1:0]      ce;
    wire [NM-1:0]      ready, valid;
    wire [32*NM-1:0]   rdata;
    wire [32*NM-1:0]   m_addr, m_wdata;
    wire [NM-1:0]      m_ren, m_wen;
    wire [4*NM-1:0]    m_mask;

    wire        mmio_req, mmio_wen;
    wire [ 1:0] mmio_core;
    wire [ 7:0] mmio_addr;
    wire [31:0] mmio_wdata;
    reg  [31:0] mmio_rdata;
    wire        hook_valid;
    wire [ 1:0] hook_core;
    wire [31:0] hook_addr, hook_wdata;
    reg         hook_allow;
    wire        wild;
    wire [32*NM-1:0] drops;
    wire        grant;
    wire [ 1:0] grant_core;

    mc_memsys #(.NCORES(NM), .ABITS(16), .MEM_LATENCY(LAT), .MEM_INTERVAL(INTV),
                .HAS_MMIO(1), .SIDE(0)) dut (
        .i_clk(clk), .i_rst(rst), .i_ce(ce),
        .o_ready(ready), .i_addr(m_addr), .i_ren(m_ren), .i_wen(m_wen),
        .i_wdata(m_wdata), .i_mask(m_mask), .o_valid(valid), .o_rdata(rdata),
        .o_mmio_req(mmio_req), .o_mmio_wen(mmio_wen), .o_mmio_core(mmio_core),
        .o_mmio_addr(mmio_addr), .o_mmio_wdata(mmio_wdata), .i_mmio_rdata(mmio_rdata),
        .o_hook_valid(hook_valid), .o_hook_core(hook_core), .o_hook_addr(hook_addr),
        .o_hook_wdata(hook_wdata), .i_hook_allow(hook_allow),
        .o_wild(wild), .o_drops(drops), .o_grant(grant), .o_grant_core(grant_core)
    );

    // ---------------- MMIO stub ----------------
    // Read value = {8'hA5, core, offset, 14-bit sequence}; the sequence
    // counts MMIO accesses. The TB model recomputes it at grant time.
    reg [13:0] mmio_seq = 0;
    always @(*) mmio_rdata = {8'hA5, mmio_core, mmio_addr, mmio_seq};
    always @(posedge clk) if (mmio_req) mmio_seq <= mmio_seq + 1;
    // Random allow (tier 1 ties it to 1; the memsys must honour it).
    always @(negedge clk) hook_allow <= ($random(seed) & 7) != 0;

    // ---------------- per-master request queues (issue order) ----------------
    localparam QN = 4096;
    reg [31:0] iq_addr  [0:NM-1][0:QN-1];
    reg        iq_wen   [0:NM-1][0:QN-1];
    reg [31:0] iq_wdata [0:NM-1][0:QN-1];
    reg [ 3:0] iq_mask  [0:NM-1][0:QN-1];
    integer    iq_tail  [0:NM-1];   // issued
    integer    iq_gnt   [0:NM-1];   // granted
    // expected responses (grant order)
    reg [31:0] eq_val   [0:NM-1][0:QN-1];
    integer    eq_time  [0:NM-1][0:QN-1];
    integer    eq_tail  [0:NM-1];
    integer    eq_head  [0:NM-1];   // consumed
    integer    reads_issued [0:NM-1];
    integer    done_ops [0:NM-1];

    // ---------------- reference memory ----------------
    reg [31:0] refmem [0:65535];
    integer i, k;
    initial begin
        for (i = 0; i < 65536; i = i + 1) begin
            refmem[i] = 32'h0;
            dut.ram[i] = 32'h0;
        end
        for (k = 0; k < NM; k = k + 1) begin
            iq_tail[k] = 0; iq_gnt[k] = 0; eq_tail[k] = 0; eq_head[k] = 0;
            reads_issued[k] = 0; done_ops[k] = 0;
        end
    end

    // ---------------- grant tap: model in grant order ----------------
    reg [NM-1:0] gnt_seen;
    integer waitcnt [0:NM-1];
    integer wild_count = 0;
    reg [31:0] gaddr, gwdata, bm, expv;
    reg        gwen;
    reg [3:0]  gmask;
    integer    gc, gi;
    always @(posedge clk) begin
        if (!rst) begin
            // round-robin check
            for (k = 0; k < NM; k = k + 1) begin
                if (dut.req_valid[k] && !dut.gnt[k] && grant) begin
                    waitcnt[k] = waitcnt[k] + 1;
                    if (waitcnt[k] > NM - 1) begin
                        $display("ERROR: port %0d starved (%0d other grants)", k, waitcnt[k]);
                        errors = errors + 1;
                    end
                end
                if (dut.gnt[k] || !dut.req_valid[k]) waitcnt[k] = 0;
            end
            if (wild) wild_count = wild_count + 1;
            if (grant) begin
                gc = grant_core;
                gaddr = dut.g_addr; gwen = dut.g_wen; gwdata = dut.g_wdata; gmask = dut.g_mask;
                gi = iq_gnt[gc];
                if (gi >= iq_tail[gc]) begin
                    $display("ERROR: grant to port %0d with no issued request (t=%0d)", gc, cycle);
                    errors = errors + 1;
                end else if (iq_addr[gc][gi % QN] !== gaddr || iq_wen[gc][gi % QN] !== gwen ||
                             (gwen && (iq_wdata[gc][gi % QN] !== gwdata || iq_mask[gc][gi % QN] !== gmask))) begin
                    $display("ERROR: port %0d grant #%0d mismatch: got a=%h w=%b d=%h exp a=%h w=%b d=%h",
                             gc, gi, gaddr, gwen, gwdata, iq_addr[gc][gi % QN], iq_wen[gc][gi % QN],
                             iq_wdata[gc][gi % QN]);
                    errors = errors + 1;
                end
                iq_gnt[gc] = gi + 1;
                // hook
                if (hook_valid !== gwen || (gwen && (hook_core !== gc || hook_addr !== gaddr ||
                                                     hook_wdata !== gwdata))) begin
                    $display("ERROR: store hook mismatch at t=%0d", cycle);
                    errors = errors + 1;
                end
                if (gaddr[31:30] == 2'b11) begin
                    if (!mmio_req || mmio_core !== gc || mmio_addr !== gaddr[7:0] || mmio_wen !== gwen) begin
                        $display("ERROR: MMIO decode mismatch at t=%0d", cycle);
                        errors = errors + 1;
                    end
                    if (!gwen) begin
                        expv = {8'hA5, gc[1:0], gaddr[7:0], mmio_seq};
                        eq_val[gc][eq_tail[gc] % QN] = expv;
                        eq_time[gc][eq_tail[gc] % QN] = cycle;
                        eq_tail[gc] = eq_tail[gc] + 1;
                    end
                end else begin
                    if (mmio_req) begin
                        $display("ERROR: RAM access raised mmio_req at t=%0d", cycle);
                        errors = errors + 1;
                    end
                    if (gwen) begin
                        if (hook_allow) begin
                            bm = {{8{gmask[3]}}, {8{gmask[2]}}, {8{gmask[1]}}, {8{gmask[0]}}};
                            refmem[gaddr[17:2]] = (refmem[gaddr[17:2]] & ~bm) | (gwdata & bm);
                        end
                    end else begin
                        eq_val[gc][eq_tail[gc] % QN] = refmem[gaddr[17:2]];
                        eq_time[gc][eq_tail[gc] % QN] = cycle;
                        eq_tail[gc] = eq_tail[gc] + 1;
                    end
                end
            end
        end else begin
            for (k = 0; k < NM; k = k + 1) waitcnt[k] = 0;
        end
    end

    // ---------------- interval check ----------------
    integer last_grant = -1000;
    always @(posedge clk) begin
        if (!rst && grant) begin
            if (cycle - last_grant < INTV) begin
                $display("ERROR: grants %0d cycles apart, MEM_INTERVAL=%0d", cycle - last_grant, INTV);
                errors = errors + 1;
            end
            last_grant = cycle;
        end
    end

    // ---------------- ready = "request FIFO not full" (depth 2) ----------------
    // Accepted-but-ungranted requests come from the scoreboard queues only.
    integer pq;
    always @(negedge clk) begin
        if (!rst && cycle > 2) begin
            for (pq = 0; pq < NM; pq = pq + 1) begin
                if (ready[pq] !== ((iq_tail[pq] - iq_gnt[pq]) < 2)) begin
                    $display("ERROR: port %0d ready=%b with %0d queued requests (t=%0d)",
                             pq, ready[pq], iq_tail[pq] - iq_gnt[pq], cycle);
                    errors = errors + 1;
                end
            end
        end
    end

    // ---------------- ce patterns (negedge only) ----------------
    integer slow_ctr = 0;
    always @(negedge clk) begin
        if (rst) ce <= {NM{1'b1}};
        else begin
            slow_ctr = (slow_ctr + 1) % SLOW_D;
            ce[0] <= 1'b1;
            if (NM > 1) ce[1] <= (slow_ctr == 0);
            if (NM > 2) ce[2] <= ($random(seed) & 1);
            if (NM > 3) ce[3] <= (cycle < crash_at);
        end
    end

    // ---------------- behavioural masters ----------------
    genvar m;
    generate for (m = 0; m < NM; m = m + 1) begin : g_m
        wire gclk = clk & ce[m];
        reg        want;
        reg        w_wen;
        reg [31:0] w_addr, w_wdata;
        reg [3:0]  w_mask;
        integer    outst = 0;
        integer    issued = 0;
        integer    max_out;
        integer    r;
        reg [31:0] got;
        integer    hi;

        initial max_out = (m == 3) ? 16 : 8;

        assign m_ren[m] = want && !w_wen && ready[m];
        assign m_wen[m] = want &&  w_wen && ready[m];
        assign m_addr[32*m +: 32]  = w_addr;
        assign m_wdata[32*m +: 32] = w_wdata;
        assign m_mask[4*m +: 4]    = w_mask;

        reg        n_want, n_wen;
        reg [31:0] n_addr, n_wdata;
        reg [3:0]  n_mask;
        reg        inject_wild = 0;

        // Computes the next request into n_* (blocking temporaries only).
        task new_req;
            begin
                r = $random(seed);
                if (issued >= NOPS) n_want = 0;
                else if ((r & 3) == 0) n_want = 0;     // idle sometimes
                else n_want = 1;
                n_wen = $random(seed) & 1;
                r = $random(seed) & 31;
                case ($random(seed) & 7)
                    0: n_addr = 32'hC002_0000 | ((r & 31) << 2);           // MMIO (RAM bits alias the test words)
                    1: n_addr = 32'h8002_0000 | (r << 2);                  // uncached alias
                    default: n_addr = 32'h0002_0000 | (r << 2);
                endcase
                n_wdata = $random(seed);
                n_mask  = (($random(seed) & 3) == 0) ? ($random(seed) & 15) : 4'hF;
                if (m == 3) begin            // greedy master: reads only, no idle
                    n_want = (issued < NOPS);
                    n_wen  = 0;
                    if (n_addr[31:30] == 2'b11) n_addr = 32'h0002_0000 | (r << 2);
                end
                if (!n_wen && outst >= max_out) n_want = 0;
                if (inject_wild) begin
                    n_want = 1; n_wen = 1; n_addr = 32'h0004_0000; n_mask = 4'hF;
                    inject_wild = 0;
                end
            end
        endtask

        // Master outputs change only through nonblocking assignments, so the
        // memsys (posedge clk) always samples the pre-edge request.
        always @(posedge gclk) begin
            if (rst) begin
                outst = 0; issued = 0;
                want <= 0; w_wen <= 0; w_addr <= 0; w_wdata <= 0; w_mask <= 4'hF;
            end else begin
                // response (pre-edge valid/rdata)
                if (valid[m]) begin
                    got = rdata[32*m +: 32];
                    hi = eq_head[m];
                    if (hi >= eq_tail[m]) begin
                        $display("ERROR: port %0d unexpected (duplicate) response %h at t=%0d", m, got, cycle);
                        errors = errors + 1;
                    end else begin
                        if (got !== eq_val[m][hi % QN]) begin
                            $display("ERROR: port %0d read #%0d got %h exp %h (t=%0d)",
                                     m, hi, got, eq_val[m][hi % QN], cycle);
                            errors = errors + 1;
                        end
                        if (cycle < eq_time[m][hi % QN] + LAT) begin
                            $display("ERROR: port %0d response too early (grant %0d now %0d)",
                                     m, eq_time[m][hi % QN], cycle);
                            errors = errors + 1;
                        end
                        eq_head[m] = hi + 1;
                    end
                    outst = outst - 1;
                    done_ops[m] = done_ops[m] + 1;
                end
                // request accepted on this edge?
                if (want && ready[m]) begin
                    iq_addr[m][iq_tail[m] % QN]  = w_addr;
                    iq_wen[m][iq_tail[m] % QN]   = w_wen;
                    iq_wdata[m][iq_tail[m] % QN] = w_wdata;
                    iq_mask[m][iq_tail[m] % QN]  = w_mask;
                    iq_tail[m] = iq_tail[m] + 1;
                    issued = issued + 1;
                    if (!w_wen) begin
                        outst = outst + 1;
                        reads_issued[m] = reads_issued[m] + 1;
                    end else
                        done_ops[m] = done_ops[m] + 1;
                    new_req;
                    want <= n_want; w_wen <= n_wen; w_addr <= n_addr;
                    w_wdata <= n_wdata; w_mask <= n_mask;
                end else if (!want) begin
                    new_req;
                    want <= n_want; w_wen <= n_wen; w_addr <= n_addr;
                    w_wdata <= n_wdata; w_mask <= n_mask;
                end
            end
        end
    end endgenerate

    // ---------------- directed wild-address access ----------------
    // Master 0 makes one store to 0x0004_0000 (addr[29:18] != 0) at cycle 50.
    integer wild_expected = 0;

    // ---------------- run control ----------------
    integer all_done;
    integer t0;
    initial begin
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        seed0 = seed;
        crash_at = 300 + ({$random(seed)} % 1500);
        repeat (5) @(posedge clk);
        @(negedge clk) rst = 0;
        // one wild access from master 0 early in the run
        wait (cycle == 50);
        g_m[0].inject_wild = 1;
        wild_expected = 1;
        // wait for live masters
        t0 = cycle;
        all_done = 0;
        while (!all_done && cycle < 400000) begin
            @(posedge clk);
            all_done = 1;
            for (k = 0; k < NM; k = k + 1)
                if (!(NM > 3 && k == 3))
                    if (iq_tail[k] < NOPS || reads_issued[k] != eq_head[k]) all_done = 0;
        end
        repeat (50) @(posedge clk);
        if (!all_done) begin
            $display("ERROR: live masters did not finish (crashed port blocked?)");
            errors = errors + 1;
        end
        for (k = 0; k < NM; k = k + 1) begin
            if (!(NM > 3 && k == 3)) begin
                if (eq_head[k] != eq_tail[k] || iq_gnt[k] != iq_tail[k]) begin
                    $display("ERROR: port %0d lost responses/requests: eq %0d/%0d iq %0d/%0d",
                             k, eq_head[k], eq_tail[k], iq_gnt[k], iq_tail[k]);
                    errors = errors + 1;
                end
                if (drops[32*k +: 32] != 0) begin
                    $display("ERROR: live port %0d dropped %0d responses", k, drops[32*k +: 32]);
                    errors = errors + 1;
                end
            end
        end
        if (NM > 3) begin
            // crashed port: granted reads - consumed = in FIFO + dropped
            k = eq_tail[3] - eq_head[3];
            if (drops[32*3 +: 32] != ((k > 8) ? k - 8 : 0) || dut.g_port[3].u_port.r_count != ((k > 8) ? 8 : k)) begin
                $display("ERROR: crashed port accounting: pending %0d drops %0d fifo %0d",
                         k, drops[32*3 +: 32], dut.g_port[3].u_port.r_count);
                errors = errors + 1;
            end
            $display("INFO: crashed port 3 at cycle %0d: %0d reads unconsumed, %0d dropped",
                     crash_at, k, drops[32*3 +: 32]);
        end
        if (wild_count != wild_expected) begin
            $display("ERROR: wild count %0d expected %0d", wild_count, wild_expected);
            errors = errors + 1;
        end
        $display("INFO: LAT=%0d INTV=%0d seed=%0d ops: %0d %0d %0d %0d cycles=%0d",
                 LAT, INTV, seed0, done_ops[0], done_ops[1], done_ops[2], (NM>3)?done_ops[3]:0, cycle);
        if (errors == 0) $display("TB_MEMSYS PASS");
        else             $display("TB_MEMSYS FAIL errors=%0d", errors);
        $finish;
    end

    initial begin
        #50000000;
        $display("TB_MEMSYS FAIL global timeout");
        $finish;
    end
endmodule

`default_nettype wire
