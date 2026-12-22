/*
 * axi_uvm_tb.sv - L1 UVM monitor/scoreboard/coverage + protocol checker test.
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
`include "simple_axi_slave.sv"

class axi_uvm_test extends uvm_test;
  `uvm_component_utils(axi_uvm_test)
  axi_master_driver drv;
  axi_monitor       mon;
  axi_scoreboard    sb;
  virtual axi_if    vif;

  function new(string name = "axi_uvm_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    drv = axi_master_driver::type_id::create("drv", this);
    mon = axi_monitor::type_id::create("mon", this);
    sb  = axi_scoreboard::type_id::create("sb", this);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("AXI_UVM", "s_axi_vif not found")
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

    // single write + read
    t = new("uw"); t.is_write=1; t.addr=32'h20; t.size=3; t.len=0;
    t.burst=2'b01; t.id=1; t.wdata=64'h1122334455667788; drv.do_transfer(t);
    t = new("ur"); t.is_write=0; t.addr=32'h20; t.size=3; t.len=0;
    t.burst=2'b01; t.id=2; t.prot=3'b010; t.master_id=32'h5678;
    t.attr=32'h2; drv.do_transfer(t);

    // INCR burst write + read (4 x 8B)
    t = new("bw"); t.is_write=1; t.addr=32'h100; t.size=3; t.len=3;
    t.burst=2'b01; t.id=3;
    for (int i = 0; i < 4; i++) t.wdata_beats.push_back(64'hA000 + i);
    drv.do_transfer(t);
    t = new("br"); t.is_write=0; t.addr=32'h100; t.size=3; t.len=3;
    t.burst=2'b01; t.id=4; drv.do_transfer(t);

    // Crossing 4KiB INCR burst with nonzero sideband: splits into 2 AXI
    // bursts; monitor should see both with original prot/master_id/attr.
    t = new("cross_bw"); t.is_write=1; t.addr=32'h0ff0; t.size=3; t.len=3;
    t.burst=2'b01; t.id=5; t.prot=3'b011; t.master_id=32'h1234;
    t.attr=32'h0000_0052;
    for (int i = 0; i < 4; i++) t.wdata_beats.push_back(64'hC000 + i);
    drv.do_transfer(t);
    if (t.resp != 0)
      `uvm_error("AXI_UVM", $sformatf("cross burst resp=%0d", t.resp))

    // AxPROT conversion unit checks (secure/user combinations)
    if (axi_item::attr_to_prot(32'h0) != 3'b011 ||
        axi_item::attr_to_prot(32'h1) != 3'b001 ||
        axi_item::attr_to_prot(32'h2) != 3'b010 ||
        axi_item::attr_to_prot(32'h3) != 3'b000 ||
        axi_item::attr_to_prot(32'h25) != 3'b011)
      `uvm_error("AXI_UVM", "attr_to_prot mapping mismatch")

    repeat (10) @(posedge vif.aclk);
    if (sb.writes != 4 || sb.reads != 2)
      `uvm_error("AXI_UVM", $sformatf("sb counts wr=%0d rd=%0d (want 4/2)",
                                      sb.writes, sb.reads))
    if (sb.errors != 0)
      `uvm_error("AXI_UVM", $sformatf("sb errors=%0d", sb.errors))
    if (mon.sample_count != 6)
      `uvm_error("AXI_UVM", $sformatf("monitor samples=%0d (want 6)",
                                      mon.sample_count))
    if (sb.items.size() >= 2) begin
      for (int k = sb.items.size() - 2; k < sb.items.size(); k++) begin
        if (sb.items[k].prot != 3'b011 || sb.items[k].master_id != 32'h1234 ||
            sb.items[k].attr != 32'h52)
          `uvm_error("AXI_UVM",
            $sformatf("split sideband lost item %0d prot=%0b mid=0x%x attr=0x%x",
                      k, sb.items[k].prot, sb.items[k].master_id,
                      sb.items[k].attr))
      end
    end
    if (sb.items.size() >= 2) begin
      if (sb.items[1].is_write != 1'b0 || sb.items[1].prot != 3'b010 ||
          sb.items[1].master_id != 32'h5678 || sb.items[1].attr != 32'h2)
        `uvm_error("AXI_UVM",
          $sformatf("AR sideband mismatch prot=%0b mid=0x%x attr=0x%x wr=%0b",
                    sb.items[1].prot, sb.items[1].master_id,
                    sb.items[1].attr, sb.items[1].is_write))
    end
    if (sb.writes == 4 && sb.reads == 2 && sb.errors == 0 &&
        mon.sample_count == 6)
      `uvm_info("AXI_UVM", "AXI_UVM_TEST: PASS", UVM_NONE)
    phase.drop_objection(this);
  endtask
endclass

module axi_uvm_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  axi_if m_axi(.aclk(aclk), .aresetn(aresetn));
  simple_axi_slave #(.MEM_SIZE(8192)) slave(
    .aclk(aclk), .aresetn(aresetn), .s_axi(m_axi));
  axi_protocol_checker chk(.s_axi(m_axi));

  initial begin
    aresetn = 1'b0;
    repeat (8) @(posedge aclk);
    aresetn = 1'b1;
  end
  initial begin
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", m_axi);
    run_test("axi_uvm_test");
  end
  final begin
    if (chk.error_count != 0)
      $display("AXI_PROTOCOL_ERROR_TOTAL: %0d", chk.error_count);
  end
endmodule
