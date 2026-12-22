/*
 * vcore_sync_tb.sv - unit test for vcore_sync_monitor.
 *
 * Drives AXI writes through axi_master_driver + simple_axi_slave and checks
 * that an address/data/strobe pattern triggers the named uvm_event once, while
 * payload mismatch and read transactions do not trigger it.
 */
`timescale 1ns/1ps
`include "uvm_macros.svh"
import uvm_pkg::*;
`include "axi_if.sv"
`include "axi_item.sv"
`include "axi_master_agent.sv"
`include "axi_monitor.sv"
`include "vcore_sync_monitor.sv"
`include "simple_axi_slave.sv"

class vcore_sync_test extends uvm_test;
  `uvm_component_utils(vcore_sync_test)

  axi_master_driver  drv;
  axi_monitor        mon;
  vcore_sync_monitor sync_mon;
  virtual axi_if     vif;

  function new(string name = "vcore_sync_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    drv = axi_master_driver::type_id::create("drv", this);
    mon = axi_monitor::type_id::create("mon", this);
    sync_mon = vcore_sync_monitor::type_id::create("sync_mon", this);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("VCORE_SYNC", "s_axi_vif not found")
  endfunction

  function void connect_phase(uvm_phase phase);
    super.connect_phase(phase);
    mon.ap.connect(sync_mon.txn_imp);
  endfunction

  task run_phase(uvm_phase phase);
    axi_item t;
    bit seen;

    phase.raise_objection(this);
    wait (vif.aresetn === 1'b1);
    repeat (4) @(posedge vif.aclk);

    sync_mon.add_pattern(
      "start_dut", 1'b1,
      32'hffff_ff00, 32'h0000_0200,
      64'h0000_0000_ffff_ffff, 64'h0000_0000_dead_beef,
      8'h0f, 8'h0f,
      32'h0, 32'h0,
      32'h0, 32'h0);
    sync_mon.add_pattern(
      "lane32", 1'b1,
      32'hffff_ffff, 32'h0000_0014,
      64'h0000_0000_ffff_ffff, 64'h0000_0000_0000_0001,
      8'hf0, 8'hf0,
      32'h0, 32'h0,
      32'h0, 32'h0);
    sync_mon.add_pattern(
      "read_hit", 1'b0,
      32'hffff_ffff, 32'h0000_0200,
      64'h0000_0000_ffff_ffff, 64'h0000_0000_dead_beef,
      8'h00, 8'h00,
      32'h0, 32'h0,
      32'h0, 32'h0);

    // Wait for the named uvm_event in parallel with the matching write.
    fork
      begin
        sync_mon.wait_pattern("start_dut");
        seen = 1'b1;
      end
    join_none
    repeat (2) @(posedge vif.aclk);

    // Matching write: addr 0x200, data 0xdead_beef, wstrb 0x0f.
    t = new("sync_wr_hit");
    t.is_write = 1'b1;
    t.addr     = 32'h0000_0200;
    t.size     = 3'd2;      // 4 bytes
    t.len      = 8'd0;
    t.burst    = 2'b01;
    t.id       = 4'd1;
    t.wdata    = 64'h0000_0000_dead_beef;
    drv.do_transfer(t);
    repeat (10) @(posedge vif.aclk);

    if (sync_mon.get_match_count("start_dut") != 1)
      `uvm_error("VCORE_SYNC", $sformatf("hit: match_count=%0d want 1",
                 sync_mon.get_match_count("start_dut")))
    if (!seen)
      `uvm_error("VCORE_SYNC", "hit: wait_pattern event did not trigger")

    // Non-zero byte lane (addr 0x14, 4B): normalized data/strobe must match.
    t = new("sync_lane");
    t.is_write = 1'b1;
    t.addr     = 32'h0000_0014;
    t.size     = 3'd2;
    t.len      = 8'd0;
    t.burst    = 2'b01;
    t.id       = 4'd5;
    t.wdata    = 64'h0000_0000_0000_0001;
    drv.do_transfer(t);
    repeat (10) @(posedge vif.aclk);
    if (sync_mon.get_match_count("lane32") != 1)
      `uvm_error("VCORE_SYNC", $sformatf("lane32: match_count=%0d want 1",
                 sync_mon.get_match_count("lane32")))

    // Read to the same address -> matches read_hit pattern, must not trigger
    // the write-only start_dut pattern.
    t = new("sync_rd");
    t.is_write = 1'b0;
    t.addr     = 32'h0000_0200;
    t.size     = 3'd2;
    t.len      = 8'd0;
    t.burst    = 2'b01;
    t.id       = 4'd3;
    t.wdata    = 64'h0;
    drv.do_transfer(t);
    repeat (10) @(posedge vif.aclk);

    if (sync_mon.get_match_count("start_dut") != 1)
      `uvm_error("VCORE_SYNC", $sformatf("read: match_count=%0d want 1",
                 sync_mon.get_match_count("start_dut")))
    if (sync_mon.get_match_count("read_hit") != 1)
      `uvm_error("VCORE_SYNC", $sformatf("read_hit: match_count=%0d want 1",
                 sync_mon.get_match_count("read_hit")))

    // Payload mismatch: same address, different data -> must not trigger.
    t = new("sync_wr_miss");
    t.is_write = 1'b1;
    t.addr     = 32'h0000_0200;
    t.size     = 3'd2;
    t.len      = 8'd0;
    t.burst    = 2'b01;
    t.id       = 4'd2;
    t.wdata    = 64'h0000_0000_dead_beee;
    drv.do_transfer(t);
    repeat (10) @(posedge vif.aclk);

    if (sync_mon.get_match_count("start_dut") != 1)
      `uvm_error("VCORE_SYNC", $sformatf("miss: match_count=%0d want 1",
                 sync_mon.get_match_count("start_dut")))

    if (sync_mon.get_match_count("start_dut") == 1 && seen &&
        sync_mon.get_match_count("lane32") == 1 &&
        sync_mon.get_match_count("read_hit") == 1)
      `uvm_info("VCORE_SYNC", "VCORE_SYNC_TEST: PASS", UVM_NONE)
    phase.drop_objection(this);
  endtask
endclass

module vcore_sync_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  axi_if m_axi(.aclk(aclk), .aresetn(aresetn));
  simple_axi_slave slave(.aclk(aclk), .aresetn(aresetn), .s_axi(m_axi));

  initial begin
    aresetn = 1'b0;
    repeat (8) @(posedge aclk);
    aresetn = 1'b1;
  end
  initial begin
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", m_axi);
    run_test("vcore_sync_test");
  end
endmodule
