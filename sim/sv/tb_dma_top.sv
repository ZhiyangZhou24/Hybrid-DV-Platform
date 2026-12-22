/*
 * tb_dma_top.sv - M5 top: OpenTitan DMA DUT wrapper + DPI bridge + UVM env.
 */
`include "uvm_macros.svh"
import uvm_pkg::*;

`include "axi_if.sv"
`include "axi_item.sv"
`include "axi_master_agent.sv"
`include "dpi_bridge.sv"
`include "axi2tlul_bridge.sv"
`include "tlul_mem_shared.sv"
`include "dma_dut_wrapper.sv"
`include "uvm_env.sv"
`include "dma_smoke_test.sv"

module tb_dma_top;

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
  end

  dma_dut_wrapper dut (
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

  /* Optional DUT-only VCD dump for toggle-rate analysis:
   *   +DUMP_VCD [+VCD_FILE=/path/to/dut.vcd]
   */
  initial begin
    string vcd_file;
    if ($test$plusargs("DUMP_VCD")) begin
      if (!$value$plusargs("VCD_FILE=%s", vcd_file))
        vcd_file = "dut.vcd";
      $dumpfile(vcd_file);
      $dumpvars(0, dut);
    end
  end

endmodule
