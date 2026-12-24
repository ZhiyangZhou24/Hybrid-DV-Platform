/* CORE-04 UVM testbench for qemu_soc + AXI-11/SoC DUT wiring.
 * UVM test gets a control/observation vif, performs reset, waits debug-FINISH
 * exit, checks IRQ rise/fall + fault/stale status, then pulses reset and checks
 * outputs clear.  Compile with VCS/UVM using sim/vcs/verify_vcs_axi_core.sh. */
`timescale 1ns/1ps
`include "uvm_macros.svh"
`include "cosim_dpi.svh"
import uvm_pkg::*;

class axi_core_uvm_test extends uvm_test;
  `uvm_component_utils(axi_core_uvm_test)
  virtual axi_core_ctrl_if ctrl;
  int timeout_cycles = 200000;

  function new(string name = "axi_core_uvm_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual axi_core_ctrl_if)::get(this, "", "ctrl_vif", ctrl))
      `uvm_fatal("AXI_CORE_UVM", "ctrl_vif not found")
    void'(uvm_config_db#(int)::get(this, "", "timeout_cycles", timeout_cycles));
  endfunction

  task run_phase(uvm_phase phase);
    int n;
    bit errors = 0;
    int unsigned irq_rises_pre, irq_falls_pre;
    phase.raise_objection(this);
    // CORE-R1-03: UVM run phase starts at time zero. Hold reset until the
    // separate delayed init process has attached/ready'd the DPI bridge and
    // raised ctrl.init_done; never delay before config_db/run_test().
    `uvm_info("AXI_CORE_UVM", $sformatf(
      "run_phase start t=%0t init_done=%0b aresetn=%0b",
      $time, ctrl.init_done, ctrl.aresetn), UVM_LOW)
    ctrl.aresetn = 1'b0;
    for (n = 0; n < timeout_cycles && ctrl.init_done !== 1'b1; n++)
      @(posedge ctrl.aclk);
    if (ctrl.init_done !== 1'b1) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "timeout waiting init_done/DPI ready handshake")
    end
    `uvm_info("AXI_CORE_UVM", $sformatf(
      "init_done observed at t=%0t; releasing reset", $time), UVM_LOW)
    // VCS-04/VCS-05: synchronized IRQ/control path must never be X at reset
    // release and after the final reset pulse.
    if ($isunknown({ctrl.irq_level, ctrl.irq_rises, ctrl.irq_falls,
                    ctrl.finished, ctrl.finish_code,
                    ctrl.master_session_fault, ctrl.slave_fault,
                    ctrl.stale_response_count})) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "X detected on control/IRQ outputs before reset release")
    end
    repeat (4) @(posedge ctrl.aclk);
    ctrl.aresetn = 1'b1;
    repeat (4) @(posedge ctrl.aclk);
    // Wait for C peer to complete forward START -> reverse read -> result ->
    // debug FINISH (qemu_axi_master sets finished/finish_code).
    for (n = 0; n < timeout_cycles && ctrl.finished !== 1'b1; n++)
      @(posedge ctrl.aclk);
    if (ctrl.finished !== 1'b1) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "timeout waiting debug FINISH")
    end
    repeat (4) @(posedge ctrl.aclk);
    if (ctrl.finish_code !== 32'd0) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", $sformatf("finish_code=%0d", ctrl.finish_code))
    end
    irq_rises_pre = ctrl.irq_rises;
    irq_falls_pre = ctrl.irq_falls;
    if (ctrl.irq_rises < 1 || ctrl.irq_falls < 1) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", $sformatf("IRQ rise/fall=%0d/%0d", ctrl.irq_rises, ctrl.irq_falls))
    end
    if (ctrl.slave_fault !== 1'b0 || ctrl.master_session_fault !== 1'b0 ||
        ctrl.stale_response_count !== 32'd0) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "unexpected fault/stale response")
    end
    if ($isunknown({ctrl.irq_level, ctrl.irq_rises, ctrl.irq_falls,
                    ctrl.finished, ctrl.finish_code,
                    ctrl.master_session_fault, ctrl.slave_fault,
                    ctrl.stale_response_count})) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "X detected on control/IRQ outputs after FINISH")
    end
    // Reset pulse must clear finished/IRQ synchronized level.
    ctrl.aresetn = 1'b0;
    repeat (4) @(posedge ctrl.aclk);
    if (ctrl.finished !== 1'b0 || ctrl.irq_level !== 1'b0) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "reset did not clear finished/IRQ level")
    end
    ctrl.aresetn = 1'b1;
    repeat (4) @(posedge ctrl.aclk);
    if ($isunknown({ctrl.irq_level, ctrl.finished, ctrl.finish_code,
                    ctrl.master_session_fault, ctrl.slave_fault})) begin
      errors = 1;
      `uvm_error("AXI_CORE_UVM", "X detected on control/IRQ outputs after final reset")
    end
    `uvm_info("AXI_CORE_UVM", $sformatf(
      "AXI_CORE_UVM_STATS irq_rises_pre=%0d irq_falls_pre=%0d post_reset_irq_level=%0b post_reset_finished=%0b finish_code=%0d stale=%0d",
      irq_rises_pre, irq_falls_pre, ctrl.irq_level, ctrl.finished,
      ctrl.finish_code, ctrl.stale_response_count), UVM_NONE)
    if (!errors)
      `uvm_info("AXI_CORE_UVM", "AXI_CORE_UVM_TEST: PASS bidirectional=1 irq=1 reset=1 finish=1", UVM_NONE)
    phase.drop_objection(this);
  endtask
endclass

module axi_core_uvm_tb;
  logic aclk = 1'b0;
  always #2 aclk = ~aclk;
  axi_core_ctrl_if ctrl(.aclk(aclk));
  logic enable = 1'b0;
  logic dut_irq;

  qemu_soc_if #(.M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(4))
    bus (.aclk(aclk), .aresetn(ctrl.aresetn));
  assign bus.enable = enable;
  assign bus.irq = dut_irq;

  qemu_soc #(.M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(4),
             .DEV_ID(0)) u_soc (
    .aclk(aclk), .aresetn(ctrl.aresetn), .enable(enable),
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

  axi_bidir_dut #(.DESC_ADDR(64'h0000_0000_4000_0000), .ID_WIDTH(4)) u_dut (
    .aclk(aclk), .aresetn(ctrl.aresetn),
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
    .rev_arsize(bus.s_arsize), .rev_arburst(bus.s_arburst), .rev_arprot(bus.s_arprot),
    .rev_armaster_id(bus.s_armaster_id), .rev_arattr(bus.s_arattr),
    .rev_arvalid(bus.s_arvalid), .rev_arready(bus.s_arready),
    .rev_rid(bus.s_rid), .rev_rdata(bus.s_rdata), .rev_rresp(bus.s_rresp),
    .rev_rlast(bus.s_rlast), .rev_rvalid(bus.s_rvalid), .rev_rready(bus.s_rready),
    .irq(dut_irq), .result_value(), .reverse_read_count()
  );
  assign bus.s_awid = '0; assign bus.s_awaddr = 64'd0; assign bus.s_awlen = 8'd0;
  assign bus.s_awsize = 3'd0; assign bus.s_awburst = 2'b01; assign bus.s_awprot = 3'd0;
  assign bus.s_awmaster_id = 32'd0; assign bus.s_awattr = 32'd0; assign bus.s_awvalid = 1'b0;
  assign bus.s_wdata = 64'd0; assign bus.s_wstrb = 8'd0; assign bus.s_wlast = 1'b0;
  assign bus.s_wvalid = 1'b0; assign bus.s_bready = 1'b0;

  assign ctrl.irq_level = bus.irq_level;
  assign ctrl.finished = bus.finished;
  assign ctrl.finish_code = bus.finish_code;
  assign ctrl.master_session_fault = bus.master_session_fault;
  assign ctrl.slave_fault = bus.slave_fault;
  assign ctrl.stale_response_count = bus.stale_response_count;
  logic last_irq;
  always_ff @(posedge aclk or negedge ctrl.aresetn) begin
    if (!ctrl.aresetn) begin
      ctrl.irq_rises <= 0; ctrl.irq_falls <= 0; last_irq <= 0;
    end else begin
      if (bus.irq_level !== last_irq) begin
        last_irq <= bus.irq_level;
        if (bus.irq_level) ctrl.irq_rises <= ctrl.irq_rises + 1;
        else ctrl.irq_falls <= ctrl.irq_falls + 1;
      end
    end
  end

  // CORE-R1-03: config_db setup and run_test() execute at simulation time 0
  // with no timing control before run_test (advertised run-phase start time 0).
  initial begin : uvm_time_zero_start
    uvm_config_db#(virtual axi_core_ctrl_if)::set(null, "*", "ctrl_vif", ctrl);
    run_test("axi_core_uvm_test");
  end

  // Separate delayed initialization process: attach/DPI ready handshake and
  // forward enable are explicitly delayed and signal ctrl.init_done before
  // publishing AXI_CORE_UVM_READY for the external C peer.
  initial begin : delayed_init_ready
    string shm_path;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (4) @(posedge aclk);
    enable = 1'b1;
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    ctrl.init_done = 1'b1;
    $display("AXI_CORE_UVM_READY t=%0t", $time);
  end
  initial begin
    #200ms;
    $fatal(1, "AXI_CORE_UVM watchdog timeout");
  end
endmodule
