`default_nettype none

// mc_sched_ext: UNFINISHED, UNVERIFIED. mc_sched plus lease-checked verification (SPEC_EXT).
module mc_sched_ext #(
    parameter VPOL     = 0,     // 0 OFF, 1 OPP, 2 OPP_WAIT, 3 FULL
    parameter FENCE_EN = 0,     // N2 lease fence
    parameter SAMPLE_S = 0,     // 0 = no forced sample, else S >= 2
    parameter Q        = 2,     // strikes before quarantine
    parameter STEAL_EN = 1      // 0 = home tasks only (tier 1 path)
) (
    input  wire         i_clk,
    input  wire         i_rst,
    input  wire [31:0]  i_lease_cfg,
    input  wire         i_req,
    input  wire         i_wen,
    input  wire [ 1:0]  i_core,
    input  wire [ 7:0]  i_addr,
    input  wire [31:0]  i_wdata,
    output reg  [31:0]  o_rdata,
    input  wire         i_hook_valid,
    input  wire [ 1:0]  i_hook_core,
    input  wire [31:0]  i_hook_addr,
    input  wire [31:0]  i_hook_wdata,
    output wire         o_hook_allow,
    output wire         o_job_done,
    output wire         o_started,
    output wire [ 1:0]  o_phase,
    output wire [ 3:0]  o_suspect,
    output wire [31:0]  o_now,
    // Tier 1 counters (COMMIT leases only)
    output wire [127:0] o_cnt_grants,
    output wire [127:0] o_cnt_steals,
    output wire [127:0] o_cnt_done_ok,
    output wire [127:0] o_cnt_done_stale,
    output wire [31:0]  o_cnt_expiries,
    output wire [31:0]  o_cnt_false_susp,
    output wire [31:0]  o_cnt_abandons,
    output wire [127:0] o_ph_cycle,
    output wire [31:0]  o_end_cycle,
    output wire [31:0]  o_start_cycle,
    // Extension counters and state
    output wire [31:0]  o_cnt_vgrants,      // plain VERIFY grants
    output wire [31:0]  o_cnt_vote_grants,  // VOTE grants
    output wire [31:0]  o_cnt_verified,     // tasks that became verified
    output wire [31:0]  o_cnt_mismatch,     // first-VERIFY fp mismatches
    output wire [31:0]  o_cnt_votes,        // votes with a majority
    output wire [31:0]  o_cnt_outv_comm,    // outvoted committers
    output wire [31:0]  o_cnt_outv_ver,     // outvoted verifiers
    output wire [31:0]  o_cnt_unresolved,   // votes with three different fps
    output wire [31:0]  o_cnt_recommit,     // re-commits started
    output wire [31:0]  o_cnt_vexpiries,    // VERIFY/VOTE lease expiries
    output wire [127:0] o_cnt_fence,        // fence drops per core
    output wire [15:0]  o_strikes,          // 4 bits per core
    output wire [ 3:0]  o_quarantined,
    output wire [63:0]  o_verified,
    output wire [63:0]  o_disputed
);
    localparam [1:0] ST_PEND  = 2'd0;
    localparam [1:0] ST_LEASE = 2'd1;
    localparam [1:0] ST_DONE  = 2'd2;

    localparam [31:0] TOK_WAIT = 32'hFFFF_FFFE;
    localparam [31:0] TOK_END  = 32'hFFFF_FFFF;
    localparam [31:0] FP_INIT  = 32'h811C_9DC5;

    localparam VON = (VPOL != 0);
    // Unsigned constants for comparisons
    localparam [3:0]  Q_U    = Q;
    localparam [15:0] SAMP_M = (SAMPLE_S >= 2) ? (SAMPLE_S - 1) : 0;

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
    wire [5:0] woff = i_addr[7:2];
    wire task_rd  = rd && (woff == 6'h01);    // 0x04
    wire done_wr  = wr && (woff == 6'h02);    // 0x08
    wire hb_wr    = wr && (woff == 6'h03);    // 0x0C
    wire start_wr = wr && (woff == 6'h10);    // 0x40
    wire cfg_wr   = wr && !started;
    wire [1:0] cfg_k = i_addr[3:2];

    wire task_act = task_rd && started && !finished;

    // Per-core extension state (declarations)
    reg  [ 5:0] cg    [0:3];    // global id of the last COMMIT grant
    reg  [15:0] ctok  [0:3];    // {phase, epoch, index} of that grant
    reg         vv    [0:3];    // VERIFY or VOTE lease valid
    reg  [ 5:0] vg    [0:3];
    reg         vvote [0:3];
    reg  [31:0] vdl   [0:3];
    reg  [15:0] vtok  [0:3];
    reg  [31:0] fp    [0:3];
    reg  [ 3:0] strikes [0:3];
    reg  [ 3:0] quar;
    wire [ 3:0] cval;           // COMMIT lease of core c is valid
    wire [ 3:0] vv_next;
    wire [ 5:0] vg_next [0:3];

    wire [3:0] core_oh = {(i_core == 2'd3), (i_core == 2'd2), (i_core == 2'd1), (i_core == 2'd0)};

    // Task table
    wire [1:0]  st_w  [0:63];
    wire [7:0]  ep_w  [0:63];
    wire [1:0]  own_w [0:63];
    wire [1:0]  comm_w[0:63];
    wire [1:0]  ver_w [0:63];
    wire [31:0] fpc_w [0:63];
    wire [31:0] fpv_w [0:63];
    wire [63:0] is_done;
    wire [63:0] is_pend;
    wire [63:0] held;
    wire [63:0] abandon_g;
    wire [63:0] pend_eff;
    wire [63:0] grant_g;
    wire [63:0] done_g;
    wire [63:0] hb_g;
    wire [63:0] exp_g;
    wire [3:0]  exp_core_c [0:64];
    wire [63:0] verified_v, disputed_v, recommit_v;
    wire [63:0] verified_nx, disputed_nx, done_nx, inver_nx;
    wire [63:0] inver_eff;      // in_verify, minus the requester's own abandoned lease
    wire [63:0] started_m, cur_m;
    wire [63:0] comm_is_c, ver_is_c, comm_is_rr;

    wire        phase_go;
    wire [6:0]  n_new;
    wire [6:0]  base_new;
    wire        grant;          // tier 1 path grant
    wire        rc_grant;       // re-commit path grant
    wire        v_grant;        // VERIFY or VOTE grant
    wire [5:0]  sel_idx;
    wire [5:0]  sel_g;
    wire [5:0]  rc_g;
    wire [5:0]  vsel_g;
    reg  [6:0]  base_cur;
    reg  [6:0]  n_cur;
    wire        done_ok;        // accepted COMMIT DONE
    wire        done_v_ok;      // accepted VERIFY/VOTE DONE
    wire [5:0]  t_g;
    wire [31:0] dl_new = now + lease;
    wire [7:0]  cur_end = {1'b0, base_cur} + {1'b0, n_cur};

    // VERIFY DONE outcome, applied to task vg[i_core]
    wire [5:0]  vg_cur   = vg[i_core];
    wire        vvote_c  = vvote[i_core];
    wire [31:0] fp_cur   = fp[i_core];
    wire        m_c      = (fp_cur == fpc_w[vg_cur]);
    wire        m_v      = (fp_cur == fpv_w[vg_cur]);
    wire ev_verified = done_v_ok && m_c;
    wire ev_mismatch = done_v_ok && !vvote_c && !m_c;
    wire ev_outv_ver = done_v_ok &&  vvote_c &&  m_c;
    wire ev_recommit = done_v_ok &&  vvote_c && !m_c &&  m_v;
    wire ev_unres    = done_v_ok &&  vvote_c && !m_c && !m_v;

    assign exp_core_c[0] = 4'd0;

    genvar g;
    generate for (g = 0; g < 64; g = g + 1) begin : g_task
        reg [1:0]  st;
        reg [7:0]  ep;
        reg [1:0]  own;
        reg [31:0] dl;
        // Extension state of the task
        reg [1:0]  committer;
        reg [31:0] fp_commit;
        reg        verified;
        reg        disputed;
        reg [1:0]  verifier;
        reg [31:0] fp_verify;
        reg        recommit;
        wire [5:0] gid = g;
        wire in_new = ({1'b0, gid} >= base_new) &&
                      ({2'b00, gid} < ({1'b0, base_new} + {1'b0, n_new}));

        assign st_w[g]   = st;
        assign ep_w[g]   = ep;
        assign own_w[g]  = own;
        assign comm_w[g] = committer;
        assign ver_w[g]  = verifier;
        assign fpc_w[g]  = fp_commit;
        assign fpv_w[g]  = fp_verify;
        assign verified_v[g] = verified;
        assign disputed_v[g] = disputed;
        assign recommit_v[g] = recommit;

        assign is_done[g]   = (st == ST_DONE);
        assign is_pend[g]   = (st == ST_PEND);
        assign held[g]      = (st == ST_LEASE) && (own == i_core);
        assign abandon_g[g] = task_act && held[g];
        assign pend_eff[g]  = is_pend[g] || abandon_g[g];
        assign grant_g[g]   = (grant && (sel_g == gid)) || (rc_grant && (rc_g == gid));
        assign done_g[g]    = done_ok && (t_g == gid);
        assign hb_g[g]      = hb_wr && held[g];
        assign exp_g[g]     = (st == ST_LEASE) && (now > dl) &&
                              !done_g[g] && !abandon_g[g] && !hb_g[g];

        assign exp_core_c[g+1] = exp_core_c[g] |
                                 ({4{exp_g[g]}} & {(own == 2'd3), (own == 2'd2),
                                                   (own == 2'd1), (own == 2'd0)});

        // Extension masks
        assign started_m[g]  = ({2'b00, gid} < cur_end);
        assign cur_m[g]      = ({1'b0, gid} >= base_cur) && ({2'b00, gid} < cur_end);
        assign comm_is_c[g]  = (committer == i_core);
        assign ver_is_c[g]   = (verifier == i_core);
        assign inver_eff[g]  = (vv[0] && (vg[0] == gid) && !(task_act && core_oh[0])) ||
                               (vv[1] && (vg[1] == gid) && !(task_act && core_oh[1])) ||
                               (vv[2] && (vg[2] == gid) && !(task_act && core_oh[2])) ||
                               (vv[3] && (vg[3] == gid) && !(task_act && core_oh[3]));
        assign inver_nx[g]   = (vv_next[0] && (vg_next[0] == gid)) ||
                               (vv_next[1] && (vg_next[1] == gid)) ||
                               (vv_next[2] && (vg_next[2] == gid)) ||
                               (vv_next[3] && (vg_next[3] == gid));

        // VERIFY DONE events for this task
        wire vhere   = done_v_ok && (vg_cur == gid);
        wire rc_here = vhere && ev_recommit;
        assign verified_nx[g] = (vhere && ev_verified) ? 1'b1 :
                                (rc_here || (vhere && ev_unres)) ? 1'b0 : verified;
        assign disputed_nx[g] = (vhere && ev_mismatch) ? 1'b1 :
                                (vhere && vvote_c) ? 1'b0 : disputed;
        assign done_nx[g]     = (is_done[g] && !rc_here) || done_g[g];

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
            end else if (rc_here) begin
                // Re-commit after an outvoted committer: new epoch
                st  <= ST_PEND;
                ep  <= ep + 8'd1;
            end else if (hb_g[g]) begin
                dl  <= dl_new;
            end
        end

        always @(posedge i_clk) begin
            if (i_rst) begin
                committer <= 2'd0;
                fp_commit <= 32'd0;
                verified  <= 1'b0;
                disputed  <= 1'b0;
                verifier  <= 2'd0;
                fp_verify <= 32'd0;
                recommit  <= 1'b0;
            end else if (phase_go && in_new) begin
                verified  <= 1'b0;
                disputed  <= 1'b0;
                recommit  <= 1'b0;
            end else begin
                verified <= verified_nx[g];
                disputed <= disputed_nx[g];
                if (done_g[g]) begin
                    committer <= i_core;
                    fp_commit <= fp_cur;
                    recommit  <= 1'b0;
                end else if (rc_here) begin
                    recommit  <= 1'b1;
                end
                if (vhere && ev_mismatch) begin
                    verifier  <= i_core;
                    fp_verify <= fp_cur;
                end
            end
        end
    end endgenerate

    wire any_vab = task_act && vv[i_core];
    wire any_abandon = (abandon_g != 64'd0) || any_vab;
    wire [3:0] exp_core = exp_core_c[64];
    wire all_done_now = (is_done == {64{1'b1}});

    // Task selection, tier 1 path
    genvar h, j;
    wire [63:0] pend_rot;
    wire [63:0] lt_n;
    // Re-commit tasks use their own path
    wire [63:0] pend_t1 = pend_eff & ~recommit_v;
    mc_rotr64 u_rot (.i_v(pend_t1), .i_sh(base_cur[5:0]), .o_v(pend_rot));
    generate for (j = 0; j < 64; j = j + 1) begin : g_lt
        wire [6:0] jj = j;
        assign lt_n[j] = (jj < n_cur);
    end endgenerate
    wire [63:0] pend_loc = pend_rot & lt_n;

    wire [63:0] qflat;
    wire [19:0] qcnt_f;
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

    wire [15:0] own_v   = (i_core == 2'd0) ? qv0 : (i_core == 2'd1) ? qv1 :
                          (i_core == 2'd2) ? qv2 : qv3;
    wire        own_any = (own_v != 16'd0);
    wire [3:0]  own_pos;
    mc_lowest16 u_own (.i_v(own_v), .o_pos(own_pos));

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
    // STEAL_EN = 0 disables stealing
    wire       steal_any = (STEAL_EN != 0) && (nbest != 5'd0);

    wire [15:0] vic_v = (best == 2'd0) ? qv0 : (best == 2'd1) ? qv1 :
                        (best == 2'd2) ? qv2 : qv3;
    wire [15:0] vic_rev;
    generate for (j = 0; j < 16; j = j + 1) begin : g_rev
        assign vic_rev[j] = vic_v[15 - j];
    end endgenerate
    wire [3:0] vic_lo_rev;
    mc_lowest16 u_vic (.i_v(vic_rev), .o_pos(vic_lo_rev));
    wire [3:0] vic_pos = ~vic_lo_rev;

    wire       sel_any  = own_any || steal_any;
    wire       is_steal = !own_any && steal_any;
    wire [1:0] sel_q    = own_any ? i_core  : best;
    wire [3:0] sel_pos  = own_any ? own_pos : vic_pos;
    assign     sel_idx  = {sel_pos, sel_q};
    assign     sel_g    = sel_idx + base_cur[5:0];

    wire [7:0]  tok_ep = ep_w[sel_g] + {7'd0, abandon_g[sel_g]};
    wire [31:0] token  = {12'd0, 2'b00, cur_phase, tok_ep, 2'b00, sel_idx};

    // Extension selection; cumulative phase bases
    wire [7:0] pb1 = {1'b0, cfg_n[0]};
    wire [7:0] pb2 = pb1 + {1'b0, cfg_n[1]};
    wire [7:0] pb3 = pb2 + {1'b0, cfg_n[2]};

    // Another core is live (not quarantined, not suspect)
    wire [3:0] healthy = ~quar & ~suspect;
    wire others_live = ((healthy & ~core_oh) != 4'd0);

    // Re-commit path: skip the old committer while another live core exists
    wire [63:0] rc_vec = pend_eff & recommit_v & ~(comm_is_c & {64{others_live}});
    wire        rc_any;
    ext_lowest64 u_rcpick (.i_v(rc_vec), .o_any(rc_any), .o_pos(rc_g));
    wire [1:0]  rc_ph;
    wire [5:0]  rc_idx;
    ext_gdec u_rcdec (.i_g(rc_g), .i_cur(cur_phase), .i_pb1(pb1), .i_pb2(pb2), .i_pb3(pb3),
                      .o_ph(rc_ph), .o_idx(rc_idx));
    wire [7:0]  rc_ep  = ep_w[rc_g] + {7'd0, abandon_g[rc_g]};
    wire [31:0] rc_tok = {12'd0, 2'b00, rc_ph, rc_ep, 2'b00, rc_idx};

    // VERIFY candidates, depending on VPOL
    wire [63:0] pol_m = (VPOL == 2) ? (cur_m & {64{!all_done_now}}) :
                        (VPOL == 1) ? {64{!all_done_now}} : {64{1'b1}};
    wire [63:0] ver_c  = started_m & is_done & ~verified_v & ~inver_eff & ~disputed_v &
                         ~comm_is_c & pol_m;
    wire [63:0] vote_c = disputed_v & ~inver_eff & ~comm_is_c & ~ver_is_c;

    reg  [1:0] rr;          // round-robin pointer over committers
    generate for (j = 0; j < 64; j = j + 1) begin : g_rr
        assign comm_is_rr[j] = (comm_w[j] == rr);
    end endgenerate
    wire        vo_rr_any, vo_any, ve_rr_any, ve_any;
    wire [5:0]  vo_rr_pos, vo_pos, ve_rr_pos, ve_pos;
    ext_lowest64 u_vo_rr (.i_v(vote_c & comm_is_rr), .o_any(vo_rr_any), .o_pos(vo_rr_pos));
    ext_lowest64 u_vo    (.i_v(vote_c),              .o_any(vo_any),    .o_pos(vo_pos));
    ext_lowest64 u_ve_rr (.i_v(ver_c & comm_is_rr),  .o_any(ve_rr_any), .o_pos(ve_rr_pos));
    ext_lowest64 u_ve    (.i_v(ver_c),               .o_any(ve_any),    .o_pos(ve_pos));
    wire [5:0] vo_sel = vo_rr_any ? vo_rr_pos : vo_pos;
    wire [5:0] ve_sel = ve_rr_any ? ve_rr_pos : ve_pos;
    wire       v_any  = VON && (vo_any || ve_any);
    wire       v_vote = vo_any;                 // votes first
    assign     vsel_g = vo_any ? vo_sel : ve_sel;
    wire [1:0] v_ph;
    wire [5:0] v_idx;
    ext_gdec u_vdec (.i_g(vsel_g), .i_cur(cur_phase), .i_pb1(pb1), .i_pb2(pb2), .i_pb3(pb3),
                     .o_ph(v_ph), .o_idx(v_idx));
    wire [7:0]  v_ep  = ep_w[vsel_g];
    wire [31:0] v_tok = {12'd0, 2'b01, v_ph, v_ep, 2'b00, v_idx};

    // Forced sample: every SAMPLE_S-th grant
    reg  [15:0] samp_ctr;
    wire samp_hit = (SAMPLE_S >= 2) && VON && (samp_ctr == 16'd0) && v_any;

    // Grant decision
    wire q_me   = quar[i_core];
    assign rc_grant = task_act && !q_me && !samp_hit && rc_any;
    assign grant    = task_act && !q_me && !samp_hit && !rc_any && sel_any;
    assign v_grant  = task_act && !q_me &&
                      (samp_hit || (!rc_any && !sel_any && v_any));
    wire   any_grant = rc_grant || grant || v_grant;

    wire [31:0] task_rdata = !started ? TOK_WAIT :
                             finished ? TOK_END  :
                             q_me     ? TOK_END  :
                             samp_hit ? v_tok    :
                             rc_any   ? rc_tok   :
                             sel_any  ? token    :
                             v_any    ? v_tok    : TOK_WAIT;

    // DONE check: must equal the token of the core's one lease
    wire [5:0]  cg_cur   = cg[i_core];
    wire [15:0] ctok_cur = ctok[i_core];
    wire [15:0] vtok_cur = vtok[i_core];
    assign t_g      = cg_cur;
    assign done_ok  = done_wr && cval[i_core] &&
                      (i_wdata == {12'd0, 2'b00, ctok_cur[15:14], ctok_cur[13:6], 2'b00, ctok_cur[5:0]});
    assign done_v_ok = done_wr && started && !finished && vv[i_core] &&
                      (i_wdata == {12'd0, 2'b01, vtok_cur[15:14], vtok_cur[13:6], 2'b00, vtok_cur[5:0]});
    wire done_stale = done_wr && !done_ok && !done_v_ok;

    // Store hook: lease fence and fingerprint fold
    wire [1:0]  hc     = i_hook_core;
    wire [31:0] ha     = {1'b0, i_hook_addr[30:0]};
    wire        h_out  = i_hook_valid && (ha[30:18] == 13'd0) && ha[17];
    wire        h_vm   = vv[hc];                         // VERIFY mode
    wire        h_lv   = cval[hc] || vv[hc];
    wire [15:0] h_tok  = h_vm ? vtok[hc] : ctok[hc];
    wire [1:0]  h_ph   = h_tok[15:14];
    wire [4:0]  h_lg   = cfg_slotlog2[h_ph];
    wire [31:0] h_ioff, h_size;
    ext_shl32 u_sh_idx (.i_v({26'd0, h_tok[5:0]}), .i_sh(h_lg), .o_v(h_ioff));
    ext_shl32 u_sh_one (.i_v(32'd1),              .i_sh(h_lg), .o_v(h_size));
    wire [31:0] h_base = cfg_outbase[h_ph] + h_ioff;
    wire [31:0] h_off  = ha - h_base;
    wire [31:0] h_msk  = h_size - 32'd1;
    wire        h_in   = (ha >= h_base) && ((h_off & ~h_msk) == 32'd0);
    wire        fence_drop = h_out && (FENCE_EN != 0) && (!h_lv || !h_in);
    wire        fold       = h_out && h_lv && h_in;
    wire [15:0] h_woff = h_off[17:2];
    wire [31:0] fp_h   = fp[hc];
    wire [31:0] fp_fold = {fp_h[26:0], fp_h[31:27]} ^ i_hook_wdata ^ {h_woff, h_woff};
    assign o_hook_allow = !(fence_drop || (fold && h_vm));

    // Per-core extension state
    wire [3:0] q_cand;
    wire [3:0] vexp_v;
    genvar cc;
    generate for (cc = 0; cc < 4; cc = cc + 1) begin : g_core
        wire [1:0] cid = cc;
        wire me      = core_oh[cc];
        wire vgr     = v_grant && me;
        wire cgr     = (grant || rc_grant) && me;
        wire vab     = task_act && me && vv[cc];
        wire vdone   = done_v_ok && me;
        wire vhb     = hb_wr && me && vv[cc];
        wire vexp    = vv[cc] && (now > vdl[cc]) && !vdone && !vab && !vhb;
        assign vexp_v[cc] = vexp;
        wire [3:0] others = healthy & ~(4'd1 << cc);
        assign cval[cc]    = (st_w[cg[cc]] == ST_LEASE) && (own_w[cg[cc]] == cid);
        assign vv_next[cc] = vgr ? 1'b1 : (vab || vdone || vexp) ? 1'b0 : vv[cc];
        assign vg_next[cc] = vgr ? vsel_g : vg[cc];
        assign q_cand[cc]  = (strikes[cc] >= Q_U) && !quar[cc] && (others != 4'd0);
        wire strike = (ev_outv_ver && (ver_w[vg_cur] == cid)) ||
                      (ev_recommit && (comm_w[vg_cur] == cid));

        always @(posedge i_clk) begin
            if (i_rst) begin
                cg[cc]    <= 6'd0;
                ctok[cc]  <= 16'd0;
                vv[cc]    <= 1'b0;
                vg[cc]    <= 6'd0;
                vvote[cc] <= 1'b0;
                vdl[cc]   <= 32'd0;
                vtok[cc]  <= 16'd0;
                fp[cc]    <= FP_INIT;
                strikes[cc] <= 4'd0;
            end else begin
                vv[cc] <= vv_next[cc];
                if (grant && me) begin
                    cg[cc]   <= sel_g;
                    ctok[cc] <= {cur_phase, tok_ep, sel_idx};
                end else if (rc_grant && me) begin
                    cg[cc]   <= rc_g;
                    ctok[cc] <= {rc_ph, rc_ep, rc_idx};
                end
                if (vgr) begin
                    vg[cc]    <= vsel_g;
                    vvote[cc] <= v_vote;
                    vdl[cc]   <= dl_new;
                    vtok[cc]  <= {v_ph, v_ep, v_idx};
                end else if (vhb) begin
                    vdl[cc]   <= dl_new;
                end
                if (cgr || vgr)
                    fp[cc] <= FP_INIT;
                else if (fold && (hc == cid))
                    fp[cc] <= fp_fold;
                if (strike && (strikes[cc] != 4'hF))
                    strikes[cc] <= strikes[cc] + 4'd1;
            end
        end
    end endgenerate

    // At most one quarantine per cycle, so the last healthy core is never quarantined
    wire [3:0] q_set = q_cand[0] ? 4'b0001 : q_cand[1] ? 4'b0010 :
                       q_cand[2] ? 4'b0100 : q_cand[3] ? 4'b1000 : 4'b0000;

    // Phase control: all entries DONE and the VPOL condition holds
    wire       all_done    = (done_nx == {64{1'b1}});
    wire       pol_ok      = (VPOL == 2) ? (((inver_nx | disputed_nx) & cur_m) == 64'd0) :
                             (VPOL == 3) ? ((cur_m & ~verified_nx) == 64'd0) : 1'b1;
    wire       end_ok      = ((VPOL == 1) || (VPOL == 2)) ? (vv_next == 4'd0) : 1'b1;
    wire       adv         = started && !finished && all_done && pol_ok;
    wire [1:0] next_k      = cur_phase + 2'd1;
    wire       next_exists = (cur_phase != 2'd3) && (cfg_n[next_k] != 7'd0);
    wire       start_go    = start_wr && !started;
    wire       start_empty = start_go && (cfg_n[0] == 7'd0);
    assign     phase_go    = (start_go && !start_empty) || (adv && next_exists);
    assign     n_new       = start_go ? cfg_n[0] : cfg_n[next_k];
    assign     base_new    = start_go ? 7'd0 : (base_cur + n_cur);
    wire [1:0] new_phase   = start_go ? 2'd0 : next_k;
    wire       finish_now  = start_empty || (adv && !next_exists && end_ok);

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
    reg [31:0] cnt_vgrants, cnt_vote_grants, cnt_verified, cnt_mismatch, cnt_votes;
    reg [31:0] cnt_outv_comm, cnt_outv_ver, cnt_unresolved, cnt_recommit, cnt_vexp;
    reg [31:0] cnt_fence [0:3];

    wire [6:0] exp_num;
    mc_popcnt64 u_expcnt (.i_v(exp_g), .o_cnt(exp_num));
    wire [2:0] vexp_num = {2'd0, vexp_v[0]} + {2'd0, vexp_v[1]} +
                          {2'd0, vexp_v[2]} + {2'd0, vexp_v[3]};

    wire susp_hit = task_act && suspect[i_core];
    wire rc_steal = (rc_idx[1:0] != i_core);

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
            quar      <= 4'd0;
            rr        <= 2'd0;
            samp_ctr  <= 16'd0;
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
            cnt_fence[0] <= 32'd0; cnt_fence[1] <= 32'd0;
            cnt_fence[2] <= 32'd0; cnt_fence[3] <= 32'd0;
            cnt_expiries   <= 32'd0;
            cnt_false_susp <= 32'd0;
            cnt_abandons   <= 32'd0;
            ph_cycle[0] <= 32'd0; ph_cycle[1] <= 32'd0;
            ph_cycle[2] <= 32'd0; ph_cycle[3] <= 32'd0;
            end_cycle <= 32'd0;
            start_cycle <= 32'd0;
            cnt_vgrants <= 32'd0; cnt_vote_grants <= 32'd0; cnt_verified <= 32'd0;
            cnt_mismatch <= 32'd0; cnt_votes <= 32'd0; cnt_outv_comm <= 32'd0;
            cnt_outv_ver <= 32'd0; cnt_unresolved <= 32'd0; cnt_recommit <= 32'd0;
            cnt_vexp <= 32'd0;
        end else begin
            now <= now + 32'd1;

            if (cfg_wr) begin
                case (i_addr[7:4])
                    4'h1:    cfg_n[cfg_k]        <= n_wr;
                    4'h2:    cfg_outbase[cfg_k]  <= i_wdata;
                    4'h3:    cfg_slotlog2[cfg_k] <= i_wdata[4:0];
                    default: ;
                endcase
            end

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

            suspect <= (suspect & ~({4{task_act}} & core_oh)) | exp_core;
            quar    <= quar | q_set;

            if (v_grant)
                rr <= comm_w[vsel_g] + 2'd1;
            if (any_grant)
                samp_ctr <= (samp_ctr == SAMP_M) ? 16'd0 : samp_ctr + 16'd1;

            // Counters
            if (grant || rc_grant)
                cnt_grants[i_core] <= cnt_grants[i_core] + 32'd1;
            if ((grant && is_steal) || (rc_grant && rc_steal))
                cnt_steals[i_core] <= cnt_steals[i_core] + 32'd1;
            if (done_ok)
                cnt_done_ok[i_core] <= cnt_done_ok[i_core] + 32'd1;
            if (done_stale)
                cnt_done_stale[i_core] <= cnt_done_stale[i_core] + 32'd1;
            if (fence_drop)
                cnt_fence[hc] <= cnt_fence[hc] + 32'd1;
            cnt_expiries <= cnt_expiries + {25'd0, exp_num};
            if (susp_hit)
                cnt_false_susp <= cnt_false_susp + 32'd1;
            if (any_abandon)
                cnt_abandons <= cnt_abandons + 32'd1;
            if (v_grant && !v_vote) cnt_vgrants     <= cnt_vgrants + 32'd1;
            if (v_grant &&  v_vote) cnt_vote_grants <= cnt_vote_grants + 32'd1;
            if (ev_verified)        cnt_verified    <= cnt_verified + 32'd1;
            if (ev_mismatch)        cnt_mismatch    <= cnt_mismatch + 32'd1;
            if (ev_outv_ver || ev_recommit) cnt_votes <= cnt_votes + 32'd1;
            if (ev_recommit)        cnt_outv_comm   <= cnt_outv_comm + 32'd1;
            if (ev_outv_ver)        cnt_outv_ver    <= cnt_outv_ver + 32'd1;
            if (ev_unres)           cnt_unresolved  <= cnt_unresolved + 32'd1;
            if (ev_recommit)        cnt_recommit    <= cnt_recommit + 32'd1;
            cnt_vexp <= cnt_vexp + {29'd0, vexp_num};
        end
    end

    // MMIO read data
    always @(*) begin
        case (woff)
            6'h00:   o_rdata = {30'd0, i_core};
            6'h01:   o_rdata = task_rdata;
            6'h11:   o_rdata = {30'd0, cur_phase};
            6'h12:   o_rdata = now;
            default: o_rdata = 32'd0;
        endcase
    end

    // Outputs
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

    assign o_cnt_vgrants     = cnt_vgrants;
    assign o_cnt_vote_grants = cnt_vote_grants;
    assign o_cnt_verified    = cnt_verified;
    assign o_cnt_mismatch    = cnt_mismatch;
    assign o_cnt_votes       = cnt_votes;
    assign o_cnt_outv_comm   = cnt_outv_comm;
    assign o_cnt_outv_ver    = cnt_outv_ver;
    assign o_cnt_unresolved  = cnt_unresolved;
    assign o_cnt_recommit    = cnt_recommit;
    assign o_cnt_vexpiries   = cnt_vexp;
    assign o_cnt_fence       = {cnt_fence[3], cnt_fence[2], cnt_fence[1], cnt_fence[0]};
    assign o_strikes         = {strikes[3], strikes[2], strikes[1], strikes[0]};
    assign o_quarantined     = quar;
    assign o_verified        = verified_v;
    assign o_disputed        = disputed_v;
endmodule

// Lowest set bit (o_any = 0 if none)
module ext_lowest64 (
    input  wire [63:0] i_v,
    output wire        o_any,
    output wire [ 5:0] o_pos
);
    wire [3:0] p0, p1, p2, p3;
    mc_lowest16 u0 (.i_v(i_v[15:0]),  .o_pos(p0));
    mc_lowest16 u1 (.i_v(i_v[31:16]), .o_pos(p1));
    mc_lowest16 u2 (.i_v(i_v[47:32]), .o_pos(p2));
    mc_lowest16 u3 (.i_v(i_v[63:48]), .o_pos(p3));
    wire a0 = (i_v[15:0]  != 16'd0);
    wire a1 = (i_v[31:16] != 16'd0);
    wire a2 = (i_v[47:32] != 16'd0);
    wire a3 = (i_v[63:48] != 16'd0);
    assign o_any = a0 || a1 || a2 || a3;
    assign o_pos = a0 ? {2'd0, p0} : a1 ? {2'd1, p1} : a2 ? {2'd2, p2} :
                   a3 ? {2'd3, p3} : 6'd0;
endmodule

// Barrel left shift by 0..31
module ext_shl32 (
    input  wire [31:0] i_v,
    input  wire [ 4:0] i_sh,
    output wire [31:0] o_v
);
    wire [31:0] s1 = i_sh[0] ? {i_v[30:0], 1'b0}  : i_v;
    wire [31:0] s2 = i_sh[1] ? {s1[29:0],  2'b0}  : s1;
    wire [31:0] s3 = i_sh[2] ? {s2[27:0],  4'b0}  : s2;
    wire [31:0] s4 = i_sh[3] ? {s3[23:0],  8'b0}  : s3;
    assign      o_v = i_sh[4] ? {s4[15:0], 16'b0} : s4;
endmodule

// Phase and phase-local index of a global id
module ext_gdec (
    input  wire [5:0] i_g,
    input  wire [1:0] i_cur,
    input  wire [7:0] i_pb1,
    input  wire [7:0] i_pb2,
    input  wire [7:0] i_pb3,
    output wire [1:0] o_ph,
    output wire [5:0] o_idx
);
    wire [7:0] g8 = {2'd0, i_g};
    wire in3 = (i_cur == 2'd3) && (g8 >= i_pb3);
    wire in2 = (i_cur >= 2'd2) && (g8 >= i_pb2);
    wire in1 = (i_cur >= 2'd1) && (g8 >= i_pb1);
    assign o_ph = in3 ? 2'd3 : in2 ? 2'd2 : in1 ? 2'd1 : 2'd0;
    wire [7:0] base = in3 ? i_pb3 : in2 ? i_pb2 : in1 ? i_pb1 : 8'd0;
    wire [7:0] d = g8 - base;
    assign o_idx = d[5:0];
endmodule

`default_nettype wire
