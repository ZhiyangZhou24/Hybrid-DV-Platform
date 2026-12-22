/*
 * axi_master_tb.sv - L1 unit testbench for axi_master_agent (UVM driver).
 *
 * A small AXI4 slave memory model with periodic ready backpressure verifies:
 *   - single-beat 8B / 4B lane accesses
 *   - INCR burst write/read (4 beats)
 *   - FIXED burst write/read
 *   - WRAP burst address order
 *   - narrow/partial byte write strobe
 *   - SLVERR on out-of-range single and burst accesses
 * Prints AXI_MASTER_TEST: PASS on success.
 */
`timescale 1ns/1ps
`include "uvm_macros.svh"
import uvm_pkg::*;
`include "axi_if.sv"
`include "axi_item.sv"
`include "axi_master_agent.sv"
`include "axi_protocol_checker.sv"

`include "simple_axi_slave.sv"


class axi_master_test extends uvm_test;
  `uvm_component_utils(axi_master_test)

  axi_master_driver drv;
  int errors = 0;
  bit [7:0] shadow [0:4095];
  int unsigned lfsr = 32'h13579bdf;

  function new(string name = "axi_master_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    drv = axi_master_driver::type_id::create("drv", this);
  endfunction

  task automatic check_cond(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      `uvm_error("AXI_TEST", msg)
    end
  endtask

  function automatic int unsigned rnd();
    lfsr = (lfsr << 13) ^ lfsr;
    lfsr = (lfsr >> 17) ^ lfsr;
    lfsr = (lfsr << 5) ^ lfsr;
    return lfsr;
  endfunction

  function automatic bit [63:0] shadow_read64(input int unsigned addr);
    bit [63:0] v;
    for (int i = 0; i < 8; i++)
      v[8*i +: 8] = shadow[addr + i];
    return v;
  endfunction

  function automatic void shadow_write64(input int unsigned addr,
                                         input bit [63:0] data);
    for (int i = 0; i < 8; i++)
      shadow[addr + i] = data[8*i +: 8];
  endfunction

  task automatic single_wr(input logic [31:0] addr, input logic [2:0] size,
                           input logic [63:0] data, output logic [1:0] resp);
    axi_item t;
    t = new("single_wr");
    t.is_write = 1; t.addr = addr; t.size = size; t.wdata = data;
    t.len = 0; t.burst = 2'b01; t.id = 4'h3;
    drv.do_transfer(t);
    resp = t.resp;
  endtask

  task automatic single_rd(input logic [31:0] addr, input logic [2:0] size,
                           output logic [63:0] data, output logic [1:0] resp);
    axi_item t;
    t = new("single_rd");
    t.is_write = 0; t.addr = addr; t.size = size;
    t.len = 0; t.burst = 2'b01; t.id = 4'h4;
    drv.do_transfer(t);
    data = t.rdata; resp = t.resp;
  endtask

  task run_phase(uvm_phase phase);
    axi_item t;
    logic [1:0] resp;
    logic [63:0] data;
    int i;

    phase.raise_objection(this);
    wait (drv.vif.aresetn === 1'b1);
    repeat (4) @(posedge drv.vif.aclk);

    /* 1. single 8B write/read */
    single_wr(32'h0020, 3, 64'h1122_3344_5566_7788, resp);
    check_cond(resp == 0, "single 8B write resp");
    single_rd(32'h0020, 3, data, resp);
    check_cond(resp == 0 && data == 64'h1122_3344_5566_7788,
          $sformatf("single 8B read got 0x%016h", data));

    /* 2. single 4B write/read at lane 4 */
    single_wr(32'h0024, 2, 64'hcafe_babe, resp);
    check_cond(resp == 0, "single 4B write resp");
    single_rd(32'h0024, 2, data, resp);
    check_cond(resp == 0 && data[31:0] == 32'hcafe_babe,
          $sformatf("single 4B read got 0x%08h", data[31:0]));

    /* 3. INCR burst: 4 x 8B at 0x100 */
    t = new("incr_wr");
    t.is_write = 1; t.addr = 32'h0100; t.size = 3; t.len = 3;
    t.burst = 2'b01; t.id = 4'h5;
    for (i = 0; i < 4; i++)
      t.wdata_beats.push_back(64'hA000_0000_0000_0000 + i);
    drv.do_transfer(t);
    check_cond(t.resp == 0, "INCR burst write resp");
    t = new("incr_rd");
    t.is_write = 0; t.addr = 32'h0100; t.size = 3; t.len = 3;
    t.burst = 2'b01; t.id = 4'h6;
    drv.do_transfer(t);
    check_cond(t.resp == 0 && t.rdata_beats.size() == 4,
          "INCR burst read resp/beats");
    for (i = 0; i < 4; i++)
      check_cond(i < t.rdata_beats.size() &&
            t.rdata_beats[i] == (64'hA000_0000_0000_0000 + i),
            $sformatf("INCR beat %0d data", i));

    /* 4. FIXED burst: 4 x 8B at 0x200; last beat value stays */
    t = new("fixed_wr");
    t.is_write = 1; t.addr = 32'h0200; t.size = 3; t.len = 3;
    t.burst = 2'b00; t.id = 4'h7;
    for (i = 0; i < 4; i++)
      t.wdata_beats.push_back(64'hB000_0000_0000_0000 + i);
    drv.do_transfer(t);
    check_cond(t.resp == 0, "FIXED burst write resp");
    t = new("fixed_rd");
    t.is_write = 0; t.addr = 32'h0200; t.size = 3; t.len = 3;
    t.burst = 2'b00; t.id = 4'h8;
    drv.do_transfer(t);
    check_cond(t.resp == 0 && t.rdata_beats.size() == 4, "FIXED burst read");
    for (i = 0; i < 4; i++)
      check_cond(i < t.rdata_beats.size() &&
            t.rdata_beats[i] == 64'hB000_0000_0000_0003,
            $sformatf("FIXED beat %0d data", i));

    /* 5. WRAP burst: 4 x 4B starting at 0x304 (block 0x300..0x30f) */
    t = new("wrap_wr");
    t.is_write = 1; t.addr = 32'h0304; t.size = 2; t.len = 3;
    t.burst = 2'b10; t.id = 4'h9;
    t.wdata_beats.push_back(64'h11);
    t.wdata_beats.push_back(64'h22);
    t.wdata_beats.push_back(64'h33);
    t.wdata_beats.push_back(64'h44);
    drv.do_transfer(t);
    check_cond(t.resp == 0, "WRAP burst write resp");
    t = new("wrap_rd");
    t.is_write = 0; t.addr = 32'h0300; t.size = 2; t.len = 3;
    t.burst = 2'b01; t.id = 4'hA;
    drv.do_transfer(t);
    check_cond(t.resp == 0 && t.rdata_beats.size() == 4, "WRAP readback beats");
    if (t.rdata_beats.size() == 4) begin
      check_cond(t.rdata_beats[0][31:0] == 32'h44, "WRAP readback 0x300");
      check_cond(t.rdata_beats[1][31:0] == 32'h11, "WRAP readback 0x304");
      check_cond(t.rdata_beats[2][31:0] == 32'h22, "WRAP readback 0x308");
      check_cond(t.rdata_beats[3][31:0] == 32'h33, "WRAP readback 0x30c");
    end

    /* 6. narrow/partial byte write with strobe */
    single_wr(32'h0400, 3, 64'h0102_0304_0506_0708, resp);
    single_wr(32'h0401, 0, 64'h0000_0000_0000_00ee, resp);
    single_rd(32'h0400, 3, data, resp);
    check_cond(resp == 0 && data == 64'h0102_0304_0506_ee08,
          $sformatf("byte write merged got 0x%016h", data));

    /* 7. error responses: out-of-range single + burst crossing 4KiB */
    single_wr(32'h1000, 3, 64'hdead_beef, resp);
    check_cond(resp == 2, $sformatf("out-of-range write resp=%0d", resp));
    single_rd(32'h1000, 3, data, resp);
    check_cond(resp == 2, $sformatf("out-of-range read resp=%0d", resp));
    t = new("cross_wr");
    t.is_write = 1; t.addr = 32'h0ff0; t.size = 3; t.len = 3;
    t.burst = 2'b01; t.id = 4'hB;
    for (i = 0; i < 4; i++) t.wdata_beats.push_back(64'h55);
    drv.do_transfer(t);
    check_cond(t.resp == 2, $sformatf("4K-cross write resp=%0d", t.resp));

    /* 8. deterministic random burst traffic (200 transactions, 8B aligned) */
    for (i = 0; i < 4096; i++)
      shadow[i] = i[7:0] ^ 8'h5a;
    for (int it = 0; it < 200; it++) begin
      int unsigned addr, id, len, burst, block, b;
      int unsigned beats;
      bit is_write;
      t = new("rand");
      is_write = rnd() & 1;
      burst = (rnd() % 3 == 0) ? 2'b00 : ((rnd() % 2 == 0) ? 2'b01 : 2'b10);
      if (burst == 2'b10)
        case (rnd() % 4)
          0: len = 0;
          1: len = 1;
          2: len = 3;
          default: len = 7;
        endcase
      else
        len = rnd() % 8;
      beats = len + 1;
      /* stay in untouched region 32'h800..0xDFF (1536B) */
      if (burst == 2'b10) begin
        block = 8 * beats;
        addr = 32'h800 + ((rnd() % (1536 / block)) * block);
      end else if (burst == 2'b01) begin
        addr = 32'h800 + ((rnd() % (192 - beats)) * 8);
      end else begin
        addr = 32'h800 + ((rnd() % 190) * 8);
      end
      id = rnd() % 16;
      t.is_write = is_write;
      t.addr = addr;
      t.size = 3;
      t.len = len[7:0];
      t.burst = burst[1:0];
      t.id = id[3:0];
      if (is_write) begin
        for (b = 0; b < beats; b++)
          t.wdata_beats.push_back({rnd(), rnd()} & 64'hffff_ffff_ffff_ffff);
      end
      drv.do_transfer(t);
      check_cond(t.resp == 0, $sformatf("random txn %0d resp=%0d", it, t.resp));
      if (is_write) begin
        for (b = 0; b < beats; b++) begin
          int unsigned ba = drv.beat_addr(t, b);
          shadow_write64(ba, t.wdata_beats[b]);
        end
      end else begin
        check_cond(t.rdata_beats.size() == beats,
                   $sformatf("random txn %0d read beats %0d", it, t.rdata_beats.size()));
        for (b = 0; b < beats && b < t.rdata_beats.size(); b++) begin
          int unsigned ba = drv.beat_addr(t, b);
          check_cond(t.rdata_beats[b] == shadow_read64(ba),
                     $sformatf("random txn %0d beat %0d readback", it, b));
        end
      end
    end

    if (errors == 0) begin
      `uvm_info("AXI_TEST", "AXI_MASTER_TEST: PASS", UVM_NONE)
    end else begin
      `uvm_error("AXI_TEST", $sformatf("AXI_MASTER_TEST: FAIL (%0d errors)", errors))
    end
    phase.drop_objection(this);
  endtask
endclass

module axi_master_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  axi_if m_axi(.aclk(aclk), .aresetn(aresetn));

  simple_axi_slave slave (
    .aclk(aclk),
    .aresetn(aresetn),
    .s_axi(m_axi)
  );
  axi_protocol_checker chk(.s_axi(m_axi));

  initial begin
    aresetn = 1'b0;
    repeat (8) @(posedge aclk);
    aresetn = 1'b1;
  end

  initial begin
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", m_axi);
    run_test("axi_master_test");
  end
  final begin
    if (chk.error_count != 0)
      $display("AXI_PROTOCOL_ERROR_TOTAL: %0d", chk.error_count);
  end
endmodule
