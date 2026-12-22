/*
 * tb_top.sv - M2 testbench top: DUT placeholder (regbank_dut) + AXI master
 *             agent + DPI bridge, connected to QEMU via shared memory.
 */
`include "uvm_macros.svh"
import uvm_pkg::*;

`include "axi_if.sv"
`include "axi_item.sv"
`include "axi_master_agent.sv"
`include "dpi_bridge.sv"
`include "regbank_dut.sv"
`include "uvm_env.sv"
`include "m2_smoke_test.sv"

module tb_top;

  logic aclk;
  logic aresetn;

  axi_if s_axi_if(.aclk(aclk), .aresetn(aresetn));
  irq_if irq_if_i();

  initial aclk = 1'b0;
  always #2 aclk = ~aclk;    /* 250 MHz */

  initial begin
    aresetn = 1'b0;
    repeat (20) @(posedge aclk);
    aresetn = 1'b1;
    if ($test$plusargs("VCORE_RESET_ON_AR")) begin
      wait (s_axi_if.arvalid);
      @(negedge aclk);
      aresetn = 1'b0;
    end
  end

  regbank_dut dut (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_axi   (s_axi_if),
    .irq     (irq_if_i.irq)
  );

  initial begin
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", s_axi_if);
    uvm_config_db#(virtual irq_if)::set(null, "*", "irq_vif", irq_if_i);
    run_test();
  end

endmodule
