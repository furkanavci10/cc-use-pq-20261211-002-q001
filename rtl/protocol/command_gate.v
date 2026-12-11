
`include "ledger_codes.vh"

module command_gate (
    input wire clk,
    input wire rst,
    input wire request_valid,
    output wire request_ready,
    input wire [3:0] request_op,
    input wire [1:0] request_bay,
    input wire [7:0] request_tag,
    input wire [15:0] request_session,
    input wire [63:0] request_data,
    input wire invoice_space,
    input wire [4:0] decision,
    input wire [159:0] decision_data,
    output wire closing,
    output wire fire,
    output reg well_formed,
    output reg response_valid,
    input wire response_ready,
    output reg [3:0] response_op,
    output reg [1:0] response_bay,
    output reg [7:0] response_tag,
    output reg [4:0] response_status,
    output reg [159:0] response_data
);
    reg session_required;
    reg body_ok;
    reg known;
    reg session_field_ok;
    reg finish_shape;
    wire response_space = !response_valid || response_ready;
    wire close_opcode = request_op == `OP_FINISH || request_op == `OP_CANCEL;

    always @* begin
        session_required = 1'b0;
        body_ok = 1'b0;
        known = 1'b1;
        session_field_ok = 1'b1;
        finish_shape = 1'b0;

        // Shape validation for the extended OP_FINISH data encodings. The
        // canonical decode lives in finish_codec; this keeps the gate able to
        // reject malformed applications before the decision bus.
        if (request_op == `OP_FINISH && request_data != 64'd0) begin
            if (request_data[63] && !request_data[62]) begin
                finish_shape = (request_data[61:48] == 14'd0) &&
                               (request_data[47:32] != 16'd0);
            end else if (request_data[63] && request_data[62]) begin
                finish_shape = (request_data[61:32] == 30'd0) &&
                               (request_data[31:0] != 32'd0);
            end else if (request_data[63:48] == 4'd0 &&
                         request_data[47:32] != 16'd0) begin
                // Sample-shaped designated final descriptor.
                finish_shape = 1'b1;
            end
        end

        case (request_op)
            `OP_RATE_SET: begin
                body_ok = request_data[63:24] == 0 && request_data[15:0] != 0;
            end
            `OP_START: begin
                session_required = 1'b1;
                body_ok = request_data[63:48] == 0 &&
                          request_data[31:26] == 0 &&
                          request_data[23:0] != 0 && request_data[47:32] != 0;
            end
            `OP_SAMPLE, `OP_RESYNC: begin
                session_required = 1'b1;
                body_ok = request_data[63:48] == 0 && request_data[47:32] != 0;
            end
            `OP_FINISH, `OP_CANCEL: begin
                session_required = 1'b1;
                if (request_op == `OP_FINISH) begin
                    body_ok = request_data == 64'd0 || finish_shape;
                end else begin
                    body_ok = request_data == 64'd0;
                end
            end
            `OP_SESSION: begin
                // data == 0: legacy current-session view (session field 0) or
                // close-application lookup by nonzero session id.
                // data == 1: latest retained close application on the bay.
                body_ok = request_data == 64'd0 || request_data == 64'd1;
                if (request_data == 64'd1) begin
                    session_field_ok = request_session == 16'd0;
                end
            end
            `OP_RATE_READ, `OP_METER, `OP_CHARGE: begin
                body_ok = request_data == 0;
            end
            `OP_ACCOUNT: begin
                body_ok = request_data <= 2;
            end
            `OP_POLICY: begin
                body_ok = request_data == 0 || (request_data[63] &&
                          request_data[39:16] != 0 && request_data[62:40] != 0);
            end
            `OP_TOTALS: begin
                body_ok = request_bay == 0 && request_data[63:1] == 0;
            end
            `OP_CLEAR: begin
                body_ok = request_bay == 0 && request_data[63:16] == 0;
            end
            `OP_EVENT: begin
                body_ok = request_bay == 0 &&
                          request_data[63:32] == 0 && request_data[31:0] != 0;
            end
            default: begin
                known = 1'b0;
            end
        endcase
        if (session_required) begin
            session_field_ok = session_field_ok && request_session != 16'd0;
        end else if (request_op != `OP_SESSION) begin
            session_field_ok = session_field_ok && request_session == 16'd0;
        end
        well_formed = known && body_ok && session_field_ok;
    end

    assign closing = well_formed && close_opcode && decision == `ST_OK;
    assign request_ready = !rst && response_space && (!closing || invoice_space);
    assign fire = request_valid && request_ready;

    always @(posedge clk) begin
        if (rst) begin
            response_valid <= 1'b0;
            response_op <= 0;
            response_bay <= 0;
            response_tag <= 0;
            response_status <= 0;
            response_data <= 0;
        end else if (fire) begin
            response_valid <= 1'b1;
            response_op <= request_op;
            response_bay <= request_bay;
            response_tag <= request_tag;
            response_status <= decision;
            response_data <= decision_data;
        end else if (response_ready) begin
            response_valid <= 1'b0;
        end
    end
endmodule
