/*
 * axi_aw_w_tb.sv - AXI4 AW/W independent progress test.
 * Slave accepts W before AW and only raises AWREADY after W handshake,
 * so the master driver must present both channels concurrently.  Monitor and
 * checker must handle W-before-AW and match the queued W beat to AW/B.
 */
`timescale 1ns/1ps
`include "uvm_macros.svh"
import uvm_pkg::*;
`include "axi_if.sv"
`include "axi_item.sv"
`include "axi_master_agent.sv"
`include "axi_monitor.sv"
`include "axi_scoreboard.sv"
`include "axi_protocol_checker.sv"

module w_first_slave (
  input logic aclk,
  input logic aresetn,
  axi_if      s_axi
);
  logic aw_seen_q, w_seen_q, bvalid_q;
  logic [3:0] bid_q;
  int unsigned early_w_seen = 0;

  assign s_axi.wready  = aresetn && !w_seen_q;
  assign s_axi.awready = aresetn && !aw_seen_q && w_seen_q;
  assign s_axi.bvalid  = bvalid_q;
  assign s_axi.bid     = bid_q;
  assign s_axi.bresp   = 2'b00;

  always @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      aw_seen_q <= 1'b0;
      w_seen_q  <= 1'b0;
      bvalid_q  <= 1'b0;
      bid_q     <= 4'd0;
    end else begin
      if (s_axi.wvalid && s_axi.wready) begin
        w_seen_q <= 1'b1;
        if (!aw_seen_q) early_w_seen <= early_w_seen + 1;
      end
      if (s_axi.awvalid && s_axi.awready) begin
        aw_seen_q <= 1'b1;
        bid_q     <= s_axi.awid;
        bvalid_q  <= 1'b1;
      end
      if (bvalid_q && s_axi.bready) begin
        bvalid_q  <= 1'b0;
        aw_seen_q <= 1'b0;
        w_seen_q  <= 1'b0;
      end
    end
  end
endmodule

class axi_aw_w_test extends uvm_test;
  `uvm_component_utils(axi_aw_w_test)
  axi_master_driver drv;
  axi_monitor       mon;
  axi_scoreboard    sb;
  virtual axi_if    vif;

  function new(string name = "axi_aw_w_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    drv = axi_master_driver::type_id::create("drv", this);
    mon = axi_monitor::type_id::create("mon", this);
    sb  = axi_scoreboard::type_id::create("sb", this);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("AXI_AW_W", "s_axi_vif not found")
  endfunction

  function void connect_phase(uvm_phase phase);
    super.connect_phase(phase);
    mon.ap.connect(sb.imp);
  endfunction

  task run_phase(uvm_phase phase);
    axi_item t;
    phase.raise_objection(this);
    wait (vif.aresetn === 1'b1);
    repeat (4) @(posedge vif.aclk);

    t = new("w_first_wr");
    t.is_write = 1'b1;
    t.addr     = 32'h0000_002C; /* lane 4, 4-byte write */
    t.size     = 3'd2;
    t.len      = 8'd0;
    t.burst    = 2'b01;
    t.id       = 4'd7;
    t.prot     = 3'b011;
    t.master_id = 32'h55AA;
    t.attr      = 32'h12;
    t.wdata     = 64'h0000_0000_CAFE_BABE;
    drv.do_transfer(t);
    if (t.resp != 2'b00)
      `uvm_error("AXI_AW_W", $sformatf("write resp=%0d", t.resp))

    repeat (10) @(posedge vif.aclk);
    if (sb.writes != 1 || mon.sample_count != 1 || sb.errors != 0)
      `uvm_error("AXI_AW_W",
        $sformatf("writes=%0d samples=%0d errors=%0d",
                  sb.writes, mon.sample_count, sb.errors))
    if (sb.items.size() >= 1) begin
      if (sb.items[0].wdata != 64'hCAFE_BABE ||
          sb.items[0].wstrb_beats.size() == 0 ||
          sb.items[0].wstrb_beats[0] != 8'hf0 ||
          sb.items[0].prot != 3'b011 ||
          sb.items[0].master_id != 32'h55AA ||
          sb.items[0].attr != 32'h12)
        `uvm_error("AXI_AW_W",
          $sformatf("monitor write sideband/data mismatch wdata=0x%x strb=%x prot=%b mid=0x%x attr=0x%x",
                    sb.items[0].wdata,
                    sb.items[0].wstrb_beats.size() ?
                      sb.items[0].wstrb_beats[0] : 8'hxx,
                    sb.items[0].prot, sb.items[0].master_id,
                    sb.items[0].attr))
    end
    if (sb.writes == 1 && mon.sample_count == 1 && sb.errors == 0)
      `uvm_info("AXI_AW_W", "AXI_AW_W_TEST: PASS", UVM_NONE)
    phase.drop_objection(this);
  endtask
endclass

module axi_aw_w_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  axi_if m_axi(.aclk(aclk), .aresetn(aresetn));
  w_first_slave slave(.aclk(aclk), .aresetn(aresetn), .s_axi(m_axi));
  axi_protocol_checker chk(.s_axi(m_axi));

  initial begin
    aresetn = 1'b0;
    repeat (8) @(posedge aclk);
    aresetn = 1'b1;
  end
  initial begin
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", m_axi);
    run_test("axi_aw_w_test");
  end
  final begin
    if (slave.early_w_seen >= 1 && chk.error_count == 0)
      $display("AXI_AW_W_SLAVE: PASS");
    else
      $display("AXI_AW_W_SLAVE: FAIL early=%0d chk=%0d",
               slave.early_w_seen, chk.error_count);
  end
endmodule
