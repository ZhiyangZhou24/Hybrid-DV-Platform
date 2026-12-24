/*
 * qemu_soc_sv_example.sv - AXI-10 standalone SystemVerilog wiring example.
 *
 * Shows qemu_soc connected to the AXI-11 native AXI DMA example DUT:
 *   QEMU M_AXI -> soc.m_* -> DUT forward AXI slave
 *   DUT reverse AXI master -> soc.s_* -> qemu_axi_slave/backend
 *   DUT irq -> soc.irq -> DPI QEMU GIC (single IRQ)
 *
 * Clock/reset: aclk/aresetn asynchronous active-low; while aresetn=0 no AXI
 * transaction is accepted. enable gates new forward QEMU requests. This top is
 * a wiring reference; the runnable testbench is sim/tests/axi_soc_tb.sv.
 */
module qemu_soc_sv_example (
  input  logic aclk,
  input  logic aresetn,
  input  logic enable
);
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
  logic [63:0] r_awaddr, r_araddr, r_wdata, r_rdata;
  logic [7:0] r_awlen, r_arlen, r_wstrb;
  logic [2:0] r_awsize, r_arsize, r_awprot, r_arprot;
  logic [1:0] r_awburst, r_arburst, r_bresp, r_rresp;
  logic [31:0] r_awmaster_id, r_awattr, r_armaster_id, r_arattr;
  logic r_awvalid, r_awready, r_wvalid, r_wready, r_wlast, r_bvalid, r_bready;
  logic r_arvalid, r_arready, r_rvalid, r_rready, r_rlast;

  logic finished, irq, irq_level, bus;
  logic [31:0] finish_code, txn_count, error_count, stale_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic slave_fault;
  logic [31:0] write_done_count, read_done_count, backend_req_count, slave_proto_count;
  logic dut_busy, dut_done, dut_error;
  logic [31:0] dut_last_len, dut_scratch, dut_protocol_errors;

  qemu_soc #(
    .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .S_MMIO_ENABLE(1'b0), .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0)
  ) u_soc (
    .aclk, .aresetn, .enable,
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
    .irq, .irq_level,
    .finished, .finish_code, .txn_count, .error_count,
    .master_session_fault, .master_bridge_inflight, .master_reply_pending,
    .stale_response_count(stale_count),
    .slave_fault, .write_done_count, .read_done_count,
    .backend_req_count, .slave_protocol_error_count(slave_proto_count)
  );

  bidir_axi_dma #(.ID_WIDTH(IDW)) u_dut (
    .aclk, .aresetn,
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
    .irq, .busy(dut_busy), .done(dut_done), .error(dut_error),
    .last_len(dut_last_len), .scratch_o(dut_scratch),
    .protocol_error_count(dut_protocol_errors)
  );
endmodule
