/*
 * axi_platform_multi_dut_tb.sv - standard qemu_soc + qemu_soc_if DUT adapter.
 * DUT_KIND=0: sim/tests/axi_bidir_dut.sv (SoC/reference CSR+reverse-read DUT)
 * DUT_KIND=1: examples/bidirectional_axi/rtl/bidir_axi_dma.sv (native DMA)
 * Only the DUT generate branch/wiring changes between DUTs; qemu_soc config,
 * clock/reset/IRQ/status contract and generated platform config are shared.
 * Uses generated hdvsoc_platform_config.svh/hdvsoc_address_map.svh selected by
 * the launcher's --config (default or second profile).
 */
`timescale 1ns/1ps
`include "cosim_dpi.svh"
`include "hdvsoc_address_map.svh"
`include "hdvsoc_platform_config.svh"
module axi_platform_multi_dut_tb #(
  parameter int DUT_KIND = 0
);
  localparam int IDW = HDVSOC_AXI_ID_BITS;
  localparam int IRQ_LINES = HDVSOC_IRQ_COUNT;
  localparam int M_AW = HDVSOC_AXI_M_ADDR_BITS;
  localparam int S_AW = HDVSOC_AXI_S_ADDR_BITS;
  localparam int DW = HDVSOC_AXI_DATA_BITS;

  logic aclk = 1'b0;
  always #2 aclk = ~aclk;
  logic aresetn = 1'b0;
  logic enable = 1'b0;

  qemu_soc_if #(.M_ADDR_WIDTH(M_AW), .S_ADDR_WIDTH(S_AW),
                .DATA_WIDTH(DW), .ID_WIDTH(IDW), .IRQ_LINES(IRQ_LINES))
    bus (.aclk(aclk), .aresetn(aresetn));
  assign bus.enable = enable;

  logic finished;
  logic [31:0] finish_code, txn_count, error_count, stale_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic slave_fault;
  logic [31:0] wd_count, rd_count, backend_count, pe_count;

  qemu_soc #(
    .M_ADDR_WIDTH(M_AW), .S_ADDR_WIDTH(S_AW), .DATA_WIDTH(DW), .ID_WIDTH(IDW),
    .M_ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .M_ADDR_BASE(64'h0),
    .M_ADD_BASE_TO_BFM(1'b0), .M_DEBUG_HANDLE(1'b1),
    .M_DEBUG_BASE(HDVSOC_DEBUG_BASE_OFFSET),
    .S_MMIO_ENABLE(1'b0), .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0),
    .IRQ_LINES(IRQ_LINES), .IRQ_SIGNAL_BASE(HDVSOC_IRQ_SIGNAL_BASE)
  ) soc (
    .aclk, .aresetn, .enable,
    .m_awid(bus.m_awid), .m_awaddr(bus.m_awaddr), .m_awlen(bus.m_awlen),
    .m_awsize(bus.m_awsize), .m_awburst(bus.m_awburst), .m_awprot(bus.m_awprot),
    .m_awmaster_id(bus.m_awmaster_id), .m_awattr(bus.m_awattr),
    .m_awvalid(bus.m_awvalid), .m_awready(bus.m_awready),
    .m_wdata(bus.m_wdata), .m_wstrb(bus.m_wstrb), .m_wlast(bus.m_wlast),
    .m_wvalid(bus.m_wvalid), .m_wready(bus.m_wready),
    .m_bid(bus.m_bid), .m_bresp(bus.m_bresp), .m_bvalid(bus.m_bvalid),
    .m_bready(bus.m_bready),
    .m_arid(bus.m_arid), .m_araddr(bus.m_araddr), .m_arlen(bus.m_arlen),
    .m_arsize(bus.m_arsize), .m_arburst(bus.m_arburst), .m_arprot(bus.m_arprot),
    .m_armaster_id(bus.m_armaster_id), .m_arattr(bus.m_arattr),
    .m_arvalid(bus.m_arvalid), .m_arready(bus.m_arready),
    .m_rid(bus.m_rid), .m_rdata(bus.m_rdata), .m_rresp(bus.m_rresp),
    .m_rlast(bus.m_rlast), .m_rvalid(bus.m_rvalid), .m_rready(bus.m_rready),
    .s_awid(bus.s_awid), .s_awaddr(bus.s_awaddr), .s_awlen(bus.s_awlen),
    .s_awsize(bus.s_awsize), .s_awburst(bus.s_awburst), .s_awprot(bus.s_awprot),
    .s_awmaster_id(bus.s_awmaster_id), .s_awattr(bus.s_awattr),
    .s_awvalid(bus.s_awvalid), .s_awready(bus.s_awready),
    .s_wdata(bus.s_wdata), .s_wstrb(bus.s_wstrb), .s_wlast(bus.s_wlast),
    .s_wvalid(bus.s_wvalid), .s_wready(bus.s_wready),
    .s_bid(bus.s_bid), .s_bresp(bus.s_bresp), .s_bvalid(bus.s_bvalid),
    .s_bready(bus.s_bready),
    .s_arid(bus.s_arid), .s_araddr(bus.s_araddr), .s_arlen(bus.s_arlen),
    .s_arsize(bus.s_arsize), .s_arburst(bus.s_arburst), .s_arprot(bus.s_arprot),
    .s_armaster_id(bus.s_armaster_id), .s_arattr(bus.s_arattr),
    .s_arvalid(bus.s_arvalid), .s_arready(bus.s_arready),
    .s_rid(bus.s_rid), .s_rdata(bus.s_rdata), .s_rresp(bus.s_rresp),
    .s_rlast(bus.s_rlast), .s_rvalid(bus.s_rvalid), .s_rready(bus.s_rready),
    .irq(bus.irq), .irq_level(bus.irq_level),
    .finished, .finish_code, .txn_count, .error_count,
    .master_session_fault, .master_bridge_inflight, .master_reply_pending,
    .stale_response_count(stale_count), .slave_fault,
    .write_done_count(wd_count), .read_done_count(rd_count),
    .backend_req_count(backend_count), .slave_protocol_error_count(pe_count)
  );

  logic dut_irq0;
  logic [IRQ_LINES-1:0] irq_driver;
  assign bus.irq = irq_driver;
  generate
    if (IRQ_LINES > 1) begin : g_irq_lo
      assign irq_driver = {{(IRQ_LINES-1){1'b0}}, dut_irq0};
    end else begin : g_irq_one
      assign irq_driver = dut_irq0;
    end
  endgenerate

  // Shared DUT observation signals (default values overridden per DUT).
  logic [31:0] dut_result, dut_last_len, dut_scratch, dut_pec, dut_rd_count;
  logic dut_done, dut_error, dut_busy;

  generate
    if (DUT_KIND == 0) begin : g_soc_dut
      // SoC/reference DUT: forward CSR slave + reverse single-read master.
      axi_bidir_dut #(.DESC_ADDR(HDVSOC_RAM_BASE), .ID_WIDTH(IDW)) u_dut (
        .aclk, .aresetn,
        .awid(bus.m_awid), .awaddr(bus.m_awaddr), .awlen(bus.m_awlen),
        .awsize(bus.m_awsize), .awburst(bus.m_awburst), .awprot(bus.m_awprot),
        .awmaster_id(bus.m_awmaster_id), .awattr(bus.m_awattr),
        .awvalid(bus.m_awvalid), .awready(bus.m_awready),
        .wdata(bus.m_wdata), .wstrb(bus.m_wstrb), .wlast(bus.m_wlast),
        .wvalid(bus.m_wvalid), .wready(bus.m_wready),
        .bid(bus.m_bid), .bresp(bus.m_bresp), .bvalid(bus.m_bvalid), .bready(bus.m_bready),
        .arid(bus.m_arid), .araddr(bus.m_araddr), .arlen(bus.m_arlen),
        .arsize(bus.m_arsize), .arburst(bus.m_arburst), .arprot(bus.m_arprot),
        .armaster_id(bus.m_armaster_id), .arattr(bus.m_arattr),
        .arvalid(bus.m_arvalid), .arready(bus.m_arready),
        .rid(bus.m_rid), .rdata(bus.m_rdata), .rresp(bus.m_rresp),
        .rlast(bus.m_rlast), .rvalid(bus.m_rvalid), .rready(bus.m_rready),
        .rev_arid(bus.s_arid), .rev_araddr(bus.s_araddr), .rev_arlen(bus.s_arlen),
        .rev_arsize(bus.s_arsize), .rev_arburst(bus.s_arburst),
        .rev_arprot(bus.s_arprot), .rev_armaster_id(bus.s_armaster_id),
        .rev_arattr(bus.s_arattr), .rev_arvalid(bus.s_arvalid),
        .rev_arready(bus.s_arready),
        .rev_rid(bus.s_rid), .rev_rdata(bus.s_rdata), .rev_rresp(bus.s_rresp),
        .rev_rlast(bus.s_rlast), .rev_rvalid(bus.s_rvalid),
        .rev_rready(bus.s_rready),
        .irq(dut_irq0), .result_value(dut_result), .reverse_read_count(dut_rd_count)
      );
      assign dut_done = 1'b1; assign dut_error = 1'b0; assign dut_busy = 1'b0;
      assign dut_last_len = 32'd0; assign dut_scratch = 32'd0; assign dut_pec = 32'd0;
      assign bus.s_awid = '0; assign bus.s_awaddr = '0; assign bus.s_awlen = '0;
      assign bus.s_awsize = '0; assign bus.s_awburst = 2'b01; assign bus.s_awprot = '0;
      assign bus.s_awmaster_id = '0; assign bus.s_awattr = '0; assign bus.s_awvalid = 1'b0;
      assign bus.s_wdata = '0; assign bus.s_wstrb = '0; assign bus.s_wlast = 1'b0;
      assign bus.s_wvalid = 1'b0; assign bus.s_bready = 1'b0;
    end else begin : g_dma_dut
      // Native AXI DMA DUT: same interface bundle, different DUT wiring only.
      bidir_axi_dma #(.ID_WIDTH(IDW)) u_dma (
        .aclk, .aresetn,
        .awid(bus.m_awid), .awaddr(bus.m_awaddr), .awlen(bus.m_awlen),
        .awsize(bus.m_awsize), .awburst(bus.m_awburst), .awprot(bus.m_awprot),
        .awmaster_id(bus.m_awmaster_id), .awattr(bus.m_awattr),
        .awvalid(bus.m_awvalid), .awready(bus.m_awready),
        .wdata(bus.m_wdata), .wstrb(bus.m_wstrb), .wlast(bus.m_wlast),
        .wvalid(bus.m_wvalid), .wready(bus.m_wready),
        .bid(bus.m_bid), .bresp(bus.m_bresp), .bvalid(bus.m_bvalid), .bready(bus.m_bready),
        .arid(bus.m_arid), .araddr(bus.m_araddr), .arlen(bus.m_arlen),
        .arsize(bus.m_arsize), .arburst(bus.m_arburst), .arprot(bus.m_arprot),
        .armaster_id(bus.m_armaster_id), .arattr(bus.m_arattr),
        .arvalid(bus.m_arvalid), .arready(bus.m_arready),
        .rid(bus.m_rid), .rdata(bus.m_rdata), .rresp(bus.m_rresp),
        .rlast(bus.m_rlast), .rvalid(bus.m_rvalid), .rready(bus.m_rready),
        .m_awid(bus.s_awid), .m_awaddr(bus.s_awaddr), .m_awlen(bus.s_awlen),
        .m_awsize(bus.s_awsize), .m_awburst(bus.s_awburst), .m_awprot(bus.s_awprot),
        .m_awmaster_id(bus.s_awmaster_id), .m_awattr(bus.s_awattr),
        .m_awvalid(bus.s_awvalid), .m_awready(bus.s_awready),
        .m_wdata(bus.s_wdata), .m_wstrb(bus.s_wstrb), .m_wlast(bus.s_wlast),
        .m_wvalid(bus.s_wvalid), .m_wready(bus.s_wready),
        .m_bid(bus.s_bid), .m_bresp(bus.s_bresp), .m_bvalid(bus.s_bvalid),
        .m_bready(bus.s_bready),
        .m_arid(bus.s_arid), .m_araddr(bus.s_araddr), .m_arlen(bus.s_arlen),
        .m_arsize(bus.s_arsize), .m_arburst(bus.s_arburst), .m_arprot(bus.s_arprot),
        .m_armaster_id(bus.s_armaster_id), .m_arattr(bus.s_arattr),
        .m_arvalid(bus.s_arvalid), .m_arready(bus.s_arready),
        .m_rid(bus.s_rid), .m_rdata(bus.s_rdata), .m_rresp(bus.s_rresp),
        .m_rlast(bus.s_rlast), .m_rvalid(bus.s_rvalid), .m_rready(bus.s_rready),
        .irq(dut_irq0), .busy(dut_busy), .done(dut_done), .error(dut_error),
        .last_len(dut_last_len), .scratch_o(dut_scratch),
        .protocol_error_count(dut_pec)
      );
      assign dut_result = 32'd0;
    end
  endgenerate

  // Handshake counters for common address/response/IRQ/reset assertions.
  int m_aw_hs, m_w_hs, m_b_hs, m_ar_hs, m_r_hs;
  int s_aw_hs, s_w_hs, s_b_hs, s_ar_hs, s_r_hs;
  int irq_rises[IRQ_LINES];
  logic [IRQ_LINES-1:0] last_irq;
  always @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      m_aw_hs <= 0; m_w_hs <= 0; m_b_hs <= 0; m_ar_hs <= 0; m_r_hs <= 0;
      s_aw_hs <= 0; s_w_hs <= 0; s_b_hs <= 0; s_ar_hs <= 0; s_r_hs <= 0;
      last_irq <= '0;
      for (int i = 0; i < IRQ_LINES; i++) irq_rises[i] <= 0;
    end else begin
      if (bus.m_awvalid && bus.m_awready) m_aw_hs <= m_aw_hs + 1;
      if (bus.m_wvalid && bus.m_wready) m_w_hs <= m_w_hs + 1;
      if (bus.m_bvalid && bus.m_bready) m_b_hs <= m_b_hs + 1;
      if (bus.m_arvalid && bus.m_arready) m_ar_hs <= m_ar_hs + 1;
      if (bus.m_rvalid && bus.m_rready) m_r_hs <= m_r_hs + 1;
      if (bus.s_awvalid && bus.s_awready) s_aw_hs <= s_aw_hs + 1;
      if (bus.s_wvalid && bus.s_wready) s_w_hs <= s_w_hs + 1;
      if (bus.s_bvalid && bus.s_bready) s_b_hs <= s_b_hs + 1;
      if (bus.s_arvalid && bus.s_arready) s_ar_hs <= s_ar_hs + 1;
      if (bus.s_rvalid && bus.s_rready) s_r_hs <= s_r_hs + 1;
      for (int i = 0; i < IRQ_LINES; i++) begin
        if (bus.irq_level[i] !== last_irq[i]) begin
          last_irq[i] <= bus.irq_level[i];
          if (bus.irq_level[i]) irq_rises[i] <= irq_rises[i] + 1;
        end
      end
    end
  end

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_PLATFORM_DUT_ERROR: %s", msg); end
  endtask

  initial begin
    string shm_path;
    int exp_irq, exp_id, exp_cpu;
    longint unsigned exp_ram;
    int saved_m_aw, saved_m_ar, saved_s_aw, saved_s_ar, saved_irq0;
    shm_path = "/tmp/axi-platform-multi-dut.shm";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if ($value$plusargs("EXPECT_IRQ_COUNT=%d", exp_irq))
      check(exp_irq == IRQ_LINES, "plusarg/config IRQ count mismatch");
    if ($value$plusargs("EXPECT_AXI_ID_BITS=%d", exp_id))
      check(exp_id == IDW, "plusarg/config AXI ID width mismatch");
    if ($value$plusargs("EXPECT_CPU_COUNT=%d", exp_cpu))
      check(exp_cpu == HDVSOC_CPU_COUNT, "plusarg/config CPU count mismatch");
    if (!$value$plusargs("EXPECT_RAM_BYTES=%d", exp_ram))
      exp_ram = HDVSOC_RAM_SIZE_MIB * 1024 * 1024;
    check(exp_ram == HDVSOC_RAM_SIZE_MIB * 1024 * 1024, "plusarg/config RAM mismatch");
    enable = 0;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(HDVSOC_RAM_BASE, HDVSOC_RAM_SIZE_MIB * 1024 * 1024);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1'b1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1;
    $display("AXI_PLATFORM_DUT_READY dut_kind=%0d profile=%s irq_lines=%0d id_bits=%0d cpu_count=%0d ram_mib=%0d",
             DUT_KIND, HDVSOC_PLATFORM_PROFILE, IRQ_LINES, IDW, HDVSOC_CPU_COUNT,
             HDVSOC_RAM_SIZE_MIB);
    wait (finished === 1'b1);
    repeat (16) @(posedge aclk);
    check(finish_code == 0, $sformatf("finish_code=%0d", finish_code));
    check(!master_session_fault && !slave_fault && stale_count == 0,
          "master/slave fault or stale response");
    check(m_aw_hs > 0 && m_w_hs == m_aw_hs && m_b_hs == m_aw_hs,
          $sformatf("forward AW/W/B handshake counts %0d/%0d/%0d", m_aw_hs, m_w_hs, m_b_hs));
    check(m_ar_hs > 0 && m_r_hs == m_ar_hs,
          $sformatf("forward AR/R handshake counts %0d/%0d", m_ar_hs, m_r_hs));
    check(s_ar_hs > 0 && s_r_hs == s_ar_hs,
          $sformatf("reverse AR/R handshake counts %0d/%0d", s_ar_hs, s_r_hs));
    check(s_aw_hs == s_w_hs && s_w_hs == s_b_hs,
          $sformatf("reverse AW/W/B handshake counts %0d/%0d/%0d", s_aw_hs, s_w_hs, s_b_hs));
    check(irq_rises[0] >= 1, $sformatf("DUT IRQ0 rises=%0d", irq_rises[0]));
    if (DUT_KIND == 0) begin
      check(dut_result == 32'h8888_8888,
            $sformatf("SoC DUT result=0x%08x", dut_result));
      check(dut_rd_count == 1, $sformatf("SoC DUT reverse_read_count=%0d", dut_rd_count));
    end else begin
      check(dut_done && !dut_error && !dut_busy, "DMA DUT done without error");
      check(dut_last_len == 32, $sformatf("DMA DUT last_len=%0d", dut_last_len));
      check(dut_pec == 0, $sformatf("DMA DUT protocol errors=%0d", dut_pec));
    end
    // Snapshot handshake counts before reset clears the monitor counters.
    saved_m_aw = m_aw_hs; saved_m_ar = m_ar_hs; saved_s_aw = s_aw_hs;
    saved_s_ar = s_ar_hs; saved_irq0 = irq_rises[0];
    // Reset check after transaction completion: qemu_soc reset clears
    // AXI valid/ready/IRQ outputs and returns to idle safely.
    @(negedge aclk); aresetn = 1'b0;
    repeat (4) @(posedge aclk);
    @(negedge aclk);
    check(bus.m_awvalid == 1'b0 && bus.m_wvalid == 1'b0 && bus.m_arvalid == 1'b0,
          "reset clears forward AXI VALID outputs");
    check(bus.irq_level == '0, "reset clears synchronized IRQ levels");
    check(bus.s_awready == 1'b0 && bus.s_arready == 1'b0,
          "reset deasserts reverse S_AXI READY outputs");
    aresetn = 1'b1;
    repeat (4) @(posedge aclk);
    if (errors == 0)
      $display("AXI_PLATFORM_DUT: PASS dut_kind=%0d profile=%s irq_lines=%0d id_bits=%0d cpu=%0d ram_mib=%0d fwd_aw=%0d fwd_ar=%0d rev_aw=%0d rev_ar=%0d irq_rises=%0d",
               DUT_KIND, HDVSOC_PLATFORM_PROFILE, IRQ_LINES, IDW, HDVSOC_CPU_COUNT,
               HDVSOC_RAM_SIZE_MIB, saved_m_aw, saved_m_ar, saved_s_aw,
               saved_s_ar, saved_irq0);
    else
      $display("AXI_PLATFORM_DUT: FAIL dut_kind=%0d errors=%0d", DUT_KIND, errors);
    $finish;
  end

  initial begin
    wait (enable === 1'b1);
    #400ms;
    $fatal(1, "AXI_PLATFORM_DUT watchdog timeout");
  end
endmodule
