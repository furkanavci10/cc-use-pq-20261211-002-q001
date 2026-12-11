`timescale 1ns/1ps
`include "ledger_codes.vh"
module close_tb;
    `include "harness.svh"

    reg [159:0] saved_invoice;
    reg [1023:0] wave_path;
    integer i;
    integer handoff_base;

    function [63:0] finish_design_payload;
        input [15:0] meter;
        input [7:0] seq;
        input [23:0] count;
        begin
            // data[63]=1 marker, data[62]=0 designated-final mode,
            // [61:48] reserved zero, then the OP_SAMPLE descriptor layout.
            finish_design_payload = {2'b10, 14'b0, meter, seq, count};
        end
    endfunction

    function [63:0] finish_deadline_payload;
        input [31:0] cycles;
        begin
            // data[63]=1 marker, data[62]=1 deadline mode, [61:32] zero.
            finish_deadline_payload = {2'b11, 30'b0, cycles};
        end
    endfunction

    task install_policy;
        input [1:0] bay;
        input [15:0] version;
        input [23:0] cap;
        input [22:0] jump;
        input [4:0] status;
        begin
            transact(`OP_POLICY, bay, 0, {1'b1, jump, cap, version}, status);
        end
    endtask

    task ship_one;
        input [159:0] expected;
        begin
            @(negedge clk);
            expect_eq(invoice_valid, 1, "drain: invoice valid");
            expect_eq(invoice_data, expected, "drain: head matches expected bill");
            invoice_ready = 1;
            #1;
            @(posedge clk);
            #1;
            expect_eq(last_invoice, expected, "receiver accepted exact invoice");
            @(negedge clk);
            invoice_ready = 0;
        end
    endtask

    task ship_capture;
        output [159:0] got;
        begin
            @(negedge clk);
            expect_eq(invoice_valid, 1, "capture drain: invoice valid");
            got = invoice_data;
            invoice_ready = 1;
            #1;
            @(posedge clk);
            #1;
            expect_eq(last_invoice, got, "receiver accepted captured invoice");
            @(negedge clk);
            invoice_ready = 0;
        end
    endtask

    task wait_invoice;
        input integer max_cycles;
        integer k;
        begin
            k = 0;
            while (invoice_valid === 1'b0 && k < max_cycles) begin
                @(posedge clk);
                #1;
                k = k + 1;
            end
            expect_eq(invoice_valid, 1, "autonomous settlement reaches the exit");
        end
    endtask

    // Wait for the deadline adjudication record to leave the close desk into
    // its retry outbox while the main spool stays full; every clock the
    // presented spool head must remain byte-stable.
    task wait_old_settled_stable;
        input integer max_cycles;
        integer k;
        reg [159:0] head;
        reg done;
        begin
            head = invoice_data;
            done = 1'b0;
            for (k = 0; k < max_cycles && !done; k = k + 1) begin
                @(posedge clk);
                #1;
                expect_eq(invoice_valid, 1, "pause: filler bill still presented");
                expect_eq(invoice_data, head, "pause: presented bill stable cycle by cycle");
                if (dut.outbox_valid === 1'b1) begin
                    done = 1'b1;
                end
            end
            expect_eq(done, 1, "deadline adjudication latched into close outbox");
            @(posedge clk);
            #1;
        end
    endtask

    task check_close_view;
        input [15:0] sid;
        input [1:0] bay;
        input [2:0] phase;
        input [7:0] late_count;
        input [31:0] units;
        input [47:0] amount;
        input [8*48-1:0] meaning;
        begin
            expect_eq(result[15:0], sid, {meaning, " session id"});
            expect_eq(result[17:16], bay, {meaning, " bay"});
            expect_eq(result[20:18], phase, {meaning, " phase"});
            expect_eq(result[31:24], late_count, {meaning, " late count"});
            expect_eq(result[111:80], units, {meaning, " settled units"});
            expect_eq(result[159:112], amount, {meaning, " settled amount"});
        end
    endtask

    // Flow 1: application naming the exact final frame; the matching late
    // frame arrives afterwards and settles the complete energy exactly once.
    task scenario_designated_final;
        reg [159:0] inv;
        begin
            reset_bus();
            add_rate(0, 0, 5);
            install_policy(0, 0, 24'd100000, 23'd4096, `ST_OK);

            open_bay(0, 10, 0, 16'd100, 24'd100000);
            sample(0, 10, 16'd100, 8'd200, 24'd1000, `ST_OK); // anchor
            sample(0, 10, 16'd100, 8'd201, 24'd1010, `ST_OK); // +10

            transact(`OP_FINISH, 0, 16'd10,
                     finish_design_payload(16'd100, 8'd203, 24'd1025),
                     `ST_PENDING);
            expect_eq(result[20:18], 3'd1, "designated apply is pending");
            expect_eq(result[47:32], 16'd100, "apply carries designated meter");
            expect_eq(result[55:48], 8'd203, "apply carries designated sequence");
            expect_eq(result[79:56], 24'd1025, "apply carries designated count");

            transact(`OP_SESSION, 0, 16'd10, 64'd0, `ST_OK);
            check_close_view(16'd10, 2'd0, 3'd1, 8'd0, 32'd0, 48'd0,
                             "pending query by session");

            transact(`OP_SESSION, 0, 16'd0, 64'd1, `ST_OK);
            expect_eq(result[15:0], 16'd10, "latest application page returns app");

            // An acceptable frame that does not match the designation keeps
            // the application open and adds its own confirmed energy.
            sample(0, 10, 16'd100, 8'd202, 24'd1020, `ST_OK); // +10
            expect_eq(result[23:0], 24'd10, "intermediate delta");
            transact(`OP_SESSION, 0, 16'd10, 64'd0, `ST_OK);
            expect_eq(result[20:18], 3'd1, "non-designated frame does not settle");

            // The designated frame itself: seq 203, count 1025 (+5).
            sample(0, 10, 16'd100, 8'd203, 24'd1025, `ST_OK);
            expect_eq(result[23:0], 24'd5, "designated final delta exactly");

            wait_invoice(40);
            inv = invoice_data;
            check_invoice(inv & {8'b0, {152{1'b1}}}, 0, 16'd10, 8'd1,
                          16'd5, 32'd25, 48'd125, 3'b000);
            expect_eq(inv[159:152], 8'd1, "complete invoice keeps policy version");

            transact(`OP_SESSION, 0, 16'd10, 64'd0, `ST_OK);
            check_close_view(16'd10, 2'd0, 3'd2, 8'd0, 32'd25, 48'd125,
                             "final result complete");
            expect_eq(result[21], 1'b0, "complete invoice not yet handed");

            ship_one(inv);
            transact(`OP_SESSION, 0, 16'd10, 64'd0, `ST_OK);
            expect_eq(result[21], 1'b1, "application marked delivered");

            transact(`OP_ACCOUNT, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[63:0], 64'd25, "designated flow confirmed units");
            expect_eq(result[127:64], 64'd125, "designated flow confirmed amount");
            expect_eq(result[143:128], 16'd1, "one voucher signed");

            // A retransmission of the completed designated frame is late and
            // stays distinguishable without touching the meter.
            sample(0, 10, 16'd100, 8'd203, 24'd1025, `ST_LATE);
            expect_eq(result[31:24], 8'd1, "completed app counts late resend");
            transact(`OP_METER, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[23:0], 24'd1025, "late resend did not move anchor");

            $display("Close flow 1 PASS: designated final settles 25 x 5 = 125 once");
        end
    endtask

    // Flow 2 (the acceptance scenario): bill exit full, deadline expires into
    // an incomplete voucher, berth reused, then old final / new initial /
    // old resend interleave and are kept strictly apart.
    task scenario_deadline_reuse;
        reg [159:0] filler [0:3];
        reg [159:0] old_actual;
        integer h0;
        integer k;
        begin
            reset_bus();
            add_rate(0, 0, 7);
            install_policy(0, 0, 24'd250, 23'd4096, `ST_OK);

            // Four immediate vouchers fill the global invoice exit.
            for (k = 1; k <= 4; k = k + 1) begin
                open_bay(0, k[15:0], 0, 16'd100, 24'd250);
                sample(0, k[15:0], 16'd100, 8'd0, 24'd1000 + k[23:0], `ST_OK);
                sample(0, k[15:0], 16'd100, 8'd1, 24'd1010 + k[23:0], `ST_OK);
                transact(`OP_FINISH, 0, k[15:0], 64'd0, `ST_OK);
                filler[k-1] = result;
            end
            expect_eq(invoice_valid, 1, "full exit presents oldest filler");
            expect_eq(invoice_data, filler[0], "filler head captured");
            transact(`OP_TOTALS, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[114:112], 3'd4, "invoice occupancy four");
            expect_eq(result[117:115], 3'd4, "high water four");

            // Old ship session 5: anchor + 35 confirmed units (35 * 7 = 245).
            open_bay(0, 16'd5, 0, 16'd100, 24'd250);
            sample(0, 16'd5, 16'd100, 8'd100, 24'd5000, `ST_OK);
            sample(0, 16'd5, 16'd100, 8'd101, 24'd5020, `ST_OK);
            sample(0, 16'd5, 16'd100, 8'd102, 24'd5035, `ST_OK);

            transact(`OP_FINISH, 0, 16'd5, finish_deadline_payload(32'd16),
                     `ST_PENDING);
            expect_eq(result[20:18], 3'd1, "deadline application accepted pending");
            transact(`OP_SESSION, 0, 16'd5, 64'd0, `ST_OK);
            check_close_view(16'd5, 2'd0, 3'd1, 8'd0, 32'd0, 48'd0,
                             "deadline todo query");

            // Deadline elapses while the exit is full. The presented filler
            // head must remain identical on every clock edge.
            wait_old_settled_stable(240);

            // Final result: incomplete voucher on the 35 confirmed units.
            transact(`OP_SESSION, 0, 16'd5, 64'd0, `ST_OK);
            check_close_view(16'd5, 2'd0, 3'd3, 8'd0, 32'd35, 48'd245,
                              "deadline partial final result");
            expect_eq(result[21], 1'b0, "old voucher still awaiting handoff");

            // The main spool still shows the oldest filler; the old voucher is
            // retained in the close outbox, not mixed into the presented head.
            expect_eq(invoice_valid, 1, "exit still presents a bill");
            expect_eq(invoice_data, filler[0], "filler head never replaced by old voucher");

            // The berth is vacated by the adjudication edge.
            transact(`OP_SESSION, 0, 16'd0, 64'd0, `ST_OK);
            expect_eq(result[82], 1'b0, "old session released");
            expect_eq(result[15:0], 16'd5, "last session identity retained");

            // Receivables already carry the old incomplete voucher once.
            transact(`OP_ACCOUNT, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[63:0], 64'd75, "40 filler units + 35 old units");
            expect_eq(result[127:64], 64'd525, "280 filler amount + 245 old amount");
            expect_eq(result[143:128], 16'd5, "five accepted applications posted");
            transact(`OP_ACCOUNT, 0, 0, 64'd2, `ST_OK);
            expect_eq(result[31:16], 16'd1, "exactly one incomplete voucher");
            expect_eq(result[47:32], 16'd0, "no cancellations");

            // Berth reuse: new session 6 on the same berth and meter.
            open_bay(0, 16'd6, 0, 16'd100, 24'd250);
            transact(`OP_SESSION, 0, 16'd0, 64'd0, `ST_OK);
            expect_eq(result[82], 1'b1, "new session active on reused berth");
            expect_eq(result[15:0], 16'd6, "new session identity");

            // 1) Old final frame arrives after vacate: must be ST_LATE.
            sample(0, 16'd5, 16'd100, 8'd103, 24'd5100, `ST_LATE);
            expect_eq(result[31:24], 8'd1, "old final classified late");

            // 2) New initial reading anchors the new session only.
            sample(0, 16'd6, 16'd100, 8'd1, 24'd9000, `ST_OK);
            expect_eq(result[34], 1'b1, "new first frame establishes anchor");
            sample(0, 16'd6, 16'd100, 8'd2, 24'd9007, `ST_OK);
            expect_eq(result[23:0], 24'd7, "new session first real delta");

            transact(`OP_CHARGE, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[31:0], 32'd7, "new usage stays in new session");
            expect_eq(result[79:32], 48'd49, "new money 7 * 7");

            transact(`OP_METER, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[23:0], 24'd9007, "meter anchor is the new reading");
            expect_eq(result[31:24], 8'd2, "meter sequence is the new sequence");
            expect_eq(result[32], 1'b1, "meter anchored");

            // 3) Old retransmission is late again and never consumed.
            sample(0, 16'd5, 16'd100, 8'd103, 24'd5100, `ST_LATE);
            transact(`OP_SESSION, 0, 16'd5, 64'd0, `ST_OK);
            check_close_view(16'd5, 2'd0, 3'd3, 8'd2, 32'd35, 48'd245,
                             "old app retains partial result with two late frames");

            transact(`OP_CHARGE, 0, 0, 64'd0, `ST_OK);
            expect_eq(result[31:0], 32'd7, "old adjudication never consumed new readings");

            // Confirm the whole exit: four fillers in FIFO order, then the old
            // incomplete voucher. Every accepted application signs out once.
            handoff_base = transfer_count;
            ship_one(filler[0]);
            ship_one(filler[1]);
            ship_one(filler[2]);
            ship_one(filler[3]);
            ship_capture(old_actual);
            check_invoice(old_actual & {8'b0, {152{1'b1}}}, 0, 16'd5, 8'd1,
                          16'd7, 32'd35, 48'd245, 3'b010);
            expect_eq(old_actual[159:152], 8'd1, "old voucher policy version");

            expect_eq(transfer_count - handoff_base, 5,
                      "exactly five handoffs for five accepted applications");
            transact(`OP_SESSION, 0, 16'd5, 64'd0, `ST_OK);
            expect_eq(result[21], 1'b1, "old application finally delivered");

            transact(`OP_ACCOUNT, 0, 0, 64'd1, `ST_OK);
            expect_eq(result[63:0], 64'd0, "pending amount retired");
            expect_eq(result[127:64], 64'd525, "forwarded amount reconciles");
            transact(`OP_ACCOUNT, 0, 0, 64'd2, `ST_OK);
            expect_eq(result[47:32], 16'd5, "delivered count five");
            expect_eq(result[31:16], 16'd1, "partial count one");
            expect_eq(invoice_valid, 1'b0, "exit drained empty");
            expect_eq(invoice_data, 160'd0, "empty exit presents zero");

            $display("Close flow 2 PASS: full-exit wait, deadline partial, reuse isolation, late x2, exactly-once drain");
        end
    endtask

    // Flow 3: acceptance rejection rules and the sample-shaped designation
    // encoding, plus ST_BUSY on a second outstanding application.
    task scenario_rejection_rules;
        reg [159:0] got;
        integer h0;
        begin
            reset_bus();
            add_rate(0, 0, 9);
            install_policy(1, 0, 24'd5000, 23'd5000, `ST_OK);

            open_bay(1, 16'd20, 0, 16'd200, 24'd5000);
            sample(1, 16'd20, 16'd200, 8'd5, 24'd2000, `ST_OK);

            // Designation naming a different meter is rejected as identity.
            transact(`OP_FINISH, 1, 16'd20,
                     finish_design_payload(16'd201, 8'd9, 24'd2100), `ST_ID);
            transact(`OP_SESSION, 1, 16'd20, 64'd0, `ST_OK);
            expect_eq(result[20:18], 3'd0, "rejected apply stored nothing");

            // Zero deadline is a format violation.
            transact(`OP_FINISH, 1, 16'd20,
                     finish_deadline_payload(32'd0), `ST_FORMAT);

            // Sample-shaped designation encoding (no marker bit) is accepted.
            transact(`OP_FINISH, 1, 16'd20,
                     sample_payload(16'd200, 8'd9, 24'd2100), `ST_PENDING);
            expect_eq(result[20:18], 3'd1, "sample-shaped designation accepted");

            // One outstanding application per berth.
            transact(`OP_FINISH, 1, 16'd20,
                     finish_deadline_payload(32'd100), `ST_BUSY);

            sample(1, 16'd20, 16'd200, 8'd6, 24'd2050, `ST_OK); // +50
            sample(1, 16'd20, 16'd200, 8'd9, 24'd2100, `ST_OK); // +50 match
            wait_invoice(40);
            check_invoice(invoice_data & {8'b0, {152{1'b1}}}, 1, 16'd20,
                          8'd1, 16'd9, 32'd100, 48'd900, 3'b000);

            sample(1, 16'd20, 16'd200, 8'd9, 24'd2100, `ST_LATE);
            transact(`OP_SESSION, 1, 16'd20, 64'd0, `ST_OK);
            expect_eq(result[31:24], 8'd1, "retained app sees late resend");

            h0 = transfer_count;
            ship_capture(got);
            expect_eq(got[15:0], 16'd20, "flow 3 invoice is session 20");
            expect_eq(transfer_count - h0, 1, "flow 3 signs exactly one invoice");
            transact(`OP_SESSION, 1, 16'd20, 64'd0, `ST_OK);
            expect_eq(result[21], 1'b1, "flow 3 delivered");

            // Original immediate interface still works after all deferred flows.
            reset_bus();
            add_rate(0, 0, 4);
            install_policy(2, 0, 24'd1000, 23'd100, `ST_OK);
            open_bay(2, 16'd30, 0, 16'd300, 24'd1000);
            sample(2, 16'd30, 16'd300, 8'd0, 24'd100, `ST_OK);
            sample(2, 16'd30, 16'd300, 8'd1, 24'd107, `ST_OK);
            transact(`OP_FINISH, 2, 16'd30, 64'd0, `ST_OK);
            check_invoice(result & {8'b0, {152{1'b1}}}, 2, 16'd30, 8'd1,
                          16'd4, 32'd7, 48'd28, 3'b000);
            ship_one(result);
            $display("Close flow 3 PASS: identity/format/busy rules, sample-shaped designation, immediate interface");
        end
    endtask

    // Flow 4: the bill exit is full of four filler vouchers when four bays
    // independently reach deadline adjudication. All four incomplete records
    // park in the retry outbox; the presented head stays stable; draining
    // releases fillers first and the four old records afterwards, once each.
    task scenario_concurrent_full_exit;
        reg [159:0] filler [0:3];
        reg [159:0] rec [0:3];
        reg [159:0] head;
        integer b;
        integer k;
        integer h0;
        reg done;
        begin
            reset_bus();
            add_rate(0, 0, 2);

            for (b = 0; b < 4; b = b + 1) begin
                open_bay(b[1:0], 16'd1, 2'd0, 16'd200 + b[15:0], 24'd100000);
                sample(b[1:0], 16'd1, 16'd200 + b[15:0], 8'd0,
                       24'd1000 + b[23:0], `ST_OK);
                sample(b[1:0], 16'd1, 16'd200 + b[15:0], 8'd1,
                       24'd1010 + b[23:0], `ST_OK);
                transact(`OP_FINISH, b[1:0], 16'd1, 64'd0, `ST_OK);
                filler[b] = result;
            end
            expect_eq(invoice_valid, 1, "flow4 full exit presents head");
            head = invoice_data;

            for (b = 0; b < 4; b = b + 1) begin
                open_bay(b[1:0], 16'd2, 2'd0, 16'd200 + b[15:0], 24'd100000);
                sample(b[1:0], 16'd2, 16'd200 + b[15:0], 8'd0,
                       24'd7000 + b[23:0], `ST_OK);
                sample(b[1:0], 16'd2, 16'd200 + b[15:0], 8'd1,
                       24'd7007 + b[23:0], `ST_OK);
                transact(`OP_FINISH, b[1:0], 16'd2,
                         finish_deadline_payload(32'd12), `ST_PENDING);
            end

            // Wait until all four records are parked in the outbox; the spool
            // head must remain the oldest filler on every beat.
            done = 1'b0;
            for (k = 0; k < 240 && !done; k = k + 1) begin
                @(posedge clk);
                #1;
                expect_eq(invoice_valid, 1, "flow4 filler still presented");
                expect_eq(invoice_data, head, "flow4 head stable through all adjudications");
                if (dut.outbox_count === 3'd4)
                    done = 1'b1;
            end
            expect_eq(done, 1, "flow4 four records parked in outbox");
            @(posedge clk);
            #1;
            expect_eq(invoice_data, filler[0], "flow4 head is still filler zero");

            for (b = 0; b < 4; b = b + 1) begin
                transact(`OP_SESSION, b[1:0], 16'd2, 64'd0, `ST_OK);
                expect_eq(result[20:18], 3'd3, "flow4 deadline partial phase");
                expect_eq(result[111:80], 32'd7, "flow4 confirmed units seven");
                expect_eq(result[159:112], 48'd14, "flow4 amount seven times two");
            end

            for (b = 0; b < 4; b = b + 1) begin
                transact(`OP_ACCOUNT, b[1:0], 0, 64'd0, `ST_OK);
                expect_eq(result[63:0], 64'd17, "flow4 bay units 10 filler + 7 old");
                expect_eq(result[127:64], 64'd34, "flow4 bay amount 20 + 14");
                expect_eq(result[143:128], 16'd2, "flow4 two vouchers per bay");
                transact(`OP_ACCOUNT, b[1:0], 0, 64'd2, `ST_OK);
                expect_eq(result[31:16], 16'd1, "flow4 one partial per bay");
            end

            h0 = transfer_count;
            for (b = 0; b < 4; b = b + 1)
                ship_one(filler[b]);
            for (b = 0; b < 4; b = b + 1)
                ship_capture(rec[b]);
            expect_eq(transfer_count - h0, 8, "flow4 exactly eight handoffs");

            for (b = 0; b < 4; b = b + 1) begin
                check_invoice(rec[b] & {8'b0, {152{1'b1}}}, b[1:0], 16'd2, 8'd1,
                              16'd2, 32'd7, 48'd14, 3'b010);
                expect_eq(rec[b][159:152], 8'd0, "flow4 default policy version");
                transact(`OP_SESSION, b[1:0], 16'd2, 64'd0, `ST_OK);
                expect_eq(result[21], 1'b1, "flow4 application delivered");
            end
            expect_eq(invoice_valid, 1'b0, "flow4 exit drained");
            $display("Close flow 4 PASS: four concurrent deadline settlements, outbox park, ordered exactly-once drain");
        end
    endtask

    initial begin
        if ($value$plusargs("vcd=%s", wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(1, close_tb);
        end
        scenario_designated_final();
        scenario_deadline_reuse();
        scenario_rejection_rules();
        scenario_concurrent_full_exit();
        $display("PASS close: %0d assertions", assertions);
        $finish;
    end
endmodule
