/*
 * qemu_soc_if_example.sv - CORE-03 reusable SV interface wiring example.
 * Same qemu_soc component + AXI-11 native DMA DUT, but all flat ports are
 * grouped through qemu_soc_if.  Switching DUT only changes the DUT
 * instantiation/wiring below; qemu_soc configuration stays unchanged.
 */
module qemu_soc_if_example (
  input logic aclk,
  input logic aresetn,
  input logic enable
);
  localparam int IDW = 4;
  qemu_soc_if #(.M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64),
                .DATA_WIDTH(64), .ID_WIDTH(IDW)) bus (.aclk(aclk), .aresetn(aresetn));
  assign bus.enable = enable;

  qemu_soc #(
    .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .M_ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .M_ADDR_BASE(64'h0),
    .M_ADD_BASE_TO_BFM(1'b0), .M_DEBUG_HANDLE(1'b1),
    .M_DEBUG_BASE(64'hF000), .S_MMIO_ENABLE(1'b0),
    .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0)
  ) u_soc (
    .aclk(aclk), .aresetn(aresetn), .enable(bus.enable),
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
    .finished(bus.finished), .finish_code(bus.finish_code),
    .txn_count(bus.txn_count), .error_count(bus.error_count),
    .master_session_fault(bus.master_session_fault),
    .master_bridge_inflight(bus.master_bridge_inflight),
    .master_reply_pending(bus.master_reply_pending),
    .stale_response_count(bus.stale_response_count),
    .slave_fault(bus.slave_fault),
    .write_done_count(bus.write_done_count), .read_done_count(bus.read_done_count),
    .backend_req_count(bus.backend_req_count),
    .slave_protocol_error_count(bus.slave_protocol_error_count)
  );

  bidir_axi_dma #(.ID_WIDTH(IDW)) u_dut (
    .aclk(aclk), .aresetn(aresetn),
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
    .m_bid(bus.s_bid), .m_bresp(bus.s_bresp), .m_bvalid(bus.s_bvalid), .m_bready(bus.s_bready),
    .m_arid(bus.s_arid), .m_araddr(bus.s_araddr), .m_arlen(bus.s_arlen),
    .m_arsize(bus.s_arsize), .m_arburst(bus.s_arburst), .m_arprot(bus.s_arprot),
    .m_armaster_id(bus.s_armaster_id), .m_arattr(bus.s_arattr),
    .m_arvalid(bus.s_arvalid), .m_arready(bus.s_arready),
    .m_rid(bus.s_rid), .m_rdata(bus.s_rdata), .m_rresp(bus.s_rresp),
    .m_rlast(bus.s_rlast), .m_rvalid(bus.s_rvalid), .m_rready(bus.s_rready),
    .irq(bus.irq), .busy(), .done(), .error(), .last_len(), .scratch_o(),
    .protocol_error_count()
  );
endmodule
