// Depth-4 FIFO of immutable 160-bit settlement records waiting for credit in
// the main invoice spool. Each accepted close application produces exactly
// one record; the queue hands it to invoice_spool exactly once.
module settle_queue (
    input  wire        clk,
    input  wire        rst,
    input  wire        push,
    input  wire [159:0] push_data,
    input  wire        pop,
    output wire [159:0] pop_data,
    output wire        valid,
    output wire        full,
    output wire [2:0]  count
);
    localparam DEPTH = 4;
    localparam AW = 2;

    reg [159:0] mem [0:DEPTH-1];
    reg [AW-1:0] head;
    reg [AW-1:0] tail;
    reg [2:0]    used;

    wire do_push = push && !full;
    wire do_pop  = pop && valid;

    assign full     = used == DEPTH;
    assign valid    = used != 3'd0;
    assign count    = used;
    assign pop_data = mem[head];

    always @(posedge clk) begin
        if (rst) begin
            head <= 0;
            tail <= 0;
            used <= 0;
        end else begin
            case ({do_push, do_pop})
                2'b10: used <= used + 3'd1;
                2'b01: used <= used - 3'd1;
                default: used <= used;
            endcase
            if (do_push) begin
                mem[tail] <= push_data;
                tail <= tail + 1'b1;
            end
            if (do_pop) begin
                head <= head + 1'b1;
            end
        end
    end
endmodule
