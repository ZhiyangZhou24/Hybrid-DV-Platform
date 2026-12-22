/*
 * axi_checker_tb.sv - negative injection test: drive a VALID/payload
 * stability violation and confirm axi_protocol_checker detects it.
 */
`timescale 1ns/1ps
`include "axi_if.sv"
`include "axi_protocol_checker.sv"

module axi_checker_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  axi_if m_axi(.aclk(aclk), .aresetn(aresetn));
  axi_protocol_checker chk(.s_axi(m_axi));

  task automatic issue_ar(input bit [3:0] id, input bit [7:0] len);
    m_axi.arid = id;
    m_axi.arlen = len;
    m_axi.arvalid = 1;
    @(negedge aclk);
    m_axi.arvalid = 0;
  endtask

  task automatic send_r(input bit [3:0] id, input bit last);
    m_axi.rid = id;
    m_axi.rlast = last;
    m_axi.rvalid = 1;
    @(negedge aclk);
    m_axi.rvalid = 0;
  endtask

  initial begin
    int baseline;
    m_axi.awvalid = 0;
    m_axi.wvalid = 0;
    m_axi.arvalid = 0;
    m_axi.awready = 1'b0;
    m_axi.wready  = 1'b0;
    m_axi.arready = 1'b0;
    m_axi.bvalid  = 1'b0;
    m_axi.rvalid  = 1'b0;
    aresetn = 1'b0;
    repeat (4) @(posedge aclk);
    aresetn = 1'b1;
    @(posedge aclk);

    @(negedge aclk);
    m_axi.awvalid = 1'b1;
    m_axi.awid    = 4'd1;
    m_axi.awaddr  = 32'h0000_0100;
    m_axi.awlen   = 8'd0;
    m_axi.awsize  = 3'd3;
    m_axi.awburst = 2'b01;
    @(negedge aclk);
    m_axi.awaddr  = 32'h0000_0200; // violation: payload changes while stalled
    @(posedge aclk);
    @(posedge aclk);
    @(negedge aclk);
    m_axi.awvalid = 1'b0;
    repeat (2) @(posedge aclk);

    @(negedge aclk);
    baseline = chk.error_count;
    if (baseline == 0) $fatal(1, "missed AW stability violation");
    m_axi.arready = 1;
    m_axi.arsize = 2;
    m_axi.arburst = 1;
    m_axi.rready = 1;
    issue_ar(1, 1);
    issue_ar(2, 0);
    send_r(1, 0);
    send_r(2, 1);
    send_r(1, 1);
    if (chk.error_count != baseline) $fatal(1, "legal interleaving rejected");
    issue_ar(3, 1);
    send_r(3, 1);
    if (chk.error_count != baseline + 1) $fatal(1, "missed early RLAST");
    send_r(3, 1);
    issue_ar(0, 0);
    send_r(0, 0);
    if (chk.error_count == baseline + 2)
      $display("AXI_CHECKER_NEGATIVE: PASS (errors=%0d)", chk.error_count);
    else
      $display("AXI_CHECKER_NEGATIVE: FAIL");
    $finish;
  end
endmodule
