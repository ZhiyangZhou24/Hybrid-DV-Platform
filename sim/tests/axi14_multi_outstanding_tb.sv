/*
 * axi14_multi_outstanding_tb.sv - AXI-14 multi-outstanding regression
 * (R1 fixes INC-02 restart false-handshake/tombstone lifecycle and INC-08
 * non-last protocol fault isolation).
 */
`timescale 1ns/1ps
module axi14_multi_outstanding_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  localparam int IW = 4, PW = 2, MAXO = 4;
  logic req_valid, req_ready;
  logic [63:0] req_seq, req_addr;
  logic [IW-1:0] req_id;
  logic [31:0] req_requester_id, req_attr;
  logic [PW-1:0] req_port;
  logic req_write;
  logic [3:0] req_size;
  logic rsp_valid, rsp_ready;
  logic [IW-1:0] rsp_id;
  logic rsp_write;
  logic [1:0] rsp_resp;
  logic [63:0] rsp_rdata;
  logic rsp_last;
  logic out_valid, out_ready;
  logic [63:0] out_seq, out_addr, out_rdata, out_generation;
  logic [IW-1:0] out_id;
  logic [31:0] out_requester_id, out_attr;
  logic [PW-1:0] out_port;
  logic out_write;
  logic [3:0] out_size;
  logic [1:0] out_resp;
  logic restart, stale_drain_ack;
  logic [63:0] generation;
  logic [31:0] outstanding_count, stale_count, completed_count;
  logic [31:0] stale_drop_count, stale_flush_count, protocol_error_count;
  logic protocol_fault, full;

  axi_multi_outstanding_manager #(.ID_WIDTH(IW), .PORT_WIDTH(PW),
                                 .MAX_OUTSTANDING(MAXO)) dut (.*);

  int errors = 0;
  int checks = 0;
  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("AXI14_ERROR: %s", msg);
    end
  endtask

  task automatic init_inputs();
    req_valid = 0; req_seq = 0; req_id = 0; req_requester_id = 0;
    req_port = 0; req_write = 0; req_addr = 0; req_size = 0; req_attr = 0;
    rsp_valid = 0; rsp_id = 0; rsp_write = 0; rsp_resp = 0;
    rsp_rdata = 0; rsp_last = 1;
    out_ready = 0; restart = 0; stale_drain_ack = 0;
  endtask

  task automatic do_reset();
    @(negedge aclk); aresetn = 0; init_inputs();
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
  endtask

  task automatic submit(input logic [63:0] seq, input logic [IW-1:0] id,
                        input logic [31:0] reqid, input logic [PW-1:0] port,
                        input logic wr, input logic [63:0] addr,
                        input logic [3:0] size, input logic [31:0] attr);
    @(negedge aclk);
    req_valid = 1; req_seq = seq; req_id = id; req_requester_id = reqid;
    req_port = port; req_write = wr; req_addr = addr; req_size = size;
    req_attr = attr;
    do @(posedge aclk); while (!(req_valid && req_ready));
    @(negedge aclk); req_valid = 0;
  endtask

  task automatic check_blocked_submit(input logic [IW-1:0] id,
                                      input logic wr, input string msg);
    int prev_count;
    prev_count = outstanding_count;
    @(negedge aclk);
    req_valid = 1; req_seq = 64'hdead; req_id = id; req_requester_id = 32'hdead;
    req_port = 0; req_write = wr; req_addr = 64'h1000; req_size = 4'd8;
    req_attr = 0;
    #1;
    check(req_ready == 1'b0, msg);
    @(posedge aclk);
    check(outstanding_count == prev_count, {msg, " (no slot allocated)"});
    @(negedge aclk); req_valid = 0;
  endtask

  task automatic respond(input logic [IW-1:0] id, input logic wr,
                         input logic [1:0] resp, input logic [63:0] data,
                         input logic last = 1'b1);
    @(negedge aclk);
    rsp_valid = 1; rsp_id = id; rsp_write = wr; rsp_resp = resp;
    rsp_rdata = data; rsp_last = last;
    do @(posedge aclk); while (!(rsp_valid && rsp_ready));
    @(negedge aclk); rsp_valid = 0; rsp_last = 1;
  endtask

  task automatic expect_out(input logic [63:0] seq, input logic [IW-1:0] id,
                            input logic [31:0] reqid, input logic [PW-1:0] port,
                            input logic wr, input logic [31:0] attr,
                            input logic [1:0] resp, input logic [63:0] data);
    wait (out_valid === 1'b1);
    @(negedge aclk);
    check(out_seq == seq, $sformatf("out_seq exp=%0d got=%0d", seq, out_seq));
    check(out_id == id, $sformatf("out_id exp=%0h got=%0h", id, out_id));
    check(out_requester_id == reqid, "out_requester_id ownership");
    check(out_port == port, "out_port ownership");
    check(out_write == wr, "out_write ownership");
    check(out_attr == attr, "out_attr ownership");
    check(out_resp == resp, $sformatf("out_resp exp=%b got=%b", resp, out_resp));
    check(out_rdata == data, "out_rdata");
    check(out_generation == generation, "out_generation matches current");
    out_ready = 1;
    @(posedge aclk);
    @(negedge aclk); out_ready = 0;
  endtask

  task automatic pulse_restart();
    @(negedge aclk); restart = 1;
    @(posedge aclk);
    @(negedge aclk); restart = 0;
    @(posedge aclk);
    @(negedge aclk);
  endtask

  task automatic pulse_stale_ack();
    @(negedge aclk); stale_drain_ack = 1;
    @(posedge aclk);
    @(negedge aclk); stale_drain_ack = 0;
    @(posedge aclk);
    @(negedge aclk);
  endtask

  initial begin
    do_reset();
    check(generation == 64'd1, "initial generation=1");
    check(outstanding_count == 0 && full == 0, "initial empty/not full");

    /* 1. Fill queue with duplicate/channel-diverse IDs. */
    submit(10, 4'h1, 32'h101, 2'd0, 1'b0, 64'h1000, 4'd8, 32'ha0);
    submit(11, 4'h2, 32'h102, 2'd1, 1'b1, 64'h2000, 4'd4, 32'ha1);
    submit(12, 4'h1, 32'h103, 2'd2, 1'b0, 64'h3000, 4'd8, 32'ha2);
    submit(13, 4'h3, 32'h104, 2'd3, 1'b1, 64'h4000, 4'd2, 32'ha3);
    @(negedge aclk);
    check(outstanding_count == 4 && stale_count == 0 && full == 1,
          "queue full after MAX_OUTSTANDING");
    check(req_ready == 0, "req_ready low when full");
    req_valid = 1; req_seq = 99; req_id = 4'h4; req_requester_id = 32'h999;
    req_port = 2'd0; req_write = 0; req_addr = 64'h9000; req_size = 4'd8;
    req_attr = 32'hff;
    @(posedge aclk);
    check(outstanding_count == 4, "full queue rejects new request");
    @(negedge aclk); req_valid = 0;

    /* 2. Cross-ID out-of-order + same-channel/ID FIFO. */
    respond(4'h3, 1'b1, 2'b00, 64'h3333);
    expect_out(13, 4'h3, 32'h104, 2'd3, 1'b1, 32'ha3, 2'b00, 64'h3333);
    respond(4'h2, 1'b1, 2'b10, 64'h2222);
    expect_out(11, 4'h2, 32'h102, 2'd1, 1'b1, 32'ha1, 2'b10, 64'h2222);
    respond(4'h1, 1'b0, 2'b00, 64'h1010);
    expect_out(10, 4'h1, 32'h101, 2'd0, 1'b0, 32'ha0, 2'b00, 64'h1010);
    respond(4'h1, 1'b0, 2'b11, 64'h1011);
    expect_out(12, 4'h1, 32'h103, 2'd2, 1'b0, 32'ha2, 2'b11, 64'h1011);
    @(negedge aclk);
    check(outstanding_count == 0 && full == 0, "queue drained after responses");
    check(completed_count == 4, "completed_count=4");
    check(stale_drop_count == 0 && protocol_error_count == 0 &&
          protocol_fault == 0, "no drops/protocol errors in normal flow");

    /* 3. Same ID across B/R channels is independent ordering domains. */
    submit(14, 4'h4, 32'h201, 2'd0, 1'b0, 64'h5000, 4'd8, 32'hb0);
    submit(15, 4'h4, 32'h202, 2'd1, 1'b1, 64'h6000, 4'd4, 32'hb1);
    respond(4'h4, 1'b1, 2'b00, 64'h4444); /* write completes first */
    expect_out(15, 4'h4, 32'h202, 2'd1, 1'b1, 32'hb1, 2'b00, 64'h4444);
    respond(4'h4, 1'b0, 2'b00, 64'h5555);
    expect_out(14, 4'h4, 32'h201, 2'd0, 1'b0, 32'hb0, 2'b00, 64'h5555);
    @(negedge aclk);
    check(completed_count == 6, "B/R same-ID completions");

    /* 4. Restart masks same-cycle handshakes (INC-02). */
    submit(20, 4'h5, 32'h205, 2'd1, 1'b0, 64'h7000, 4'd8, 32'hc5);
    submit(21, 4'h6, 32'h206, 2'd2, 1'b1, 64'h8000, 4'd4, 32'hc6);
    @(negedge aclk);
    check(outstanding_count == 2, "two outstanding before restart");
    restart = 1;
    req_valid = 1; req_seq = 70; req_id = 4'h7; req_write = 1;
    req_requester_id = 32'h707; req_port = 2'd0; req_addr = 64'h1100;
    req_size = 4'd8; req_attr = 0;
    rsp_valid = 1; rsp_id = 4'h6; rsp_write = 1; rsp_resp = 0;
    rsp_rdata = 64'hdead; rsp_last = 1;
    #1;
    check(req_ready == 1'b0 && rsp_ready == 1'b0,
          "restart masks req/rsp handshake");
    @(posedge aclk);
    @(negedge aclk);
    restart = 0; req_valid = 0; rsp_valid = 0;
    @(posedge aclk);
    @(negedge aclk);
    check(generation == 64'd2, "restart increments generation");
    check(outstanding_count == 2 && stale_count == 2,
          "restart converts outstanding to stale tombstones");
    check(completed_count == 6 && stale_drop_count == 0,
          "no false completion/handshake during restart");
    check(protocol_error_count == 0, "no protocol error on restart");

    /* 5. Stale ID+channel reuse blocked until late response consumed. */
    check_blocked_submit(4'h5, 1'b0, "stale read ID reuse blocked");
    check_blocked_submit(4'h6, 1'b1, "stale write ID reuse blocked");
    /* Same ID on opposite channel is independent and allowed. */
    submit(23, 4'h5, 32'h225, 2'd3, 1'b1, 64'h7500, 4'd4, 32'he5);
    /* Different ID on same channel allowed. */
    submit(22, 4'h7, 32'h227, 2'd2, 1'b0, 64'h7700, 4'd8, 32'he7);
    @(negedge aclk);
    check(stale_count == 2 && outstanding_count == 4,
          "new requests coexist with tombstones");
    /* Late responses consume old tombstones (no output). */
    respond(4'h6, 1'b1, 2'b00, 64'hdead0001);
    respond(4'h5, 1'b0, 2'b00, 64'hdead0002);
    repeat (2) @(posedge aclk);
    @(negedge aclk);
    check(stale_drop_count == 2, "two stale late responses dropped");
    check(stale_count == 0 && outstanding_count == 2,
          "stale tombstones drained");
    check(out_valid == 0, "stale response produced no completion");
    respond(4'h5, 1'b1, 2'b00, 64'h5555);
    expect_out(23, 4'h5, 32'h225, 2'd3, 1'b1, 32'he5, 2'b00, 64'h5555);
    respond(4'h7, 1'b0, 2'b00, 64'h7777);
    expect_out(22, 4'h7, 32'h227, 2'd2, 1'b0, 32'he7, 2'b00, 64'h7777);
    @(negedge aclk);
    check(completed_count == 8, "post-restart completions delivered");

    /* 6. Old response never arrives: stale_drain_ack releases tombstones. */
    submit(24, 4'h8, 32'h308, 2'd0, 1'b0, 64'h8800, 4'd8, 32'hf8);
    submit(25, 4'h9, 32'h309, 2'd1, 1'b1, 64'h9900, 4'd4, 32'hf9);
    pulse_restart();
    @(negedge aclk);
    check(generation == 64'd3 && stale_count == 2, "second restart tombstones");
    check_blocked_submit(4'h8, 1'b0, "old ID8 read blocked before flush");
    pulse_stale_ack();
    check(stale_count == 0 && outstanding_count == 0,
          "stale_drain_ack clears tombstones");
    check(stale_flush_count == 2, "stale_flush_count tracks flushed tombstones");
    submit(26, 4'h8, 32'h328, 2'd2, 1'b0, 64'h8820, 4'd8, 32'h18);
    respond(4'h8, 1'b0, 2'b00, 64'h8888);
    expect_out(26, 4'h8, 32'h328, 2'd2, 1'b0, 32'h18, 2'b00, 64'h8888);

    /* 7. Restart cancels a pending output completion. */
    submit(27, 4'h4, 32'h407, 2'd0, 1'b1, 64'h4400, 4'd4, 32'h47);
    respond(4'h4, 1'b1, 2'b00, 64'h4747);
    @(negedge aclk);
    check(out_valid == 1'b1, "pending output before restart");
    restart = 1;
    @(posedge aclk);
    @(negedge aclk); restart = 0;
    @(posedge aclk);
    @(negedge aclk);
    check(out_valid == 1'b0, "restart cancels pending output");
    check(stale_count == 0 && outstanding_count == 0,
          "restart cancel of captured output leaves no stale slot");
    @(negedge aclk);

    /* 8. Non-last response is protocol fault; same-ID next response must not
     * complete either slot or misattribute data (INC-08). */
    begin
      int completed_before_fault;
      completed_before_fault = completed_count;
    submit(30, 4'ha, 32'h50a, 2'd0, 1'b0, 64'ha000, 4'd8, 32'h5a);
    submit(31, 4'ha, 32'h51a, 2'd1, 1'b0, 64'ha100, 4'd8, 32'h5b);
    respond(4'ha, 1'b0, 2'b00, 64'h1111, 1'b0); /* missing LAST */
    @(negedge aclk);
    check(protocol_fault == 1'b1 && protocol_error_count == 1,
          "non-last sets protocol fault/error count");
    check(out_valid == 1'b0 && outstanding_count == 2,
          "non-last emits no completion and keeps slots");
    respond(4'ha, 1'b0, 2'b00, 64'h2222, 1'b1);
    repeat (2) @(posedge aclk);
    @(negedge aclk);
    check(out_valid == 1'b0 && outstanding_count == 2,
          "faulted stream drops next same-ID response without mismatch");
    check(completed_count == completed_before_fault,
          $sformatf("completed_count unchanged by faulted stream (%0d/%0d)",
                    completed_count, completed_before_fault));
    check(req_ready == 1'b0, "protocol fault blocks new requests");
    end
    pulse_restart();
    check(protocol_fault == 1'b0 && stale_count == 2,
          "restart clears protocol fault and tombstones slots");
    pulse_stale_ack();
    submit(32, 4'ha, 32'h52a, 2'd2, 1'b0, 64'ha200, 4'd8, 32'h5c);
    respond(4'ha, 1'b0, 2'b00, 64'h3333, 1'b1);
    expect_out(32, 4'ha, 32'h52a, 2'd2, 1'b0, 32'h5c, 2'b00, 64'h3333);

    /* 9. Orphan response and output backpressure. */
    begin
      int d0;
      d0 = stale_drop_count;
      respond(4'hb, 1'b0, 2'b00, 64'h4444);
      repeat (2) @(posedge aclk);
      @(negedge aclk);
      check(stale_drop_count == d0 + 1 && out_valid == 0,
            "orphan response dropped");
    end
    submit(40, 4'hc, 32'h60c, 2'd1, 1'b0, 64'hc000, 4'd8, 32'h6c);
    submit(41, 4'hc, 32'h61c, 2'd2, 1'b0, 64'hc100, 4'd8, 32'h6d);
    respond(4'hc, 1'b0, 2'b00, 64'h4040);
    @(negedge aclk);
    check(out_valid == 1 && rsp_ready == 0,
          "unconsumed output backpressures next response");
    fork
      begin
        respond(4'hc, 1'b0, 2'b10, 64'h4141);
      end
      begin
        expect_out(40, 4'hc, 32'h60c, 2'd1, 1'b0, 32'h6c, 2'b00, 64'h4040);
      end
    join
    expect_out(41, 4'hc, 32'h61c, 2'd2, 1'b0, 32'h6d, 2'b10, 64'h4141);
    @(negedge aclk);
    check(outstanding_count == 0, "all completions drained");

    /* 10. R2-01: stale non-LAST beat must not release tombstone; old tail
     * must never complete a newer same-ID request. */
    do_reset();
    begin
      int cb, db;
      cb = completed_count; db = stale_drop_count;
      submit(100, 4'h1, 32'h1001, 2'd0, 1'b0, 64'h10000, 4'd8, 32'h111);
      pulse_restart();
      @(negedge aclk);
      check(generation == 64'd2 && stale_count == 1 && outstanding_count == 1,
            "R2-01 stale tombstone created");
      respond(4'h1, 1'b0, 2'b00, 64'hdead0001, 1'b0);
      @(negedge aclk);
      check(protocol_fault == 1'b1 && protocol_error_count == 1,
            "R2-01 stale non-last sets protocol fault/error");
      check(stale_count == 1 && outstanding_count == 1 &&
            stale_drop_count == db,
            "R2-01 stale non-last keeps tombstone and does not drop slot");
      check_blocked_submit(4'h1, 1'b0, "R2-01 same-ID B blocked after stale non-last");
      @(negedge aclk);
      check(out_valid == 1'b0 && completed_count == cb,
            "R2-01 stale non-last emits no completion");
      respond(4'h1, 1'b0, 2'b00, 64'hdead0002, 1'b1);
      repeat (2) @(posedge aclk);
      @(negedge aclk);
      check(out_valid == 1'b0 && completed_count == cb,
            "R2-01 old tail cannot complete newer B");
      check(outstanding_count == 0 && stale_count == 0 &&
            stale_drop_count == db + 1,
            "R2-01 old tail consumes retained stale tombstone only");
      check(protocol_fault == 1'b1,
            "R2-01 stale fault remains until drain ack/restart/reset");
      check_blocked_submit(4'h1, 1'b0, "R2-01 B blocked until drain ack");
      /* Clean up an erroneous out_valid from a buggy variant to avoid hang. */
      if (out_valid) begin
        out_ready = 1; @(posedge aclk); @(negedge aclk); out_ready = 0;
      end
      pulse_stale_ack();
      @(negedge aclk);
      check(protocol_fault == 1'b0, "R2-01 stale_drain_ack clears stale fault");
      submit(101, 4'h1, 32'h1002, 2'd1, 1'b0, 64'h10040, 4'd8, 32'h112);
      respond(4'h1, 1'b0, 2'b00, 64'hbeef0001, 1'b1);
      expect_out(101, 4'h1, 32'h1002, 2'd1, 1'b0, 32'h112, 2'b00, 64'hbeef0001);
      @(negedge aclk);
      check(completed_count == cb + 1 && stale_drop_count == db + 1,
            "R2-01 only new B completes with new data");
    end

    /* 11. R2-01: multiple old same-ID slots are drained in order and never
     * misassociate with a new same-ID request. */
    do_reset();
    begin
      int cb, db;
      cb = completed_count; db = stale_drop_count;
      submit(200, 4'h2, 32'h2001, 2'd0, 1'b0, 64'h20000, 4'd8, 32'h211);
      submit(201, 4'h2, 32'h2002, 2'd1, 1'b0, 64'h20040, 4'd8, 32'h212);
      pulse_restart();
      @(negedge aclk);
      check(generation == 64'd2 && stale_count == 2,
            "R2-01 two old same-ID tombstones");
      respond(4'h2, 1'b0, 2'b00, 64'ha1000001, 1'b0);
      @(negedge aclk);
      check(protocol_fault == 1'b1 && protocol_error_count == 1 &&
            stale_count == 2 && stale_drop_count == db,
            "R2-01 multi old first non-last keeps both tombstones");
      check_blocked_submit(4'h2, 1'b0, "R2-01 multi old same-ID blocked");
      @(negedge aclk);
      respond(4'h2, 1'b0, 2'b00, 64'ha1ffffff, 1'b1);
      repeat (2) @(posedge aclk);
      @(negedge aclk);
      check(stale_count == 1 && stale_drop_count == db + 1 &&
            out_valid == 1'b0 && completed_count == cb,
            "R2-01 first old tail drains only oldest tombstone");
      check_blocked_submit(4'h2, 1'b0, "R2-01 multi old blocked after first tail");
      @(negedge aclk);
      if (out_valid) begin
        out_ready = 1; @(posedge aclk); @(negedge aclk); out_ready = 0;
      end
      respond(4'h2, 1'b0, 2'b00, 64'ha2ffffff, 1'b1);
      repeat (2) @(posedge aclk);
      @(negedge aclk);
      check(stale_count == 0 && stale_drop_count == db + 2 &&
            out_valid == 1'b0 && completed_count == cb,
            "R2-01 second old tail drains second tombstone, no B completion");
      check_blocked_submit(4'h2, 1'b0, "R2-01 multi old blocked until drain ack");
      @(negedge aclk);
      if (out_valid) begin
        out_ready = 1; @(posedge aclk); @(negedge aclk); out_ready = 0;
      end
      pulse_stale_ack();
      @(negedge aclk);
      check(protocol_fault == 1'b0, "R2-01 multi stale drain clears fault");
      submit(202, 4'h2, 32'h2003, 2'd2, 1'b0, 64'h20080, 4'd8, 32'h213);
      respond(4'h2, 1'b0, 2'b00, 64'hbeef0002, 1'b1);
      expect_out(202, 4'h2, 32'h2003, 2'd2, 1'b0, 32'h213, 2'b00, 64'hbeef0002);
      @(negedge aclk);
      check(completed_count == cb + 1,
            "R2-01 multi old only new B completed");
    end

    /* 12. R2-01: explicit stale_drain_ack recovers when old tail never comes. */
    do_reset();
    begin
      int cb;
      cb = completed_count;
      submit(300, 4'h3, 32'h3001, 2'd0, 1'b0, 64'h30000, 4'd8, 32'h311);
      pulse_restart();
      respond(4'h3, 1'b0, 2'b00, 64'hcafe0001, 1'b0);
      @(negedge aclk);
      check(protocol_fault == 1'b1 && stale_count == 1,
            "R2-01 drain test stale non-last fault");
      pulse_stale_ack();
      @(negedge aclk);
      check(stale_count == 0 && stale_flush_count == 1 &&
            protocol_fault == 1'b0,
            "R2-01 stale_drain_ack flushes retained tombstone and clears fault");
      submit(301, 4'h3, 32'h3002, 2'd1, 1'b0, 64'h30040, 4'd8, 32'h312);
      respond(4'h3, 1'b0, 2'b00, 64'hbeef0003, 1'b1);
      expect_out(301, 4'h3, 32'h3002, 2'd1, 1'b0, 32'h312, 2'b00, 64'hbeef0003);
      @(negedge aclk);
      check(completed_count == cb + 1,
            "R2-01 drain recovery new B completes once");
    end

    /* 13. R3-04: stale fault must keep unrelated live completions; B
     * completes exactly once, slot recycled, same-ID reuse works after drain. */
    do_reset();
    begin
      int cb, db;
      cb = completed_count; db = stale_drop_count;
      submit(400, 4'h4, 32'h4001, 2'd0, 1'b0, 64'h40000, 4'd8, 32'h411);
      pulse_restart();
      @(negedge aclk);
      check(generation == 64'd2 && stale_count == 1,
            "R3-04 A stale tombstone created");
      submit(401, 4'h5, 32'h4002, 2'd1, 1'b0, 64'h40040, 4'd8, 32'h412);
      @(negedge aclk);
      check(outstanding_count == 2 && stale_count == 1,
            "R3-04 stale A and live B coexist");
      respond(4'h4, 1'b0, 2'b00, 64'haaaa0001, 1'b0);
      @(negedge aclk);
      check(protocol_fault == 1'b1 && protocol_error_count == 1 &&
            stale_count == 1 && outstanding_count == 2 &&
            stale_drop_count == db,
            "R3-04 stale non-last sets fault and keeps A tombstone/B live");
      check(req_ready == 1'b0, "R3-04 stale fault blocks new requests");
      respond(4'h5, 1'b0, 2'b00, 64'hbbbb0002, 1'b1);
      @(negedge aclk);
      check(out_valid == 1'b1 && out_seq == 401 &&
            out_rdata == 64'hbbbb0002,
            "R3-04 unrelated live B completes during stale fault");
      if (out_valid) begin
        check(out_id == 4'h5 && out_requester_id == 32'h4002 &&
              out_port == 2'd1 && out_generation == generation,
              "R3-04 live B completion ownership preserved");
        out_ready = 1; @(posedge aclk); @(negedge aclk); out_ready = 0;
      end
      @(negedge aclk);
      check(completed_count == cb + 1 && outstanding_count == 1 &&
            stale_count == 1,
            "R3-04 B retired once while A tombstone retained");
      /* Old A tail drains only stale A, never B; B already completed. */
      respond(4'h4, 1'b0, 2'b00, 64'haaaa0002, 1'b1);
      repeat (2) @(posedge aclk);
      @(negedge aclk);
      check(stale_count == 0 && outstanding_count == 0 &&
            stale_drop_count == db + 1 && out_valid == 1'b0 &&
            completed_count == cb + 1,
            "R3-04 old A tail drains tombstone without disturbing B/outstanding");
      check(protocol_fault == 1'b1,
            "R3-04 stale fault persists until explicit drain ack");
      pulse_stale_ack();
      @(negedge aclk);
      check(protocol_fault == 1'b0 && outstanding_count == 0,
            "R3-04 drain ack clears stale fault and slot fully reclaimed");
      /* Recovery for a buggy variant where B response was swallowed. */
      if (outstanding_count != 0) begin
        pulse_restart();
        pulse_stale_ack();
      end
      submit(402, 4'h5, 32'h4003, 2'd2, 1'b0, 64'h40080, 4'd8, 32'h413);
      respond(4'h5, 1'b0, 2'b00, 64'hbbbb0003, 1'b1);
      expect_out(402, 4'h5, 32'h4003, 2'd2, 1'b0, 32'h413, 2'b00, 64'hbbbb0003);
      @(negedge aclk);
      check(completed_count == cb + 2 && outstanding_count == 0,
            "R3-04 same-ID reuse after drain completes exactly once");
    end

    if (errors) begin
      $display("AXI14_MULTI_OUTSTANDING_TEST: FAIL errors=%0d checks=%0d",
               errors, checks);
      $fatal(1, "AXI-14 test failed");
    end
    $display("AXI14_MULTI_OUTSTANDING_TEST: PASS checks=%0d max_outstanding=%0d generation=%0d",
             checks, MAXO, generation);
    $finish;
  end
endmodule
