`include "ledger_codes.vh"

// Close-application desk for deferred OP_FINISH handling.
//
// One retained application slot per berth. A deferred finish application is
// accepted with ST_PENDING and waits either for the exact designated final
// frame (same session id, same meter, same sequence and cumulative count) or
// for its cycle deadline. Adjudication raises a one-cycle grant that lets the
// top level latch the immutable invoice, post berth receivables and release
// the session on the same edge. The record then waits in settle_queue for
// invoice_spool credit, so a full bill exit never loses or duplicates a
// settlement and the berth can be reused before late frames arrive.
//
// Frames that arrive after the slot is adjudicated and carry the retained
// application identity are classified ST_LATE here and counted; they never
// reach meter_capture/charge_book because session routing already rejects
// them, and the desk matching is keyed by (bay, session, meter, designation).
module close_desk (
    input  wire        clk,
    input  wire        rst,

    // Current request probe (combinational request port).
    input  wire [3:0]  probe_op,
    input  wire [1:0]  probe_bay,
    input  wire [15:0] probe_session,
    input  wire [63:0] probe_data,
    input  wire        probe_well_formed,
    input  wire        request_valid,
    input  wire        sample_fire,

    // Accepted deferred application load pulse.
    input  wire        apply_accept,
    input  wire [1:0]  apply_bay,
    input  wire [15:0] apply_session,
    input  wire [7:0]  apply_tag,
    input  wire [1:0]  apply_kind,
    input  wire [15:0] apply_session_meter,
    input  wire [15:0] apply_design_meter,
    input  wire [7:0]  apply_design_seq,
    input  wire [23:0] apply_design_count,
    input  wire [31:0] apply_deadline,
    input  wire [4:0]  apply_access_status,
    input  wire        apply_seeded,

    // Committed sample observation on the current request.
    input  wire        sample_commit,

    // Settlement snapshot (top muxes the per-bay views to the granted bay).
    input  wire [31:0] snap_units,
    input  wire [47:0] snap_amount,

    // Invoice handoff snoop for delivery tracking.
    input  wire        handoff,
    input  wire [159:0] handed_record,

    // Retry queue backpressure.
    input  wire        outbox_full,

    // Close-application query.
    input  wire [1:0]  query_bay,
    input  wire [15:0] query_session,
    input  wire        query_latest,

    // Combinational decision support.
    output reg  [4:0]  apply_status,
    output wire [159:0] apply_view,
    output wire        late_hit,
    output wire [159:0] late_view,
    output wire [159:0] close_view,

    // One-cycle adjudication grant (combinational pulse).
    output reg         desk_grant,
    output reg  [1:0]  desk_bay,
    output reg  [1:0]  grant_kind,

    // Observability counters.
    output wire [15:0] stat_accepted,
    output wire [15:0] stat_final,
    output wire [15:0] stat_deadline,
    output wire [15:0] stat_late
);
    // Phase codes encoded in close_view[20:18].
    localparam [2:0] PHASE_NONE     = 3'd0;
    localparam [2:0] PHASE_PENDING  = 3'd1;
    localparam [2:0] PHASE_FINAL    = 3'd2;
    localparam [2:0] PHASE_DEADLINE = 3'd3;

    reg         app_valid   [0:3];
    reg         app_pending [0:3];
    reg [15:0]  app_session [0:3];
    reg [15:0]  app_meter   [0:3];
    reg [7:0]   app_tag     [0:3];
    reg [1:0]   app_mode    [0:3]; // 1 designated final, 2 deadline
    reg [7:0]   app_dseq    [0:3];
    reg [23:0]  app_dcnt    [0:3];
    reg [31:0]  dl_left     [0:3];
    reg [1:0]   app_outcome [0:3]; // 1 completed on designated final, 2 deadline partial
    reg [7:0]   late_count  [0:3];
    reg         app_delivered [0:3];
    reg [31:0]  res_units   [0:3];
    reg [47:0]  res_amount  [0:3];
    reg         settle_req  [0:3];
    reg [1:0]   settle_kind [0:3];

    reg [15:0] cnt_accepted;
    reg [15:0] cnt_final;
    reg [15:0] cnt_deadline;
    reg [15:0] cnt_late;

    assign stat_accepted = cnt_accepted;
    assign stat_final    = cnt_final;
    assign stat_deadline = cnt_deadline;
    assign stat_late     = cnt_late;

    function [15:0] sat16;
        input [15:0] previous;
        input [15:0] extra;
        reg [16:0] sum;
        begin
            sum = {1'b0, previous} + {1'b0, extra};
            sat16 = sum[16] ? 16'hffff : sum[15:0];
        end
    endfunction

    function [7:0] sat8_add1;
        input [7:0] previous;
        begin
            sat8_add1 = previous == 8'hff ? 8'hff : previous + 8'd1;
        end
    endfunction

    function [159:0] pack_view;
        input [15:0]  sid;
        input [1:0]   bay;
        input [2:0]   phase;
        input         delivered;
        input         late_seen;
        input [7:0]   late_total;
        input [15:0]  meter;
        input [7:0]   dseq;
        input [23:0]  dcnt;
        input [31:0]  units;
        input [47:0]  amount;
        begin
            pack_view = 160'b0;
            pack_view[15:0]    = sid;
            pack_view[17:16]   = bay;
            pack_view[20:18]   = phase;
            pack_view[21]      = delivered;
            pack_view[23]      = late_seen;
            pack_view[31:24]   = late_total;
            pack_view[47:32]   = meter;
            pack_view[55:48]   = dseq;
            pack_view[79:56]   = dcnt;
            pack_view[111:80]  = units;
            pack_view[159:112] = amount;
        end
    endfunction

    // A committed sample matches a pending designated application only when
    // every identity coordinate agrees.
    function match_pending_designation;
        input [1:0] b;
        begin
            match_pending_designation =
                app_pending[b] && app_mode[b] == 2'd1 &&
                app_session[b] == probe_session &&
                app_meter[b]   == probe_data[47:32] &&
                app_dseq[b]    == probe_data[31:24] &&
                app_dcnt[b]    == probe_data[23:0];
        end
    endfunction

    // A frame aimed at an already adjudicated retained application is late.
    wire late_match_bay = probe_well_formed && probe_op == `OP_SAMPLE &&
                          app_valid[probe_bay] && !app_pending[probe_bay] &&
                          app_session[probe_bay] == probe_session &&
                          app_meter[probe_bay]   == probe_data[47:32] &&
                          (app_mode[probe_bay] == 2'd2 ||
                           (app_mode[probe_bay] == 2'd1 &&
                            app_dseq[probe_bay] == probe_data[31:24] &&
                            app_dcnt[probe_bay] == probe_data[23:0]));
    assign late_hit = late_match_bay;

    // Acceptance verdict for the request currently on the port.
    always @* begin
        apply_status = `ST_OK;
        if (probe_op == `OP_FINISH && apply_kind != 2'd0) begin
            if (apply_access_status != `ST_OK) begin
                apply_status = apply_access_status;
            end else if (!apply_seeded) begin
                apply_status = `ST_UNSEEDED;
            end else if (app_pending[probe_bay]) begin
                apply_status = `ST_BUSY;
            end else if (apply_kind == 2'd1 &&
                         apply_design_meter != apply_session_meter) begin
                apply_status = `ST_ID;
            end else begin
                apply_status = `ST_PENDING;
            end
        end
    end

    // Immediate answer for the accepted application: a pending view built from
    // the request fields (the table update lands on the same clock edge).
    assign apply_view = pack_view(
        probe_session, probe_bay, PHASE_PENDING, 1'b0, 1'b0, 8'd0,
        apply_kind == 2'd1 ? apply_design_meter : apply_session_meter,
        apply_kind == 2'd1 ? apply_design_seq   : 8'd0,
        apply_kind == 2'd1 ? apply_design_count : 24'd0,
        32'd0, 48'd0);

    // Rich answer for a late frame: echo the classified application result and
    // the offending frame coordinates in the designation fields.
    assign late_view = pack_view(
        app_session[probe_bay], probe_bay,
        app_outcome[probe_bay] == 2'd1 ? PHASE_FINAL : PHASE_DEADLINE,
        app_delivered[probe_bay], late_count[probe_bay] != 8'd0,
        sat8_add1(late_count[probe_bay]),
        app_meter[probe_bay], probe_data[31:24], probe_data[23:0],
        res_units[probe_bay], res_amount[probe_bay]);

    // Query view for OP_SESSION with a nonzero session id or data[0]=1.
    reg [159:0] query_pack;
    always @* begin
        query_pack = 160'b0;
        if (app_valid[query_bay] &&
            (query_latest || query_session == app_session[query_bay])) begin
            query_pack = pack_view(
                app_session[query_bay], query_bay,
                app_pending[query_bay] ? PHASE_PENDING :
                    (app_outcome[query_bay] == 2'd1 ? PHASE_FINAL : PHASE_DEADLINE),
                app_delivered[query_bay], late_count[query_bay] != 8'd0,
                late_count[query_bay], app_meter[query_bay],
                app_dseq[query_bay], app_dcnt[query_bay],
                res_units[query_bay], res_amount[query_bay]);
        end
    end
    assign close_view = query_pack;

    // Priority grant of an adjudication request. Grant only when no request is
    // being driven (so the per-bay view mux cannot perturb a live handshake)
    // and the retry outbox has room.
    integer g;
    always @* begin
        desk_grant = 1'b0;
        desk_bay   = 2'd0;
        grant_kind = 2'd0;
        for (g = 0; g < 4; g = g + 1) begin
            if (!desk_grant && settle_req[g] && !request_valid &&
                !outbox_full) begin
                desk_grant = 1'b1;
                desk_bay   = g[1:0];
                grant_kind = settle_kind[g];
            end
        end
    end

    integer b;
    always @(posedge clk) begin
        if (rst) begin
            for (b = 0; b < 4; b = b + 1) begin
                app_valid[b]       <= 1'b0;
                app_pending[b]     <= 1'b0;
                app_session[b]     <= 16'd0;
                app_meter[b]       <= 16'd0;
                app_tag[b]         <= 8'd0;
                app_mode[b]        <= 2'd0;
                app_dseq[b]        <= 8'd0;
                app_dcnt[b]        <= 24'd0;
                dl_left[b]         <= 32'd0;
                app_outcome[b]     <= 2'd0;
                late_count[b]      <= 8'd0;
                app_delivered[b]   <= 1'b0;
                res_units[b]       <= 32'd0;
                res_amount[b]      <= 48'd0;
                settle_req[b]      <= 1'b0;
                settle_kind[b]     <= 2'd0;
            end
            cnt_accepted <= 16'd0;
            cnt_final    <= 16'd0;
            cnt_deadline <= 16'd0;
            cnt_late     <= 16'd0;
        end else begin
            // New application accepted (verdict already checked combinationally).
            if (apply_accept) begin
                app_valid[apply_bay]     <= 1'b1;
                app_pending[apply_bay]   <= 1'b1;
                app_session[apply_bay]   <= apply_session;
                app_meter[apply_bay]     <= apply_kind == 2'd1 ?
                                             apply_design_meter : apply_session_meter;
                app_tag[apply_bay]       <= apply_tag;
                app_mode[apply_bay]      <= apply_kind;
                app_dseq[apply_bay]      <= apply_design_seq;
                app_dcnt[apply_bay]      <= apply_design_count;
                dl_left[apply_bay]       <= apply_kind == 2'd2 ? apply_deadline : 32'd0;
                app_outcome[apply_bay]   <= 2'd0;
                late_count[apply_bay]    <= 8'd0;
                app_delivered[apply_bay] <= 1'b0;
                res_units[apply_bay]     <= 32'd0;
                res_amount[apply_bay]    <= 48'd0;
                settle_req[apply_bay]    <= 1'b0;
                settle_kind[apply_bay]   <= 2'd0;
                cnt_accepted <= sat16(cnt_accepted, 16'd1);
            end

            // Deadline countdown and expiry.
            for (b = 0; b < 4; b = b + 1) begin
                if (app_pending[b] && app_mode[b] == 2'd2) begin
                    if (dl_left[b] <= 32'd1) begin
                        app_pending[b]   <= 1'b0;
                        app_outcome[b]   <= 2'd2;
                        settle_req[b]    <= 1'b1;
                        settle_kind[b]   <= 2'd2;
                        dl_left[b]       <= 32'd0;
                        cnt_deadline     <= sat16(cnt_deadline, 16'd1);
                    end else begin
                        dl_left[b] <= dl_left[b] - 32'd1;
                    end
                end
            end

            // Designated final frame accepted by the meter: adjudicate complete.
            if (sample_commit && match_pending_designation(probe_bay)) begin
                b = probe_bay;
                app_pending[b] <= 1'b0;
                app_outcome[b] <= 2'd1;
                settle_req[b]  <= 1'b1;
                settle_kind[b] <= 2'd1;
                cnt_final      <= sat16(cnt_final, 16'd1);
            end

            // Late frame of an already adjudicated application. Count only on
            // the accepted sample command edge; the probe fields remain held
            // by the requestor after the transaction ends.
            if (sample_fire && late_hit) begin
                b = probe_bay;
                late_count[b] <= sat8_add1(late_count[b]);
                cnt_late      <= sat16(cnt_late, 16'd1);
            end

            // Grant commit: latch the settled snapshot and clear the request.
            if (desk_grant) begin
                b = desk_bay;
                settle_req[b] <= 1'b0;
                res_units[b]  <= snap_units;
                res_amount[b] <= snap_amount;
            end

            // Invoice handed to the receiver: mark the retained application.
            if (handoff && !apply_accept) begin
                for (b = 0; b < 4; b = b + 1) begin
                    if (app_valid[b] &&
                        handed_record[15:0] == app_session[b] &&
                        handed_record[17:16] == b[1:0]) begin
                        app_delivered[b] <= 1'b1;
                    end
                end
            end
        end
    end
endmodule
