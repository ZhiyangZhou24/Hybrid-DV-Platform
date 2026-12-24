/*
 * axi_slave_tb.sv - AXI2 slave protocol regression (Verilator, no UVM).
 * Instantiates qemu_axi_slave + axi_mock_backend and exercises AW/W
 * independence, arbitration, backpressure, narrow lanes, WSTRB, bursts,
 * WLAST errors, address errors, reset-in-flight and backend fault separation.
 */
`timescale 1ns/1ps

module axi_slave_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  localparam int AW = 64;
  localparam int DW = 64;
  localparam int IW = 4;
  localparam logic [63:0] MOCK_BASE = 64'h0000_0000_4000_0000;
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

  axi_mock_backend #(.MEM_BYTES(MEMB), .BASE_ADDR(MOCK_BASE)) backend (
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
    if (!cond) begin
      errors++;
      $display("AXI_SLAVE_TEST_ERROR: %s", msg);
    end
  endtask

  function automatic logic [7:0] low_mask(input logic [3:0] bytes);
    case (bytes)
      4'd1: low_mask = 8'h01; 4'd2: low_mask = 8'h03;
      4'd4: low_mask = 8'h0f; 4'd8: low_mask = 8'hff;
      default: low_mask = 8'h00;
    endcase
  endfunction

  function automatic logic [63:0] model_read(input logic [63:0] addr,
                                              input logic [3:0] bytes);
    logic [63:0] v;
    int off;
    v = 64'd0;
    off = int'(addr - MOCK_BASE);
    for (int i = 0; i < 8; i++)
      if (i < int'(bytes)) v[8*i +: 8] = model[off + i];
    return v;
  endfunction

  task automatic model_write(input logic [63:0] addr, input logic [3:0] bytes,
                             input logic [63:0] wd);
    int off;
    off = int'(addr - MOCK_BASE);
    for (int i = 0; i < 8; i++)
      if (i < int'(bytes)) model[off + i] = wd[8*i +: 8];
  endtask

  task automatic init_inputs();
    awid = 0; awaddr = 0; awlen = 0; awsize = 0; awburst = 1; awprot = 0;
    awmaster_id = 0; awattr = 0; awvalid = 0;
    wdata = 0; wstrb = 0; wlast = 0; wvalid = 0; bready = 0;
    arid = 0; araddr = 0; arlen = 0; arsize = 0; arburst = 1; arprot = 0;
    armaster_id = 0; arattr = 0; arvalid = 0; rready = 0;
  endtask

  task automatic reset_all();
    @(negedge aclk);
    aresetn = 0;
    init_inputs();
    force_fault = 0; force_slverr = 0; resp_delay = 0;
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    for (int i = 0; i < MEMB; i++) model[i] = 8'd0;
  endtask

  task automatic send_aw(input logic [63:0] addr, input logic [2:0] szlog,
                         input logic [7:0] len, input logic [1:0] burst,
                         input logic [3:0] id);
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = szlog; awlen = len; awburst = burst;
    awid = id; awprot = 3'b011; awmaster_id = 32'h22; awattr = 32'h33; awvalid = 1;
    do @(posedge aclk); while (!(awvalid && awready));
    @(negedge aclk); awvalid = 0;
  endtask

  task automatic send_w(input logic [63:0] d, input logic [7:0] s,
                        input logic last);
    @(negedge aclk);
    wdata = d; wstrb = s; wlast = last; wvalid = 1;
    do @(posedge aclk); while (!(wvalid && wready));
    @(negedge aclk); wvalid = 0; wlast = 0;
  endtask

  task automatic wait_b(output logic [3:0] id_o, output logic [1:0] resp_o,
                        input int hold_cycles = 0);
    logic [1:0] r0;
    logic [3:0] b0;
    wait (bvalid === 1'b1);
    @(negedge aclk);
    id_o = bid; resp_o = bresp; b0 = bid; r0 = bresp;
    for (int i = 0; i < hold_cycles; i++) begin
      @(posedge aclk);
      check(bvalid === 1'b1 && bid === b0 && bresp === r0,
            "BVALID/BID/BRESP unstable under BREADY backpressure");
    end
    @(negedge aclk); bready = 1;
    @(posedge aclk);
    @(negedge aclk); bready = 0;
  endtask

  task automatic send_aw_w(input logic [63:0] addr, input logic [2:0] szlog,
                           input logic [7:0] len, input logic [1:0] burst,
                           input logic [3:0] id, input logic [63:0] d,
                           input logic [7:0] strb, input logic last);
    logic aw_done, w_done;
    aw_done = 1'b0; w_done = 1'b0;
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = szlog; awlen = len; awburst = burst;
    awid = id; awprot = 3'b011; awmaster_id = 32'h22; awattr = 32'h33; awvalid = 1'b1;
    wdata = d; wstrb = strb; wlast = last; wvalid = 1'b1;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (awvalid && awready) aw_done = 1'b1;
      if (wvalid && wready) w_done = 1'b1;
      @(negedge aclk);
      if (aw_done) awvalid = 1'b0;
      if (w_done) wvalid = 1'b0;
    end
  endtask

  task automatic send_ar(input logic [63:0] addr, input logic [2:0] szlog,
                         input logic [7:0] len, input logic [1:0] burst,
                         input logic [3:0] id);
    @(negedge aclk);
    araddr = addr[AW-1:0]; arsize = szlog; arlen = len; arburst = burst;
    arid = id; arprot = 3'b011; armaster_id = 32'h44; arattr = 32'h55; arvalid = 1;
    do @(posedge aclk); while (!(arvalid && arready));
    @(negedge aclk); arvalid = 0;
  endtask

  task automatic get_r_single(output logic [63:0] d, output logic [1:0] resp,
                              output logic [3:0] id_o, output logic last,
                              input int hold_cycles = 0);
    logic [63:0] d0;
    logic [1:0] r0;
    logic [3:0] i0;
    wait (rvalid === 1'b1);
    @(negedge aclk);
    d = rdata; resp = rresp; id_o = rid; last = rlast;
    d0 = rdata; r0 = rresp; i0 = rid;
    for (int i = 0; i < hold_cycles; i++) begin
      @(posedge aclk);
      check(rvalid === 1'b1 && rdata === d0 && rresp === r0 && rid === i0,
            "RVALID/RDATA/RRESP/RID unstable under RREADY backpressure");
    end
    @(negedge aclk); rready = 1;
    @(posedge aclk);
    @(negedge aclk); rready = 0;
  endtask

  task automatic do_write(input logic [63:0] addr, input logic [3:0] bytes,
                          input logic [63:0] data, input logic [7:0] strb,
                          input logic [3:0] id, output logic [1:0] resp,
                          input int b_hold = 0);
    logic [2:0] sz;
    logic [63:0] lane_data;
    logic [3:0] bid_o;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    lane_data = data << (8 * addr[2:0]);
    send_aw_w(addr, sz, 8'd0, 2'b01, id, lane_data, strb, 1'b1);
    wait_b(bid_o, resp, b_hold);
    check(bid_o == id, $sformatf("write BID preserved id=%0h got=%0h", id, bid_o));
  endtask

  task automatic do_read(input logic [63:0] addr, input logic [3:0] bytes,
                         input logic [3:0] id, output logic [63:0] data,
                         output logic [1:0] resp, input int r_hold = 0);
    logic [2:0] sz;
    logic [63:0] raw;
    logic [3:0] rid_o;
    logic last;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_ar(addr, sz, 8'd0, 2'b01, id);
    get_r_single(raw, resp, rid_o, last, r_hold);
    check(rid_o == id, $sformatf("read RID preserved id=%0h got=%0h", id, rid_o));
    check(last == 1'b1, "single read RLAST must be 1");
    data = raw;
  endtask

  logic mon_b_seen, mon_r_seen;
  logic [3:0] mon_bid, mon_rid;
  logic [1:0] mon_bresp, mon_rresp;
  logic [63:0] mon_rdata;
  logic mon_rlast;
  always @(posedge aclk) begin
    if (aresetn) begin
      if (bvalid && bready) begin
        mon_b_seen <= 1'b1; mon_bid <= bid; mon_bresp <= bresp;
      end
      if (rvalid && rready) begin
        mon_r_seen <= 1'b1; mon_rid <= rid; mon_rresp <= rresp;
        mon_rdata <= rdata; mon_rlast <= rlast;
      end
    end
  end
  logic [1:0] resp, bresp_o;
  logic [63:0] rdata_o, exp;
  logic [3:0] bid_o, rid_o;
  logic rlast_o;
  logic [7:0] mask;
  int brq0, wd0, rd0, pec0;

  initial begin
    force_fault = 0; force_slverr = 0; resp_delay = 0;
    init_inputs();
    reset_all();

    // 1. AW before W.
    send_aw(MOCK_BASE + 'h10, 3'd2, 8'd0, 2'b01, 4'h1);
    repeat (3) @(posedge aclk);
    send_w(64'h1122_3344 << 8*0, 8'h0f, 1'b1);
    wait_b(bid_o, resp);
    check(resp == 2'b00 && bid_o == 4'h1, "AW-before-W write OKAY");
    model_write(MOCK_BASE + 'h10, 4, 64'h1122_3344);

    // 2. W before AW.
    send_w(64'haabb_ccdd << 32, 8'hf0, 1'b1);
    repeat (3) @(posedge aclk);
    send_aw(MOCK_BASE + 'h14, 3'd2, 8'd0, 2'b01, 4'h2);
    wait_b(bid_o, resp);
    check(resp == 2'b00 && bid_o == 4'h2, "W-before-AW write OKAY");
    model_write(MOCK_BASE + 'h14, 4, 64'haabb_ccdd);

    // 3. AW/W same cycle + BREADY backpressure (4 cycles).
    do_write(MOCK_BASE + 'h18, 4'd4, 64'h5566_7788, 8'h0f, 4'h3, resp, 4);
    check(resp == 2'b00, "same-cycle AW/W write with BREADY backpressure");
    model_write(MOCK_BASE + 'h18, 4, 64'h5566_7788);

    // 4. RREADY backpressure and narrow all sizes/lanes.
    for (int sz = 1; sz <= 8; sz = sz * 2) begin
      for (int lane = 0; lane < 8; lane += sz) begin
        logic [63:0] v;
        logic [7:0] lm;
        logic [63:0] a;
        a = MOCK_BASE + 64'h100 + lane;
        v = {32'h0, 8'(sz), 8'(lane), 8'h5a, 8'hc3};
        v = v & ((sz == 8) ? 64'hffff_ffff_ffff_ffff : ((64'd1 << (8*sz)) - 64'd1));
        lm = (sz == 8) ? 8'hff : (((8'd1 << sz) - 8'd1) << lane);
        do_write(a, 4'(sz), v, lm, 4'h4, resp);
        check(resp == 2'b00, $sformatf("narrow write OK sz=%0d lane=%0d", sz, lane));
        model_write(a, 4'(sz), v);
        // Read back with RREADY backpressure.
        do_read(a, 4'(sz), 4'h5, rdata_o, resp, 3);
        check(resp == 2'b00 && (rdata_o >> (8*lane)) == v,
              $sformatf("narrow readback sz=%0d lane=%0d raw=0x%0h exp=0x%0h",
                        sz, lane, rdata_o, v << (8*lane)));
      end
    end

    // Verify full backend memory against independent model at test end via reads.
    for (int off = 'h10; off < 'h1c; off += 4) begin
      logic [63:0] a;
      a = MOCK_BASE + off;
      do_read(a, 4'd4, 4'h7, rdata_o, resp);
      exp = model_read(a, 4);
      check(resp == 2'b00 && rdata_o == (exp << (8*a[2:0])),
            $sformatf("model memory mismatch off=0x%0x got=0x%0h exp=0x%0h", off, rdata_o, exp << (8*a[2:0])));
    end

    // 5. Zero WSTRB legal -> OKAY, no backend request/side effect.
    do_write(MOCK_BASE + 'h20, 4'd4, 64'h4433_2211, 8'h0f, 4'h8, resp);
    check(resp == 2'b00, "setup legal write at 0x20");
    model_write(MOCK_BASE + 'h20, 4, 64'h4433_2211);
    exp = model_read(MOCK_BASE + 'h20, 4);
    brq0 = brq_count;
    do_write(MOCK_BASE + 'h20, 4'd4, 64'hdead_beef, 8'h00, 4'h8, resp);
    check(resp == 2'b00 && brq_count == brq0, "zero WSTRB completes OKAY without backend");
    do_read(MOCK_BASE + 'h20, 4'd4, 4'h8, rdata_o, resp);
    check(rdata_o == exp && model_read(MOCK_BASE + 'h20, 4) == exp, "zero WSTRB no memory side effect");

    // 6. Sparse/illegal WSTRB -> SLVERR, no backend request/side effect.
    brq0 = brq_count;
    do_write(MOCK_BASE + 'h20, 4'd4, 64'hdead_beef << 8*0, 8'h03, 4'h9, resp);
    check(resp == 2'b10 && brq_count == brq0, "sparse WSTRB rejected SLVERR without backend");
    do_write(MOCK_BASE + 'h20, 4'd4, 64'hdead_beef, 8'h10, 4'h9, resp);
    check(resp == 2'b10 && brq_count == brq0, "out-of-lane WSTRB rejected SLVERR");
    do_read(MOCK_BASE + 'h20, 4'd4, 4'ha, rdata_o, resp);
    check(rdata_o == exp, "illegal WSTRB no memory side effect");
    // Recover with legal write after error.
    do_write(MOCK_BASE + 'h20, 4'd4, 64'h7788_99aa, 8'h0f, 4'ha, resp);
    check(resp == 2'b00, "legal write after WSTRB error recovers");
    model_write(MOCK_BASE + 'h20, 4, 64'h7788_99aa);

    // 7. Unsupported write burst len=2: drain 3 beats, one B SLVERR, no backend.
    brq0 = brq_count;
    exp = model_read(MOCK_BASE + 'h30, 4);
    send_aw(MOCK_BASE + 'h30, 3'd2, 8'd2, 2'b01, 4'hb);
    send_w(64'h1111_1111, 8'h0f, 1'b0);
    send_w(64'h2222_2222, 8'h0f, 1'b0);
    send_w(64'h3333_3333, 8'h0f, 1'b1);
    wait_b(bid_o, resp);
    check(resp == 2'b10 && bid_o == 4'hb && brq_count == brq0,
          "unsupported write burst drained with SLVERR and no backend");
    do_read(MOCK_BASE + 'h30, 4'd4, 4'hb, rdata_o, resp);
    check(rdata_o == exp, "unsupported write burst no side effect");
    // WLAST mismatch on single write: B SLVERR + protocol error count increment.
    pec0 = pec_count;
    send_aw(MOCK_BASE + 'h34, 3'd2, 8'd0, 2'b01, 4'hc);
    send_w(64'h4444_4444 << 32, 8'hf0, 1'b0);
    // WLAST=0 with len=0: slave accepts first beat and returns B SLVERR;
    // send_w waits for handshake; WLAST mismatch detected in S_IDLE dispatch.
    wait_b(bid_o, resp);
    check(resp == 2'b10 && bid_o == 4'hc && pec_count == pec0 + 1,
          "WLAST mismatch single write SLVERR + protocol counter");
    // Subsequent legal write+read still works.
    do_write(MOCK_BASE + 'h38, 4'd4, 64'h1234_5678, 8'h0f, 4'hd, resp);
    check(resp == 2'b00, "legal write after WLAST error recovers");
    model_write(MOCK_BASE + 'h38, 4, 64'h1234_5678);

    // 8. Unsupported read burst len=3: 4 SLVERR beats, RLAST only on beat3.
    brq0 = brq_count;
    send_ar(MOCK_BASE + 'h40, 3'd2, 8'd3, 2'b01, 4'he);
    for (int b = 0; b < 4; b++) begin
      get_r_single(rdata_o, resp, rid_o, rlast_o, (b == 1) ? 2 : 0);
      check(resp == 2'b10 && rid_o == 4'he && rdata_o == 64'd0,
            $sformatf("read burst error beat=%0d rresp/rid/data", b));
      check(rlast_o == (b == 3), $sformatf("read burst RLAST beat=%0d/%0d", b, 3));
    end
    check(brq_count == brq0, "unsupported read burst no backend request");
    // Recovery read.
    do_read(MOCK_BASE + 'h20, 4'd4, 4'hf, rdata_o, resp);
    check(resp == 2'b00 && rdata_o == 64'h7788_99aa, "legal read after burst error recovers");

    // 9. Address/width/protocol boundary errors.
    // unaligned read (DECERR)
    send_ar(MOCK_BASE + 'h102, 3'd2, 8'd0, 2'b01, 4'h1);
    get_r_single(rdata_o, resp, rid_o, rlast_o);
    check(resp == 2'b11 && rid_o == 4'h1 && rlast_o, "unaligned read DECERR");
    // illegal AxSIZE=4 (32B) -> DECERR
    send_ar(MOCK_BASE + 'h100, 3'd4, 8'd0, 2'b01, 4'h2);
    get_r_single(rdata_o, resp, rid_o, rlast_o);
    check(resp == 2'b11, "illegal AxSIZE read DECERR");
    // unaligned crossing at 4K boundary -> DECERR (AXI-08 mapping)
    send_ar(MOCK_BASE + 'hffc, 3'd3, 8'd0, 2'b01, 4'h3);
    get_r_single(rdata_o, resp, rid_o, rlast_o);
    check(resp == 2'b11, "unaligned 4K-boundary read DECERR");
    // last aligned 8-byte access fits (0xff8..0xfff) -> OKAY
    do_write(MOCK_BASE + 'hff8, 4'd8, 64'h0102_0304_0506_0708, 8'hff, 4'h3, resp);
    check(resp == 2'b00, "last RAM 8-byte write boundary OK");
    model_write(MOCK_BASE + 'hff8, 4'd8, 64'h0102_0304_0506_0708);
    do_read(MOCK_BASE + 'hff8, 4'd8, 4'h3, rdata_o, resp);
    check(resp == 2'b00 && rdata_o == 64'h0102_0304_0506_0708, "last RAM 8-byte read boundary OK");
    // out-of-mock-RAM -> backend DECERR
    send_ar(MOCK_BASE + 64'h2000, 3'd2, 8'd0, 2'b01, 4'h4);
    get_r_single(rdata_o, resp, rid_o, rlast_o);
    check(resp == 2'b11, "backend out-of-range read DECERR");
    // backend SLVERR injection -> SLVERR, no fault, recovery
    force_slverr = 1;
    do_read(MOCK_BASE + 'h20, 4'd4, 4'h5, rdata_o, resp);
    check(resp == 2'b10 && fault == 1'b0, "backend SLVERR distinct from fault");
    force_slverr = 0;
    do_read(MOCK_BASE + 'h20, 4'd4, 4'h6, rdata_o, resp);
    check(resp == 2'b00 && rdata_o == 64'h7788_99aa, "recovery after backend SLVERR");

    // 10. Simultaneous read/write and multiple VALID (AW+W+AR same cycle).
    brq0 = brq_count;
    mon_b_seen = 0; mon_r_seen = 0;
    @(negedge aclk);
    awaddr = MOCK_BASE + 'h50; awsize = 3'd2; awlen = 0; awburst = 2'b01;
    awid = 4'h7; awvalid = 1; awprot = 3'b011;
    wdata = 64'hcafe_f00d; wstrb = 8'h0f; wlast = 1; wvalid = 1;
    araddr = MOCK_BASE + 'h18; arsize = 3'd2; arlen = 0; arburst = 2'b01;
    arid = 4'h8; arvalid = 1; arprot = 3'b011;
    do @(posedge aclk); while (!(awvalid && awready && wvalid && wready && arvalid && arready));
    @(negedge aclk);
    awvalid = 0; wvalid = 0; arvalid = 0;
    bready = 1; rready = 1;
    wait (mon_b_seen && mon_r_seen);
    @(negedge aclk); bready = 0; rready = 0;
    check(mon_bresp == 2'b00 && mon_bid == 4'h7, "simultaneous write B");
    check(mon_rresp == 2'b00 && mon_rid == 4'h8 && mon_rlast &&
          mon_rdata == 64'h5566_7788, "simultaneous read R data");
    model_write(MOCK_BASE + 'h50, 4, 64'hcafe_f00d);
    check(brq_count == brq0 + 2, "simultaneous read/write exactly two backend requests");

    // 10b. Explicit AxBURST/AxLEN matrix, read and write directions.
    // Legal single beat FIXED(00)/INCR(01); WRAP(10)/reserved(11) single -> SLVERR;
    // any len>0 -> bounded drain/error beats, never backend/side effect.
    begin
      logic [63:0] ba;
      logic [2:0] bsz;
      logic [3:0] bbytes;
      logic [7:0] bstrb;
      logic [63:0] bdata;
      logic [63:0] brd;
      logic [1:0] bresp_r;
      logic [3:0] bri;
      logic brl;
      ba = MOCK_BASE + 64'h80; bsz = 3'd2; bbytes = 4'd4;
      bstrb = 8'h0f; bdata = 64'h1357_2468;
      // Legal FIXED single write/read
      brq0 = brq_count;
      send_aw_w(ba, bsz, 8'd0, 2'b00, 4'h1, bdata, bstrb, 1'b1);
      wait_b(bid_o, bresp_r, 2);
      check(bresp_r == 2'b00 && bid_o == 4'h1, "single FIXED write OKAY");
      model_write(ba, bbytes, bdata);
      check(brq_count == brq0 + 1, "single FIXED write backend count");
      send_ar(ba, bsz, 8'd0, 2'b00, 4'h2);
      get_r_single(brd, bresp_r, bri, brl, 2);
      check(bresp_r == 2'b00 && bri == 4'h2 && brl && brd == (bdata << (8*ba[2:0])),
            "single FIXED read OKAY");
      // Legal INCR single read/write
      brq0 = brq_count;
      send_aw_w(ba + 8, bsz, 8'd0, 2'b01, 4'h3, bdata ^ 64'hffff, bstrb, 1'b1);
      wait_b(bid_o, bresp_r);
      check(bresp_r == 2'b00 && bid_o == 4'h3, "single INCR write OKAY");
      model_write(ba + 8, bbytes, bdata ^ 64'hffff);
      check(brq_count == brq0 + 1, "single INCR write backend count");
      send_ar(ba + 8, bsz, 8'd0, 2'b01, 4'h4);
      get_r_single(brd, bresp_r, bri, brl);
      check(bresp_r == 2'b00 && bri == 4'h4 && brl &&
            brd == (bdata ^ 64'hffff), "single INCR read OKAY");

      // Illegal single WRAP(10) write and read: SLVERR, no backend, no side effect.
      brq0 = brq_count;
      exp = model_read(ba, bbytes);
      send_aw_w(ba, bsz, 8'd0, 2'b10, 4'h5, 64'hdead_beef, bstrb, 1'b1);
      wait_b(bid_o, bresp_r, 3);
      check(bresp_r == 2'b10 && bid_o == 4'h5 && brq_count == brq0,
            "single WRAP write -> SLVERR no backend");
      send_ar(ba, bsz, 8'd0, 2'b10, 4'h6);
      get_r_single(brd, bresp_r, bri, brl, 3);
      check(bresp_r == 2'b10 && bri == 4'h6 && brl && brq_count == brq0,
            "single WRAP read -> SLVERR no backend");
      do_read(ba, bbytes, 4'h7, brd, bresp_r);
      check(bresp_r == 2'b00 && brd == exp, "single WRAP no memory side effect");

      // Illegal reserved single burst(11) write and read.
      brq0 = brq_count;
      send_aw_w(ba, bsz, 8'd0, 2'b11, 4'h8, 64'hbad0_bad0, bstrb, 1'b1);
      wait_b(bid_o, bresp_r);
      check(bresp_r == 2'b10 && brq_count == brq0, "reserved single write -> SLVERR");
      send_ar(ba, bsz, 8'd0, 2'b11, 4'h9);
      get_r_single(brd, bresp_r, bri, brl);
      check(bresp_r == 2'b10 && brl && brq_count == brq0, "reserved single read -> SLVERR");

      // Multi-beat write drain matrix (FIXED/INCR/WRAP/reserved), len=1 (2 beats):
      // absorb both W beats, one B SLVERR, no backend/side effect.
      for (int bi = 0; bi < 4; bi++) begin
        logic [1:0] bst;
        bst = bi[1:0];
        brq0 = brq_count;
        send_aw(ba + 8, bsz, 8'd1, bst, 4'ha);
        send_w(64'h1111_1111, 8'h0f, 1'b0);
        send_w(64'h2222_2222, 8'h0f, 1'b1);
        wait_b(bid_o, bresp_r);
        check(bresp_r == 2'b10 && bid_o == 4'ha && brq_count == brq0,
              $sformatf("multi-beat write burst=%0d drained SLVERR no backend", bst));
      end
      // Multi-beat read error matrix, len=1 (2 beats): 2 R beats, RLAST last,
      // no backend.
      for (int bi = 0; bi < 4; bi++) begin
        logic [1:0] bst;
        bst = bi[1:0];
        brq0 = brq_count;
        send_ar(ba + 8, bsz, 8'd1, bst, 4'hb);
        for (int bb = 0; bb < 2; bb++) begin
          get_r_single(brd, bresp_r, bri, brl, (bb == 0) ? 2 : 0);
          check(bresp_r == 2'b10 && bri == 4'hb && brl == (bb == 1),
                $sformatf("multi-beat read burst=%0d beat=%0d error/RLAST", bst, bb));
        end
        check(brq_count == brq0, "multi-beat read error no backend");
      end
      // Recovery after burst/WRAP errors: legal write/read both directions.
      do_write(ba + 8, bbytes, 64'h2468_1357, bstrb, 4'hc, bresp_r);
      check(bresp_r == 2'b00, "legal write after burst/WRAP errors");
      model_write(ba + 8, bbytes, 64'h2468_1357);
      do_read(ba + 8, bbytes, 4'hd, brd, bresp_r);
      check(bresp_r == 2'b00 && brd == 64'h2468_1357, "legal read after burst/WRAP errors");
    end

    // 11. Reset in flight: backend delayed read; reset clears B/R VALID.
    resp_delay = 8'd8;
    send_ar(MOCK_BASE + 'h20, 3'd2, 8'd0, 2'b01, 4'h9);
    repeat (2) @(posedge aclk);
    @(negedge aclk); aresetn = 0;
    #1;
    check(bvalid == 0 && rvalid == 0 && awready == 0 && wready == 0 && arready == 0,
          "reset in flight stops accepts and clears B/R VALID");
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1; resp_delay = 8'd0;
    repeat (2) @(posedge aclk);
    do_read(MOCK_BASE + 'h20, 4'd4, 4'ha, rdata_o, resp);
    check(resp == 2'b00 && rdata_o == 64'h7788_99aa, "post-reset legal read succeeds");

    // 12. Backend fault is sticky, distinct from bus error; reset recovers.
    force_fault = 1;
    send_ar(MOCK_BASE + 'h20, 3'd2, 8'd0, 2'b01, 4'hb);
    repeat (4) @(posedge aclk);
    check(fault == 1'b1, "backend fault sets sticky fault");
    check(rvalid == 1'b0 && bvalid == 1'b0, "backend fault produces no normal AXI response");
    check(awready == 0 && wready == 0 && arready == 0, "fault blocks new requests");
    @(negedge aclk); aresetn = 0; force_fault = 0;
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    check(fault == 1'b0, "reset clears fault");
    do_read(MOCK_BASE + 'h38, 4'd4, 4'hc, rdata_o, resp);
    check(resp == 2'b00 && rdata_o == 64'h1234_5678, "recovery after fault reset");

    if (errors == 0)
      $display("AXI_SLAVE_TEST: PASS (aw/w order/backpressure/narrow/wstrb/burst/wlast/reset/fault)");
    else
      $display("AXI_SLAVE_TEST: FAIL errors=%0d", errors);
    $finish;
  end

  initial begin
    #2000000ns;
    $fatal(1, "AXI_SLAVE_TEST watchdog timeout");
  end
endmodule
