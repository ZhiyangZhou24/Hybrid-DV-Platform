/*
 * axi_random_tb.sv - AXI2-F reproducible random/stress test.
 * Random address/size/legal WSTRB/AW-W order/backpressure/backend delay/
 * SLVERR injection/reset insertion, checked against an independent byte model.
 * Prints seed, actual transaction counts and error/reset coverage.
 */
`timescale 1ns/1ps
module axi_random_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int AW = 64, DW = 64, IW = 4;
  localparam logic [63:0] MEM_BASE = 64'h0000_0000_4000_0000;
  localparam int MEMB = 4096;

  logic [IW-1:0] awid, bid, arid, rid;
  logic [AW-1:0] awaddr, araddr;
  logic [7:0] awlen, arlen;
  logic [2:0] awsize, arsize, awprot, arprot;
  logic [1:0] awburst, arburst, bresp, rresp;
  logic [31:0] awmaster_id, awattr, armaster_id, arattr;
  logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic arvalid, arready, rvalid, rready, rlast;
  logic [DW-1:0] wdata, rdata;
  logic [7:0] wstrb;
  logic be_req_valid, be_req_ready, be_req_write;
  logic [63:0] be_req_addr, be_req_wdata, be_rsp_rdata;
  logic [3:0] be_req_size;
  logic [7:0] be_req_wstrb;
  logic be_rsp_valid, be_rsp_ready, be_rsp_fault;
  logic [1:0] be_rsp_resp;
  logic fault;
  logic [31:0] wd_count, rd_count, brq_count, pec_count;
  logic force_fault, force_slverr;
  logic [7:0] resp_delay;

  qemu_axi_slave #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW)) dut (
    .aclk, .aresetn,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .be_req_valid, .be_req_ready, .be_req_write, .be_req_addr, .be_req_size,
    .be_req_wdata, .be_req_wstrb,
    .be_rsp_valid, .be_rsp_ready, .be_rsp_rdata, .be_rsp_resp, .be_rsp_fault,
    .fault,
    .write_done_count(wd_count), .read_done_count(rd_count),
    .backend_req_count(brq_count), .protocol_error_count(pec_count)
  );
  axi_mock_backend #(.MEM_BYTES(MEMB), .BASE_ADDR(MEM_BASE)) backend (
    .aclk, .aresetn,
    .req_valid(be_req_valid), .req_ready(be_req_ready), .req_write(be_req_write),
    .req_addr(be_req_addr), .req_size(be_req_size), .req_wdata(be_req_wdata),
    .req_wstrb(be_req_wstrb),
    .rsp_valid(be_rsp_valid), .rsp_ready(be_rsp_ready), .rsp_rdata(be_rsp_rdata),
    .rsp_resp(be_rsp_resp), .rsp_fault(be_rsp_fault),
    .force_fault(force_fault), .force_slverr(force_slverr), .resp_delay(resp_delay)
  );

  byte unsigned model [0:MEMB-1];
  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_RANDOM_ERROR: %s", msg); end
  endtask

  function automatic logic [63:0] model_read(input logic [63:0] addr,
                                              input logic [3:0] bytes);
    logic [63:0] v; int off;
    v = 0; off = int'(addr - MEM_BASE);
    for (int i = 0; i < 8; i++)
      if (i < int'(bytes)) v[8*i +: 8] = model[off + i];
    return v;
  endfunction

  task automatic model_write(input logic [63:0] addr, input logic [3:0] bytes,
                             input logic [63:0] data);
    int off; off = int'(addr - MEM_BASE);
    for (int i = 0; i < 8; i++)
      if (i < int'(bytes)) model[off + i] = data[8*i +: 8];
  endtask

  // Deterministic xorshift32 PRNG; seed is recorded in results.
  int unsigned rng_state;
  function automatic int unsigned rnd();
    rng_state = rng_state ^ (rng_state << 13);
    rng_state = rng_state ^ (rng_state >> 17);
    rng_state = rng_state ^ (rng_state << 5);
    return rng_state;
  endfunction

  task automatic init_inputs();
    awid = 0; awaddr = 0; awlen = 0; awsize = 0; awburst = 1; awprot = 0;
    awmaster_id = 0; awattr = 0; awvalid = 0;
    wdata = 0; wstrb = 0; wlast = 0; wvalid = 0; bready = 0;
    arid = 0; araddr = 0; arlen = 0; arsize = 0; arburst = 1; arprot = 0;
    armaster_id = 0; arattr = 0; arvalid = 0; rready = 0;
  endtask

  task automatic reset_pulse();
    @(negedge aclk); aresetn = 0; init_inputs(); force_slverr = 0; resp_delay = 0;
    repeat (2) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
  endtask

  task automatic send_aw(input logic [63:0] addr, input logic [2:0] sz,
                         input logic [3:0] id);
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = sz; awlen = 0; awburst = 2'b01;
    awid = id; awprot = 3'b011; awvalid = 1;
    do @(posedge aclk); while (!(awvalid && awready));
    @(negedge aclk); awvalid = 0;
  endtask

  task automatic send_w(input logic [63:0] d, input logic [7:0] s);
    @(negedge aclk);
    wdata = d; wstrb = s; wlast = 1; wvalid = 1;
    do @(posedge aclk); while (!(wvalid && wready));
    @(negedge aclk); wvalid = 0; wlast = 0;
  endtask

  task automatic send_aw_w(input logic [63:0] addr, input logic [2:0] sz,
                           input logic [3:0] id, input logic [63:0] d,
                           input logic [7:0] s);
    logic aw_done, w_done;
    aw_done = 0; w_done = 0;
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = sz; awlen = 0; awburst = 2'b01;
    awid = id; awprot = 3'b011; awvalid = 1;
    wdata = d; wstrb = s; wlast = 1; wvalid = 1;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (awvalid && awready) aw_done = 1;
      if (wvalid && wready) w_done = 1;
      @(negedge aclk);
      if (aw_done) awvalid = 0;
      if (w_done) wvalid = 0;
    end
  endtask

  task automatic wait_b(input int hold, output logic [1:0] resp);
    logic [3:0] b; logic [1:0] r0;
    wait (bvalid === 1'b1);
    @(negedge aclk); b = bid; resp = bresp; r0 = bresp;
    for (int i = 0; i < hold; i++) begin
      @(posedge aclk);
      check(bvalid === 1'b1 && bid === b && bresp === r0,
            "B backpressure stability");
    end
    @(negedge aclk); bready = 1;
    @(posedge aclk);
    @(negedge aclk); bready = 0;
  endtask

  task automatic send_ar(input logic [63:0] addr, input logic [2:0] sz,
                         input logic [3:0] id);
    @(negedge aclk);
    araddr = addr[AW-1:0]; arsize = sz; arlen = 0; arburst = 2'b01;
    arid = id; arprot = 3'b011; arvalid = 1;
    do @(posedge aclk); while (!(arvalid && arready));
    @(negedge aclk); arvalid = 0;
  endtask

  task automatic wait_r(input int hold, output logic [63:0] d,
                        output logic [1:0] resp);
    logic [63:0] d0; logic [1:0] r0; logic [3:0] i0;
    wait (rvalid === 1'b1);
    @(negedge aclk); d = rdata; resp = rresp; d0 = rdata; r0 = rresp; i0 = rid;
    for (int i = 0; i < hold; i++) begin
      @(posedge aclk);
      check(rvalid === 1'b1 && rdata === d0 && rresp === r0 && rid === i0,
            "R backpressure stability");
    end
    @(negedge aclk); rready = 1;
    @(posedge aclk);
    @(negedge aclk); rready = 0;
  endtask

  initial begin
    int seed, txns, writes, reads, inj_errors, resets, r, order;
    logic [63:0] addr, data, raw, expected_raw;
    logic [3:0] bytes;
    logic [2:0] sz;
    logic [7:0] strb;
    logic [1:0] resp;
    seed = 'h12345; txns = 250;
    void'($value$plusargs("SEED=%d", seed));
    void'($value$plusargs("TXNS=%d", txns));
    rng_state = seed;
    writes = 0; reads = 0; inj_errors = 0; resets = 0;
    force_fault = 0; force_slverr = 0; resp_delay = 0;
    for (int i = 0; i < MEMB; i++) model[i] = 8'd0;
    init_inputs();
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);

    for (int t = 0; t < txns; t++) begin
      // Random reset insertion between transactions (state/model persist).
      if (t > 0 && (t % 67) == 0) begin
        reset_pulse();
        resets++;
        force_slverr = 0; resp_delay = 0;
      end
      r = rnd() % 8;
      bytes = (r == 0) ? 4'd1 : (r <= 2) ? 4'd2 : (r <= 5) ? 4'd4 : 4'd8;
      sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
      // Address within first 1 KiB; aligned to access size.
      addr = MEM_BASE + ((rnd() % (1024 - int'(bytes) + 1)) & ~(int'(bytes) - 1));
      data = {rnd(), rnd()};
      data = data & ((bytes == 8) ? 64'hffff_ffff_ffff_ffff : ((64'd1 << (8*bytes)) - 64'd1));
      strb = ((bytes == 8) ? 8'hff : (((8'd1 << bytes) - 8'd1) << addr[2:0]));
      // Mix legal zero WSTRB (no side effect) and full-lane strobes.
      if ((rnd() % 8) == 0) strb = 8'h00;
      force_slverr = ((rnd() % 11) == 0);
      resp_delay = rnd() % 4;
      order = rnd() % 3;
      if ((rnd() & 1) == 1) begin
        // Write.
        writes++;
        if (force_slverr && strb != 8'h00) inj_errors++;
        if (order == 0) begin
          send_aw(addr, sz, 4'h5);
          repeat (rnd() % 4) @(posedge aclk);
          send_w(data << (8*addr[2:0]), strb);
        end else if (order == 1) begin
          send_w(data << (8*addr[2:0]), strb);
          repeat (rnd() % 4) @(posedge aclk);
          send_aw(addr, sz, 4'h5);
        end else begin
          send_aw_w(addr, sz, 4'h5, data << (8*addr[2:0]), strb);
        end
        wait_b(rnd() % 4, resp);
        if (force_slverr && strb != 8'h00) begin
          check(resp == 2'b10, "injected write SLVERR");
        end else begin
          check(resp == 2'b00, "random write OKAY (including zero-strobe)");
          if (strb != 8'h00) model_write(addr, bytes, data);
        end
      end else begin
        // Read.
        reads++;
        if (force_slverr) inj_errors++;
        send_ar(addr, sz, 4'h6);
        wait_r(rnd() % 4, raw, resp);
        if (force_slverr) check(resp == 2'b10, "injected read SLVERR");
        else begin
          expected_raw = model_read(addr, bytes) << (8*addr[2:0]);
          check(resp == 2'b00 && raw == expected_raw,
                $sformatf("read mismatch addr=0x%0h sz=%0d got=0x%0h exp=0x%0h",
                          addr, bytes, raw, expected_raw));
        end
      end
    end

    // Final byte-level sweep of the first 1 KiB against the reference model.
    force_slverr = 0; resp_delay = 0;
    for (int off = 0; off < 1024; off += 8) begin
      addr = MEM_BASE + off;
      send_ar(addr, 3'd3, 4'h7);
      wait_r(0, raw, resp);
      check(resp == 2'b00 && raw == model_read(addr, 8),
            $sformatf("final sweep mismatch off=0x%0x got=0x%0h exp=0x%0h",
                      off, raw, model_read(addr, 8)));
    end

    if (errors == 0)
      $display("AXI_RANDOM_TEST: PASS seed=%0d txns=%0d writes=%0d reads=%0d injected_errors=%0d resets=%0d sweep=128",
               seed, txns, writes, reads, inj_errors, resets);
    else
      $display("AXI_RANDOM_TEST: FAIL seed=%0d errors=%0d", seed, errors);
    $finish;
  end

  initial begin
    #5000000ns;
    $fatal(1, "AXI_RANDOM_TEST watchdog timeout");
  end
endmodule
