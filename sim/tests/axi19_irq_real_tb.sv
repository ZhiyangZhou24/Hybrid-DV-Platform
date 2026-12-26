/*
 * axi19_irq_real_tb.sv - AXI-19 real QEMU + qemu_soc multi-line IRQ test.
 * Uses generated platform config (second profile: 2 vCPU, 128 MiB, ID8,
 * 4 IRQ lines SPIs 48..51, level+edge mix) and qemu_soc_if wiring to a
 * simple forward-AXI IRQ generation DUT.  Guest programs GICv3 for all
 * four SPIs and validates independent/concurrent/mask/repeat/clear/rearm.
 */
`timescale 1ns/1ps
`include "cosim_dpi.svh"
`include "hdvsoc_address_map.svh"
`include "hdvsoc_platform_config.svh"
module axi19_irq_real_tb;
  localparam int IDW = HDVSOC_AXI_ID_BITS;
  logic aclk = 1'b0;
  always #2 aclk = ~aclk;
  logic aresetn = 1'b0;
  logic enable = 1'b0;

  qemu_soc_if #(
    .M_ADDR_WIDTH(HDVSOC_AXI_M_ADDR_BITS),
    .S_ADDR_WIDTH(HDVSOC_AXI_S_ADDR_BITS),
    .DATA_WIDTH(HDVSOC_AXI_DATA_BITS),
    .ID_WIDTH(IDW),
    .IRQ_LINES(HDVSOC_IRQ_COUNT)
  ) bus (.aclk(aclk), .aresetn(aresetn));
  assign bus.enable = enable;

  logic finished;
  logic [31:0] finish_code, txn_count, error_count, stale_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic slave_fault;
  logic [31:0] wd_count, rd_count, backend_count, pe_count;

  qemu_soc #(
    .M_ADDR_WIDTH(HDVSOC_AXI_M_ADDR_BITS),
    .S_ADDR_WIDTH(HDVSOC_AXI_S_ADDR_BITS),
    .DATA_WIDTH(HDVSOC_AXI_DATA_BITS), .ID_WIDTH(IDW),
    .M_ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .M_ADDR_BASE(64'h0),
    .M_ADD_BASE_TO_BFM(1'b0), .M_DEBUG_HANDLE(1'b1),
    .M_DEBUG_BASE(HDVSOC_DEBUG_BASE_OFFSET),
    .S_MMIO_ENABLE(1'b0), .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0),
    .IRQ_LINES(HDVSOC_IRQ_COUNT), .IRQ_SIGNAL_BASE(HDVSOC_IRQ_SIGNAL_BASE)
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

  axi19_irq_dut #(.ID_WIDTH(IDW), .IRQ_LINES(HDVSOC_IRQ_COUNT)) dut (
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
    .irq_lines(bus.irq)
  );

  // The test DUT does not initiate reverse AXI transactions.
  assign bus.s_awid = '0; assign bus.s_awaddr = '0; assign bus.s_awlen = '0;
  assign bus.s_awsize = '0; assign bus.s_awburst = 2'b01; assign bus.s_awprot = '0;
  assign bus.s_awmaster_id = '0; assign bus.s_awattr = '0; assign bus.s_awvalid = 0;
  assign bus.s_wdata = '0; assign bus.s_wstrb = '0; assign bus.s_wlast = 0;
  assign bus.s_wvalid = 0; assign bus.s_bready = 0;
  assign bus.s_arid = '0; assign bus.s_araddr = '0; assign bus.s_arlen = '0;
  assign bus.s_arsize = '0; assign bus.s_arburst = 2'b01; assign bus.s_arprot = '0;
  assign bus.s_armaster_id = '0; assign bus.s_arattr = '0; assign bus.s_arvalid = 0;
  assign bus.s_rready = 0;

  int irq_rises[HDVSOC_IRQ_COUNT];
  int irq_falls[HDVSOC_IRQ_COUNT];
  logic [HDVSOC_IRQ_COUNT-1:0] last_irq;
  always @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      last_irq <= '0;
      for (int i = 0; i < HDVSOC_IRQ_COUNT; i++) begin
        irq_rises[i] <= 0; irq_falls[i] <= 0;
      end
    end else begin
      for (int i = 0; i < HDVSOC_IRQ_COUNT; i++) begin
        if (bus.irq_level[i] !== last_irq[i]) begin
          last_irq[i] <= bus.irq_level[i];
          if (bus.irq_level[i]) irq_rises[i] <= irq_rises[i] + 1;
          else irq_falls[i] <= irq_falls[i] + 1;
        end
      end
    end
  end

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI19_REAL_ERROR: %s", msg); end
  endtask

  initial begin
    string shm_path;
    int exp_irq, exp_id, exp_cpu;
    longint unsigned exp_ram;
    shm_path = "/tmp/axi19-irq-bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if ($value$plusargs("EXPECT_IRQ_COUNT=%d", exp_irq))
      check(exp_irq == HDVSOC_IRQ_COUNT, "plusarg/config IRQ count mismatch");
    if ($value$plusargs("EXPECT_AXI_ID_BITS=%d", exp_id))
      check(exp_id == IDW, "plusarg/config AXI ID width mismatch");
    if ($value$plusargs("EXPECT_CPU_COUNT=%d", exp_cpu))
      check(exp_cpu == HDVSOC_CPU_COUNT, "plusarg/config CPU count mismatch");
    if (!$value$plusargs("EXPECT_RAM_BYTES=%d", exp_ram)) exp_ram = HDVSOC_RAM_SIZE_MIB * 1024 * 1024;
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
    $display("AXI19_REAL_READY profile=%s irq_count=%0d id_bits=%0d cpu_count=%0d ram_mib=%0d",
             HDVSOC_PLATFORM_PROFILE, HDVSOC_IRQ_COUNT, IDW, HDVSOC_CPU_COUNT,
             HDVSOC_RAM_SIZE_MIB);
    wait (finished === 1'b1);
    repeat (16) @(posedge aclk);
    check(finish_code == 0, $sformatf("finish_code=%0d", finish_code));
    check(!master_session_fault && !slave_fault && stale_count == 0,
          "fault/stale unexpected");
    check(backend_count == 0, $sformatf("reverse backend should be idle: %0d", backend_count));
    for (int i = 0; i < HDVSOC_IRQ_COUNT; i++) begin
      check(irq_rises[i] >= 1, $sformatf("line%0d no IRQ rise (rises=%0d)", i, irq_rises[i]));
      check(irq_falls[i] >= 1, $sformatf("line%0d no IRQ fall (falls=%0d)", i, irq_falls[i]));
      check(bus.irq_level[i] == 1'b0, $sformatf("line%0d still high at finish", i));
    end
    begin
      int rises_total, falls_total;
      rises_total = 0; falls_total = 0;
      for (int i = 0; i < HDVSOC_IRQ_COUNT; i++) begin
        rises_total += irq_rises[i];
        falls_total += irq_falls[i];
      end
      if (errors == 0) begin
        $display("AXI19_REAL_IRQ_TB: PASS profile=%s irq_count=%0d id_bits=%0d cpu=%0d ram_mib=%0d cycles=%0d rises_total=%0d falls_total=%0d",
                 HDVSOC_PLATFORM_PROFILE, HDVSOC_IRQ_COUNT, IDW, HDVSOC_CPU_COUNT,
                 HDVSOC_RAM_SIZE_MIB, $time / 4, rises_total, falls_total);
        for (int i = 0; i < HDVSOC_IRQ_COUNT; i++)
          $display("AXI19_REAL_IRQ_LINE profile=%s line=%0d intid=%0d rises=%0d falls=%0d final_level=%0d",
                   HDVSOC_PLATFORM_PROFILE, i, hdvsoc_irq_intid(i),
                   irq_rises[i], irq_falls[i], bus.irq_level[i]);
      end else begin
        $display("AXI19_REAL_IRQ_TB: FAIL errors=%0d", errors);
      end
    end
    $finish;
  end

  initial begin
    wait (enable === 1'b1);
    #400ms;
    $fatal(1, "AXI19_REAL_IRQ_TB watchdog timeout");
  end
endmodule
