/*
 * axi_soc_tb.sv - AXI-10 qemu_soc integration test with real QEMU guest.
 * Reuses the sprint-2 native AXI bidirectional DUT/guest to prove:
 *   QEMU M_AXI -> qemu_soc.m_* -> DUT AXI slave -> DUT AXI master ->
 *   qemu_soc.s_* -> qemu_axi_slave/backend -> async Reverse DPI -> QEMU RAM;
 *   DUT irq -> qemu_soc.irq -> DPI -> QEMU GIC path (monitored via irq_level).
 */
`timescale 1ns/1ps
module axi_soc_tb;
  logic aclk = 1'b0, aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int IDW = 4;

  logic [IDW-1:0] f_awid, f_bid, f_arid, f_rid;
  logic [31:0] f_awaddr, f_araddr, f_awmaster_id, f_awattr, f_armaster_id, f_arattr;
  logic [7:0] f_awlen, f_arlen;
  logic [2:0] f_awsize, f_arsize, f_awprot, f_arprot;
  logic [1:0] f_awburst, f_arburst, f_bresp, f_rresp;
  logic f_awvalid, f_awready, f_wvalid, f_wready, f_wlast, f_bvalid, f_bready;
  logic f_arvalid, f_arready, f_rvalid, f_rready, f_rlast;
  logic [63:0] f_wdata, f_rdata;
  logic [7:0] f_wstrb;

  logic [IDW-1:0] r_awid, r_bid, r_arid, r_rid;
  logic [63:0] r_awaddr, r_araddr;
  logic [7:0] r_awlen, r_arlen;
  logic [2:0] r_awsize, r_arsize, r_awprot, r_arprot;
  logic [1:0] r_awburst, r_arburst, r_bresp, r_rresp;
  logic [31:0] r_awmaster_id, r_awattr, r_armaster_id, r_arattr;
  logic r_awvalid, r_awready, r_wvalid, r_wready, r_wlast, r_bvalid, r_bready;
  logic r_arvalid, r_arready, r_rvalid, r_rready, r_rlast;
  logic [63:0] r_wdata, r_rdata;
  logic [7:0] r_wstrb;

  logic enable, finished, busy, dut_irq, irq_level;
  logic [31:0] finish_code, txn_count, error_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic [31:0] stale_response_count;
  logic slave_fault;
  logic [31:0] slv_wd, slv_rd, slv_brq, slv_pec;
  logic [31:0] dut_result, dut_rev_reads;

  qemu_soc #(
    .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .M_ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .M_ADDR_BASE(64'h0),
    .M_ADD_BASE_TO_BFM(1'b0), .M_DEBUG_HANDLE(1'b1),
    .M_DEBUG_BASE(64'hF000), .S_MMIO_ENABLE(1'b0),
    .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0)
  ) soc (
    .aclk(aclk), .aresetn(aresetn), .enable(enable),
    .m_awid(f_awid), .m_awaddr(f_awaddr), .m_awlen(f_awlen), .m_awsize(f_awsize),
    .m_awburst(f_awburst), .m_awprot(f_awprot), .m_awmaster_id(f_awmaster_id),
    .m_awattr(f_awattr), .m_awvalid(f_awvalid), .m_awready(f_awready),
    .m_wdata(f_wdata), .m_wstrb(f_wstrb), .m_wlast(f_wlast), .m_wvalid(f_wvalid),
    .m_wready(f_wready),
    .m_bid(f_bid), .m_bresp(f_bresp), .m_bvalid(f_bvalid), .m_bready(f_bready),
    .m_arid(f_arid), .m_araddr(f_araddr), .m_arlen(f_arlen), .m_arsize(f_arsize),
    .m_arburst(f_arburst), .m_arprot(f_arprot), .m_armaster_id(f_armaster_id),
    .m_arattr(f_arattr), .m_arvalid(f_arvalid), .m_arready(f_arready),
    .m_rid(f_rid), .m_rdata(f_rdata), .m_rresp(f_rresp), .m_rlast(f_rlast),
    .m_rvalid(f_rvalid), .m_rready(f_rready),
    .s_awid(r_awid), .s_awaddr(r_awaddr), .s_awlen(r_awlen), .s_awsize(r_awsize),
    .s_awburst(r_awburst), .s_awprot(r_awprot), .s_awmaster_id(r_awmaster_id),
    .s_awattr(r_awattr), .s_awvalid(r_awvalid), .s_awready(r_awready),
    .s_wdata(r_wdata), .s_wstrb(r_wstrb), .s_wlast(r_wlast), .s_wvalid(r_wvalid),
    .s_wready(r_wready),
    .s_bid(r_bid), .s_bresp(r_bresp), .s_bvalid(r_bvalid), .s_bready(r_bready),
    .s_arid(r_arid), .s_araddr(r_araddr), .s_arlen(r_arlen), .s_arsize(r_arsize),
    .s_arburst(r_arburst), .s_arprot(r_arprot), .s_armaster_id(r_armaster_id),
    .s_arattr(r_arattr), .s_arvalid(s_arvalid_g), .s_arready(s_arready_g),
    .s_rid(r_rid), .s_rdata(r_rdata), .s_rresp(r_rresp), .s_rlast(r_rlast),
    .s_rvalid(r_rvalid), .s_rready(r_rready),
    .irq(dut_irq), .irq_level(irq_level),
    .finished(finished), .finish_code(finish_code),
    .txn_count(txn_count), .error_count(error_count),
    .master_session_fault(master_session_fault),
    .master_bridge_inflight(master_bridge_inflight),
    .master_reply_pending(master_reply_pending),
    .stale_response_count(stale_response_count),
    .slave_fault(slave_fault),
    .write_done_count(slv_wd), .read_done_count(slv_rd),
    .backend_req_count(slv_brq), .slave_protocol_error_count(slv_pec)
  );

  axi_bidir_dut #(.DESC_ADDR(64'h0000_0000_4000_0000), .ID_WIDTH(IDW)) dut (
    .aclk(aclk), .aresetn(aresetn),
    .awid(f_awid), .awaddr(f_awaddr), .awlen(f_awlen), .awsize(f_awsize),
    .awburst(f_awburst), .awprot(f_awprot), .awmaster_id(f_awmaster_id),
    .awattr(f_awattr), .awvalid(f_awvalid), .awready(f_awready),
    .wdata(f_wdata), .wstrb(f_wstrb), .wlast(f_wlast), .wvalid(f_wvalid), .wready(f_wready),
    .bid(f_bid), .bresp(f_bresp), .bvalid(f_bvalid), .bready(f_bready),
    .arid(f_arid), .araddr(f_araddr), .arlen(f_arlen), .arsize(f_arsize),
    .arburst(f_arburst), .arprot(f_arprot), .armaster_id(f_armaster_id),
    .arattr(f_arattr), .arvalid(f_arvalid), .arready(f_arready),
    .rid(f_rid), .rdata(f_rdata), .rresp(f_rresp), .rlast(f_rlast),
    .rvalid(f_rvalid), .rready(f_rready),
    .rev_arid(r_arid), .rev_araddr(r_araddr), .rev_arlen(r_arlen),
    .rev_arsize(r_arsize), .rev_arburst(r_arburst), .rev_arprot(r_arprot),
    .rev_armaster_id(r_armaster_id), .rev_arattr(r_arattr),
    .rev_arvalid(r_arvalid), .rev_arready(r_arready),
    .rev_rid(r_rid), .rev_rdata(r_rdata), .rev_rresp(r_rresp),
    .rev_rlast(r_rlast), .rev_rvalid(r_rvalid), .rev_rready(r_rready),
    .irq(dut_irq), .result_value(dut_result), .reverse_read_count(dut_rev_reads)
  );

  logic [IDW-1:0] unused_awid = '0, unused_arid = '0, unused_bid = '0, unused_rid = '0;
  logic [63:0] unused_awaddr = '0, unused_araddr = '0, unused_wdata = '0;
  logic [7:0] unused_awlen = '0, unused_arlen = '0, unused_wstrb = '0;
  logic [2:0] unused_awsize = '0, unused_arsize = '0;
  logic [1:0] unused_awburst = '0, unused_arburst = '0;
  logic [31:0] unused_awmid = '0, unused_awattr = '0, unused_armid = '0, unused_arattr = '0;

  longint unsigned cycles;
  int f_aw_hs, f_w_hs, f_b_hs, f_ar_hs, f_r_hs;
  int r_aw_hs, r_w_hs, r_b_hs, r_ar_hs, r_r_hs;
  int irq_rises, irq_falls;
  logic last_irq;

  /* Optional in-flight barrier gate: hold DUT reverse AR before handoff to
   * qemu_soc until the release file exists.  Default (no plusarg) is open. */
  logic gate_open = 1'b0;
  logic s_arvalid_g;
  logic s_arready_g;
  string gate_file;
  integer gate_fd;
  assign s_arvalid_g = r_arvalid && gate_open;
  assign r_arready = s_arready_g && gate_open;
  initial begin
    gate_file = "";
    void'($value$plusargs("INFLIGHT_GATE=%s", gate_file));
    if (gate_file == "") begin
      gate_open = 1'b1;
    end else begin
      gate_fd = 0;
      while (gate_fd == 0) begin
        gate_fd = $fopen(gate_file, "r");
        if (gate_fd == 0) #1us;
      end
      $fclose(gate_fd);
      gate_open = 1'b1;
    end
  end
  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      cycles <= 0; f_aw_hs <= 0; f_w_hs <= 0; f_b_hs <= 0; f_ar_hs <= 0; f_r_hs <= 0;
      r_aw_hs <= 0; r_w_hs <= 0; r_b_hs <= 0; r_ar_hs <= 0; r_r_hs <= 0;
      irq_rises <= 0; irq_falls <= 0; last_irq <= 0;
    end else begin
      cycles <= cycles + 1;
      if (f_awvalid && f_awready) f_aw_hs <= f_aw_hs + 1;
      if (f_wvalid && f_wready) f_w_hs <= f_w_hs + 1;
      if (f_bvalid && f_bready) f_b_hs <= f_b_hs + 1;
      if (f_arvalid && f_arready) f_ar_hs <= f_ar_hs + 1;
      if (f_rvalid && f_rready) f_r_hs <= f_r_hs + 1;
      if (r_awvalid && r_awready) r_aw_hs <= r_aw_hs + 1;
      if (r_wvalid && r_wready) r_w_hs <= r_w_hs + 1;
      if (r_bvalid && r_bready) r_b_hs <= r_b_hs + 1;
      if (r_arvalid && r_arready) r_ar_hs <= r_ar_hs + 1;
      if (r_rvalid && r_rready) r_r_hs <= r_r_hs + 1;
      if (irq_level !== last_irq) begin
        last_irq <= irq_level;
        if (irq_level) irq_rises <= irq_rises + 1;
        else irq_falls <= irq_falls + 1;
      end
    end
  end

  int errors = 0;
  logic [31:0] expect_result = 32'h8888_8888;
  int hold_cycles = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_SOC_ERROR: %s", msg); end
  endtask

  initial begin
    string shm_path;
    int b_f_b, b_f_ar, b_f_r, b_r_ar, b_r_r, b_irq_rises, b_irq_falls;
    longint unsigned b_cycles;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    void'($value$plusargs("EXPECT_RESULT=%h", expect_result));
    void'($value$plusargs("HOLD_CYCLES=%d", hold_cycles));
    enable = 0;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1;
    $display("AXI_SOC_READY");
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    if (gate_file != "") begin
      wait (r_arvalid === 1'b1);
      repeat (2) @(posedge aclk);
      check(finished === 1'b0 && f_b_hs == 0 && f_ar_hs == 0 && f_r_hs == 0 &&
            r_ar_hs == 0 && r_r_hs == 0 && irq_falls == 0 && dut_rev_reads == 0 &&
            master_bridge_inflight === 1'b1,
            "in-flight barrier reached before any completion");
      b_f_b = f_b_hs; b_f_ar = f_ar_hs; b_f_r = f_r_hs;
      b_r_ar = r_ar_hs; b_r_r = r_r_hs;
      b_irq_rises = irq_rises; b_irq_falls = irq_falls;
      b_cycles = cycles;
      $display("AXI_SOC_INFLIGHT_READY cycles=%0d fwd_aw=%0d fwd_w=%0d fwd_b=%0d fwd_ar=%0d fwd_r=%0d rev_ar=%0d rev_r=%0d irq_rises=%0d irq_falls=%0d backend=%0d bridge_inflight=%0d reply_pending=%0d result=0x%08x finished=%0d",
               cycles, f_aw_hs, f_w_hs, f_b_hs, f_ar_hs, f_r_hs,
               r_ar_hs, r_r_hs, irq_rises, irq_falls, slv_brq,
               master_bridge_inflight, master_reply_pending, dut_result, finished);
      $display("AXI_SOC_BARRIER_WAIT cycles=%0d", cycles);
      wait (gate_open === 1'b1);
      @(posedge aclk);
      $display("AXI_SOC_INFLIGHT_RELEASED cycles=%0d", cycles);
    end
    wait (finished === 1'b1);
    repeat (8) @(posedge aclk);
    check(f_aw_hs == 1 && f_w_hs == 1 && f_b_hs == 1, "forward START write/B count");
    check(f_ar_hs == 1 && f_r_hs == 1, "forward result read count");
    check(r_ar_hs == 1 && r_r_hs == 1, "reverse descriptor read count");
    check(dut_result == expect_result,
          $sformatf("DUT result got=0x%08x expect=0x%08x", dut_result, expect_result));
    check(dut_rev_reads == 1 && slv_brq == 1 && slv_rd == 1 && slv_wd == 0,
          "reverse backend/read counts");
    check(irq_rises >= 1 && irq_falls >= 1, "qemu_soc IRQ level rise/fall");
    check(!slave_fault && !master_session_fault && stale_response_count == 0,
          "no faults/stale");
    check(cycles > 0, "SV clock advancing");
    if (gate_file != "") begin
      check(f_b_hs > b_f_b && f_ar_hs > b_f_ar && f_r_hs > b_f_r &&
            r_ar_hs > b_r_ar && r_r_hs > b_r_r && irq_falls > b_irq_falls &&
            dut_result == expect_result,
            "post-barrier new forward completion, reverse handshakes, IRQ and result");
      $display("AXI_SOC_BARRIER_DELTA cycles=%0d barrier_cycles=%0d d_fwd_b=%0d d_fwd_ar=%0d d_fwd_r=%0d d_rev_ar=%0d d_rev_r=%0d d_irq_rises=%0d d_irq_falls=%0d result=0x%08x",
               cycles, b_cycles, f_b_hs - b_f_b, f_ar_hs - b_f_ar, f_r_hs - b_f_r,
               r_ar_hs - b_r_ar, r_r_hs - b_r_r, irq_rises - b_irq_rises,
               irq_falls - b_irq_falls, dut_result);
    end
    if (errors == 0)
      $display("AXI_SOC_TEST: PASS cycles=%0d fwd_aw=%0d fwd_w=%0d fwd_b=%0d fwd_ar=%0d fwd_r=%0d rev_ar=%0d rev_r=%0d irq_rises=%0d irq_falls=%0d backend=%0d result=0x%08x",
               cycles, f_aw_hs, f_w_hs, f_b_hs, f_ar_hs, f_r_hs, r_ar_hs, r_r_hs,
               irq_rises, irq_falls, slv_brq, dut_result);
    else
      $display("AXI_SOC_TEST: FAIL errors=%0d", errors);
    if (hold_cycles > 0) begin
      $display("AXI_SOC_HOLD_START cycles=%0d", hold_cycles);
      repeat (hold_cycles) @(posedge aclk);
    end
    $finish;
  end
  initial begin
    wait (enable === 1'b1);
    #200ms;
    $fatal(1, "AXI_SOC_TEST watchdog timeout");
  end
endmodule
