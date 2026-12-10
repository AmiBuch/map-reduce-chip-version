`default_nettype none

// mc_sched: tier 1 memory-mapped lease scheduler (SPEC sections 6 and 7).
module mc_sched (
    input  wire         i_clk,
    input  wire         i_rst,
    // Lease length, static during a run
    input  wire [31:0]  i_lease_cfg,
    // MMIO access (one per cycle)
    input  wire         i_req,
    input  wire         i_wen,
    input  wire [ 1:0]  i_core,
    input  wire [ 7:0]  i_addr,
    input  wire [31:0]  i_wdata,
    output reg  [31:0]  o_rdata,
    // Store hook (tier 1: always allow)
    input  wire         i_hook_valid,
    input  wire [ 1:0]  i_hook_core,
    input  wire [31:0]  i_hook_addr,
    input  wire [31:0]  i_hook_wdata,
    output wire         o_hook_allow,
    // Status
    output wire         o_job_done,
    output wire         o_started,
    output wire [ 1:0]  o_phase,
    output wire [ 3:0]  o_suspect,
    output wire [31:0]  o_now,
    // Event counters (sim statistics); per-core and per-phase values are 32-bit slices
    output wire [127:0] o_cnt_grants,
    output wire [127:0] o_cnt_steals,
    output wire [127:0] o_cnt_done_ok,
    output wire [127:0] o_cnt_done_stale,
    output wire [31:0]  o_cnt_expiries,
    output wire [31:0]  o_cnt_false_susp,
    output wire [31:0]  o_cnt_abandons,
    output wire [127:0] o_ph_cycle,
    output wire [31:0]  o_end_cycle,
    output wire [31:0]  o_start_cycle
);
    localparam [1:0] ST_PEND  = 2'd0;
    localparam [1:0] ST_LEASE = 2'd1;
    localparam [1:0] ST_DONE  = 2'd2;

    localparam [31:0] TOK_WAIT = 32'hFFFF_FFFE;
    localparam [31:0] TOK_END  = 32'hFFFF_FFFF;

    // Global registers
    reg  [31:0] now;
    reg  [31:0] lease;
    reg         started;
    reg         finished;
    reg  [ 1:0] cur_phase;
    reg  [ 6:0] cfg_n       [0:3];
    reg  [31:0] cfg_outbase [0:3];
    reg  [ 4:0] cfg_slotlog2[0:3];
    reg  [ 3:0] suspect;

    // MMIO decode
    wire rd       = i_req && !i_wen;
    wire wr       = i_req &&  i_wen;
    // Offset is addr[7:2]
    wire [5:0] woff = i_addr[7:2];
    wire task_rd  = rd && (woff == 6'h01);    // 0x04
    wire done_wr  = wr && (woff == 6'h02);    // 0x08
    wire hb_wr    = wr && (woff == 6'h03);    // 0x0C
    wire start_wr = wr && (woff == 6'h10);    // 0x40
    wire cfg_wr   = wr && !started;
    wire [1:0] cfg_k = i_addr[3:2];

    // TASK read that reaches the abandon step (SPEC 7.3 step 3)
    wire task_act = task_rd && started && !finished;

    // Task table. Priority: phase start > grant > abandon > expiry; DONE, HEARTBEAT beat expiry.
    wire [1:0]  st_w  [0:63];
    wire [7:0]  ep_w  [0:63];
    wire [1:0]  own_w [0:63];
    wire [63:0] is_done;
    wire [63:0] is_pend;
    wire [63:0] held;       // LEASED by the requesting core
    wire [63:0] abandon_g;
    wire [63:0] pend_eff;
    wire [63:0] grant_g;
    wire [63:0] done_g;
    wire [63:0] hb_g;
    wire [63:0] exp_g;
    wire [3:0]  exp_core_c [0:64];

    wire        phase_go;
    wire [6:0]  n_new;
    wire [6:0]  base_new;
    wire        grant;
    wire [5:0]  sel_idx;    // phase-local index of the selected task
    wire [5:0]  sel_g;      // its global id
    wire [5:0]  t_g;        // global id named by a DONE token
    reg  [6:0]  base_cur;   // global id of task 0 of the current phase
    reg  [6:0]  n_cur;      // number of tasks in the current phase
    wire        done_ok;
    wire [31:0] dl_new = now + lease;

    assign exp_core_c[0] = 4'd0;

    genvar g;
    generate for (g = 0; g < 64; g = g + 1) begin : g_task
        reg [1:0]  st;
        reg [7:0]  ep;
        reg [1:0]  own;
        reg [31:0] dl;
        wire [5:0] gid = g;
        // Entry belongs to the phase that starts this cycle
        wire in_new = ({1'b0, gid} >= base_new) &&
                      ({2'b00, gid} < ({1'b0, base_new} + {1'b0, n_new}));

        assign st_w[g]  = st;
        assign ep_w[g]  = ep;
        assign own_w[g] = own;

        assign is_done[g]   = (st == ST_DONE);
        assign is_pend[g]   = (st == ST_PEND);
        assign held[g]      = (st == ST_LEASE) && (own == i_core);
        assign abandon_g[g] = task_act && held[g];
        assign pend_eff[g]  = is_pend[g] || abandon_g[g];
        assign grant_g[g]   = grant && (sel_g == gid);
        assign done_g[g]    = done_ok && (t_g == gid);
        assign hb_g[g]      = hb_wr && held[g];
        assign exp_g[g]     = (st == ST_LEASE) && (now > dl) &&
                              !done_g[g] && !abandon_g[g] && !hb_g[g];

        assign exp_core_c[g+1] = exp_core_c[g] |
                                 ({4{exp_g[g]}} & {(own == 2'd3), (own == 2'd2),
                                                   (own == 2'd1), (own == 2'd0)});

        always @(posedge i_clk) begin
            if (i_rst) begin
                st  <= ST_DONE;
                ep  <= 8'd0;
                own <= 2'd0;
                dl  <= 32'd0;
            end else if (phase_go && in_new) begin
                st  <= ST_PEND;
                ep  <= 8'd0;
            end else if (grant_g[g]) begin
                st  <= ST_LEASE;
                own <= i_core;
                dl  <= dl_new;
                ep  <= ep + {7'd0, abandon_g[g]};
            end else if (abandon_g[g] || exp_g[g]) begin
                st  <= ST_PEND;
                ep  <= ep + 8'd1;
            end else if (done_g[g]) begin
                st  <= ST_DONE;
            end else if (hb_g[g]) begin
                dl  <= dl_new;
            end
        end
    end endgenerate

    wire any_abandon = (abandon_g != 64'd0);
    wire [3:0] exp_core = exp_core_c[64];

    // Task selection (SPEC 7.3 step 5)
    genvar h, j;
    // Rotate PENDING into phase-local order; mask i >= N
    wire [63:0] pend_rot;
    wire [63:0] lt_n;
    mc_rotr64 u_rot (.i_v(pend_eff), .i_sh(base_cur[5:0]), .o_v(pend_rot));
    generate for (j = 0; j < 64; j = j + 1) begin : g_lt
        wire [6:0] jj = j;
        assign lt_n[j] = (jj < n_cur);
    end endgenerate
    wire [63:0] pend_loc = pend_rot & lt_n;

    // Queue h holds local indices i with i[1:0] == h
    wire [63:0] qflat;      // queue h is qflat[(h << 4) +: 16]
    wire [19:0] qcnt_f;     // count of queue h is qcnt_f[((h << 2) + h) +: 5]
    generate for (h = 0; h < 4; h = h + 1) begin : g_queue
        for (j = 0; j < 16; j = j + 1) begin : g_bit
            assign qflat[(h << 4) + j] = pend_loc[(j << 2) + h];
        end
        mc_popcnt16 u_cnt (.i_v(qflat[(h << 4) +: 16]), .o_cnt(qcnt_f[((h << 2) + h) +: 5]));
    end endgenerate
    wire [15:0] qv0 = qflat[15:0];
    wire [15:0] qv1 = qflat[31:16];
    wire [15:0] qv2 = qflat[47:32];
    wire [15:0] qv3 = qflat[63:48];
    wire [4:0]  qn0 = qcnt_f[4:0];
    wire [4:0]  qn1 = qcnt_f[9:5];
    wire [4:0]  qn2 = qcnt_f[14:10];
    wire [4:0]  qn3 = qcnt_f[19:15];

    // First choice: own queue, lowest index.
    wire [15:0] own_v   = (i_core == 2'd0) ? qv0 : (i_core == 2'd1) ? qv1 :
                          (i_core == 2'd2) ? qv2 : qv3;
    wire        own_any = (own_v != 16'd0);
    wire [3:0]  own_pos;
    mc_lowest16 u_own (.i_v(own_v), .o_pos(own_pos));

    // Steal: other core with the most PENDING tasks; ties go to the first in ring order
    wire [1:0] c1 = i_core + 2'd1;
    wire [1:0] c2 = i_core + 2'd2;
    wire [1:0] c3 = i_core + 2'd3;
    wire [4:0] n1 = (c1 == 2'd0) ? qn0 : (c1 == 2'd1) ? qn1 : (c1 == 2'd2) ? qn2 : qn3;
    wire [4:0] n2 = (c2 == 2'd0) ? qn0 : (c2 == 2'd1) ? qn1 : (c2 == 2'd2) ? qn2 : qn3;
    wire [4:0] n3 = (c3 == 2'd0) ? qn0 : (c3 == 2'd1) ? qn1 : (c3 == 2'd2) ? qn2 : qn3;
    wire [1:0] b12  = (n2 > n1) ? c2 : c1;
    wire [4:0] nb12 = (n2 > n1) ? n2 : n1;
    wire [1:0] best = (n3 > nb12) ? c3 : b12;
    wire [4:0] nbest = (n3 > nb12) ? n3 : nb12;
    wire       steal_any = (nbest != 5'd0);

    wire [15:0] vic_v = (best == 2'd0) ? qv0 : (best == 2'd1) ? qv1 :
                        (best == 2'd2) ? qv2 : qv3;
    wire [15:0] vic_rev;
    generate for (j = 0; j < 16; j = j + 1) begin : g_rev
        assign vic_rev[j] = vic_v[15 - j];
    end endgenerate
    wire [3:0] vic_lo_rev;
    mc_lowest16 u_vic (.i_v(vic_rev), .o_pos(vic_lo_rev));
    wire [3:0] vic_pos = ~vic_lo_rev;   // 15 - x

    wire       sel_any  = own_any || steal_any;
    wire       is_steal = !own_any && steal_any;
    wire [1:0] sel_q    = own_any ? i_core  : best;
    wire [3:0] sel_pos  = own_any ? own_pos : vic_pos;
    assign     sel_idx  = {sel_pos, sel_q};
    assign     grant    = task_act && sel_any;
    assign     sel_g    = sel_idx + base_cur[5:0];

    wire [7:0]  tok_ep = ep_w[sel_g] + {7'd0, abandon_g[sel_g]};
    wire [31:0] token  = {12'd0, 2'b00, cur_phase, tok_ep, 2'b00, sel_idx};

    wire [31:0] task_rdata = !started ? TOK_WAIT :
                             finished ? TOK_END  :
                             sel_any  ? token    : TOK_WAIT;

    // DONE check: word must equal the issued token and index must be in range (SPEC 7.4)
    assign t_g = i_wdata[5:0] + base_cur[5:0];
    assign done_ok = done_wr &&
                     (i_wdata[31:18] == 14'd0) &&
                     (i_wdata[7:0] < {1'b0, n_cur}) &&
                     (i_wdata[17:16] == cur_phase) &&
                     (st_w[t_g] == ST_LEASE) &&
                     (own_w[t_g] == i_core) &&
                     (ep_w[t_g] == i_wdata[15:8]);
    wire done_stale = done_wr && !done_ok;

    // Phase control: the DONE that completes a phase starts the next one in its own cycle
    wire       all_done    = ((is_done | done_g) == {64{1'b1}});
    wire       adv         = started && !finished && done_ok && all_done;
    wire [1:0] next_k      = cur_phase + 2'd1;
    wire       next_exists = (cur_phase != 2'd3) && (cfg_n[next_k] != 7'd0);
    wire       start_go    = start_wr && !started;
    wire       start_empty = start_go && (cfg_n[0] == 7'd0);   // SPEC C9
    assign     phase_go    = (start_go && !start_empty) || (adv && next_exists);
    assign     n_new       = start_go ? cfg_n[0] : cfg_n[next_k];
    assign     base_new    = start_go ? 7'd0 : (base_cur + n_cur);
    wire [1:0] new_phase   = start_go ? 2'd0 : next_k;
    wire       finish_now  = start_empty || (adv && !next_exists);

    // PH_NTASKS is 7 bits wide
    wire [6:0] n_wr = i_wdata[6:0];

    // Event counters
    reg [31:0] cnt_grants    [0:3];
    reg [31:0] cnt_steals    [0:3];
    reg [31:0] cnt_done_ok   [0:3];
    reg [31:0] cnt_done_stale[0:3];
    reg [31:0] cnt_expiries;
    reg [31:0] cnt_false_susp;
    reg [31:0] cnt_abandons;
    reg [31:0] ph_cycle      [0:3];
    reg [31:0] end_cycle;
    reg [31:0] start_cycle;

    wire [6:0] exp_num;
    mc_popcnt64 u_expcnt (.i_v(exp_g), .o_cnt(exp_num));

    wire susp_hit = task_act && suspect[i_core];

    always @(posedge i_clk) begin
        if (i_rst) begin
            now       <= 32'd0;
            lease     <= i_lease_cfg;
            started   <= 1'b0;
            finished  <= 1'b0;
            cur_phase <= 2'd0;
            base_cur  <= 7'd0;
            n_cur     <= 7'd0;
            suspect   <= 4'd0;
            cfg_n[0] <= 7'd0; cfg_n[1] <= 7'd0; cfg_n[2] <= 7'd0; cfg_n[3] <= 7'd0;
            cfg_outbase[0] <= 32'd0; cfg_outbase[1] <= 32'd0;
            cfg_outbase[2] <= 32'd0; cfg_outbase[3] <= 32'd0;
            cfg_slotlog2[0] <= 5'd0; cfg_slotlog2[1] <= 5'd0;
            cfg_slotlog2[2] <= 5'd0; cfg_slotlog2[3] <= 5'd0;
            cnt_grants[0] <= 32'd0; cnt_grants[1] <= 32'd0;
            cnt_grants[2] <= 32'd0; cnt_grants[3] <= 32'd0;
            cnt_steals[0] <= 32'd0; cnt_steals[1] <= 32'd0;
            cnt_steals[2] <= 32'd0; cnt_steals[3] <= 32'd0;
            cnt_done_ok[0] <= 32'd0; cnt_done_ok[1] <= 32'd0;
            cnt_done_ok[2] <= 32'd0; cnt_done_ok[3] <= 32'd0;
            cnt_done_stale[0] <= 32'd0; cnt_done_stale[1] <= 32'd0;
            cnt_done_stale[2] <= 32'd0; cnt_done_stale[3] <= 32'd0;
            cnt_expiries   <= 32'd0;
            cnt_false_susp <= 32'd0;
            cnt_abandons   <= 32'd0;
            ph_cycle[0] <= 32'd0; ph_cycle[1] <= 32'd0;
            ph_cycle[2] <= 32'd0; ph_cycle[3] <= 32'd0;
            end_cycle <= 32'd0;
            start_cycle <= 32'd0;
        end else begin
            now <= now + 32'd1;

            // Configuration (ignored after START)
            if (cfg_wr) begin
                case (i_addr[7:4])
                    4'h1:    cfg_n[cfg_k]        <= n_wr;
                    4'h2:    cfg_outbase[cfg_k]  <= i_wdata;
                    4'h3:    cfg_slotlog2[cfg_k] <= i_wdata[4:0];
                    default: ;
                endcase
            end

            // Phase control
            if (start_go) begin
                started     <= 1'b1;
                start_cycle <= now;
            end
            if (phase_go) begin
                cur_phase <= new_phase;
                base_cur  <= base_new;
                n_cur     <= n_new;
                ph_cycle[new_phase] <= now;
            end
            if (finish_now) begin
                finished  <= 1'b1;
                end_cycle <= now;
            end

            // Suspect flags: set by expiry, cleared by a TASK read
            suspect <= (suspect & ~({4{task_act}} & {(i_core == 2'd3), (i_core == 2'd2),
                                                     (i_core == 2'd1), (i_core == 2'd0)}))
                       | exp_core;

            // Counters
            if (grant)
                cnt_grants[i_core] <= cnt_grants[i_core] + 32'd1;
            if (grant && is_steal)
                cnt_steals[i_core] <= cnt_steals[i_core] + 32'd1;
            if (done_ok)
                cnt_done_ok[i_core] <= cnt_done_ok[i_core] + 32'd1;
            if (done_stale)
                cnt_done_stale[i_core] <= cnt_done_stale[i_core] + 32'd1;
            cnt_expiries <= cnt_expiries + {25'd0, exp_num};
            if (susp_hit)
                cnt_false_susp <= cnt_false_susp + 32'd1;
            if (any_abandon)
                cnt_abandons <= cnt_abandons + 32'd1;
        end
    end

    // MMIO read data
    always @(*) begin
        case (woff)
            6'h00:   o_rdata = {30'd0, i_core};       // CORE_ID 0x00
            6'h01:   o_rdata = task_rdata;            // TASK    0x04
            6'h11:   o_rdata = {30'd0, cur_phase};    // PHASE   0x44
            6'h12:   o_rdata = now;                   // CYCLE   0x48
            default: o_rdata = 32'd0;
        endcase
    end

    // Outputs
    assign o_hook_allow = 1'b1;
    assign o_job_done   = finished;
    assign o_started    = started;
    assign o_phase      = cur_phase;
    assign o_suspect    = suspect;
    assign o_now        = now;

    assign o_cnt_grants     = {cnt_grants[3], cnt_grants[2], cnt_grants[1], cnt_grants[0]};
    assign o_cnt_steals     = {cnt_steals[3], cnt_steals[2], cnt_steals[1], cnt_steals[0]};
    assign o_cnt_done_ok    = {cnt_done_ok[3], cnt_done_ok[2], cnt_done_ok[1], cnt_done_ok[0]};
    assign o_cnt_done_stale = {cnt_done_stale[3], cnt_done_stale[2],
                               cnt_done_stale[1], cnt_done_stale[0]};
    assign o_cnt_expiries   = cnt_expiries;
    assign o_cnt_false_susp = cnt_false_susp;
    assign o_cnt_abandons   = cnt_abandons;
    assign o_ph_cycle       = {ph_cycle[3], ph_cycle[2], ph_cycle[1], ph_cycle[0]};
    assign o_end_cycle      = end_cycle;
    assign o_start_cycle    = start_cycle;
endmodule

// Barrel rotator: o_v[i] = i_v[(i + i_sh) mod 64]
module mc_rotr64 (
    input  wire [63:0] i_v,
    input  wire [ 5:0] i_sh,
    output wire [63:0] o_v
);
    wire [63:0] s1 = i_sh[0] ? {i_v[0],      i_v[63:1]}  : i_v;
    wire [63:0] s2 = i_sh[1] ? {s1[1:0],     s1[63:2]}   : s1;
    wire [63:0] s3 = i_sh[2] ? {s2[3:0],     s2[63:4]}   : s2;
    wire [63:0] s4 = i_sh[3] ? {s3[7:0],     s3[63:8]}   : s3;
    wire [63:0] s5 = i_sh[4] ? {s4[15:0],    s4[63:16]}  : s4;
    assign      o_v = i_sh[5] ? {s5[31:0],   s5[63:32]}  : s5;
endmodule

// Index of the lowest set bit (0 if none)
module mc_lowest16 (
    input  wire [15:0] i_v,
    output wire [ 3:0] o_pos
);
    wire       b3 = (i_v[7:0] == 8'd0);
    wire [7:0] v8 = b3 ? i_v[15:8] : i_v[7:0];
    wire       b2 = (v8[3:0] == 4'd0);
    wire [3:0] v4 = b2 ? v8[7:4] : v8[3:0];
    wire       b1 = (v4[1:0] == 2'd0);
    wire [1:0] v2 = b1 ? v4[3:2] : v4[1:0];
    wire       b0 = !v2[0];
    assign o_pos = {b3, b2, b1, b0};
endmodule

// Population count, 16 bits
module mc_popcnt16 (
    input  wire [15:0] i_v,
    output wire [ 4:0] o_cnt
);
    wire [4:0] s [0:16];
    assign s[0] = 5'd0;
    genvar k;
    generate for (k = 0; k < 16; k = k + 1) begin : g_add
        assign s[k+1] = s[k] + {4'd0, i_v[k]};
    end endgenerate
    assign o_cnt = s[16];
endmodule

// Population count, 64 bits
module mc_popcnt64 (
    input  wire [63:0] i_v,
    output wire [ 6:0] o_cnt
);
    wire [4:0] c0, c1, c2, c3;
    mc_popcnt16 u0 (.i_v(i_v[15:0]),  .o_cnt(c0));
    mc_popcnt16 u1 (.i_v(i_v[31:16]), .o_cnt(c1));
    mc_popcnt16 u2 (.i_v(i_v[47:32]), .o_cnt(c2));
    mc_popcnt16 u3 (.i_v(i_v[63:48]), .o_cnt(c3));
    assign o_cnt = {2'd0, c0} + {2'd0, c1} + {2'd0, c2} + {2'd0, c3};
endmodule

`default_nettype wire
