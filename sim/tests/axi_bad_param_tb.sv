/* Negative parameter test: unsupported AXI interface combinations must fail. */
`timescale 1ns/1ps
module axi_bad_param_tb #(
  parameter int ADDR_WIDTH = 24,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH = 4
);
  logic aclk = 1'b0;
  logic aresetn = 1'b1;
  axi_if #(.ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH)) dut
    (.aclk(aclk), .aresetn(aresetn));
  initial begin
    #1;
    $display("AXI_BAD_PARAM: UNEXPECTED PASS");
    $finish;
  end
endmodule
