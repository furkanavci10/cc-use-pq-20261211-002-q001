# Bus-level evidence for the deferred close acceptance (tests/close_tb.sv).
# Checks every rising clock edge from the VCD:
#   * reset discards response and invoice outputs;
#   * a presented invoice held with invoice_ready=0 stays byte-stable and
#     valid on every beat (the "pause" during a full bill exit);
#   * a held response keeps all fields stable;
#   * invoice handoffs are counted and must match the expected total passed
#     with -v expect_handoff=N (the close TB signs sixteen bills in total).
function fail(message) {
    print "close VCD failed at " time ": " message > "/dev/stderr"
    failed = 1
    exit 1
}

function edge() {
    if (old["clk"] == "0" && value["clk"] == "1") {
        edges++
        if (old["rst"] == "1") {
            if (value["invoice_valid"] != "0" || value["response_valid"] != "0")
                fail("reset did not discard both outputs")
        } else {
            received = old["invoice_valid"] == "1" && old["invoice_ready"] == "1"
            if (old["invoice_valid"] == "1" && old["invoice_ready"] == "0") {
                if (value["invoice_valid"] != "1")
                    fail("held invoice lost valid")
                if ("d" old["invoice_data"] != "d" value["invoice_data"])
                    fail("presented invoice changed during pause")
            }
            if (old["response_valid"] == "1" && old["response_ready"] == "0") {
                for (key in response)
                    if ("d" value[key] != "d" old[key])
                        fail("held response field changed: " key)
            }
            if (received)
                handed++
        }
    }
    for (key in value)
        old[key] = value[key]
}

BEGIN {
    if (expect_handoff == "")
        expect_handoff = 16
    split("clk rst request_ready request_valid request_op request_tag request_bay invoice_valid invoice_ready invoice_data", wanted, " ")
    for (i in wanted)
        names[wanted[i]] = 1
    split("response_valid response_ready response_op response_tag response_bay response_status response_data", response_names, " ")
    for (i in response_names) {
        names[response_names[i]] = 1
        if (response_names[i] != "response_ready")
            response[response_names[i]] = 1
    }
}
$1 == "$var" && $5 in names { id[$4] = $5; seen[$5] = 1; next }
/^#/ {
    if (started)
        edge()
    time = substr($0, 2)
    started = 1
    next
}
/^b/ && $2 in id {
    value[id[$2]] = substr($1, 2)
    next
}
/^[01xz]/ {
    token = substr($1, 2)
    if (token in id)
        value[id[token]] = substr($1, 1, 1)
}
END {
    if (failed)
        exit 1
    for (name in names)
        if (!(name in seen))
            fail("missing signal " name)
    edge()
    printf "Close VCD evidence: edges=%d handoffs=%d expected=%d\n", edges, handed, expect_handoff
    if (handed != expect_handoff)
        fail("invoice handoff count mismatch")
}
