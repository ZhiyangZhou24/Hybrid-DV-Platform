/*
 * bidir_axi_example_tb.sv - AXI-11 reference DUT example testbench.
 * Real QEMU guest + qemu_soc + native AXI DMA DUT.
 * MODE=dma: descriptor DMA flow, WFI CPU pause, reverse RAM, IRQ, local SRAM.
 * MODE=mmio: forward CSR MMIO read/write only; reverse path must stay idle.
 */
`timescale 1ns/1ps
module bidir_axi_example_tb;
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
  logic [IDW-1:0] unused_r_awid, unused_r_arid, unused_r_bid, unused_r_rid;
  logic [63:0] unused_r_awaddr, unused_r_araddr, unused_r_wdata;
  logic [7:0] unused_r_awlen, unused_r_arlen, unused_r_wstrb;
  logic [2:0] unused_r_awsize, unused_r_arsize;
  logic [1:0] unused_r_awburst, unused_r_arburst;
  logic [31:0] unused_r_awmaster_id, unused_r_awattr, unused_r_armaster_id, unused_r_arattr;

  logic enable, finished, busy, dut_irq, irq_level;
  logic [31:0] finish_code, txn_count, error_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic [31:0] stale_response_count;
  logic slave_fault;
  logic [31:0] slv_wd, slv_rd, slv_brq, slv_pec;
  logic dut_busy, dut_done, dut_error;
  logic [31:0] dut_last_len, dut_scratch, dut_protocol_errors;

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
    .s_arattr(r_arattr), .s_arvalid(r_arvalid), .s_arready(r_arready),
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

  bidir_axi_dma #(.ID_WIDTH(IDW)) dut (
    .aclk(aclk), .aresetn(aresetn),
    .awid(f_awid), .awaddr(f_awaddr), .awlen(f_awlen), .awsize(f_awsize),
    .awburst(f_awburst), .awprot(f_awprot), .awmaster_id(f_awmaster_id),
    .awattr(f_awattr), .awvalid(f_awvalid), .awready(f_awready),
    .wdata(f_wdata), .wstrb(f_wstrb), .wlast(f_wlast), .wvalid(f_wvalid),
    .wready(f_wready),
    .bid(f_bid), .bresp(f_bresp), .bvalid(f_bvalid), .bready(f_bready),
    .arid(f_arid), .araddr(f_araddr), .arlen(f_arlen), .arsize(f_arsize),
    .arburst(f_arburst), .arprot(f_arprot), .armaster_id(f_armaster_id),
    .arattr(f_arattr), .arvalid(f_arvalid), .arready(f_arready),
    .rid(f_rid), .rdata(f_rdata), .rresp(f_rresp), .rlast(f_rlast),
    .rvalid(f_rvalid), .rready(f_rready),
    .m_awid(r_awid), .m_awaddr(r_awaddr), .m_awlen(r_awlen), .m_awsize(r_awsize),
    .m_awburst(r_awburst), .m_awprot(r_awprot), .m_awmaster_id(r_awmaster_id),
    .m_awattr(r_awattr), .m_awvalid(r_awvalid), .m_awready(r_awready),
    .m_wdata(r_wdata), .m_wstrb(r_wstrb), .m_wlast(r_wlast), .m_wvalid(r_wvalid),
    .m_wready(r_wready),
    .m_bid(r_bid), .m_bresp(r_bresp), .m_bvalid(r_bvalid), .m_bready(r_bready),
    .m_arid(r_arid), .m_araddr(r_araddr), .m_arlen(r_arlen), .m_arsize(r_arsize),
    .m_arburst(r_arburst), .m_arprot(r_arprot), .m_armaster_id(r_armaster_id),
    .m_arattr(r_arattr), .m_arvalid(r_arvalid), .m_arready(r_arready),
    .m_rid(r_rid), .m_rdata(r_rdata), .m_rresp(r_rresp), .m_rlast(r_rlast),
    .m_rvalid(r_rvalid), .m_rready(r_rready),
    .irq(dut_irq), .busy(dut_busy), .done(dut_done), .error(dut_error),
    .last_len(dut_last_len), .scratch_o(dut_scratch),
    .protocol_error_count(dut_protocol_errors)
  );

  longint unsigned cycles;
  int f_aw_hs, f_w_hs, f_b_hs, f_ar_hs, f_r_hs;
  int r_aw_hs, r_w_hs, r_b_hs, r_ar_hs, r_r_hs;
  int irq_rises, irq_falls;
  logic last_irq;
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
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_EXAMPLE_ERROR: %s", msg); end
  endtask

  string mode;
  initial begin
    string shm_path;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (!$value$plusargs("MODE=%s", mode)) mode = "dma";
    enable = 0;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1;
    $display("AXI_EXAMPLE_READY mode=%s", mode);
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    wait (finished === 1'b1);
    repeat (8) @(posedge aclk);

    check(finish_code == 0, $sformatf("finish_code=%0d", finish_code));
    check(!slave_fault && !master_session_fault && stale_response_count == 0,
          "no master/slave fault or stale");
    check(f_aw_hs == f_w_hs && f_w_hs == f_b_hs, "forward AW/W/B balanced");
    check(f_ar_hs == f_r_hs, "forward AR/R balanced");
    check(cycles > 0, "SV clock advancing");
    if (mode == "dma") begin
      check(dut_done && !dut_busy && !dut_error, "DUT DMA done without error");
      check(dut_last_len == 32, $sformatf("DUT last_len=%0d", dut_last_len));
      check(f_aw_hs >= 8 && f_ar_hs >= 10,
            $sformatf("forward counts aw=%0d ar=%0d", f_aw_hs, f_ar_hs));
      /* Round 1 (8B): 4 desc reads + 1 src read + 1 write;
       * Round 2 (32B): 4 desc reads + 4 src reads + 4 writes. */
      check(r_ar_hs == 13 && r_r_hs == 13 && r_aw_hs == 5 && r_w_hs == 5 && r_b_hs == 5,
            $sformatf("reverse counts aw=%0d w=%0d b=%0d ar=%0d r=%0d",
                      r_aw_hs, r_w_hs, r_b_hs, r_ar_hs, r_r_hs));
      check(slv_brq == 18 && slv_rd == 13 && slv_wd == 5,
            $sformatf("backend=%0d rd=%0d wd=%0d", slv_brq, slv_rd, slv_wd));
      check(irq_rises == 2 && irq_falls == 2,
            $sformatf("IRQ rises=%0d falls=%0d", irq_rises, irq_falls));
      check(dut_protocol_errors == 0,
            $sformatf("DUT protocol errors=%0d", dut_protocol_errors));
      check(dut.local_sram[0] == 64'h0123456789abcdef &&
            dut.local_sram[1] == 64'hfedcba9876543210 &&
            dut.local_sram[2] == 64'h1122334455667788 &&
            dut.local_sram[3] == 64'h8877665544332211,
            "DUT local SRAM contents");
      if (errors == 0)
        $display("AXI_DMA_EXAMPLE_TB: PASS cycles=%0d fwd_aw=%0d fwd_ar=%0d rev_aw=%0d rev_ar=%0d backend=%0d irq_rises=%0d irq_falls=%0d last_len=%0d",
                 cycles, f_aw_hs, f_ar_hs, r_aw_hs, r_ar_hs, slv_brq,
                 irq_rises, irq_falls, dut_last_len);
      else
        $display("AXI_DMA_EXAMPLE_TB: FAIL errors=%0d", errors);
    end else if (mode == "mmio") begin
      check(f_aw_hs >= 3 && f_ar_hs >= 3,
            $sformatf("mmio forward counts aw=%0d ar=%0d", f_aw_hs, f_ar_hs));
      check(r_aw_hs == 0 && r_w_hs == 0 && r_b_hs == 0 && r_ar_hs == 0 && r_r_hs == 0,
            "MMIO mode has no reverse AXI transactions");
      check(slv_brq == 0 && slv_rd == 0 && slv_wd == 0,
            "MMIO mode backend idle");
      check(dut_scratch == 32'h12345678, $sformatf("DUT scratch=0x%08x", dut_scratch));
      check(!dut_busy && !dut_done && !dut_error, "DUT DMA idle in MMIO mode");
      check(irq_rises == 0, "no IRQ in MMIO mode");
      if (errors == 0)
        $display("AXI_MMIO_EXAMPLE_TB: PASS cycles=%0d fwd_aw=%0d fwd_ar=%0d backend=%0d scratch=0x%08x",
                 cycles, f_aw_hs, f_ar_hs, slv_brq, dut_scratch);
      else
        $display("AXI_MMIO_EXAMPLE_TB: FAIL errors=%0d", errors);
    end else begin
      $fatal(1, "unknown MODE=%s", mode);
    end
    $finish;
  end
  initial begin
    wait (enable === 1'b1);
    #200ms;
    $fatal(1, "AXI_EXAMPLE watchdog timeout mode=%s", mode);
  end
endmodule
