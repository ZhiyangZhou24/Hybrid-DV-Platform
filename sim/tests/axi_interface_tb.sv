/* AXI2 interface parameterization smoke test: default/32/64 combinations. */
`timescale 1ns/1ps
module axi_interface_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b1;
  always #2 aclk = ~aclk;
  axi_if dut_default (.aclk(aclk), .aresetn(aresetn));
  axi_if #(.ADDR_WIDTH(32), .DATA_WIDTH(64), .ID_WIDTH(4)) dut32 (.aclk(aclk), .aresetn(aresetn));
  axi_if #(.ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(8)) dut64 (.aclk(aclk), .aresetn(aresetn));
  initial begin
    if ($bits(dut_default.awaddr) != 32) $fatal(1, "default ADDR_WIDTH != 32");
    if ($bits(dut_default.wdata) != 64) $fatal(1, "default DATA_WIDTH != 64");
    if ($bits(dut_default.wstrb) != 8) $fatal(1, "default STRB_WIDTH != 8");
    if ($bits(dut_default.awid) != 4) $fatal(1, "default ID_WIDTH != 4");
    if ($bits(dut32.awaddr) != 32) $fatal(1, "32-bit ADDR_WIDTH != 32");
    if ($bits(dut64.awaddr) != 64) $fatal(1, "64-bit ADDR_WIDTH != 64");
    if ($bits(dut64.awid) != 8) $fatal(1, "8-bit ID_WIDTH != 8");
    #1;
    dut64.awaddr = 64'h0000_0001_0000_0020;
    dut_default.awmaster_id = 32'h1234_5678;
    dut_default.awattr = 32'h9abc_def0;
    #1;
    if (dut64.awaddr[32] !== 1'b1) $fatal(1, "64-bit address truncated");
    if (dut_default.awmaster_id !== 32'h1234_5678 ||
        dut_default.awattr !== 32'h9abc_def0)
      $fatal(1, "QEMU sideband fields truncated");
    $display("AXI_INTERFACE_TEST: PASS (default=32/64/4, 32-bit, 64-bit/8-id)");
    $finish;
  end
endmodule
