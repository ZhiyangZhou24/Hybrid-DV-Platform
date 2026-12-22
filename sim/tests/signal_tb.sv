/*
 * signal_tb.sv - L1/L2 test for dpi_bridge signal_vif + generic signal APIs.
 * Verifies multi-line SV->QEMU levels/events (including 1-cycle short pulse)
 * and QEMU->SV levels/events through vcore_signal_if.
 */
`timescale 1ns/1ps
`include "uvm_macros.svh"
import uvm_pkg::*;
`include "axi_if.sv"
`include "axi_item.sv"
`include "axi_master_agent.sv"
`include "dpi_bridge.sv"
`include "uvm_env.sv"

class signal_bridge_test extends uvm_test;
  `uvm_component_utils(signal_bridge_test)
  cosim_env env;
  virtual axi_if vif;
  virtual vcore_signal_if sig_vif;

  function new(string name = "signal_bridge_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    env = cosim_env::type_id::create("env", this);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("SIG_TEST", "s_axi_vif not found")
    if (!uvm_config_db#(virtual vcore_signal_if)::get(this, "", "signal_vif", sig_vif))
      `uvm_fatal("SIG_TEST", "signal_vif not found")
  endfunction

  task run_phase(uvm_phase phase);
    int unsigned n = 0;
    phase.raise_objection(this);
    wait (vif.aresetn === 1'b1);
    repeat (12) @(posedge vif.aclk);

    // SV -> QEMU: static lines 0 & 55 set; line 7 one-cycle pulse
    @(negedge vif.aclk);
    sig_vif.sv_to_qemu = (64'd1 << 0) | (64'd1 << 55);
    @(negedge vif.aclk);
    sig_vif.sv_to_qemu = (64'd1 << 0) | (64'd1 << 55) | (64'd1 << 7);
    @(negedge vif.aclk);
    sig_vif.sv_to_qemu = (64'd1 << 0) | (64'd1 << 55);
    repeat (2) @(posedge vif.aclk);

    // Wait for QEMU->SV signals from mock peer (lines 5,6,7).
    while ((sig_vif.qemu_to_sv & ((64'd1 << 5) | (64'd1 << 6) | (64'd1 << 7))) !==
           ((64'd1 << 5) | (64'd1 << 6) | (64'd1 << 7))) begin
      @(posedge vif.aclk);
      n++;
      if (n > 2000) begin
        `uvm_error("SIG_TEST", "timeout waiting for qemu_to_sv lines")
        break;
      end
    end
    if (env.bridge.sample_signals() !== ((64'd1 << 5) | (64'd1 << 6) | (64'd1 << 7)))
      `uvm_error("SIG_TEST", "sample_signals mask mismatch")
    if (env.bridge.signal_events(5) != 3 || env.bridge.signal_events(6) != 1 ||
        env.bridge.signal_events(7) != 2)
      `uvm_error("SIG_TEST", "qemu->sv event counts mismatch")

    if (n <= 2000)
      `uvm_info("SIG_TEST", "SIGNAL_IF_TEST: PASS", UVM_NONE)
    phase.drop_objection(this);
  endtask
endclass

module signal_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  axi_if          s_axi_if(.aclk(aclk), .aresetn(aresetn));
  irq_if          irq_if_i();
  vcore_signal_if sig_if(.aclk(aclk));

  initial begin
    aresetn = 1'b0;
    repeat (20) @(posedge aclk);
    aresetn = 1'b1;
  end

  initial begin
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", s_axi_if);
    uvm_config_db#(virtual irq_if)::set(null, "*", "irq_vif", irq_if_i);
    uvm_config_db#(virtual vcore_signal_if)::set(null, "*", "signal_vif", sig_if);
    run_test("signal_bridge_test");
  end
endmodule
