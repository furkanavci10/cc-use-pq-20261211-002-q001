`include "ledger_codes.vh"

module shore_ledger (
    input wire clk,
    input wire rst,
    input wire request_valid,
    output wire request_ready,
    input wire [3:0] request_op,
    input wire [1:0] request_bay,
    input wire [7:0] request_tag,
    input wire [15:0] request_session,
    input wire [63:0] request_data,
    output wire response_valid,
    input wire response_ready,
    output wire [3:0] response_op,
    output wire [1:0] response_bay,
    output wire [7:0] response_tag,
    output wire [4:0] response_status,
    output wire [159:0] response_data,
    output wire invoice_valid,
    input wire invoice_ready,
    output wire [159:0] invoice_data
);
    wire fire;
    wire well_formed;
    wire closing;
    wire invoice_space;
    wire [4:0] decision;
    wire [159:0] answer;
    wire changes;
    wire [4:0] policy_status;
    wire [159:0] policy_view;
    wire cap_allowed;
    wire [23:0] cap_ceiling;
    wire [23:0] max_step;
    wire [15:0] policy_version;
    wire [4:0] rate_status;
    wire [7:0] catalog_revision;
    wire [15:0] catalog_price;
    wire catalog_enabled;
    wire [7:0] rate_next_revision;
    wire [15:0] offered_price;
    wire [7:0] offered_revision;
    wire offered_rate_valid;
    wire [4:0] start_status;
    wire [4:0] access_status;
    wire [4:0] instrument_status;
    wire active;
    wire any_active;
    wire [3:0] active_mask;
    wire [15:0] session_id;
    wire [15:0] meter_id;
    wire [23:0] session_cap;
    wire [1:0] rate_slot;
    wire [7:0] rate_revision;
    wire [15:0] price;
    wire partial;
    wire [31:0] opening_ordinal;
    wire [4:0] sample_status;
    wire [4:0] resync_status;
    wire [23:0] sample_units;
    wire [7:0] sample_gap;
    wire sample_wrap;
    wire [23:0] last_count;
    wire [7:0] last_sequence;
    wire seeded;
    wire held;
    wire [15:0] good_samples;
    wire [15:0] missing_samples;
    wire [15:0] wrap_count;
    wire [15:0] disruptions;
    wire [15:0] recoveries;
    wire [4:0] last_fault;
    wire [31:0] units;
    wire [47:0] amount;
    wire [31:0] cap_excess;
    wire cap_reached;
    wire cap_report;
    wire arithmetic_limited;
    wire [23:0] largest_step;
    wire [15:0] paid_samples;
    wire [2:0] occupancy;
    wire [2:0] high_water;
    wire [15:0] handed_off;
    wire [15:0] wait_cycles;
    wire [15:0] exchanges;
    wire [4:0] clear_status;
    wire [4:0] event_read_status;
    wire [115:0] event_record;
    wire [31:0] latest;
    wire [31:0] oldest;
    wire [31:0] next_ordinal;
    wire [15:0] diagnostics_epoch;
    wire [15:0] accepted;
    wire [15:0] rejected;
    wire [15:0] duplicate;
    wire [15:0] cap_events;
    wire [15:0] evicted;
    wire [15:0] completed;
    wire [3:0] retention;
    wire [63:0] account_units;
    wire [63:0] account_amount;
    wire [63:0] account_pending;
    wire [63:0] account_forwarded;
    wire [15:0] account_confirmed;
    wire [15:0] account_cancelled;
    wire [15:0] account_partial;
    wire [15:0] account_delivered;
    wire [2:0] account_outstanding;
    wire account_limited;

    // Deferred close application (指定终读 / 截止时间) support.
    wire        finish_is;
    wire [1:0]  finish_kind;
    wire        finish_deferred;
    wire        finish_shape_ok;
    wire [15:0] finish_design_meter;
    wire [7:0]  finish_design_seq;
    wire [23:0] finish_design_count;
    wire [31:0] finish_deadline;
    wire [1:0]  state_bay;
    wire        desk_grant;
    wire [1:0]  desk_bay;
    wire [1:0]  grant_kind;
    wire [4:0]  close_apply_status;
    wire [159:0] close_apply_view;
    wire        late_hit;
    wire [159:0] late_view;
    wire [159:0] close_view;
    wire        close_query;
    wire        apply_accept;
    wire        sample_frame_fire;
    wire        outbox_valid;
    wire        outbox_full;
    wire [2:0]  outbox_count;
    wire [159:0] outbox_record;
    wire        outbox_transfer;
    wire        spool_push;
    wire [159:0] spool_record;
    wire        accounts_post;
    wire [1:0]  posted_bay_mux;
    wire        record_partial;
    wire        record_is_cancel;
    wire [15:0] close_accepted;
    wire [15:0] close_final;
    wire [15:0] close_deadline;
    wire [15:0] close_late;

    wire is_cancel = request_op == `OP_CANCEL;
    wire rate_commit = fire && request_op == `OP_RATE_SET && decision == `ST_OK;
    wire open_session = fire && request_op == `OP_START && decision == `ST_OK;
    wire post_invoice = fire && closing;
    wire sample_capture = fire && well_formed && request_op == `OP_SAMPLE &&
                          instrument_status == `ST_OK;
    wire sample_commit = sample_capture && sample_status == `ST_OK;
    wire sample_fault = sample_capture &&
                        (sample_status == `ST_CONFLICT || sample_status == `ST_JUMP);
    wire resync_commit = fire && request_op == `OP_RESYNC && decision == `ST_OK;
    wire handoff = invoice_valid && invoice_ready;
    wire note_event = fire && changes;
    wire clear_commit = fire && request_op == `OP_CLEAR && decision == `ST_OK;
    wire can_clear = !any_active && occupancy == 0;
    wire [23:0] log_units = sample_commit ? sample_units : 24'b0;
    wire [7:0] log_gap = sample_commit ? sample_gap : 8'b0;
    wire log_wrap = sample_commit && sample_wrap;
    wire log_cap = sample_commit && cap_report;

    // The per-bay state arrays are normally read through the current request
    // bay. During an autonomous adjudication grant they are read through the
    // granted application bay so the immutable record snapshots the right
    // session/charge state. Grants only run while request_valid is low.
    assign sample_frame_fire = fire && well_formed && request_op == `OP_SAMPLE;
    assign close_query = request_op == `OP_SESSION && well_formed &&
                         (request_session != 16'd0 || request_data[0]);
    assign state_bay = desk_grant ? desk_bay : request_bay;
    assign apply_accept = fire && request_op == `OP_FINISH &&
                          finish_deferred && decision == `ST_PENDING;
    assign outbox_transfer = outbox_valid && invoice_space && !post_invoice;
    assign spool_push = post_invoice || outbox_transfer;
    assign spool_record = post_invoice ? invoice_record : outbox_record;
    assign accounts_post = post_invoice || desk_grant;
    assign posted_bay_mux = desk_grant ? desk_bay : request_bay;
    // Deadline adjudication always signs an incomplete voucher; a final-match
    // settlement keeps the session's existing dispute/incomplete marker.
    assign record_partial = partial || (desk_grant && grant_kind == 2'd2);
    assign record_is_cancel = post_invoice && is_cancel;

    wire [159:0] invoice_record;
    reg [159:0] session_view;
    reg [159:0] meter_view;
    reg [159:0] charge_view;
    reg [159:0] totals_view;
    reg [159:0] account_view;

    always @* begin
        session_view = 0;
        session_view[15:0] = session_id;
        session_view[31:16] = meter_id;
        session_view[55:32] = session_cap;
        session_view[57:56] = rate_slot;
        session_view[65:58] = rate_revision;
        session_view[81:66] = price;
        session_view[82] = active;
        session_view[83] = partial;
        session_view[87:84] = active_mask;
        session_view[119:88] = opening_ordinal;
        session_view[135:120] = policy_version;
        session_view[159:136] = cap_ceiling;

        meter_view = 0;
        meter_view[23:0] = last_count;
        meter_view[31:24] = last_sequence;
        meter_view[32] = seeded;
        meter_view[33] = held;
        meter_view[38:34] = last_fault;
        meter_view[55:40] = good_samples;
        meter_view[71:56] = missing_samples;
        meter_view[87:72] = wrap_count;
        meter_view[103:88] = disruptions;
        meter_view[119:104] = recoveries;
        meter_view[135:120] = meter_id;

        charge_view = 0;
        charge_view[31:0] = units;
        charge_view[79:32] = amount;
        charge_view[111:80] = cap_excess;
        charge_view[112] = cap_reached;
        charge_view[113] = arithmetic_limited;
        charge_view[137:114] = largest_step;
        charge_view[153:138] = paid_samples;

        totals_view = 0;
        if (request_data[0]) begin
            totals_view[31:0] = latest;
            totals_view[63:32] = oldest;
            totals_view[67:64] = retention;
            totals_view[83:68] = evicted;
            totals_view[99:84] = diagnostics_epoch;
            totals_view[115:100] = wait_cycles;
            totals_view[131:116] = exchanges;
        end else begin
            totals_view[15:0] = diagnostics_epoch;
            totals_view[31:16] = accepted;
            totals_view[47:32] = rejected;
            totals_view[63:48] = duplicate;
            totals_view[79:64] = cap_events;
            totals_view[95:80] = completed;
            totals_view[111:96] = handed_off;
            totals_view[114:112] = occupancy;
            totals_view[117:115] = high_water;
            totals_view[121:118] = active_mask;
            totals_view[137:122] = close_accepted;
            totals_view[153:138] = close_late;
        end

        account_view = 0;
        if (request_data[1]) begin
            account_view[15:0] = account_cancelled;
            account_view[31:16] = account_partial;
            account_view[47:32] = account_delivered;
        end else if (request_data[0]) begin
            account_view[63:0] = account_pending;
            account_view[127:64] = account_forwarded;
        end else begin
            account_view[63:0] = account_units;
            account_view[127:64] = account_amount;
            account_view[143:128] = account_confirmed;
        end
        account_view[146:144] = account_outstanding;
        account_view[147] = account_limited;
    end

    command_gate gate (
        .clk(clk), .rst(rst),
        .request_valid(request_valid),
        .request_ready(request_ready),
        .request_op(request_op),
        .request_bay(request_bay),
        .request_tag(request_tag),
        .request_session(request_session),
        .request_data(request_data),
        .invoice_space(invoice_space),
        .decision(decision),
        .decision_data(answer),
        .closing(closing),
        .fire(fire),
        .well_formed(well_formed),
        .response_valid(response_valid),
        .response_ready(response_ready),
        .response_op(response_op),
        .response_bay(response_bay),
        .response_tag(response_tag),
        .response_status(response_status),
        .response_data(response_data)
    );

    rate_book tariffs (
        .clk(clk), .rst(rst),
        .update(rate_commit),
        .update_slot(request_bay),
        .new_price(request_data[15:0]),
        .expected_revision(request_data[23:16]),
        .lookup_slot(request_data[25:24]),
        .status(rate_status),
        .revision(catalog_revision),
        .unit_price(catalog_price),
        .enabled(catalog_enabled),
        .next_revision(rate_next_revision),
        .lookup_price(offered_price),
        .lookup_revision(offered_revision),
        .lookup_enabled(offered_rate_valid)
    );

    session_book sessions (
        .clk(clk), .rst(rst),
        .bay(state_bay),
        .start(open_session),
        .finish(post_invoice || desk_grant),
        .mark_fault(sample_fault),
        .requested_id(request_session),
        .requested_meter(request_data[47:32]),
        .requested_cap(request_data[23:0]),
        .offered_rate_slot(request_data[25:24]),
        .offered_revision(offered_revision),
        .offered_price(offered_price),
        .offered_rate_valid(offered_rate_valid),
        .cap_allowed(cap_allowed),
        .incidents(next_ordinal),
        .start_status(start_status),
        .access_status(access_status),
        .instrument_status(instrument_status),
        .active(active),
        .any_active(any_active),
        .active_mask(active_mask),
        .session_id(session_id),
        .meter_id(meter_id),
        .session_cap(session_cap),
        .rate_slot(rate_slot),
        .rate_revision(rate_revision),
        .price(price),
        .partial(partial),
        .opening_ordinal(opening_ordinal)
    );

    meter_capture meters (
        .clk(clk), .rst(rst),
        .bay(state_bay),
        .new_session(open_session),
        .closed(post_invoice || desk_grant),
        .observe(sample_capture),
        .reanchor(resync_commit),
        .raw_count(request_data[23:0]),
        .raw_sequence(request_data[31:24]),
        .max_step(max_step),
        .sample_status(sample_status),
        .resync_status(resync_status),
        .sample_units(sample_units),
        .sample_gap(sample_gap),
        .sample_wrap(sample_wrap),
        .last_count(last_count),
        .last_sequence(last_sequence),
        .seeded(seeded),
        .held(held),
        .good_samples(good_samples),
        .missing_samples(missing_samples),
        .wrap_count(wrap_count),
        .disruptions(disruptions),
        .recoveries(recoveries),
        .last_fault(last_fault)
    );

    charge_book charges (
        .clk(clk), .rst(rst),
        .bay(state_bay),
        .opened(open_session),
        .bill_sample(sample_commit),
        .delta(sample_units),
        .cap(session_cap),
        .price(price),
        .units(units),
        .amount(amount),
        .cap_excess(cap_excess),
        .cap_reached(cap_reached),
        .cap_report(cap_report),
        .arithmetic_limited(arithmetic_limited),
        .largest_step(largest_step),
        .paid_samples(paid_samples)
    );

    invoice_spool spool (
        .clk(clk), .rst(rst),
        .push(spool_push),
        .record(spool_record),
        .can_push(invoice_space),
        .invoice_valid(invoice_valid),
        .invoice_ready(invoice_ready),
        .invoice_data(invoice_data),
        .occupancy(occupancy),
        .high_water(high_water),
        .handed_off(handed_off),
        .wait_cycles(wait_cycles),
        .exchanges(exchanges)
    );

    berth_accounts accounts (
        .clk(clk), .rst(rst),
        .inspect_bay(request_bay),
        .posted(accounts_post),
        .posted_bay(posted_bay_mux),
        .posted_units(units),
        .posted_amount(amount),
        .posted_cancelled(record_is_cancel),
        .posted_partial(record_partial),
        .handed(handoff),
        .handed_bay(invoice_data[17:16]),
        .handed_amount(invoice_data[147:100]),
        .confirmed_units(account_units),
        .confirmed_amount(account_amount),
        .awaiting_amount(account_pending),
        .delivered_amount(account_forwarded),
        .confirmed(account_confirmed),
        .cancelled(account_cancelled),
        .partial(account_partial),
        .delivered(account_delivered),
        .outstanding(account_outstanding),
        .arithmetic_limited(account_limited)
    );

    receipt_log logbook (
        .clk(clk), .rst(rst),
        .log_write(note_event),
        .event_op(request_op),
        .event_bay(request_bay),
        .event_tag(request_tag),
        .event_session(request_session),
        .event_status(decision),
        .event_units(log_units),
        .event_gap(log_gap),
        .event_wrap(log_wrap),
        .event_cap(log_cap),
        .clear(clear_commit),
        .expected_epoch(request_data[15:0]),
        .can_clear(can_clear),
        .requested_ordinal(request_data[31:0]),
        .clear_status(clear_status),
        .next_ordinal(next_ordinal),
        .event_read_status(event_read_status),
        .event_record(event_record),
        .latest(latest),
        .oldest(oldest),
        .epoch(diagnostics_epoch),
        .accepted(accepted),
        .rejected(rejected),
        .duplicate(duplicate),
        .cap_events(cap_events),
        .evicted(evicted),
        .completed(completed),
        .retention(retention)
    );

    berth_policy policy (
        .clk(clk), .rst(rst),
        .bay(state_bay),
        .active(active),
        .install(fire && well_formed && request_op == `OP_POLICY && request_data[63]),
        .expected_version(request_data[15:0]),
        .offered_cap(request_data[39:16]),
        .offered_step(request_data[62:40]),
        .requested_cap(request_data[23:0]),
        .install_status(policy_status),
        .cap_allowed(cap_allowed),
        .cap_ceiling(cap_ceiling),
        .max_step(max_step),
        .version(policy_version),
        .view(policy_view)
    );

    invoice_fields record_fields (
        .bay(state_bay), .session_id(session_id),
        .rate_slot(rate_slot), .rate_revision(rate_revision), .price(price),
        .session_cap(session_cap), .units(units), .amount(amount),
        .is_cancel(record_is_cancel), .partial(record_partial),
        .cap_reached(cap_reached),
        .arithmetic_limited(arithmetic_limited), .policy_version(policy_version),
        .invoice_record(invoice_record)
    );

    finish_codec finish_codec_inst (
        .op(request_op),
        .data(request_data),
        .is_finish(finish_is),
        .kind(finish_kind),
        .deferred(finish_deferred),
        .shape_ok(finish_shape_ok),
        .design_meter(finish_design_meter),
        .design_seq(finish_design_seq),
        .design_count(finish_design_count),
        .deadline_cycles(finish_deadline)
    );

    settle_queue close_outbox (
        .clk(clk), .rst(rst),
        .push(desk_grant),
        .push_data(invoice_record),
        .pop(outbox_transfer),
        .pop_data(outbox_record),
        .valid(outbox_valid),
        .full(outbox_full),
        .count(outbox_count)
    );

    close_desk close_desk_inst (
        .clk(clk), .rst(rst),
        .probe_op(request_op),
        .probe_bay(request_bay),
        .probe_session(request_session),
        .probe_data(request_data),
        .probe_well_formed(well_formed),
        .request_valid(request_valid),
        .sample_fire(sample_frame_fire),
        .apply_accept(apply_accept),
        .apply_bay(request_bay),
        .apply_session(request_session),
        .apply_tag(request_tag),
        .apply_kind(finish_kind),
        .apply_session_meter(meter_id),
        .apply_design_meter(finish_design_meter),
        .apply_design_seq(finish_design_seq),
        .apply_design_count(finish_design_count),
        .apply_deadline(finish_deadline),
        .apply_access_status(access_status),
        .apply_seeded(seeded),
        .sample_commit(sample_commit),
        .snap_units(units),
        .snap_amount(amount),
        .handoff(handoff),
        .handed_record(invoice_data),
        .outbox_full(outbox_full),
        .query_bay(request_bay),
        .query_session(request_session),
        .query_latest(request_data[0]),
        .apply_status(close_apply_status),
        .apply_view(close_apply_view),
        .late_hit(late_hit),
        .late_view(late_view),
        .close_view(close_view),
        .desk_grant(desk_grant),
        .desk_bay(desk_bay),
        .grant_kind(grant_kind),
        .stat_accepted(close_accepted),
        .stat_final(close_final),
        .stat_deadline(close_deadline),
        .stat_late(close_late)
    );

    decision_bus arbiter (
        .op(request_op),
        .bay(request_bay),
        .request_data(request_data),
        .well_formed(well_formed),
        .rate_status(rate_status),
        .rate_next_revision(rate_next_revision),
        .catalog_revision(catalog_revision),
        .catalog_price(catalog_price),
        .catalog_enabled(catalog_enabled),
        .offered_revision(offered_revision),
        .offered_price(offered_price),
        .start_status(start_status),
        .access_status(access_status),
        .instrument_status(instrument_status),
        .sample_status(sample_status),
        .resync_status(resync_status),
        .clear_status(clear_status),
        .event_read_status(event_read_status),
        .event_record(event_record),
        .diagnostics_epoch(diagnostics_epoch),
        .next_ordinal(next_ordinal),
        .sample_units(sample_units),
        .sample_gap(sample_gap),
        .sample_wrap(sample_wrap),
        .cap_report(cap_report),
        .seeded(seeded),
        .held(held),
        .partial(partial),
        .units(units),
        .invoice_record(invoice_record),
        .session_view(session_view),
        .meter_view(meter_view),
        .charge_view(charge_view),
        .totals_view(totals_view),
        .account_view(account_view),
        .decision(decision),
        .answer(answer),
        .changes(changes),
        .policy_status(policy_status),
        .policy_view(policy_view),
        .finish_deferred(finish_deferred),
        .close_apply_status(close_apply_status),
        .close_apply_view(close_apply_view),
        .close_query(close_query),
        .close_view(close_view),
        .late_hit(late_hit),
        .late_view(late_view)
    );
endmodule
