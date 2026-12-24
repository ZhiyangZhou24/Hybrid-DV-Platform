/*
 * axi_dma_forward_tb.sv - AXI-11 forward slave protocol tests (S3-R1-01/03).
 * Drives the DUT forward AXI4 slave directly (no QEMU) and checks:
 *  - WSTRB zero/partial/low-half/high-half byte writes on CSR + local SRAM;
 *  - out-of-lane/illegal masks return SLVERR with no side effects;
 *  - CTRL.START and IRQ_CLEAR masking semantics;
 *  - single-beat WLAST missing, single-beat WRAP/reserved rejection;
 *  - multi-beat write burst drains all beats (or WLAST/expected bound), one
 *    B SLVERR at end, backpressure stable, no side effects;
 *  - read burst returns LEN+1 SLVERR beats with RLAST on final beat and
 *    backpressure stable; subsequent legal read/write recovers.
 * A minimal stub master returns R SLVERR on first descriptor AR so a CTRL
 * start reaches D_ERROR and raises irq for IRQ_CLEAR mask tests.
 */
`timescale 1ns/1ps
module axi_dma_forward_tb;
  logic aclk = 1'b0, aresetn = 1'b0;
  always #5 aclk = ~aclk;
  localparam int IDW = 4;

  logic [IDW-1:0] awid, bid, arid, rid;
  logic [31:0] awaddr, araddr, awmaster_id, awattr, armaster_id, arattr;
  logic [7:0] awlen, arlen;
  logic [2:0] awsize, arsize, awprot, arprot;
  logic [1:0] awburst, arburst, bresp, rresp;
  logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic arvalid, arready, rvalid, rready, rlast;
  logic [63:0] wdata, rdata;
  logic [7:0] wstrb;

  logic [IDW-1:0] m_awid, m_bid, m_arid, m_rid;
  logic [63:0] m_awaddr, m_araddr, m_wdata, m_rdata;
  logic [7:0] m_awlen, m_arlen, m_wstrb;
  logic [2:0] m_awsize, m_arsize, m_awprot, m_arprot;
  logic [1:0] m_awburst, m_arburst, m_bresp, m_rresp;
  logic [31:0] m_awmaster_id, m_awattr, m_armaster_id, m_arattr;
  logic m_awvalid, m_awready, m_wvalid, m_wready, m_wlast, m_bvalid, m_bready;
  logic m_arvalid, m_arready, m_rvalid, m_rready, m_rlast;
  logic irq, busy, done, error;
  logic [31:0] last_len, scratch_o, protocol_error_count;

  bidir_axi_dma #(.ID_WIDTH(IDW)) dut (
    .aclk, .aresetn,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .m_awid, .m_awaddr, .m_awlen, .m_awsize, .m_awburst, .m_awprot,
    .m_awmaster_id, .m_awattr, .m_awvalid, .m_awready,
    .m_wdata, .m_wstrb, .m_wlast, .m_wvalid, .m_wready,
    .m_bid, .m_bresp, .m_bvalid, .m_bready,
    .m_arid, .m_araddr, .m_arlen, .m_arsize, .m_arburst, .m_arprot,
    .m_armaster_id, .m_arattr, .m_arvalid, .m_arready,
    .m_rid, .m_rdata, .m_rresp, .m_rlast, .m_rvalid, .m_rready,
    .irq, .busy, .done, .error, .last_len, .scratch_o, .protocol_error_count
  );

  /* Minimal DMA master stub: first descriptor read returns R SLVERR. */
  assign m_arready = 1'b1;
  assign m_rvalid = 1'b1;
  assign m_rid = IDW'(5);
  assign m_rdata = 64'd0;
  assign m_rresp = 2'b10;
  assign m_rlast = 1'b1;
  assign m_awready = 1'b0;
  assign m_wready = 1'b0;
  assign m_bvalid = 1'b0;
  assign m_bid = IDW'(5);
  assign m_bresp = 2'b00;

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_FORWARD_ERROR: %s", msg); end
  endtask

  task automatic drive_idle();
    awid='0; awaddr='0; awlen=0; awsize=0; awburst=1; awprot=0;
    awmaster_id=0; awattr=0; awvalid=0;
    wdata=0; wstrb=0; wlast=0; wvalid=0; bready=0;
    arid='0; araddr='0; arlen=0; arsize=0; arburst=1; arprot=0;
    armaster_id=0; arattr=0; arvalid=0; rready=0;
  endtask

  task automatic reset_dut();
    @(negedge aclk);
    aresetn = 0; drive_idle();
    repeat (3) @(negedge aclk);
    aresetn = 1;
    repeat (2) @(posedge aclk);
  endtask

  task automatic aw_send(input logic [IDW-1:0] id, input logic [31:0] addr,
                         input logic [7:0] len, input logic [2:0] size,
                         input logic [1:0] burst);
    @(negedge aclk);
    awid=id; awaddr=addr; awlen=len; awsize=size; awburst=burst;
    awprot=3'b011; awmaster_id=0; awattr=0; awvalid=1'b1;
    forever begin
      @(posedge aclk);
      if (awvalid && awready) break;
    end
    @(negedge aclk); awvalid=1'b0;
  endtask

  task automatic w_send(input logic [63:0] data, input logic [7:0] strb,
                        input logic last);
    @(negedge aclk);
    wdata=data; wstrb=strb; wlast=last; wvalid=1'b1;
    forever begin
      @(posedge aclk);
      if (wvalid && wready) break;
    end
    @(negedge aclk); wvalid=1'b0;
  endtask

  task automatic ar_send(input logic [IDW-1:0] id, input logic [31:0] addr,
                         input logic [7:0] len, input logic [2:0] size,
                         input logic [1:0] burst);
    @(negedge aclk);
    arid=id; araddr=addr; arlen=len; arsize=size; arburst=burst;
    arprot=3'b011; armaster_id=0; arattr=0; arvalid=1'b1;
    forever begin
      @(posedge aclk);
      if (arvalid && arready) break;
    end
    @(negedge aclk); arvalid=1'b0;
  endtask

  task automatic b_recv(output logic [1:0] r, output logic [IDW-1:0] id,
                        input int backpressure);
    logic [1:0] hold_resp; logic [IDW-1:0] hold_id;
    @(negedge aclk); bready = 1'b0;
    while (bvalid !== 1'b1) @(negedge aclk);
    hold_resp = bresp; hold_id = bid;
    for (int i = 0; i < backpressure; i++) begin
      @(negedge aclk);
      check(bvalid === 1'b1 && bresp === hold_resp && bid === hold_id,
            "B payload/VALID stable under BREADY backpressure");
    end
    r = hold_resp; id = hold_id;
    bready = 1'b1;
    @(posedge aclk);
    @(negedge aclk);
    bready = 1'b0;
  endtask

  task automatic r_recv(output logic [63:0] d, output logic [1:0] r,
                        output logic last, output logic [IDW-1:0] id,
                        input int backpressure);
    logic [63:0] hd; logic [1:0] hr; logic hl; logic [IDW-1:0] hi;
    @(negedge aclk); rready = 1'b0;
    while (rvalid !== 1'b1) @(negedge aclk);
    hd = rdata; hr = rresp; hl = rlast; hi = rid;
    for (int i = 0; i < backpressure; i++) begin
      @(negedge aclk);
      check(rvalid === 1'b1 && rdata === hd && rresp === hr &&
            rlast === hl && rid === hi,
            "R payload/VALID stable under RREADY backpressure");
    end
    d = hd; r = hr; last = hl; id = hi;
    rready = 1'b1;
    @(posedge aclk);
    @(negedge aclk);
    rready = 1'b0;
  endtask

  task automatic single_write(input logic [IDW-1:0] id, input logic [31:0] addr,
                              input logic [7:0] strb, input logic [63:0] data,
                              input logic last, input logic [1:0] burst,
                              input int bbp,
                              output logic [1:0] resp, output logic [IDW-1:0] bid_o);
    aw_send(id, addr, 8'd0, 3'd2, burst);
    w_send(data, strb, last);
    b_recv(resp, bid_o, bbp);
  endtask

  task automatic single_read(input logic [IDW-1:0] id, input logic [31:0] addr,
                             input logic [2:0] size, input logic [1:0] burst,
                             input int rbp,
                             output logic [63:0] d, output logic [1:0] resp,
                             output logic last, output logic [IDW-1:0] rid_o);
    ar_send(id, addr, 8'd0, size, burst);
    r_recv(d, resp, last, rid_o, rbp);
  endtask

  logic [1:0] resp; logic [IDW-1:0] bid_o; logic [63:0] rd;
  logic rlast_o; logic [IDW-1:0] rid_o;
  int pe_base;

  initial begin
    drive_idle();
    repeat (4) @(posedge aclk);
    reset_dut();

    /* ============ S3-R1-01: WSTRB CSR/SRAM ============ */
    // zero WSTRB on DESC_LO: OKAY, no change
    single_write(4'h1, 32'h10, 8'h00, 64'h12345678, 1'b1, 2'b01, 2, resp, bid_o);
    check(resp == 2'b00 && bid_o == 4'h1, "zero-WSTRB DESC_LO OKAY/BID");
    check(dut.desc_lo_q == 32'd0, "zero-WSTRB DESC_LO no side effect");

    // zero WSTRB on CTRL.START: OKAY, no DMA start
    single_write(4'h2, 32'h00, 8'h00, 64'd1, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && bid_o == 4'h2, "zero-WSTRB CTRL OKAY");
    repeat (3) @(posedge aclk);
    check(!busy && !done && !error && !irq && !m_arvalid,
          "zero-WSTRB CTRL no START side effect");

    // high-half-only WSTRB on CTRL (byte0 not written, data bit0=1): no start
    single_write(4'h3, 32'h00, 8'h0c, 64'h00000000_12345678, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "high-half WSTRB CTRL OKAY");
    repeat (3) @(posedge aclk);
    check(!busy && !done && !error && !irq && !m_arvalid,
          "high-half WSTRB CTRL no START side effect");

    // full DESC_LO, then low-half and high-half byte updates
    single_write(4'h4, 32'h10, 8'h0f, 64'h11223344, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "full WSTRB DESC_LO OKAY");
    single_write(4'h4, 32'h10, 8'h03, 64'h0000beef, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "low-half WSTRB DESC_LO OKAY");
    check(dut.desc_lo_q == 32'h1122beef, $sformatf("DESC_LO low-half 0x%08x", dut.desc_lo_q));
    single_write(4'h4, 32'h10, 8'h0c, 64'h55660000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "high-half WSTRB DESC_LO OKAY");
    check(dut.desc_lo_q == 32'h5566beef, $sformatf("DESC_LO high-half 0x%08x", dut.desc_lo_q));

    // DESC_HI at lane4 (0x14): full + low/high half of 32-bit register
    single_write(4'h5, 32'h14, 8'hf0, 64'haabbccdd << 32, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.desc_hi_q == 32'haabbccdd, "DESC_HI full WSTRB");
    single_write(4'h5, 32'h14, 8'h30, 64'h00001234_00000000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.desc_hi_q == 32'haabb1234, "DESC_HI low-half WSTRB");
    single_write(4'h5, 32'h14, 8'hc0, 64'h56780000_00000000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.desc_hi_q == 32'h56781234, "DESC_HI high-half WSTRB");

    // SCRATCH at lane4 (0x1c)
    single_write(4'h6, 32'h1c, 8'hf0, 64'h12345678 << 32, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.scratch_q == 32'h12345678, "SCRATCH full WSTRB");
    single_write(4'h6, 32'h1c, 8'h30, 64'h0000abcd_00000000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.scratch_q == 32'h1234abcd, "SCRATCH low-half WSTRB");
    single_write(4'h6, 32'h1c, 8'hc0, 64'h98760000_00000000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.scratch_q == 32'h9876abcd, "SCRATCH high-half WSTRB");
    check(dut_proto_ok(), "protocol count still 0 after legal partial CSR writes");

    // illegal masks (outside addressed lane) -> SLVERR, no side effect
    single_write(4'h7, 32'h10, 8'hf0, 64'hdeadbeef, 1'b1, 2'b01, 2, resp, bid_o);
    check(resp == 2'b10 && dut.desc_lo_q == 32'h5566beef, "wrong-lane WSTRB DESC_LO SLVERR/no change");
    single_write(4'h7, 32'h10, 8'h10, 64'hdeadbeef, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b10 && dut.desc_lo_q == 32'h5566beef, "out-of-range WSTRB bit SLVERR/no change");
    single_write(4'h7, 32'h00, 8'hf0, 64'd1, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b10 && !busy && !done && !error && !m_arvalid,
          "wrong-lane CTRL WSTRB SLVERR/no start");

    // local SRAM: full word setup, zero mask, partial low/high and lane4 lanes
    single_write(4'h8, 32'h1000, 8'h0f, 64'h11223344, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "SRAM low half full write OKAY");
    single_write(4'h8, 32'h1004, 8'hf0, 64'h55667788 << 32, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "SRAM high half full write OKAY");
    check(dut.local_sram[0] == 64'h5566778811223344, "SRAM setup word");
    single_write(4'h8, 32'h1000, 8'h00, 64'haabbccdd, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.local_sram[0] == 64'h5566778811223344,
          "zero-WSTRB SRAM OKAY/no side effect");
    single_write(4'h8, 32'h1000, 8'h03, 64'h0000beef, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.local_sram[0] == 64'h556677881122beef,
          "SRAM partial low-half byte update");
    single_write(4'h8, 32'h1000, 8'h0c, 64'h12340000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.local_sram[0] == 64'h556677881234beef,
          "SRAM partial high-half byte update");
    single_write(4'h8, 32'h1004, 8'h30, 64'h0000cafe_00000000, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.local_sram[0] == 64'h5566cafe1234beef,
          "SRAM partial lane4 low-half byte update");
    single_write(4'h8, 32'h1004, 8'h0c, 64'hffffffff, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b10 && dut.local_sram[0] == 64'h5566cafe1234beef,
          "SRAM out-of-lane WSTRB SLVERR/no change");

    // CSR readback verifies partial values/lane shifting
    single_read(4'h9, 32'h10, 3'd2, 2'b01, 1, rd, resp, rlast_o, rid_o);
    check(resp == 2'b00 && rlast_o && rid_o == 4'h9 &&
          (rd & 64'hffffffff) == 64'h5566beef, "CSR readback DESC_LO");
    single_read(4'h9, 32'h14, 3'd2, 2'b01, 1, rd, resp, rlast_o, rid_o);
    check(resp == 2'b00 && ((rd >> 32) & 32'hffffffff) == 32'h56781234,
          "CSR readback DESC_HI lane4");
    single_read(4'h9, 32'h1000, 3'd3, 2'b01, 1, rd, resp, rlast_o, rid_o);
    check(resp == 2'b00 && rd == 64'h5566cafe1234beef, "SRAM readback full word");

    /* CTRL partial byte0 with START triggers DMA error path -> irq=1. */
    single_write(4'ha, 32'h00, 8'h01, 64'd1, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00, "CTRL byte0 low-mask START OKAY");
    wait (error === 1'b1 && irq === 1'b1 && busy === 1'b0);
    repeat (2) @(posedge aclk);
    check(done === 1'b1 && error === 1'b1 && irq === 1'b1, "DMA error path sets done/error/irq");

    // IRQ_CLEAR zero/high-half/out-of-lane masks: irq stays 1, OKAY/SLVERR
    single_write(4'hb, 32'h40, 8'h00, 64'd0, 1'b1, 2'b01, 2, resp, bid_o);
    check(resp == 2'b00 && irq === 1'b1, "zero-WSTRB IRQ_CLEAR OKAY/no clear");
    single_write(4'hb, 32'h40, 8'h0c, 64'd0, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && irq === 1'b1, "high-half WSTRB IRQ_CLEAR OKAY/no clear");
    single_write(4'hb, 32'h40, 8'h10, 64'd0, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b10 && irq === 1'b1, "out-of-lane IRQ_CLEAR SLVERR/no clear");
    single_write(4'hb, 32'h40, 8'h01, 64'd0, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && irq === 1'b0, "byte0 WSTRB IRQ_CLEAR clears irq");
    single_read(4'hb, 32'h04, 3'd2, 2'b01, 0, rd, resp, rlast_o, rid_o);
    check(resp == 2'b00 && ((rd >> 32) & 32'hffffffff) == 32'h6,
          "STATUS after clear: done=1 error=1 irq=0");

    /* Reset DUT state for protocol burst tests (stub master error path). */
    reset_dut();
    // Establish a known baseline scratch value after reset.
    single_write(4'h1, 32'h1c, 8'hf0, 64'h13572468 << 32, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.scratch_q == 32'h13572468, "post-reset scratch baseline");

    /* ============ S3-R1-03: burst/WLAST/backpressure/recovery ============ */
    // Single-beat missing WLAST: SLVERR, no side effect, protocol count +1
    pe_base = protocol_error_count;
    aw_send(4'h1, 32'h10, 8'd0, 3'd2, 2'b01);
    w_send(64'hdeadbeef, 8'h0f, 1'b0);
    b_recv(resp, bid_o, 2);
    check(resp == 2'b10 && bid_o == 4'h1 && dut.desc_lo_q == 32'd0,
          "single-beat missing WLAST SLVERR/no change");
    check(protocol_error_count == pe_base + 1, "missing WLAST protocol_error_count++");
    single_write(4'h2, 32'h10, 8'h0f, 64'hcafebabe, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.desc_lo_q == 32'hcafebabe, "valid write recovers after missing WLAST");

    // Single-beat WRAP/reserved burst rejection (write and read)
    single_write(4'h3, 32'h1c, 8'hf0, 64'h0, 1'b1, 2'b10, 1, resp, bid_o);
    check(resp == 2'b10 && dut.scratch_q == 32'h13572468, "single-beat WRAP write SLVERR/no change");
    single_write(4'h3, 32'h1c, 8'hf0, 64'h0, 1'b1, 2'b11, 0, resp, bid_o);
    check(resp == 2'b10 && dut.scratch_q == 32'h13572468, "single-beat reserved write SLVERR/no change");
    single_read(4'h3, 32'h1c, 3'd2, 2'b10, 1, rd, resp, rlast_o, rid_o);
    check(resp == 2'b10 && rlast_o && rid_o == 4'h3, "single-beat WRAP read SLVERR+RLAST");

    // Multi-beat write burst: 3 beats, no B until final beat; one B SLVERR;
    // side-effect free; B backpressure stable; protocol count unchanged.
    pe_base = protocol_error_count;
    single_write(4'h4, 32'h10, 8'h0f, 64'h11223344, 1'b1, 2'b01, 0, resp, bid_o); // baseline
    check(resp == 2'b00, "burst pre-write baseline OKAY");
    aw_send(4'h5, 32'h10, 8'd2, 3'd2, 2'b01);
    w_send(64'h11111111, 8'h0f, 1'b0);
    repeat (2) @(negedge aclk);
    check(bvalid === 1'b0, "burst write no B after first beat");
    w_send(64'h22222222, 8'h0f, 1'b0);
    repeat (2) @(negedge aclk);
    check(bvalid === 1'b0, "burst write no B after second beat");
    w_send(64'h33333333, 8'h0f, 1'b1);
    b_recv(resp, bid_o, 3);
    check(resp == 2'b10 && bid_o == 4'h5 && dut.desc_lo_q == 32'h11223344,
          "burst write one B SLVERR/no side effect");
    check(protocol_error_count == pe_base, "complete burst WLAST sequence no protocol error");
    // no extra B response
    repeat (3) @(negedge aclk);
    check(bvalid === 1'b0, "burst write exactly one B");
    single_write(4'h6, 32'h10, 8'h0f, 64'h55667788, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.desc_lo_q == 32'h55667788, "write recovers after burst error");

    // Burst write missing WLAST after expected LEN+1 beats: B SLVERR,
    // protocol_error_count +1, no side effects, then recovery.
    pe_base = protocol_error_count;
    aw_send(4'h7, 32'h1c, 8'd1, 3'd2, 2'b01);
    w_send(64'h00000001 << 32, 8'hf0, 1'b0);
    repeat (2) @(negedge aclk);
    check(bvalid === 1'b0, "burst(len=1) no B after first beat");
    w_send(64'h00000002 << 32, 8'hf0, 1'b0); // missing WLAST at final expected beat
    b_recv(resp, bid_o, 1);
    check(resp == 2'b10 && bid_o == 4'h7 && dut.scratch_q == 32'h13572468,
          "burst missing WLAST SLVERR/no change");
    check(protocol_error_count == pe_base + 1, "burst missing WLAST protocol_error_count++");
    single_write(4'h8, 32'h1c, 8'hf0, 64'h000000aa << 32, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.scratch_q == 32'h000000aa, "write recovers after burst missing WLAST");

    // Burst write early WLAST on first beat: immediate B SLVERR, protocol++.
    pe_base = protocol_error_count;
    aw_send(4'h9, 32'h14, 8'd2, 3'd2, 2'b01);
    w_send(64'hdeadbeef, 8'hf0, 1'b1);
    b_recv(resp, bid_o, 0);
    check(resp == 2'b10 && bid_o == 4'h9, "burst early WLAST B SLVERR");
    check(protocol_error_count == pe_base + 1, "burst early WLAST protocol_error_count++");
    single_write(4'h9, 32'h14, 8'hf0, 64'h13579bdf << 32, 1'b1, 2'b01, 0, resp, bid_o);
    check(resp == 2'b00 && dut.desc_hi_q == 32'h13579bdf, "write recovers after early WLAST");

    // Read burst: 3 beats, RLAST only final, all SLVERR, backpressure stable.
    pe_base = protocol_error_count;
    ar_send(4'ha, 32'h1000, 8'd2, 3'd2, 2'b01);
    r_recv(rd, resp, rlast_o, rid_o, 2);
    check(resp == 2'b10 && rlast_o == 1'b0 && rid_o == 4'ha && rd == 64'd0,
          "read burst beat0 SLVERR/no RLAST");
    r_recv(rd, resp, rlast_o, rid_o, 2);
    check(resp == 2'b10 && rlast_o == 1'b0 && rid_o == 4'ha && rd == 64'd0,
          "read burst beat1 SLVERR/no RLAST");
    r_recv(rd, resp, rlast_o, rid_o, 2);
    check(resp == 2'b10 && rlast_o == 1'b1 && rid_o == 4'ha && rd == 64'd0,
          "read burst beat2 SLVERR+RLAST");
    repeat (3) @(negedge aclk);
    check(rvalid === 1'b0, "read burst no extra R beat");
    check(protocol_error_count == pe_base, "read burst does not alter protocol count");
    single_read(4'hb, 32'h10, 3'd2, 2'b01, 1, rd, resp, rlast_o, rid_o);
    check(resp == 2'b00 && rlast_o && (rd & 64'hffffffff) == 64'h55667788,
          "read recovers after burst error");

    // Read burst WRAP len=1 -> 2 SLVERR beats with final RLAST, then recovery.
    ar_send(4'hc, 32'h1000, 8'd1, 3'd2, 2'b10);
    r_recv(rd, resp, rlast_o, rid_o, 1);
    check(resp == 2'b10 && rlast_o == 1'b0 && rid_o == 4'hc, "WRAP read burst beat0");
    r_recv(rd, resp, rlast_o, rid_o, 1);
    check(resp == 2'b10 && rlast_o == 1'b1 && rid_o == 4'hc, "WRAP read burst beat1 RLAST");
    single_read(4'hd, 32'h04, 3'd2, 2'b01, 0, rd, resp, rlast_o, rid_o);
    check(resp == 2'b00 && rlast_o, "read recovers after WRAP burst");

    if (errors == 0)
      $display("AXI_DMA_FORWARD_TB: PASS (WSTRB zero/partial/invalid, START/IRQ masks, WLAST/burst drain/read bursts/backpressure/recovery)");
    else
      $display("AXI_DMA_FORWARD_TB: FAIL errors=%0d", errors);
    $finish;
  end

  function automatic bit dut_proto_ok();
    return protocol_error_count == 32'd0;
  endfunction

  initial begin
    #2000000ns;
    $fatal(1, "AXI_DMA_FORWARD_TB watchdog timeout");
  end
endmodule
