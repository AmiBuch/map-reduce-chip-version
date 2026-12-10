`default_nettype none

// mc_ring: tier 2 ring scheduler (docs/SPEC_T2.md); drop-in for mc_sched plus per-QU clock enables.
module mc_ring #(
    parameter H             = 16,  // BEAT interval
    parameter W             = 64,     // watch timeout
    parameter STEAL_TIMEOUT = 256,    // give up a steal
    parameter SWEEP_SHIFT   = 1,  // SWEEP_T = LEASE_LEN << SWEEP_SHIFT
    parameter SWEEP_EN      = 1,  // 0 turns the sweep off
    parameter NLINK         = 2,  // links per QU: 2 = c+1, c+2; 3 adds c+3
    parameter HOLD          = 1024  // cycles a stolen task stays reserved for the thief's core (0 = livelock)
) (
    input  wire         i_clk,
    input  wire         i_rst,
    input  wire [31:0]  i_lease_cfg,
    // MMIO access (one per cycle)
    input  wire         i_req,
    input  wire         i_wen,
    input  wire [ 1:0]  i_core,
    input  wire [ 7:0]  i_addr,
    input  wire [31:0]  i_wdata,
    output reg  [31:0]  o_rdata,
    // Store hook (always allow)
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
    // Counters as in mc_sched (32-bit slice per core)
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
    // Tier 2 extras
    input  wire [ 3:0]  i_qu_ce,
    output wire [31:0]  o_cnt_takeovers,
    output wire [31:0]  o_cnt_sweeps,
    output wire [31:0]  o_cnt_dups,         // accepted DONE whose bit was already 1
    output wire [31:0]  o_cnt_giveaways,    // STEAL_RESP created by a victim
    output wire [31:0]  o_cnt_steal_to,     // steal timeouts
    output wire [159:0] o_cnt_msgs,  // messages sent, by type
    output wire [31:0]  o_max_fifo,         // largest receive-FIFO occupancy seen
    output wire [63:0]  o_done_vec
);
    localparam [31:0] TOK_WAIT = 32'hFFFF_FFFE;
    localparam [31:0] TOK_END  = 32'hFFFF_FFFF;

    // Shared block: CFG, START, DONE table and phase state (ungated clock)
    reg  [31:0] now;
    reg  [31:0] lease;
    reg         started;
    reg         finished;
    reg  [ 1:0] cur_phase;
    reg  [ 6:0] base_cur;
    reg  [ 6:0] n_cur;
    reg  [63:0] pmask;          // tasks of the current phase
    reg  [63:0] done;           // DONE table: set only, never cleared in a job
    reg  [ 6:0] cfg_n       [0:3];
    reg  [31:0] cfg_outbase [0:3];
    reg  [ 4:0] cfg_slotlog2[0:3];

    wire       rd       = i_req && !i_wen;
    wire       wr       = i_req &&  i_wen;
    wire [5:0] woff     = i_addr[7:2];
    wire       start_wr = wr && (woff == 6'h10);
    // Global activity pulse (grant, DONE or HEARTBEAT); resets every sweep timer
    wire       activity;
    wire       cfg_wr   = wr && !started;
    wire [1:0] cfg_k    = i_addr[3:2];
    wire [6:0] n_wr     = i_wdata[6:0];

    // QU outputs, before the crash mask
    wire [3:0]   q_done_set;
    wire [23:0]  q_done_g;          // 6 bits per QU
    wire [127:0] q_task_rdata;
    wire [3:0]   q_suspect;
    wire [3:0]   ev_grant, ev_abandon, ev_fsusp, ev_dok, ev_dstale, ev_dup, ev_exp,
                 ev_stealrx, ev_give, ev_take, ev_sweep, ev_steal_to;
    wire [19:0]  ev_msg;            // 5 bits (one-hot type) per QU
    wire [11:0]  q_fifo_max;        // 3 bits per QU

    // DONE set from the accessed QU
    wire [3:0]  dset_m = q_done_set & i_qu_ce;
    wire        dset_v = (dset_m != 4'd0);
    wire [5:0]  dset_g = (i_core == 2'd0) ? q_done_g[5:0]   :
                         (i_core == 2'd1) ? q_done_g[11:6]  :
                         (i_core == 2'd2) ? q_done_g[17:12] : q_done_g[23:18];
    wire [63:0] dset_oh;
    t2_onehot64 u_dsoh (.i_v(dset_v), .i_idx(dset_g), .o_oh(dset_oh));
    wire [63:0] done_nx = done | dset_oh;
    // Activity pulse
    assign activity = (wr && ((woff == 6'h02) || (woff == 6'h03))) ||
                      ((ev_grant & i_qu_ce) != 4'd0);

    // Phase control (same rules as mc_sched)
    wire       all_done    = ((done_nx & pmask) == pmask);
    wire       adv         = started && !finished && dset_v && all_done;
    wire [1:0] next_k      = cur_phase + 2'd1;
    wire       next_exists = (cur_phase != 2'd3) && (cfg_n[next_k] != 7'd0);
    wire       start_go    = start_wr && !started;
    wire       start_empty = start_go && (cfg_n[0] == 7'd0);
    wire       phase_go    = (start_go && !start_empty) || (adv && next_exists);
    wire [6:0] n_new       = start_go ? cfg_n[0] : cfg_n[next_k];
    wire [6:0] base_new    = start_go ? 7'd0 : (base_cur + n_cur);
    wire [1:0] new_phase   = start_go ? 2'd0 : next_k;
    wire       finish_now  = start_empty || (adv && !next_exists);

    // Masks of the starting phase: all tasks, and home tasks of tile t at hm_new[64*t +: 64]
    wire [63:0]  pmask_new;
    wire [255:0] hm_new;
    genvar g;
    generate for (g = 0; g < 64; g = g + 1) begin : g_pm
        wire [6:0] gid = g;
        wire [6:0] loc = gid - base_new;
        assign pmask_new[g] = (gid >= base_new) && (gid < (base_new + n_new));
        assign hm_new[g]       = pmask_new[g] && (loc[1:0] == 2'd0);
        assign hm_new[64 + g]  = pmask_new[g] && (loc[1:0] == 2'd1);
        assign hm_new[128 + g] = pmask_new[g] && (loc[1:0] == 2'd2);
        assign hm_new[192 + g] = pmask_new[g] && (loc[1:0] == 2'd3);
    end endgenerate

    always @(posedge i_clk) begin
        if (i_rst) begin
            now       <= 32'd0;
            lease     <= i_lease_cfg;
            started   <= 1'b0;
            finished  <= 1'b0;
            cur_phase <= 2'd0;
            base_cur  <= 7'd0;
            n_cur     <= 7'd0;
            pmask     <= 64'd0;
            done      <= 64'd0;
            cfg_n[0] <= 7'd0; cfg_n[1] <= 7'd0; cfg_n[2] <= 7'd0; cfg_n[3] <= 7'd0;
            cfg_outbase[0] <= 32'd0; cfg_outbase[1] <= 32'd0;
            cfg_outbase[2] <= 32'd0; cfg_outbase[3] <= 32'd0;
            cfg_slotlog2[0] <= 5'd0; cfg_slotlog2[1] <= 5'd0;
            cfg_slotlog2[2] <= 5'd0; cfg_slotlog2[3] <= 5'd0;
        end else begin
            now  <= now + 32'd1;
            done <= done_nx;
            if (cfg_wr) begin
                case (i_addr[7:4])
                    4'h1:    cfg_n[cfg_k]        <= n_wr;
                    4'h2:    cfg_outbase[cfg_k]  <= i_wdata;
                    4'h3:    cfg_slotlog2[cfg_k] <= i_wdata[4:0];
                    default: ;
                endcase
            end
            if (start_go)
                started <= 1'b1;
            if (phase_go) begin
                cur_phase <= new_phase;
                base_cur  <= base_new;
                n_cur     <= n_new;
                pmask     <= pmask_new;
            end
            if (finish_now)
                finished <= 1'b1;
        end
    end

    // Queue units and links; slot j of QU c goes to QU (c+j+1) mod 4
    wire [15:0] tx_v_raw;
    wire [15:0] tx_rdy;
    wire [15:0] rx_rdy;
    wire [72:0] tx_msg [0:15];

    genvar c, j;
    generate for (c = 0; c < 4; c = c + 1) begin : g_qu
        wire gclk;
        // Sim-only clock gate
        t2_clkgate u_gate (.i_clk(i_clk), .i_ce(i_qu_ce[c]), .o_gclk(gclk));

        wire [72:0] rx0 = tx_msg[(((c + 3) & 3) << 2) + 0];
        wire [72:0] rx1 = tx_msg[(((c + 2) & 3) << 2) + 1];
        wire [72:0] rx2 = tx_msg[(((c + 1) & 3) << 2) + 2];
        wire [2:0]  rxv = {tx_v_raw[(((c + 1) & 3) << 2) + 2] & i_qu_ce[(c + 1) & 3],
                           tx_v_raw[(((c + 2) & 3) << 2) + 1] & i_qu_ce[(c + 2) & 3],
                           tx_v_raw[(((c + 3) & 3) << 2) + 0] & i_qu_ce[(c + 3) & 3]};
        // A stopped receiver drops every message
        wire [2:0]  txr = {rx_rdy[(((c + 3) & 3) << 2) + 2] | !i_qu_ce[(c + 3) & 3],
                           rx_rdy[(((c + 2) & 3) << 2) + 1] | !i_qu_ce[(c + 2) & 3],
                           rx_rdy[(((c + 1) & 3) << 2) + 0] | !i_qu_ce[(c + 1) & 3]};
        assign tx_rdy[(c << 2) + 2 : (c << 2)] = txr;
        assign tx_v_raw[(c << 2) + 3] = 1'b0;
        assign tx_rdy[(c << 2) + 3]   = 1'b0;
        assign rx_rdy[(c << 2) + 3]   = 1'b0;
        assign tx_msg[(c << 2) + 3]   = 73'd0;

        t2_qu #(
            .C(c), .NLINK(NLINK), .H(H), .W(W), .STEAL_TIMEOUT(STEAL_TIMEOUT),
            .SWEEP_EN(SWEEP_EN), .SWEEP_SHIFT(SWEEP_SHIFT), .HOLD(HOLD)
        ) u_qu (
            .i_clk       (gclk),
            .i_rst       (i_rst),
            .i_now       (now),
            .i_lease     (lease),
            .i_started   (started),
            .i_finished  (finished),
            .i_phase     (cur_phase),
            .i_base      (base_cur),
            .i_pmask     (pmask),
            .i_done      (done),
            .i_phase_go  (phase_go),
            .i_hm_new    (hm_new),
            .i_activity  (activity),
            .i_req       (i_req && (i_core == c)),
            .i_wen       (i_wen),
            .i_addr      (i_addr),
            .i_wdata     (i_wdata),
            .o_task_rdata(q_task_rdata[(c << 5) +: 32]),
            .o_done_set  (q_done_set[c]),
            .o_done_g    (q_done_g[((c << 2) + (c << 1)) +: 6]),
            .o_suspect   (q_suspect[c]),
            .o_tx_v0     (tx_v_raw[(c << 2) + 0]),
            .o_tx_v1     (tx_v_raw[(c << 2) + 1]),
            .o_tx_v2     (tx_v_raw[(c << 2) + 2]),
            .o_tx_msg0   (tx_msg[(c << 2) + 0]),
            .o_tx_msg1   (tx_msg[(c << 2) + 1]),
            .o_tx_msg2   (tx_msg[(c << 2) + 2]),
            .i_tx_rdy    (txr),
            .i_rx_v      (rxv),
            .i_rx_msg0   (rx0),
            .i_rx_msg1   (rx1),
            .i_rx_msg2   (rx2),
            .o_rx_rdy    (rx_rdy[(c << 2) + 2 : (c << 2)]),
            .o_ev_grant  (ev_grant[c]),
            .o_ev_abandon(ev_abandon[c]),
            .o_ev_fsusp  (ev_fsusp[c]),
            .o_ev_dok    (ev_dok[c]),
            .o_ev_dstale (ev_dstale[c]),
            .o_ev_dup    (ev_dup[c]),
            .o_ev_exp    (ev_exp[c]),
            .o_ev_stealrx(ev_stealrx[c]),
            .o_ev_give   (ev_give[c]),
            .o_ev_take   (ev_take[c]),
            .o_ev_sweep  (ev_sweep[c]),
            .o_ev_steal_to(ev_steal_to[c]),
            .o_ev_msg    (ev_msg[((c << 2) + c) +: 5]),
            .o_fifo_max  (q_fifo_max[((c << 1) + c) +: 3])
        );
    end endgenerate

    // MMIO read data
    wire [31:0] task_rd = (i_core == 2'd0) ? q_task_rdata[31:0]  :
                          (i_core == 2'd1) ? q_task_rdata[63:32] :
                          (i_core == 2'd2) ? q_task_rdata[95:64] : q_task_rdata[127:96];
    always @(*) begin
        case (woff)
            6'h00:   o_rdata = {30'd0, i_core};       // CORE_ID
            6'h01:   o_rdata = task_rd;  // TASK (from QU i_core)
            6'h11:   o_rdata = {30'd0, cur_phase};    // PHASE
            6'h12:   o_rdata = now;                   // CYCLE
            default: o_rdata = 32'd0;
        endcase
    end

    // Event counters (sim statistics); a stopped QU has no events
    wire [3:0] m_grant  = ev_grant    & i_qu_ce;
    wire [3:0] m_steal  = ev_stealrx  & i_qu_ce;
    wire [3:0] m_dok    = ev_dok      & i_qu_ce;
    wire [3:0] m_dstale = ev_dstale   & i_qu_ce;

    reg [31:0] cnt_exp, cnt_fsusp, cnt_aband, cnt_take, cnt_sweep, cnt_dup, cnt_give, cnt_sto;
    reg [31:0] cnt_msg [0:4];
    reg [31:0] max_fifo;
    reg [31:0] ph_cycle [0:3];
    reg [31:0] end_cycle, start_cycle;

    wire [2:0] n_exp, n_take, n_sweep, n_give, n_sto;
    t2_pop4 u_p0 (.i_v(ev_exp      & i_qu_ce), .o_n(n_exp));
    t2_pop4 u_p1 (.i_v(ev_take     & i_qu_ce), .o_n(n_take));
    t2_pop4 u_p2 (.i_v(ev_sweep    & i_qu_ce), .o_n(n_sweep));
    t2_pop4 u_p3 (.i_v(ev_give     & i_qu_ce), .o_n(n_give));
    t2_pop4 u_p4 (.i_v(ev_steal_to & i_qu_ce), .o_n(n_sto));
    wire [2:0] n_msg [0:4];
    genvar k;
    generate for (k = 0; k < 5; k = k + 1) begin : g_msgcnt
        t2_pop4 u_pm (.i_v({ev_msg[15 + k], ev_msg[10 + k], ev_msg[5 + k], ev_msg[k]} & i_qu_ce),
                      .o_n(n_msg[k]));
    end endgenerate
    wire [2:0] fm01 = (q_fifo_max[5:3]  > q_fifo_max[2:0]) ? q_fifo_max[5:3]  : q_fifo_max[2:0];
    wire [2:0] fm23 = (q_fifo_max[11:9] > q_fifo_max[8:6]) ? q_fifo_max[11:9] : q_fifo_max[8:6];
    wire [2:0] fmax = (fm23 > fm01) ? fm23 : fm01;

    always @(posedge i_clk) begin
        if (i_rst) begin
            cnt_exp <= 32'd0; cnt_fsusp <= 32'd0; cnt_aband <= 32'd0; cnt_take <= 32'd0;
            cnt_sweep <= 32'd0; cnt_dup <= 32'd0; cnt_give <= 32'd0; cnt_sto <= 32'd0;
            cnt_msg[0] <= 32'd0; cnt_msg[1] <= 32'd0; cnt_msg[2] <= 32'd0;
            cnt_msg[3] <= 32'd0; cnt_msg[4] <= 32'd0;
            max_fifo <= 32'd0;
            ph_cycle[0] <= 32'd0; ph_cycle[1] <= 32'd0;
            ph_cycle[2] <= 32'd0; ph_cycle[3] <= 32'd0;
            end_cycle <= 32'd0; start_cycle <= 32'd0;
        end else begin
            cnt_exp   <= cnt_exp   + {29'd0, n_exp};
            cnt_take  <= cnt_take  + {29'd0, n_take};
            cnt_sweep <= cnt_sweep + {29'd0, n_sweep};
            cnt_give  <= cnt_give  + {29'd0, n_give};
            cnt_sto   <= cnt_sto   + {29'd0, n_sto};
            cnt_msg[0] <= cnt_msg[0] + {29'd0, n_msg[0]};
            cnt_msg[1] <= cnt_msg[1] + {29'd0, n_msg[1]};
            cnt_msg[2] <= cnt_msg[2] + {29'd0, n_msg[2]};
            cnt_msg[3] <= cnt_msg[3] + {29'd0, n_msg[3]};
            cnt_msg[4] <= cnt_msg[4] + {29'd0, n_msg[4]};
            if ((ev_fsusp & i_qu_ce) != 4'd0)   cnt_fsusp <= cnt_fsusp + 32'd1;
            if ((ev_abandon & i_qu_ce) != 4'd0) cnt_aband <= cnt_aband + 32'd1;
            if ((ev_dup & i_qu_ce) != 4'd0)     cnt_dup   <= cnt_dup + 32'd1;
            if ({29'd0, fmax} > max_fifo)       max_fifo  <= {29'd0, fmax};
            if (start_go)   start_cycle <= now;
            if (phase_go)   ph_cycle[new_phase] <= now;
            if (finish_now) end_cycle <= now;
        end
    end

    generate for (c = 0; c < 4; c = c + 1) begin : g_cnt
        reg [31:0] grants, steals, dok, dstale;
        always @(posedge i_clk) begin
            if (i_rst) begin
                grants <= 32'd0; steals <= 32'd0; dok <= 32'd0; dstale <= 32'd0;
            end else begin
                if (m_grant[c])  grants <= grants + 32'd1;
                if (m_steal[c])  steals <= steals + 32'd1;
                if (m_dok[c])    dok    <= dok + 32'd1;
                if (m_dstale[c]) dstale <= dstale + 32'd1;
            end
        end
        assign o_cnt_grants    [(c << 5) +: 32] = grants;
        assign o_cnt_steals    [(c << 5) +: 32] = steals;
        assign o_cnt_done_ok   [(c << 5) +: 32] = dok;
        assign o_cnt_done_stale[(c << 5) +: 32] = dstale;
    end endgenerate

    // Outputs
    assign o_hook_allow     = 1'b1;
    assign o_job_done       = finished;
    assign o_started        = started;
    assign o_phase          = cur_phase;
    assign o_suspect        = q_suspect;
    assign o_now            = now;
    assign o_cnt_expiries   = cnt_exp;
    assign o_cnt_false_susp = cnt_fsusp;
    assign o_cnt_abandons   = cnt_aband;
    assign o_ph_cycle       = {ph_cycle[3], ph_cycle[2], ph_cycle[1], ph_cycle[0]};
    assign o_end_cycle      = end_cycle;
    assign o_start_cycle    = start_cycle;
    assign o_cnt_takeovers  = cnt_take;
    assign o_cnt_sweeps     = cnt_sweep;
    assign o_cnt_dups       = cnt_dup;
    assign o_cnt_giveaways  = cnt_give;
    assign o_cnt_steal_to   = cnt_sto;
    assign o_cnt_msgs       = {cnt_msg[4], cnt_msg[3], cnt_msg[2], cnt_msg[1], cnt_msg[0]};
    assign o_max_fifo       = max_fifo;
    assign o_done_vec       = done;
endmodule

// t2_qu: one queue unit. Message: [72:70] type, [69:68] src, [67:66] aux, [65:64] org, [63:0] data.
module t2_qu #(
    parameter [1:0] C       = 2'd0,
    parameter NLINK         = 2,
    parameter H             = 16,
    parameter W             = 64,
    parameter STEAL_TIMEOUT = 256,
    parameter SWEEP_EN      = 1,
    parameter SWEEP_SHIFT   = 1,
    parameter HOLD          = 1024
) (
    input  wire          i_clk,
    input  wire          i_rst,
    // Shared block (read every cycle)
    input  wire [31:0]   i_now,
    input  wire [31:0]   i_lease,
    input  wire          i_started,
    input  wire          i_finished,
    input  wire [ 1:0]   i_phase,
    input  wire [ 6:0]   i_base,
    input  wire [63:0]   i_pmask,
    input  wire [63:0]   i_done,
    input  wire          i_phase_go,
    input  wire [255:0]  i_hm_new,
    input  wire          i_activity,  // global activity pulse
    // MMIO from core C
    input  wire          i_req,
    input  wire          i_wen,
    input  wire [ 7:0]   i_addr,
    input  wire [31:0]   i_wdata,
    output wire [31:0]   o_task_rdata,
    output wire          o_done_set,
    output wire [ 5:0]   o_done_g,
    output wire          o_suspect,
    // Links
    output wire          o_tx_v0, o_tx_v1, o_tx_v2,
    output wire [72:0]   o_tx_msg0, o_tx_msg1, o_tx_msg2,
    input  wire [ 2:0]   i_tx_rdy,
    input  wire [ 2:0]   i_rx_v,
    input  wire [72:0]   i_rx_msg0, i_rx_msg1, i_rx_msg2,
    output wire [ 2:0]   o_rx_rdy,
    // Events
    output wire          o_ev_grant, o_ev_abandon, o_ev_fsusp, o_ev_dok, o_ev_dstale,
    output wire          o_ev_dup, o_ev_exp, o_ev_stealrx, o_ev_give, o_ev_take,
    output wire          o_ev_sweep, o_ev_steal_to,
    output wire [ 4:0]   o_ev_msg,
    output wire [ 2:0]   o_fifo_max
);
    localparam [2:0] M_BEAT = 3'd1;
    localparam [2:0] M_SNAP = 3'd2;
    localparam [2:0] M_REQ  = 3'd3;
    localparam [2:0] M_RESP = 3'd4;
    localparam [2:0] M_DEAD = 3'd5;
    localparam [31:0] TOK_WAIT = 32'hFFFF_FFFE;
    localparam [31:0] TOK_END  = 32'hFFFF_FFFF;

    // Ring neighbours (constants)
    localparam [15:0] W_M1  = W - 1;
    localparam [15:0] H_M1  = H - 1;
    localparam [15:0] ST_M1 = STEAL_TIMEOUT - 1;
    localparam [15:0] HD_M1 = (HOLD > 0) ? (HOLD - 1) : 0;
    localparam [1:0] T1 = C + 2'd1;     // c+1
    localparam [1:0] T2 = C + 2'd2;     // c+2
    localparam [1:0] T3 = C + 2'd3;     // c+3 = c-1

    // Per-QU state
    reg  [63:0] own;            // OWN
    reg  [63:0] shadow;  // SHADOW: copy of pred's OWN
    reg         lease_v;        // LEASE of own core
    reg  [ 5:0] lease_g;
    reg  [17:0] lease_tok;  // issued token bits 17:0
    reg  [31:0] lease_dl;
    reg  [ 7:0] grant_ctr;
    reg         own_dirty;
    reg  [ 1:0] succ, pred;
    reg         succ_v, pred_v; // 0: no live neighbour left
    reg  [ 3:0] adopted;
    reg  [ 3:0] dead_known;  // tiles known dead
    reg         steal_wait;     // steal_state: 0 IDLE, 1 WAITING
    reg  [15:0] steal_timer;
    reg         steal_fail;  // last steal ended empty or timed out
    reg  [32:0] sweep_timer;
    reg  [15:0] watch_timer;
    reg  [15:0] beat_timer;
    reg         suspect;
    reg         fw_v;           // one slot for a forwarded or answered message
    reg  [72:0] fw_msg;
    reg         req_pend;       // own new STEAL_REQ waits for the link
    reg         dd_v;           // own DEAD notice waits for the link
    reg  [ 1:0] dd_d;
    reg         held_v;  // stolen task reserved for the own core
    reg  [ 5:0] held_g;
    reg  [15:0] held_timer;

    // Receive FIFOs
    wire [72:0] hd0, hd1, hd2;
    wire [ 2:0] hv;
    wire [ 2:0] pop;
    wire [ 2:0] cnt0, cnt1, cnt2;
    t2_fifo4 u_f0 (.i_clk(i_clk), .i_rst(i_rst), .i_push(i_rx_v[0]), .i_data(i_rx_msg0),
                   .i_pop(pop[0]), .o_head(hd0), .o_valid(hv[0]), .o_rdy(o_rx_rdy[0]), .o_count(cnt0));
    t2_fifo4 u_f1 (.i_clk(i_clk), .i_rst(i_rst), .i_push(i_rx_v[1]), .i_data(i_rx_msg1),
                   .i_pop(pop[1]), .o_head(hd1), .o_valid(hv[1]), .o_rdy(o_rx_rdy[1]), .o_count(cnt1));
    t2_fifo4 u_f2 (.i_clk(i_clk), .i_rst(i_rst), .i_push(i_rx_v[2]), .i_data(i_rx_msg2),
                   .i_pop(pop[2]), .o_head(hd2), .o_valid(hv[2]), .o_rdy(o_rx_rdy[2]), .o_count(cnt2));
    wire [2:0] fm01 = (cnt1 > cnt0) ? cnt1 : cnt0;
    assign o_fifo_max = (cnt2 > fm01) ? cnt2 : fm01;

    // Common derived values
    wire [63:0] own_live = own & ~i_done;               // OWN without DONE tasks
    wire [63:0] own_ph   = own_live & i_pmask;          // ... of the current phase
    wire [63:0] lease_oh;
    t2_onehot64 u_loh (.i_v(lease_v), .i_idx(lease_g), .o_oh(lease_oh));
    wire        job_act = i_started && !i_finished;

    // TASK read, DONE, HEARTBEAT and watchdog (SPEC_T2 §6)
    wire [5:0] woff     = i_addr[7:2];
    wire task_rd  = i_req && !i_wen && (woff == 6'h01);
    wire done_wr  = i_req &&  i_wen && (woff == 6'h02);
    wire hb_wr    = i_req &&  i_wen && (woff == 6'h03);

    // Before START -> WAIT, after the end -> END, no side effect
    wire task_act = task_rd && job_act;
    // A valid lease is revoked; the task stays in OWN
    wire abandon  = task_act && lease_v;
    // A request clears suspicion (readmission)
    wire fsusp    = task_act && suspect;
    // Grant the lowest global id of OWN in the current phase
    wire        avail_any = (own_ph != 64'd0);
    wire [5:0]  sel_g;
    t2_lowest64 u_lo (.i_v(own_ph), .o_pos(sel_g));
    wire        grant   = task_act && avail_any;
    wire [5:0]  sel_loc = sel_g - i_base[5:0];
    wire [17:0] tok18   = {i_phase, grant_ctr, 2'b00, sel_loc};  // token
    // Spare = in OWN, not DONE, not leased, and not granted this cycle
    wire [63:0] grant_oh;
    t2_onehot64 u_goh (.i_v(grant), .i_idx(sel_g), .o_oh(grant_oh));
    // HOLD: a stolen task is not spare until the own core takes it, HOLD cycles pass or the phase changes
    wire [63:0] held_oh;
    t2_onehot64 u_hoh (.i_v(held_v && (HOLD > 0)), .i_idx(held_g), .o_oh(held_oh));
    wire [63:0] spare     = own_ph & ~lease_oh & ~grant_oh & ~held_oh;
    wire        spare_any = (spare != 64'd0);
    wire [5:0]  spare_hi;                               // highest global id
    t2_highest64 u_hi (.i_v(spare), .o_pos(spare_hi));

    // WAIT; start a steal if idle
    wire start_steal = task_act && !avail_any && !steal_wait;

    assign o_task_rdata = !i_started  ? TOK_WAIT :
                          i_finished  ? TOK_END  :
                          avail_any   ? {14'd0, tok18} : TOK_WAIT;

    // DONE: accept only the issued token, bit for bit
    wire done_ok    = done_wr && job_act && lease_v && (i_wdata == {14'd0, lease_tok});
    wire done_stale = done_wr && !done_ok;
    wire done_dup   = done_ok && i_done[lease_g];
    assign o_done_set = done_ok;
    assign o_done_g   = lease_g;

    // HEARTBEAT: renew the deadline of a valid lease
    wire hb = hb_wr && lease_v;

    // Watchdog: the access wins over expiry in the same cycle; no expiry after the job end
    wire expiry = lease_v && (i_now > lease_dl) && !task_act && !done_ok && !hb && job_act;

    // Failure detection: any message from pred (pushed or still queued) is a sign of life
    wire [1:0] po = C - pred;                           // 1, 2 or 3
    wire [2:0] arr = i_rx_v | hv;
    wire arrive_pred = pred_v &&
        (((po == 2'd1) && arr[0]) || ((po == 2'd2) && arr[1]) || ((po == 2'd3) && arr[2]));
    wire declare = pred_v && !arrive_pred && (watch_timer >= W_M1);
    wire [1:0] dcl_d = pred;                            // d = pred

    // Message input: one per cycle, pred link first; messages that need the output wait for the forward slot
    wire [2:0] ty0 = hd0[72:70];
    wire [2:0] ty1 = hd1[72:70];
    wire [2:0] ty2 = hd2[72:70];
    wire [2:0] nout = {(ty2 == M_REQ) || (ty2 == M_RESP) || (ty2 == M_DEAD),
                       (ty1 == M_REQ) || (ty1 == M_RESP) || (ty1 == M_DEAD),
                       (ty0 == M_REQ) || (ty0 == M_RESP) || (ty0 == M_DEAD)};
    wire [2:0] okv  = hv & ~(nout & {3{fw_v}});
    wire [2:0] pk_pred = pred_v ? (okv & {(po == 2'd3), (po == 2'd2), (po == 2'd1)}) : 3'd0;
    wire [2:0] pk_any  = okv[0] ? 3'b001 : okv[1] ? 3'b010 : okv[2] ? 3'b100 : 3'b000;
    assign pop = (pk_pred != 3'd0) ? pk_pred : pk_any;
    wire        m_v    = (pop != 3'd0);
    wire [72:0] m      = ({73{pop[0]}} & hd0) | ({73{pop[1]}} & hd1) | ({73{pop[2]}} & hd2);
    wire [2:0]  m_type = m[72:70];
    wire [1:0]  m_src  = m[69:68];
    wire [1:0]  m_aux  = m[67:66];
    wire [1:0]  m_org  = m[65:64];
    wire [5:0]  m_g    = m[5:0];

    wire is_snap = m_v && (m_type == M_SNAP);
    wire is_req  = m_v && (m_type == M_REQ);
    wire is_resp = m_v && (m_type == M_RESP);
    wire is_dead = m_v && (m_type == M_DEAD);
    // BEAT: only resets the watch timer

    // SNAPSHOT: SHADOW = pred's OWN; ignore one from a non-pred or an older phase
    wire snap_ok = is_snap && pred_v && (m_src == pred) && (m_aux == i_phase);

    // Steal: STEAL_REQ(T) and STEAL_RESP(T, g)
    wire req_home   = is_req && (m_aux == C);                        // own request came back: ring empty
    wire req_absorb = is_req && (m_aux != C) && adopted[m_aux];  // thief is a tile I adopted: drop
    wire req_give   = is_req && (m_aux != C) && !adopted[m_aux] && spare_any;   // victim: give highest spare
    wire req_fwd    = is_req && (m_aux != C) && !adopted[m_aux] && !spare_any;  // forward to succ
    wire resp_mine  = is_resp && (m_aux == C);
    wire resp_absorb= is_resp && (m_aux != C) && adopted[m_aux];  // task for an adopted thief: keep it
    wire resp_add   = (resp_mine || resp_absorb) && !i_done[m_g];    // thief adds g if DONE[g] = 0
    wire resp_fwd   = is_resp && (m_aux != C) && !adopted[m_aux];
    wire steal_to   = steal_wait && (steal_timer >= ST_M1);

    // DEAD notices and neighbour update
    wire [3:0] self_oh = 4'b0001 << C;
    wire [3:0] dcl_oh  = {4{declare}} & {(dcl_d == 2'd3), (dcl_d == 2'd2), (dcl_d == 2'd1), (dcl_d == 2'd0)};
    wire [3:0] rxd_oh  = {4{is_dead}} & {(m_aux == 2'd3), (m_aux == 2'd2), (m_aux == 2'd1), (m_aux == 2'd0)};
    wire [3:0] dk_nx   = (dead_known | dcl_oh | rxd_oh) & ~self_oh;
    // Nearest live tile after C (succ) and before C (pred)
    wire       sf_v = !dk_nx[T1] || !dk_nx[T2] || !dk_nx[T3];
    wire [1:0] sf   = !dk_nx[T1] ? T1 : (!dk_nx[T2] ? T2 : T3);
    wire       pf_v = !dk_nx[T3] || !dk_nx[T2] || !dk_nx[T1];
    wire [1:0] pf   = !dk_nx[T3] ? T3 : (!dk_nx[T2] ? T2 : T1);
    // The successor adopts the whole run of dead tiles just before C
    wire       r1 = dk_nx[T3];
    wire       r2 = r1 && dk_nx[T2];
    wire       r3 = r2 && dk_nx[T1];
    wire [3:0] run_dead = ({4{r1}} & (4'b0001 << T3)) | ({4{r2}} & (4'b0001 << T2)) |
                          ({4{r3}} & (4'b0001 << T1));
    wire       dead_is_succ = is_dead && succ_v && (m_aux == succ);
    wire       dcl_is_succ  = declare && succ_v && (dcl_d == succ);
    wire       succ_upd     = dead_is_succ || dcl_is_succ;
    // Drop a DEAD notice for a tile already known dead (else it can circle forever)
    wire       dead_fwd     = is_dead && !dead_is_succ && (m_org != C) &&  // else: came back to its sender
                              !dead_known[m_aux];

    wire [3:0] adopted_nx = declare ? (adopted | run_dead | dcl_oh) : adopted;
    wire [1:0] pred_nx    = declare ? pf   : pred;
    wire       pred_v_nx  = declare ? pf_v : pred_v;

    // Sweep
    wire [32:0] sweep_t    = {1'b0, i_lease} << SWEEP_SHIFT;
    wire        phase_open = ((i_pmask & ~i_done) != 64'd0);
    // Armed only once a dead tile is known (else it duplicates running tasks)
    wire        sweep_cond = (SWEEP_EN != 0) && job_act && phase_open &&
                             (own_ph == 64'd0) && steal_fail && (dead_known != 4'd0);
    wire        sweep      = sweep_cond && (sweep_timer >= sweep_t);

    // Phase start: OWN = home tasks of C and adopted tiles; SHADOW = pred's + unadopted dead
    wire [63:0] hm0 = i_hm_new[63:0];
    wire [63:0] hm1 = i_hm_new[127:64];
    wire [63:0] hm2 = i_hm_new[191:128];
    wire [63:0] hm3 = i_hm_new[255:192];
    wire [3:0]  own_tiles = adopted_nx | self_oh;
    wire [3:0]  pred_oh   = {(pred_nx == 2'd3), (pred_nx == 2'd2), (pred_nx == 2'd1), (pred_nx == 2'd0)};
    wire [3:0]  sh_tiles  = pred_v_nx ? (pred_oh | (dk_nx & ~adopted_nx)) : 4'd0;
    wire [63:0] own_load  = ({64{own_tiles[0]}} & hm0) | ({64{own_tiles[1]}} & hm1) |
                            ({64{own_tiles[2]}} & hm2) | ({64{own_tiles[3]}} & hm3);
    wire [63:0] sh_load   = ({64{sh_tiles[0]}} & hm0) | ({64{sh_tiles[1]}} & hm1) |
                            ({64{sh_tiles[2]}} & hm2) | ({64{sh_tiles[3]}} & hm3);

    // OWN update: one term per rule
    wire [63:0] oh_done, oh_give, oh_add;
    t2_onehot64 u_ohd (.i_v(done_ok),  .i_idx(lease_g),  .o_oh(oh_done));
    t2_onehot64 u_ohg (.i_v(req_give), .i_idx(spare_hi), .o_oh(oh_give));
    t2_onehot64 u_oha (.i_v(resp_add), .i_idx(m_g),      .o_oh(oh_add));
    wire [63:0] own_clr = ({64{task_act}} & i_done)  // grant
                        | oh_done  // accepted DONE
                        | oh_give;  // victim gives g
    wire [63:0] own_set = oh_add  // thief receives g
                        | ({64{declare}} & shadow & ~i_done & i_pmask)  // takeover
                        | ({64{sweep}} & i_pmask & ~i_done);  // sweep
    wire [63:0] own_nx  = i_phase_go ? own_load : ((own & ~own_clr) | own_set);

    // own_dirty: set by steal, phase, takeover and sweep events, not by DONE removal
    wire dirty_set = req_give  // SNAPSHOT without g follows STEAL_RESP(g)
                   | resp_add  // thief
                   | declare  // takeover
                   | succ_upd  // new successor gets a full SNAPSHOT
                   | sweep  // sweep
                   | i_phase_go;  // phase start

    // Output to succ, priority STEAL_RESP > STEAL_REQ > DEAD > SNAPSHOT > BEAT
    wire [1:0] so    = succ - C;                       // 1, 2 or 3
    wire       tx_ok = succ_v && ((so == 2'd1) || (so == 2'd2) || ((so == 2'd3) && (NLINK > 2)));
    wire       rdy   = (so == 2'd1) ? i_tx_rdy[0] : (so == 2'd2) ? i_tx_rdy[1] : i_tx_rdy[2];
    wire [2:0] fw_ty = fw_msg[72:70];

    wire c_resp  = fw_v && (fw_ty == M_RESP);
    wire c_freq  = fw_v && (fw_ty == M_REQ);
    wire c_fdead = fw_v && (fw_ty == M_DEAD);
    wire s_fwhi  = c_resp || c_freq;                              // RESP or forwarded REQ
    wire s_nreq  = !s_fwhi && req_pend;                           // own new REQ
    wire s_fdead = !s_fwhi && !req_pend && c_fdead;               // forwarded DEAD
    wire s_ndead = !s_fwhi && !req_pend && !c_fdead && dd_v;      // own DEAD
    wire s_snap  = !s_fwhi && !req_pend && !c_fdead && !dd_v && own_dirty;
    wire s_beat  = !s_fwhi && !req_pend && !c_fdead && !dd_v && !own_dirty &&
                   (beat_timer >= H_M1);
    wire any_out = s_fwhi || s_nreq || s_fdead || s_ndead || s_snap || s_beat;
    wire send    = tx_ok && rdy && any_out;

    wire [72:0] tx_msg = (s_fwhi || s_fdead) ? fw_msg :
                         s_nreq  ? {M_REQ,  C, C,    2'd0, 64'd0} :
                         s_ndead ? {M_DEAD, C, dd_d, C,    64'd0} :
                         s_snap  ? {M_SNAP, C, i_phase, 2'd0, own} :  // phase tag
                                   {M_BEAT, C, 2'd0, 2'd0, 64'd0};
    assign o_tx_msg0 = tx_msg;
    assign o_tx_msg1 = tx_msg;
    assign o_tx_msg2 = tx_msg;
    assign o_tx_v0   = send && (so == 2'd1);
    assign o_tx_v1   = send && (so == 2'd2);
    assign o_tx_v2   = send && (so == 2'd3);
    wire fw_sent = send && (s_fwhi || s_fdead);

    // Enters the forward slot this cycle (only when fw_v = 0)
    wire        fw_load = req_give || req_fwd || resp_fwd || dead_fwd;
    wire [72:0] fw_new  = req_give ? {M_RESP, C, m_aux, 2'd0, 58'd0, spare_hi} :
                                     {m[72:70], C, m[67:0]};

    // Sequential update
    always @(posedge i_clk) begin
        if (i_rst) begin
            own        <= 64'd0;
            shadow     <= 64'd0;
            lease_v    <= 1'b0;
            lease_g    <= 6'd0;
            lease_tok  <= 18'd0;
            lease_dl   <= 32'd0;
            grant_ctr  <= 8'd0;
            own_dirty  <= 1'b0;
            succ       <= T1;
            pred       <= T3;
            succ_v     <= 1'b1;
            pred_v     <= 1'b1;
            adopted    <= 4'd0;
            dead_known <= 4'd0;
            steal_wait <= 1'b0;
            steal_timer<= 16'd0;
            steal_fail <= 1'b0;
            sweep_timer<= 33'd0;
            watch_timer<= 16'd0;
            beat_timer <= 16'd0;
            suspect    <= 1'b0;
            fw_v       <= 1'b0;
            fw_msg     <= 73'd0;
            req_pend   <= 1'b0;
            dd_v       <= 1'b0;
            dd_d       <= 2'd0;
            held_v     <= 1'b0;
            held_g     <= 6'd0;
            held_timer <= 16'd0;
        end else begin
            own <= own_nx;

            // Lease
            if (grant) begin
                lease_v   <= 1'b1;
                lease_g   <= sel_g;
                lease_tok <= tok18;
                lease_dl  <= i_now + i_lease;
            end else if (abandon || done_ok || expiry) begin
                lease_v   <= 1'b0;
            end else if (hb) begin
                lease_dl  <= i_now + i_lease;
            end
            if (grant)
                grant_ctr <= grant_ctr + 8'd1;
            // suspect: set by expiry, cleared by a TASK read
            if (expiry)
                suspect <= 1'b1;
            else if (task_act)
                suspect <= 1'b0;

            // SNAPSHOT / SHADOW
            if (i_phase_go)
                shadow <= sh_load;
            else if (declare)
                shadow <= 64'd0;  // takeover
            else if (snap_ok)
                shadow <= m[63:0];

            // own_dirty
            own_dirty <= dirty_set || (own_dirty && !(send && s_snap));

            // Steal state of the thief
            if (start_steal) begin
                steal_wait  <= 1'b1;
                steal_timer <= 16'd0;
            end else if (resp_mine) begin
                steal_wait  <= 1'b0;
            end else if (req_home) begin
                steal_wait  <= 1'b0;
            end else if (steal_to) begin
                steal_wait  <= 1'b0;
            end else if (req_pend && !tx_ok) begin
                steal_wait  <= 1'b0;  // no successor: ring empty
            end else if (steal_wait) begin
                steal_timer <= steal_timer + 16'd1;
            end
            if (i_phase_go)
                steal_fail <= 1'b0;
            else if (resp_mine)
                steal_fail <= !resp_add;                 // a DONE task is no gain
            else if ((req_home && steal_wait) || steal_to || (req_pend && !tx_ok))
                steal_fail <= 1'b1;
            if (start_steal)
                req_pend <= 1'b1;
            else if ((send && s_nreq) || !tx_ok || steal_to)
                req_pend <= 1'b0;

            // Forward slot
            if (fw_load) begin
                fw_v   <= 1'b1;
                fw_msg <= fw_new;
            end else if (fw_sent || !tx_ok) begin
                fw_v   <= 1'b0;                          // no successor: dropped
            end

            // BEAT timer: any sent message counts as a BEAT
            if (send)
                beat_timer <= 16'd0;
            else if (beat_timer < H_M1)
                beat_timer <= beat_timer + 16'd1;

            // Watch timer
            if (!pred_v || arrive_pred || declare)
                watch_timer <= 16'd0;
            else
                watch_timer <= watch_timer + 16'd1;

            // Takeover and DEAD notices
            dead_known <= dk_nx;
            adopted    <= adopted_nx;
            pred       <= pred_nx;
            pred_v     <= pred_v_nx;
            if (succ_upd) begin
                succ   <= sf;
                succ_v <= sf_v;
            end
            if (declare) begin
                dd_v <= 1'b1;
                dd_d <= dcl_d;
            end else if ((send && s_ndead) || !tx_ok) begin
                dd_v <= 1'b0;
            end

            // HOLD of a stolen task
            if (resp_mine && resp_add) begin
                held_v     <= 1'b1;
                held_g     <= m_g;
                held_timer <= 16'd0;
            end else if (task_act || i_phase_go || (held_timer >= HD_M1)) begin
                held_v     <= 1'b0;
            end else if (held_v) begin
                held_timer <= held_timer + 16'd1;
            end

            // Sweep timer
            if (i_phase_go || !sweep_cond || sweep || i_activity)
                sweep_timer <= 33'd0;
            else
                sweep_timer <= sweep_timer + 33'd1;
        end
    end

    // Events
    assign o_suspect    = suspect;
    assign o_ev_grant   = grant;
    assign o_ev_abandon = abandon;
    assign o_ev_fsusp   = fsusp;
    assign o_ev_dok     = done_ok;
    assign o_ev_dstale  = done_stale;
    assign o_ev_dup     = done_dup;
    assign o_ev_exp     = expiry;
    assign o_ev_stealrx = resp_mine && resp_add;
    assign o_ev_give    = req_give;
    assign o_ev_take    = declare;
    assign o_ev_sweep   = sweep;
    assign o_ev_steal_to= steal_to;
    assign o_ev_msg     = {send && (tx_msg[72:70] == M_DEAD), send && (tx_msg[72:70] == M_RESP),
                           send && (tx_msg[72:70] == M_REQ),  send && (tx_msg[72:70] == M_SNAP),
                           send && (tx_msg[72:70] == M_BEAT)};
endmodule

// 4-entry receive FIFO; o_rdy comes from the count register only
module t2_fifo4 #(
    parameter DW = 73
) (
    input  wire          i_clk,
    input  wire          i_rst,
    input  wire          i_push,
    input  wire [DW-1:0] i_data,
    input  wire          i_pop,
    output wire [DW-1:0] o_head,
    output wire          o_valid,
    output wire          o_rdy,
    output wire [ 2:0]   o_count
);
    reg [DW-1:0] mem [0:3];
    reg [1:0]    rp, wp;
    reg [2:0]    cnt;
    wire do_push = i_push && (cnt != 3'd4);
    wire do_pop  = i_pop  && (cnt != 3'd0);
    always @(posedge i_clk) begin
        if (i_rst) begin
            rp  <= 2'd0;
            wp  <= 2'd0;
            cnt <= 3'd0;
        end else begin
            if (do_push) begin
                mem[wp] <= i_data;
                wp      <= wp + 2'd1;
            end
            if (do_pop)
                rp <= rp + 2'd1;
            cnt <= cnt + {2'd0, do_push} - {2'd0, do_pop};
        end
    end
    assign o_head  = mem[rp];
    assign o_valid = (cnt != 3'd0);
    assign o_rdy   = (cnt != 3'd4);
    assign o_count = cnt;
endmodule

// One-hot decode of a 6-bit index, gated by i_v
module t2_onehot64 (
    input  wire        i_v,
    input  wire [ 5:0] i_idx,
    output wire [63:0] o_oh
);
    genvar g;
    generate for (g = 0; g < 64; g = g + 1) begin : g_b
        wire [5:0] gid = g;
        assign o_oh[g] = i_v && (i_idx == gid);
    end endgenerate
endmodule

// Index of the lowest set bit (0 if none)
module t2_lowest64 (
    input  wire [63:0] i_v,
    output wire [ 5:0] o_pos
);
    wire        b5  = (i_v[31:0] == 32'd0);
    wire [31:0] v32 = b5 ? i_v[63:32] : i_v[31:0];
    wire        b4  = (v32[15:0] == 16'd0);
    wire [15:0] v16 = b4 ? v32[31:16] : v32[15:0];
    wire        b3  = (v16[7:0] == 8'd0);
    wire [7:0]  v8  = b3 ? v16[15:8] : v16[7:0];
    wire        b2  = (v8[3:0] == 4'd0);
    wire [3:0]  v4  = b2 ? v8[7:4] : v8[3:0];
    wire        b1  = (v4[1:0] == 2'd0);
    wire [1:0]  v2  = b1 ? v4[3:2] : v4[1:0];
    wire        b0  = !v2[0];
    assign o_pos = {b5, b4, b3, b2, b1, b0};
endmodule

// Index of the highest set bit (63 if none)
module t2_highest64 (
    input  wire [63:0] i_v,
    output wire [ 5:0] o_pos
);
    wire [63:0] rev;
    genvar g;
    generate for (g = 0; g < 64; g = g + 1) begin : g_r
        assign rev[g] = i_v[63 - g];
    end endgenerate
    wire [5:0] lo;
    t2_lowest64 u_lo (.i_v(rev), .o_pos(lo));
    assign o_pos = ~lo;
endmodule

// Population count, 4 bits
module t2_pop4 (
    input  wire [3:0] i_v,
    output wire [2:0] o_n
);
    assign o_n = {2'd0, i_v[0]} + {2'd0, i_v[1]} + {2'd0, i_v[2]} + {2'd0, i_v[3]};
endmodule

`default_nettype wire
