/*
 * axi2_master_tb.sv - AXI2 master protocol regression (Verilator, no UVM).
 * Tests qemu_axi_master's axi_master_bfm with synthetic single-beat slave:
 * single/narrow lanes, channel delays/backpressure, SLVERR/DECERR, ID/RLAST
 * mismatch, 32-bit high-address rejection, 64-bit boundary addresses, and
 * reset in flight. Prints AXI_MASTER_TEST: PASS on success.
 */
`timescale 1ns/1ps

module axi2_master_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  localparam int AW = 64;
  localparam int DW = 64;
  localparam int IW = 4;

  // Master request/response wires
  logic req_valid, req_ready, req_write;
  logic [63:0] req_addr, req_wdata;
  logic [3:0] req_size;
  logic [7:0] req_len, req_wstrb;
  logic [IW-1:0] req_id;
  logic [2:0] req_prot;
  logic [31:0] req_master_id, req_attr;
  logic rsp_valid, rsp_ready;
  logic [63:0] rsp_rdata;
  logic [1:0] rsp_resp;
  logic [IW-1:0] rsp_id;
  logic busy, protocol_error;

  // AXI master wires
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

  axi_master_bfm #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW)) dut (
    .aclk, .aresetn,
    .req_valid, .req_ready, .req_write, .req_addr, .req_size_bytes(req_size),
    .req_len, .req_wdata, .req_wstrb, .req_id, .req_prot, .req_master_id, .req_attr,
    .rsp_valid, .rsp_ready, .rsp_rdata, .rsp_resp, .rsp_id,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .busy, .protocol_error,
    .stale_read_ids('0), .stale_write_ids('0)
  );

  // Second 32-bit BFM for high-address rejection (no slave response needed).
  logic req32_valid, req32_ready, req32_write;
  logic [63:0] req32_addr, req32_wdata, rsp32_rdata;
  logic [3:0] req32_size;
  logic [7:0] req32_len, req32_wstrb;
  logic [3:0] req32_id, rsp32_id, awid32, bid32, arid32, rid32;
  logic [2:0] req32_prot, awsize32, arsize32, awprot32, arprot32;
  logic [31:0] req32_master_id, req32_attr, awmaster_id32, awattr32, armaster_id32, arattr32;
  logic [31:0] awaddr32, araddr32;
  logic [7:0] awlen32, arlen32;
  logic [1:0] awburst32, arburst32, bresp32, rresp32;
  logic [63:0] wdata32, rdata32;
  logic [7:0] wstrb32;
  logic awvalid32, awready32, wvalid32, wready32, wlast32, bvalid32, bready32;
  logic arvalid32, arready32, rvalid32, rready32, rlast32;
  logic rsp32_valid, rsp32_ready, busy32, proto32;
  assign awready32 = 1'b0; assign wready32 = 1'b0; assign bvalid32 = 1'b0;
  assign bid32 = '0; assign bresp32 = 2'b00; assign arready32 = 1'b0;
  assign rvalid32 = 1'b0; assign rid32 = '0; assign rdata32 = 64'd0;
  assign rresp32 = 2'b00; assign rlast32 = 1'b0;

  axi_master_bfm #(.ADDR_WIDTH(32), .DATA_WIDTH(DW), .ID_WIDTH(IW)) dut32 (
    .aclk, .aresetn,
    .req_valid(req32_valid), .req_ready(req32_ready), .req_write(req32_write),
    .req_addr(req32_addr), .req_size_bytes(req32_size), .req_len(req32_len),
    .req_wdata(req32_wdata), .req_wstrb(req32_wstrb), .req_id(req32_id),
    .req_prot(req32_prot), .req_master_id(req32_master_id), .req_attr(req32_attr),
    .rsp_valid(rsp32_valid), .rsp_ready(rsp32_ready), .rsp_rdata(rsp32_rdata),
    .rsp_resp(rsp32_resp), .rsp_id(rsp32_id),
    .awid(awid32), .awaddr(awaddr32), .awlen(awlen32), .awsize(awsize32),
    .awburst(awburst32), .awprot(awprot32), .awmaster_id(awmaster_id32),
    .awattr(awattr32), .awvalid(awvalid32), .awready(awready32),
    .wdata(wdata32), .wstrb(wstrb32), .wlast(wlast32), .wvalid(wvalid32), .wready(wready32),
    .bid(bid32), .bresp(bresp32), .bvalid(bvalid32), .bready(bready32),
    .arid(arid32), .araddr(araddr32), .arlen(arlen32), .arsize(arsize32),
    .arburst(arburst32), .arprot(arprot32), .armaster_id(armaster_id32),
    .arattr(arattr32), .arvalid(arvalid32), .arready(arready32),
    .rid(rid32), .rdata(rdata32), .rresp(rresp32), .rlast(rlast32),
    .rvalid(rvalid32), .rready(rready32), .busy(busy32), .protocol_error(proto32),
    .stale_read_ids('0), .stale_write_ids('0)
  );
  logic [1:0] rsp32_resp;

  // ------------------------- Slave model -------------------------
  int cfg_aw_delay = 0, cfg_w_delay = 0, cfg_b_delay = 0;
  int cfg_ar_delay = 0, cfg_r_delay = 0;
  logic [1:0] cfg_bresp = 2'b00, cfg_rresp = 2'b00;
  logic [3:0] cfg_bid_xor = 4'h0, cfg_rid_xor = 4'h0;
  logic cfg_rlast_bad = 1'b0;
  logic [63:0] read_value = 64'h0;

  logic aw_got, w_got, ar_got, b_active, r_active;
  int aw_cnt, w_cnt, b_cnt, ar_cnt, r_cnt;
  logic [63:0] cap_awaddr, cap_araddr, cap_wdata;
  logic [7:0] cap_awlen, cap_arlen, cap_wstrb;
  logic [2:0] cap_awsize, cap_arsize, cap_awprot, cap_arprot;
  logic [1:0] cap_awburst, cap_arburst;
  logic [3:0] cap_awid, cap_arid;
  logic [31:0] cap_awmaster, cap_awattr, cap_armaster, cap_arattr;
  logic cap_wlast;
  int mast_aw_hs, mast_w_hs, mast_ar_hs;
  int stab_errors = 0;

  // Stability checker for master VALID/payload while stalled.
  logic stall_aw, stall_w, stall_ar;
  logic [63:0] st_awaddr, st_araddr, st_wdata;
  logic [7:0] st_wstrb, st_awlen, st_arlen;
  logic [2:0] st_awsize, st_arsize;
  logic [1:0] st_awburst, st_arburst;
  logic [3:0] st_awid, st_arid;
  logic [31:0] st_awmaster, st_awattr, st_armaster, st_arattr;
  logic [2:0] st_awprot, st_arprot;
  logic st_wlast;

  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      aw_got <= 0; w_got <= 0; ar_got <= 0; b_active <= 0; r_active <= 0;
      aw_cnt <= 0; w_cnt <= 0; b_cnt <= 0; ar_cnt <= 0; r_cnt <= 0;
      awready <= 0; wready <= 0; bvalid <= 0; arready <= 0; rvalid <= 0;
      bid <= 0; bresp <= 0; rid <= 0; rdata <= 0; rresp <= 0; rlast <= 0;
      cap_awaddr <= 0; cap_araddr <= 0; cap_wdata <= 0; cap_awlen <= 0;
      cap_arlen <= 0; cap_wstrb <= 0; cap_awsize <= 0; cap_arsize <= 0;
      cap_awprot <= 0; cap_arprot <= 0; cap_awburst <= 0; cap_arburst <= 0;
      cap_awid <= 0; cap_arid <= 0; cap_awmaster <= 0; cap_awattr <= 0;
      cap_armaster <= 0; cap_arattr <= 0; cap_wlast <= 0;
      mast_aw_hs <= 0; mast_w_hs <= 0; mast_ar_hs <= 0;
    end else begin
      // -------- AW channel --------
      if (!aw_got && !b_active) begin
        if (awvalid) begin
          if (!awready) begin
            if (aw_cnt >= cfg_aw_delay) awready <= 1;
            else aw_cnt <= aw_cnt + 1;
          end
          if (awvalid && awready) begin
            cap_awaddr <= awaddr; cap_awlen <= awlen; cap_awsize <= awsize;
            cap_awburst <= awburst; cap_awprot <= awprot; cap_awid <= awid;
            cap_awmaster <= awmaster_id; cap_awattr <= awattr;
            aw_got <= 1; awready <= 0; aw_cnt <= 0; mast_aw_hs <= mast_aw_hs + 1;
          end
        end else begin
          awready <= 0; aw_cnt <= 0;
        end
      end else begin
        awready <= 0;
      end
      // -------- W channel --------
      if (!w_got && !b_active) begin
        if (wvalid) begin
          if (!wready) begin
            if (w_cnt >= cfg_w_delay) wready <= 1;
            else w_cnt <= w_cnt + 1;
          end
          if (wvalid && wready) begin
            cap_wdata <= wdata; cap_wstrb <= wstrb; cap_wlast <= wlast;
            w_got <= 1; wready <= 0; w_cnt <= 0; mast_w_hs <= mast_w_hs + 1;
          end
        end else begin
          wready <= 0; w_cnt <= 0;
        end
      end else begin
        wready <= 0;
      end
      // -------- B channel --------
      if (aw_got && w_got && !b_active && !bvalid) begin
        b_active <= 1;
        b_cnt <= cfg_b_delay;
      end
      if (b_active) begin
        if (b_cnt > 0) begin
          b_cnt <= b_cnt - 1;
        end else if (!bvalid) begin
          bvalid <= 1;
          bid <= cap_awid ^ cfg_bid_xor;
          bresp <= cfg_bresp;
        end
        if (bvalid && bready) begin
          bvalid <= 0; b_active <= 0; aw_got <= 0; w_got <= 0;
        end
      end
      // -------- AR channel --------
      if (!ar_got && !r_active) begin
        if (arvalid) begin
          if (!arready) begin
            if (ar_cnt >= cfg_ar_delay) arready <= 1;
            else ar_cnt <= ar_cnt + 1;
          end
          if (arvalid && arready) begin
            cap_araddr <= araddr; cap_arlen <= arlen; cap_arsize <= arsize;
            cap_arburst <= arburst; cap_arprot <= arprot; cap_arid <= arid;
            cap_armaster <= armaster_id; cap_arattr <= arattr;
            ar_got <= 1; arready <= 0; ar_cnt <= 0; mast_ar_hs <= mast_ar_hs + 1;
          end
        end else begin
          arready <= 0; ar_cnt <= 0;
        end
      end else begin
        arready <= 0;
      end
      // -------- R channel --------
      if (ar_got && !r_active && !rvalid) begin
        r_active <= 1;
        r_cnt <= cfg_r_delay;
      end
      if (r_active) begin
        if (r_cnt > 0) begin
          r_cnt <= r_cnt - 1;
        end else if (!rvalid) begin
          rvalid <= 1;
          rid <= cap_arid ^ cfg_rid_xor;
          rresp <= cfg_rresp;
          rdata <= read_value << (8 * cap_araddr[2:0]);
          rlast <= cfg_rlast_bad ? 1'b0 : 1'b1;
        end
        if (rvalid && rready) begin
          rvalid <= 0; r_active <= 0; ar_got <= 0;
        end
      end
    end
  end

  // Master channel stability monitor (while valid && !ready).
  always @(posedge aclk) begin
    if (!aresetn) begin
      stall_aw <= 0; stall_w <= 0; stall_ar <= 0;
    end else begin
      if (awvalid && !awready) begin
        if (stall_aw && (awaddr !== st_awaddr || awlen !== st_awlen ||
                         awsize !== st_awsize || awburst !== st_awburst ||
                         awprot !== st_awprot || awid !== st_awid ||
                         awmaster_id !== st_awmaster || awattr !== st_awattr)) begin
          stab_errors = stab_errors + 1;
          $display("AXI_MASTER_STABILITY_ERROR AW changed while stalled");
        end
        stall_aw <= 1; st_awaddr <= awaddr; st_awlen <= awlen; st_awsize <= awsize;
        st_awburst <= awburst; st_awprot <= awprot; st_awid <= awid;
        st_awprot <= awprot; st_awmaster <= awmaster_id; st_awattr <= awattr;
      end else stall_aw <= 0;
      if (wvalid && !wready) begin
        if (stall_w && (wdata !== st_wdata || wstrb !== st_wstrb || wlast !== st_wlast)) begin
          stab_errors = stab_errors + 1;
          $display("AXI_MASTER_STABILITY_ERROR W changed while stalled");
        end
        stall_w <= 1; st_wdata <= wdata; st_wstrb <= wstrb; st_wlast <= wlast;
      end else stall_w <= 0;
      if (arvalid && !arready) begin
        if (stall_ar && (araddr !== st_araddr || arlen !== st_arlen ||
                         arsize !== st_arsize || arburst !== st_arburst ||
                         arprot !== st_arprot || arid !== st_arid ||
                         armaster_id !== st_armaster || arattr !== st_arattr)) begin
          stab_errors = stab_errors + 1;
          $display("AXI_MASTER_STABILITY_ERROR AR changed while stalled");
        end
        stall_ar <= 1; st_araddr <= araddr; st_arlen <= arlen; st_arsize <= arsize;
        st_arburst <= arburst; st_arprot <= arprot; st_arid <= arid;
        st_arprot <= arprot; st_armaster <= armaster_id; st_arattr <= arattr;
      end else stall_ar <= 0;
    end
  end

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      $display("AXI_MASTER_TEST_ERROR: %s", msg);
    end
  endtask

  task automatic do_req(input bit wr, input logic [63:0] addr, input logic [3:0] size,
                        input logic [7:0] len, input logic [63:0] wd, input logic [7:0] ws,
                        input logic [3:0] id, input logic [2:0] prot,
                        input logic [31:0] mid, input logic [31:0] attr,
                        output logic [1:0] resp, output logic [63:0] rd,
                        output logic [3:0] rid_out);
    @(negedge aclk);
    req_write = wr; req_addr = addr; req_size = size; req_len = len;
    req_wdata = wd; req_wstrb = ws; req_id = id; req_prot = prot;
    req_master_id = mid; req_attr = attr; req_valid = 1'b1;
    do @(posedge aclk); while (!(req_valid && req_ready));
    @(negedge aclk);
    req_valid = 1'b0;
    while (!rsp_valid) @(negedge aclk);
    resp = rsp_resp; rd = rsp_rdata; rid_out = rsp_id;
    rsp_ready = 1'b1;
    @(posedge aclk);
    @(negedge aclk);
    rsp_ready = 1'b0;
  endtask

  logic [1:0] resp;
  logic [63:0] rd;
  logic [3:0] rid_out;

  initial begin
    req_valid = 0; req_write = 0; req_addr = 0; req_size = 4'd4; req_len = 0;
    req_wdata = 0; req_wstrb = 0; req_id = 0; req_prot = 0; req_master_id = 0; req_attr = 0;
    rsp_ready = 0;
    req32_valid = 0; req32_write = 0; req32_addr = 0; req32_size = 4'd4; req32_len = 0;
    req32_wdata = 0; req32_wstrb = 0; req32_id = 0; req32_prot = 0;
    req32_master_id = 0; req32_attr = 0; rsp32_ready = 0;
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);

    // 1. Single 8-byte write/read.
    read_value = 64'h1122_3344_5566_7788;
    do_req(1, 64'h0000_0000_0000_0020, 4'd8, 8'd0, 64'h0123_4567_89ab_cdef, 8'hff,
           4'h1, 3'b011, 32'h1234, 32'habcd, resp, rd, rid_out);
    check(resp == 2'b00, "single 8B write resp");
    check(cap_wdata == 64'h0123_4567_89ab_cdef && cap_wstrb == 8'hff, "single 8B WDATA/WSTRB");
    do_req(0, 64'h0000_0000_0000_0020, 4'd8, 8'd0, 64'h0, 8'h0,
           4'h2, 3'b011, 32'h1234, 32'habcd, resp, rd, rid_out);
    check(resp == 2'b00 && rd == 64'h1122_3344_5566_7788, "single 8B read data");
    check(cap_awaddr == 64'h20 && cap_araddr == 64'h20, "single addr width");

    // 2. Narrow transfers every lane (1/2/4/8 bytes).
    for (int sz = 1; sz <= 8; sz = sz * 2) begin
      for (int lane = 0; lane < 8; lane += sz) begin
        logic [63:0] val;
        logic [7:0] lm;
        val = {32'h0, 8'(sz), 8'(lane), 8'h5a, 8'hc3};
        val = val & ((sz == 8) ? 64'hffff_ffff_ffff_ffff : ((64'd1 << (8*sz)) - 64'd1));
        lm = ((sz == 8) ? 8'hff : (((8'd1 << sz) - 8'd1) << lane));
        read_value = val;
        do_req(1, 64'h100 + lane, 4'(sz), 8'd0, val, lm, 4'h3, 3'b011, 32'h0, 32'h0,
               resp, rd, rid_out);
        check(resp == 2'b00, $sformatf("narrow W sz=%0d lane=%0d resp", sz, lane));
        check(cap_wdata == (val << (8 * lane)) && cap_wstrb == lm,
              $sformatf("narrow W sz=%0d lane=%0d data/strb", sz, lane));
        do_req(0, 64'h100 + lane, 4'(sz), 8'd0, 64'h0, 8'h0, 4'h4, 3'b011, 32'h0, 32'h0,
               resp, rd, rid_out);
        check(resp == 2'b00 && rd == val,
              $sformatf("narrow R sz=%0d lane=%0d got=0x%0h exp=0x%0h", sz, lane, rd, val));
      end
    end

    // 3. Channel delays/backpressure (independent AW/W/AR and B/R latency).
    cfg_aw_delay = 3; cfg_w_delay = 5; cfg_b_delay = 4;
    cfg_ar_delay = 2; cfg_r_delay = 3;
    do_req(1, 64'h200, 4'd4, 8'd0, 64'hdead_beef, 8'h0f, 4'h5, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b00 && cap_wdata == (64'hdead_beef << (8*0)), "delayed write");
    read_value = 64'hcafe_babe;
    do_req(0, 64'h204, 4'd4, 8'd0, 64'h0, 8'h0, 4'h6, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b00 && rd == 64'hcafe_babe, "delayed read");
    cfg_aw_delay = 0; cfg_w_delay = 0; cfg_b_delay = 0; cfg_ar_delay = 0; cfg_r_delay = 0;

    // 4. SLVERR / DECERR propagation.
    cfg_bresp = 2'b10; cfg_rresp = 2'b11;
    do_req(1, 64'h300, 4'd4, 8'd0, 64'h1, 8'h0f, 4'h7, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b10, "B SLVERR propagation");
    do_req(0, 64'h300, 4'd4, 8'd0, 64'h0, 8'h0, 4'h8, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b11, "R DECERR propagation");
    cfg_bresp = 2'b00; cfg_rresp = 2'b00;

    // 5. ID mismatch / RLAST mismatch -> explicit SLVERR + protocol_error.
    cfg_bid_xor = 4'h1;
    do_req(1, 64'h400, 4'd4, 8'd0, 64'h55, 8'h0f, 4'h9, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b10 && rid_out == 4'h8, "BID mismatch rejected");
    check(protocol_error == 1'b1, "BID mismatch protocol_error set");
    cfg_bid_xor = 4'h0;
    // Reset protocol_error by toggling reset; also exercises reset idle.
    @(negedge aclk); aresetn = 0;
    repeat (2) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    cfg_rlast_bad = 1'b1;
    do_req(0, 64'h400, 4'd4, 8'd0, 64'h0, 8'h0, 4'ha, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b10 && protocol_error == 1'b1, "RLAST mismatch rejected");
    cfg_rlast_bad = 1'b0;

    // 6. Local request rejection (invalid size/len/WSTRB) no AXI handshake.
    begin
      int aw0, w0, ar0;
      aw0 = mast_aw_hs; w0 = mast_w_hs; ar0 = mast_ar_hs;
      do_req(1, 64'h500, 4'd3, 8'd0, 64'h0, 8'h0f, 4'hb, 3'b011, 32'h0, 32'h0,
             resp, rd, rid_out);
      check(resp == 2'b10, "invalid size -> SLVERR");
      do_req(1, 64'h500, 4'd4, 8'd1, 64'h0, 8'h0f, 4'hb, 3'b011, 32'h0, 32'h0,
             resp, rd, rid_out);
      check(resp == 2'b10, "unsupported len -> SLVERR");
      do_req(1, 64'h500, 4'd4, 8'd0, 64'h0, 8'h10, 4'hb, 3'b011, 32'h0, 32'h0,
             resp, rd, rid_out);
      check(resp == 2'b10, "illegal wstrb -> SLVERR");
      do_req(1, 64'h502, 4'd4, 8'd0, 64'h0, 8'h0f, 4'hb, 3'b011, 32'h0, 32'h0,
             resp, rd, rid_out);
      check(resp == 2'b11, "unaligned -> DECERR");
      check(mast_aw_hs == aw0 && mast_w_hs == w0 && mast_ar_hs == ar0,
            "local rejects cause no AXI handshake");
    end

    // 7. 64-bit boundaries and overflow.
    read_value = 64'h1234_5678_9abc_def0;
    begin
      logic [63:0] bnd_a [0:2];
      logic [3:0] bnd_s [0:2];
      bnd_a[0] = 64'h0000_0000_ffff_fffc; bnd_s[0] = 4'd4;
      bnd_a[1] = 64'h0000_0001_0000_0000; bnd_s[1] = 4'd4;
      bnd_a[2] = 64'hffff_ffff_ffff_fff8; bnd_s[2] = 4'd8;
      read_value = 64'h1234_5678_9abc_def0;
      for (int i = 0; i < 3; i++) begin
        logic [63:0] expv;
        expv = (bnd_s[i] == 4'd8) ? read_value : (read_value & 64'hffff_ffff);
        do_req(0, bnd_a[i], bnd_s[i], 8'd0, 64'h0, 8'h0, 4'hc, 3'b011, 32'h0, 32'h0,
               resp, rd, rid_out);
        check(resp == 2'b00 && cap_araddr == bnd_a[i] && rd == expv,
              $sformatf("64-bit boundary 0x%016x preserved", bnd_a[i]));
      end
    end
    do_req(1, 64'hffff_ffff_ffff_fffc, 4'd8, 8'd0, 64'h0, 8'hff, 4'hd, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b11, "64-bit addr+size overflow rejected");

    // 8. 32-bit BFM rejects high nonzero address without truncation/truncated pins.
    @(negedge aclk);
    req32_write = 0; req32_addr = 64'h0000_0001_0000_0000; req32_size = 4'd4;
    req32_len = 0; req32_wdata = 0; req32_wstrb = 0; req32_id = 4'h1;
    req32_prot = 3'b011; req32_master_id = 0; req32_attr = 0; req32_valid = 1;
    do @(posedge aclk); while (!(req32_valid && req32_ready));
    @(negedge aclk); req32_valid = 0;
    while (!rsp32_valid) @(negedge aclk);
    check(rsp32_resp == 2'b11, "32-bit high address rejected DECERR");
    check(awvalid32 == 0 && arvalid32 == 0, "32-bit high address no AXI VALID");
    rsp32_ready = 1; @(posedge aclk); @(negedge aclk); rsp32_ready = 0;

    // 9. Reset in flight: start write, accept AW/W, assert reset before B.
    cfg_b_delay = 10;
    @(negedge aclk);
    req_write = 1; req_addr = 64'h600; req_size = 4'd4; req_len = 0;
    req_wdata = 64'hbeef; req_wstrb = 8'h0f; req_id = 4'he; req_prot = 3'b011;
    req_master_id = 0; req_attr = 0; req_valid = 1;
    do @(posedge aclk); while (!(req_valid && req_ready));
    @(negedge aclk); req_valid = 0;
    wait (awvalid || wvalid);
    repeat (2) @(posedge aclk);
    @(negedge aclk); aresetn = 0;
    #1;
    check(awvalid == 0 && wvalid == 0 && arvalid == 0 && bready == 0 && rready == 0,
          "reset clears AXI VALID/READY outputs");
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    cfg_b_delay = 0;
    repeat (2) @(posedge aclk);
    do_req(1, 64'h604, 4'd4, 8'd0, 64'h1234, 8'hf0, 4'hf, 3'b011, 32'h0, 32'h0,
           resp, rd, rid_out);
    check(resp == 2'b00 && cap_awaddr == 64'h604, "post-reset transaction succeeds");

    check(stab_errors == 0, $sformatf("payload stability errors=%0d", stab_errors));
    if (errors == 0)
      $display("AXI_MASTER_TEST: PASS (single/narrow/delay/error/id/reset/32/64)");
    else
      $display("AXI_MASTER_TEST: FAIL errors=%0d", errors);
    $finish;
  end

  initial begin
    #1000000ns;
    $fatal(1, "AXI_MASTER_TEST watchdog timeout");
  end
endmodule
