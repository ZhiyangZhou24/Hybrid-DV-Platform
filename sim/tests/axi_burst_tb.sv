/*
 * axi_burst_tb.sv - AXI-13 INCR burst regression (qemu_axi_slave + mock RAM).
 *
 * Covers full-width and narrow INCR bursts, per-beat WSTRB, WLAST early/
 * missing, 4KiB boundary rejection, FIXED/WRAP rejection, mid-burst backend
 * error deterministic behavior, R backpressure/RLAST, recovery and payload
 * reclaim accounting (no backend request after error / rejected burst).
 */
`timescale 1ns/1ps
module axi_burst_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  localparam int AW = 64, DW = 64, IW = 4;
  localparam logic [63:0] BASE = 64'h0000_0000_4000_0000;
  localparam int MEMB = 8192;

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
  logic [31:0] burst_alloc_count, burst_release_count, burst_abort_count;
  logic burst_active;
  logic force_fault, force_slverr;
  logic [7:0] resp_delay;

  qemu_axi_slave #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW),
                   .ENABLE_BURST(1'b1)) dut (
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
    .backend_req_count(brq_count), .protocol_error_count(pec_count),
    .burst_payload_alloc_count(burst_alloc_count),
    .burst_payload_release_count(burst_release_count),
    .burst_payload_abort_count(burst_abort_count),
    .burst_payload_active(burst_active)
  );

  axi_mock_backend #(.MEM_BYTES(MEMB), .BASE_ADDR(BASE)) backend (
    .aclk, .aresetn,
    .req_valid(be_req_valid), .req_ready(be_req_ready), .req_write(be_req_write),
    .req_addr(be_req_addr), .req_size(be_req_size), .req_wdata(be_req_wdata),
    .req_wstrb(be_req_wstrb),
    .rsp_valid(be_rsp_valid), .rsp_ready(be_rsp_ready), .rsp_rdata(be_rsp_rdata),
    .rsp_resp(be_rsp_resp), .rsp_fault(be_rsp_fault),
    .force_fault(force_fault), .force_slverr(force_slverr), .resp_delay(resp_delay)
  );

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      $display("AXI_BURST_ERROR: %s", msg);
    end
  endtask

  logic [63:0] wr_data [0:255];
  logic [7:0]  wr_strb [0:255];

  task automatic init_inputs();
    awid = 0; awaddr = 0; awlen = 0; awsize = 0; awburst = 2'b01; awprot = 0;
    awmaster_id = 0; awattr = 0; awvalid = 0;
    wdata = 0; wstrb = 0; wlast = 0; wvalid = 0; bready = 0;
    arid = 0; araddr = 0; arlen = 0; arsize = 0; arburst = 2'b01; arprot = 0;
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
  endtask

  task automatic send_aw(input logic [63:0] addr, input logic [2:0] szlog,
                         input logic [7:0] len, input logic [1:0] burst,
                         input logic [3:0] id);
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = szlog; awlen = len; awburst = burst;
    awid = id; awprot = 3'b011; awmaster_id = 32'h22; awattr = 32'h33;
    awvalid = 1;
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
    logic [3:0] b0;
    logic [1:0] r0;
    wait (bvalid === 1'b1);
    @(negedge aclk);
    id_o = bid; resp_o = bresp; b0 = bid; r0 = bresp;
    for (int i = 0; i < hold_cycles; i++) begin
      @(posedge aclk);
      check(bvalid === 1'b1 && bid === b0 && bresp === r0,
            "B stability under BREADY backpressure");
    end
    @(negedge aclk); bready = 1;
    @(posedge aclk);
    @(negedge aclk); bready = 0;
  endtask

  task automatic send_ar(input logic [63:0] addr, input logic [2:0] szlog,
                         input logic [7:0] len, input logic [1:0] burst,
                         input logic [3:0] id);
    @(negedge aclk);
    araddr = addr[AW-1:0]; arsize = szlog; arlen = len; arburst = burst;
    arid = id; arprot = 3'b011; armaster_id = 32'h44; arattr = 32'h55;
    arvalid = 1;
    do @(posedge aclk); while (!(arvalid && arready));
    @(negedge aclk); arvalid = 0;
  endtask

  task automatic get_r_beat(output logic [63:0] d, output logic [1:0] resp,
                            output logic [3:0] id_o, output logic last,
                            input int hold_cycles = 0);
    logic [63:0] d0;
    logic [1:0] r0;
    logic [3:0] i0;
    logic l0;
    wait (rvalid === 1'b1);
    @(negedge aclk);
    d = rdata; resp = rresp; id_o = rid; last = rlast;
    d0 = rdata; r0 = rresp; i0 = rid; l0 = rlast;
    for (int i = 0; i < hold_cycles; i++) begin
      @(posedge aclk);
      check(rvalid === 1'b1 && rdata === d0 && rresp === r0 &&
            rid === i0 && rlast === l0,
            "R stability under RREADY backpressure");
    end
    @(negedge aclk); rready = 1;
    @(posedge aclk);
    @(negedge aclk); rready = 0;
  endtask

  task automatic single_write(input logic [63:0] addr, input logic [3:0] bytes,
                              input logic [63:0] d, input logic [7:0] s,
                              input logic [3:0] id, output logic [1:0] resp);
    logic [2:0] sz;
    logic [3:0] bid_o;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_aw(addr, sz, 8'd0, 2'b01, id);
    send_w(d, s, 1'b1);
    wait_b(bid_o, resp);
    check(bid_o == id, "single write BID");
  endtask

  task automatic single_read(input logic [63:0] addr, input logic [3:0] bytes,
                             input logic [3:0] id, output logic [63:0] d,
                             output logic [1:0] resp);
    logic [2:0] sz;
    logic [3:0] rid_o;
    logic last;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_ar(addr, sz, 8'd0, 2'b01, id);
    get_r_beat(d, resp, rid_o, last);
    check(rid_o == id && last === 1'b1, "single read RID/RLAST");
  endtask

  task automatic burst_write(input logic [63:0] addr, input logic [3:0] bytes,
                             input int beats, input logic [1:0] burst,
                             input logic [3:0] id, output logic [1:0] resp,
                             input int b_hold = 0);
    logic [2:0] sz;
    logic [3:0] bid_o;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_aw(addr, sz, 8'(beats - 1), burst, id);
    for (int i = 0; i < beats; i++)
      send_w(wr_data[i], wr_strb[i], (i == beats - 1));
    wait_b(bid_o, resp, b_hold);
    check(bid_o == id, "burst write BID");
  endtask

  task automatic read_single_resp(input logic [63:0] addr, input logic [3:0] bytes,
                                  input logic [3:0] id, output logic [63:0] d,
                                  output logic [1:0] resp);
    single_read(addr, bytes, id, d, resp);
  endtask

  initial begin
    int b0, r0, w0, p0;
    logic [63:0] d;
    logic [1:0] resp;
    logic [3:0] id_o;
    logic last;
    init_inputs();
    reset_all();

    /* 1. Full-width INCR write/read, 4 beats. */
    b0 = brq_count; w0 = wd_count; r0 = rd_count;
    for (int i = 0; i < 4; i++) begin
      wr_data[i] = 64'h1111_2222_3333_4444 * (i + 1);
      wr_strb[i] = 8'hff;
    end
    burst_write(BASE + 64'h000, 4'd8, 4, 2'b01, 4'h5, resp);
    check(resp == 2'b00, "full burst write OKAY");
    check(brq_count - b0 == 4, "full burst write backend req count=4");
    check(wd_count == w0 + 1, "full burst write done count");
    send_ar(BASE + 64'h000, 3'd3, 8'd3, 2'b01, 4'h6);
    for (int i = 0; i < 4; i++) begin
      get_r_beat(d, resp, id_o, last, 1);
      check(resp == 2'b00 && id_o == 4'h6 && d == wr_data[i],
            $sformatf("full burst read beat %0d data/resp", i));
      check(last == (i == 3), $sformatf("full burst RLAST beat %0d", i));
    end
    check(brq_count - b0 == 8, "full burst read backend req count=8");
    check(rd_count == r0 + 1, "full burst read done count");
    /* 2. Narrow INCR per-beat WSTRB, zero-strobe no backend, lane placement. */
    b0 = brq_count;
    for (int i = 0; i < 4; i++) begin
      wr_data[i] = 64'h0;
      wr_strb[i] = 8'hff;
    end
    burst_write(BASE + 64'h100, 4'd8, 4, 2'b01, 4'h1, resp);
    check(resp == 2'b00, "zero init burst");
    b0 = brq_count;
    /* 4-byte INCR at offsets 0x100,0x104,0x108,0x10c: lane masks 0f,f0,0f,f0 */
    wr_data[0] = 64'h0000_0000_1122_3344; wr_strb[0] = 8'h0f;
    wr_data[1] = 64'h0000_0000_5566_7788; wr_strb[1] = 8'h00; /* zero strobe */
    wr_data[2] = 64'h0000_0000_99aa_bbcc; wr_strb[2] = 8'h0f;
    wr_data[3] = 64'hdead_beef_cafe_babe; wr_strb[3] = 8'hf0;
    burst_write(BASE + 64'h100, 4'd4, 4, 2'b01, 4'h2, resp);
    check(resp == 2'b00, "narrow burst with zero strobe OKAY");
    check(brq_count - b0 == 3, "zero-strobe beat skips backend request");
    send_ar(BASE + 64'h100, 3'd2, 8'd3, 2'b01, 4'h3);
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'h0000_0000_1122_3344,
          "narrow beat0 lane0 data");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'h0, "narrow beat1 zero strobe kept zero");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'h0000_0000_99aa_bbcc,
          "narrow beat2 lane0 data");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && last == 1'b1 && d == 64'hdead_beef_0000_0000,
          "narrow beat3 lane4 data and RLAST");
    /* Sparse WSTRB: rejected before any backend request/side effect. */
    b0 = brq_count;
    wr_data[0] = 64'hbad0_bad0_bad0_bad0; wr_strb[0] = 8'h0f;
    wr_data[1] = 64'hbad1_bad1_bad1_bad1; wr_strb[1] = 8'h00;
    burst_write(BASE + 64'h300, 4'd8, 2, 2'b01, 4'h4, resp);
    check(resp == 2'b10 && brq_count == b0,
          "sparse WSTRB burst rejected SLVERR without backend");
    /* 3. WLAST early / missing: bounded SLVERR, no backend/side effects. */
    b0 = brq_count; p0 = pec_count;
    send_aw(BASE + 64'h200, 3'd3, 8'd1, 2'b01, 4'h7); /* 2 beats expected */
    send_w(64'h1111, 8'hff, 1'b0);
    send_w(64'h2222, 8'hff, 1'b1); /* early WLAST? beat2 is final for len=1 */
    wait_b(id_o, resp);
    check(resp == 2'b00, "WLAST control burst 2-beat baseline"); /* valid case */

    send_aw(BASE + 64'h220, 3'd3, 8'd2, 2'b01, 4'h8); /* 3 beats expected */
    send_w(64'h3333, 8'hff, 1'b0);
    send_w(64'h4444, 8'hff, 1'b1); /* early WLAST on beat 2 of 3 */
    wait_b(id_o, resp);
    check(resp == 2'b10 && brq_count == b0 + 2, "early WLAST rejects no extra backend");
    check(pec_count > p0, "early WLAST increments protocol_error_count");

    b0 = brq_count;
    send_aw(BASE + 64'h240, 3'd3, 8'd1, 2'b01, 4'h9); /* 2 beats, both WLAST=0 */
    send_w(64'h5555, 8'hff, 1'b0);
    send_w(64'h6666, 8'hff, 1'b0);
    wait_b(id_o, resp);
    check(resp == 2'b10 && brq_count == b0,
          "missing WLAST rejects without backend");
    /* 4. 4KiB boundary crossing burst rejected and drained. */
    b0 = brq_count;
    for (int i = 0; i < 4; i++) begin
      wr_data[i] = 64'hcafe_0000_0000_0000 | i; wr_strb[i] = 8'hff;
    end
    burst_write(BASE + 64'hff0, 4'd8, 4, 2'b01, 4'ha, resp);
    check(resp == 2'b10 && brq_count == b0,
          "4KiB crossing burst rejected SLVERR without backend");
    single_read(BASE + 64'hff0, 4'd8, 4'hb, d, resp);
    check(resp == 2'b00 && d == 64'd0, "4KiB crossing left memory unchanged");
    /* 5. FIXED / WRAP multi-beat rejected; read burst error beats + RLAST. */
    b0 = brq_count;
    wr_data[0] = 64'h1; wr_strb[0] = 8'hff;
    wr_data[1] = 64'h2; wr_strb[1] = 8'hff;
    burst_write(BASE + 64'h400, 4'd8, 2, 2'b00, 4'hc, resp);
    check(resp == 2'b10 && brq_count == b0,
          "multi-beat FIXED rejected SLVERR without backend");
    burst_write(BASE + 64'h420, 4'd8, 2, 2'b10, 4'hd, resp);
    check(resp == 2'b10 && brq_count == b0,
          "multi-beat WRAP rejected SLVERR without backend");
    send_ar(BASE + 64'h440, 3'd3, 8'd1, 2'b10, 4'he);
    for (int i = 0; i < 2; i++) begin
      get_r_beat(d, resp, id_o, last, 1);
      check(resp == 2'b10 && id_o == 4'he && d == 64'd0 && last == (i == 1),
            $sformatf("multi-beat WRAP read error beat %0d", i));
    end
    /* 6. Mid-burst backend error (write): first beat commits, stop after 2nd. */
    b0 = brq_count;
    for (int i = 0; i < 4; i++) begin
      wr_data[i] = 64'h0; wr_strb[i] = 8'hff;
    end
    burst_write(BASE + 64'h500, 4'd8, 4, 2'b01, 4'h1, resp);
    check(resp == 2'b00, "mid-error setup clear");
    b0 = brq_count;
    for (int i = 0; i < 4; i++) begin
      wr_data[i] = 64'ha0 + i; wr_strb[i] = 8'hff;
    end
    fork
      begin
        do @(posedge aclk); while (!(be_req_valid && be_req_ready));
        @(negedge aclk); force_slverr = 1;
      end
    join_none
    burst_write(BASE + 64'h500, 4'd8, 4, 2'b01, 4'h1, resp);
    check(resp == 2'b10, "mid-burst write SLVERR");
    check(brq_count - b0 == 2, "mid-burst write stops backend after error beat");
    force_slverr = 0;
    send_ar(BASE + 64'h500, 3'd3, 8'd3, 2'b01, 4'h2);
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'ha0, "mid-burst write beat0 committed");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'd0, "mid-burst write beat1 not committed");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'd0, "mid-burst write beat2 not committed");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'd0 && last == 1'b1,
          "mid-burst write beat3 not committed");
    /* 7. Mid-burst backend error (read): first beat OK, rest SLVERR, RLAST. */
    for (int i = 0; i < 4; i++) begin
      wr_data[i] = 64'hb0 + i; wr_strb[i] = 8'hff;
    end
    burst_write(BASE + 64'h600, 4'd8, 4, 2'b01, 4'h3, resp);
    check(resp == 2'b00, "mid-read setup");
    b0 = brq_count;
    fork
      begin
        do @(posedge aclk); while (!(be_req_valid && be_req_ready));
        @(negedge aclk); force_slverr = 1;
      end
    join_none
    send_ar(BASE + 64'h600, 3'd3, 8'd3, 2'b01, 4'h4);
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'hb0 && last == 1'b0,
          "mid-burst read beat0 OK data");
    for (int i = 1; i < 4; i++) begin
      get_r_beat(d, resp, id_o, last, 0);
      check(resp == 2'b10 && d == 64'd0 && last == (i == 3),
            $sformatf("mid-burst read error beat %0d", i));
    end
    check(brq_count - b0 == 2, "mid-burst read stops backend after error beat");
    force_slverr = 0;
    /* 7b. MMIO (non-RAM) multi-beat burst stays rejected -> single-beat only. */
    b0 = brq_count;
    wr_data[0] = 64'h0; wr_strb[0] = 8'hff;
    wr_data[1] = 64'h0; wr_strb[1] = 8'hff;
    burst_write(64'h0900_0024, 4'd4, 2, 2'b01, 4'h9, resp);
    check(resp == 2'b10 && brq_count == b0,
          "MMIO multi-beat burst rejected (single-beat policy)");
    send_ar(64'h0900_0024, 3'd2, 8'd1, 2'b01, 4'ha);
    for (int i = 0; i < 2; i++) begin
      get_r_beat(d, resp, id_o, last, 0);
      check(resp == 2'b10 && d == 64'd0 && last == (i == 1),
            $sformatf("MMIO read burst error beat %0d", i));
    end

    /* 7c. INC-10: B backpressure holds payload active/release count until
     * actual B handshake; release must not occur when BVALID is asserted. */
    begin
      int a0, r0;
      a0 = burst_alloc_count; r0 = burst_release_count;
      for (int i = 0; i < 4; i++) begin
        wr_data[i] = 64'h9000_0000_0000_0000 | 64'(i);
        wr_strb[i] = 8'hff;
      end
      send_aw(BASE + 64'h700, 3'd3, 8'd3, 2'b01, 4'hb);
      for (int i = 0; i < 4; i++)
        send_w(wr_data[i], wr_strb[i], (i == 3));
      wait (bvalid === 1'b1);
      @(negedge aclk);
      check(burst_active == 1'b1 && burst_alloc_count == a0 + 1 &&
            burst_release_count == r0,
            "burst payload held while BVALID backpressured");
      repeat (5) @(posedge aclk);
      @(negedge aclk);
      check(bvalid == 1'b1 && burst_active == 1'b1 &&
            burst_release_count == r0,
            "burst payload release waits for B handshake under backpressure");
      bready = 1;
      @(posedge aclk);
      @(negedge aclk); bready = 0;
      check(burst_active == 1'b0 && burst_release_count == r0 + 1,
            "burst payload released at B handshake");
    end

    /* 7d. 256-beat burst ending exactly at 4 KiB boundary; release counts. */
    begin
      int a0, r0;
      a0 = burst_alloc_count; r0 = burst_release_count;
      for (int i = 0; i < 256; i++) begin
        wr_data[i] = 64'h2560_0000_0000_0000 | 64'(i);
        wr_strb[i] = 8'hff;
      end
      burst_write(BASE + 64'h800, 4'd8, 256, 2'b01, 4'hc, resp);
      check(resp == 2'b00, "256-beat burst ending exactly at 4KiB accepted");
      check(burst_alloc_count == a0 + 1 && burst_release_count == r0 + 1 &&
            burst_active == 1'b0, "256-beat payload alloc/release balanced");
      send_ar(BASE + 64'h800, 3'd3, 8'd255, 2'b01, 4'hd);
      for (int i = 0; i < 256; i++) begin
        get_r_beat(d, resp, id_o, last, 0);
        if (i == 0 || i == 255)
          check(resp == 2'b00 && d == wr_data[i] && last == (i == 255),
                $sformatf("256-beat read beat %0d", i));
      end
    end

    /* 7e. Backend error on final beat: earlier beats committed, final not. */
    begin
      int b0, r0;
      for (int i = 0; i < 4; i++) begin
        wr_data[i] = 64'h0; wr_strb[i] = 8'hff;
      end
      burst_write(BASE + 64'ha00, 4'd8, 4, 2'b01, 4'h1, resp);
      b0 = brq_count; r0 = burst_release_count;
      for (int i = 0; i < 4; i++) begin
        wr_data[i] = 64'h1a0 + i; wr_strb[i] = 8'hff;
      end
      fork
        begin
          for (int k = 0; k < 3; k++) begin
            do @(posedge aclk); while (!(be_req_valid && be_req_ready));
          end
          @(negedge aclk); force_slverr = 1;
        end
      join_none
      burst_write(BASE + 64'ha00, 4'd8, 4, 2'b01, 4'h1, resp);
      check(resp == 2'b10, "last-beat backend error returns SLVERR");
      check(brq_count - b0 == 4,
            "last-beat error submits all 4 beats (3 OK + failed final beat)");
      force_slverr = 0;
      check(burst_release_count == r0 + 1 && burst_active == 1'b0,
            "last-beat error releases payload after B handshake");
      send_ar(BASE + 64'ha00, 3'd3, 8'd3, 2'b01, 4'h2);
      for (int i = 0; i < 4; i++) begin
        get_r_beat(d, resp, id_o, last, 0);
        check(resp == 2'b00 && d == ((i < 3) ? (64'h1a0 + i) : 64'd0),
              $sformatf("last-beat error data beat %0d", i));
      end
    end

    /* 7f. Transport fault aborts active payload cache; reset clears state. */
    begin
      int ab0;
      ab0 = burst_abort_count;
      force_fault = 1;
      for (int i = 0; i < 2; i++) begin
        wr_data[i] = 64'h0; wr_strb[i] = 8'hff;
      end
      send_aw(BASE + 64'hb00, 3'd3, 8'd1, 2'b01, 4'h1);
      send_w(wr_data[0], wr_strb[0], 1'b0);
      send_w(wr_data[1], wr_strb[1], 1'b1);
      wait (fault === 1'b1);
      @(negedge aclk);
      check(burst_abort_count == ab0 + 1 && burst_active == 1'b0,
            "transport fault aborts active burst payload cache");
      reset_all();
      check(burst_alloc_count == 0 && burst_release_count == 0 &&
            burst_abort_count == 0 && burst_active == 1'b0,
            "reset clears burst payload lifecycle counters/state");
      for (int i = 0; i < 2; i++) begin
        wr_data[i] = 64'h5a5a_0000_0000_0000 | i; wr_strb[i] = 8'hff;
      end
      burst_write(BASE + 64'hb00, 4'd8, 2, 2'b01, 4'h1, resp);
      check(resp == 2'b00 && burst_active == 1'b0,
            "normal burst recovers after fault/reset");
    end

    /* 8. Recovery after all errors: single and burst work. */
    single_write(BASE + 64'h700, 4'd8, 64'h0123_4567_89ab_cdef, 8'hff,
                 4'h5, resp);
    check(resp == 2'b00, "single write after burst errors");
    single_read(BASE + 64'h700, 4'd8, 4'h6, d, resp);
    check(resp == 2'b00 && d == 64'h0123_4567_89ab_cdef,
          "single read after burst errors");
    for (int i = 0; i < 2; i++) begin
      wr_data[i] = 64'h5a5a_0000_0000_0000 | i; wr_strb[i] = 8'hff;
    end
    burst_write(BASE + 64'h720, 4'd8, 2, 2'b01, 4'h7, resp);
    check(resp == 2'b00, "burst write after errors");
    send_ar(BASE + 64'h720, 3'd3, 8'd1, 2'b01, 4'h8);
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'h5a5a_0000_0000_0000 && last == 0,
          "recovery burst beat0");
    get_r_beat(d, resp, id_o, last, 0);
    check(resp == 2'b00 && d == 64'h5a5a_0000_0000_0001 && last == 1,
          "recovery burst beat1");

    if (errors) begin
      $display("AXI_BURST_TEST: FAIL errors=%0d", errors);
      $fatal(1, "AXI-13 burst test failed");
    end
    $display("AXI_BURST_TEST: PASS (INCR full/narrow/WSTRB/WLAST/4KiB/backend-error/recovery)");
    $finish;
  end
endmodule
