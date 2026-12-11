`include "ledger_codes.vh"

// Decodes the OP_FINISH (结束申请) data field.
//
//   data == 0 ....................................... legacy immediate close
//
// Deferred application marker, data[63] == 1:
//   data[62] == 0 ................................... designated final reading
//       [61:48] reserved zero
//       [47:32] designated meter number (must match the session meter)
//       [31:24] designated final sequence
//       [23:0]  designated final cumulative count
//   data[62] == 1 ................................... deadline close
//       [61:32] reserved zero
//       [31:0]  deadline in clock cycles (nonzero)
//
// A sample-shaped payload with data[63:48] == 0 and a nonzero meter field is
// accepted as the same designated-final encoding, so a finish application can
// carry the exact frame descriptor using the OP_SAMPLE field layout.
module finish_codec (
    input  wire [3:0]  op,
    input  wire [63:0] data,
    output wire        is_finish,
    output reg  [1:0]  kind,       // 0 immediate, 1 designated final, 2 deadline
    output wire        deferred,
    output reg         shape_ok,   // legal finish encoding
    output wire [15:0] design_meter,
    output wire [7:0]  design_seq,
    output wire [23:0] design_count,
    output wire [31:0] deadline_cycles
);
    assign is_finish       = op == `OP_FINISH;
    assign deferred        = is_finish && kind != 2'd0;
    assign design_meter    = data[47:32];
    assign design_seq      = data[31:24];
    assign design_count    = data[23:0];
    assign deadline_cycles = data[31:0];

    always @* begin
        kind     = 2'd0;
        shape_ok = 1'b1;
        if (is_finish) begin
            if (data == 64'd0) begin
                kind = 2'd0;
                shape_ok = 1'b1;
            end else if (data[63] && !data[62]) begin
                kind = 2'd1;
                shape_ok = (data[61:48] == 14'd0) && (data[47:32] != 16'd0);
            end else if (data[63] && data[62]) begin
                kind = 2'd2;
                shape_ok = (data[61:32] == 30'd0) && (data[31:0] != 32'd0);
            end else if (data[63:48] == 4'd0 && data[47:32] != 16'd0) begin
                // Sample-shaped designated final descriptor.
                kind = 2'd1;
                shape_ok = 1'b1;
            end else begin
                kind = 2'd0;
                shape_ok = 1'b0;
            end
        end
    end
endmodule
