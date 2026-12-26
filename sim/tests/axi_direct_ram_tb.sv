/*
 * axi_direct_ram_tb.sv - AXI-15 direct shared-RAM backend regression.
 *
 * Verifies explicit enable/policy checks, CPU/DMA ownership, barrier,
 * cancel/drain/reuse, byte/narrow writes and rejection of MMIO/proxy,
 * unmapped, wrong-owner, disabled, misaligned and sparse-strobe accesses.
 */
`timescale 1ns/1ps
`include "cosim_dpi.svh"
module axi_direct_ram_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam logic [63:0] BASE = 64'h0000_0000_4000_0000;
  localparam int RAMSZ = 65536;

  logic req_valid, req_ready;
  logic req_write;
  logic [63:0] req_addr, req_wdata;
  logic [3:0] req_size;
  logic [7:0] req_wstrb;
  logic rsp_valid, rsp_ready;
  logic [63:0] rsp_rdata;
  logic [1:0] rsp_resp;
  logic rsp_fault;
  logic enable, owner_valid;
  logic [1:0] owner, req_owner;
  logic barrier_req, barrier_ack, drain_req, cancel_req, drain_done;
  logic [31:0] direct_read_count, direct_write_count, denied_count;
  logic [31:0] cancel_drain_count;

  axi_direct_ram_backend dut (.*);

  int errors = 0;
  int checks = 0;
  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("AXI15_ERROR: %s", msg);
    end
  endtask

  string shm_path, ram_path;
  integer fi;

  task automatic do_request(input logic wr, input logic [63:0] addr,
                            input logic [3:0] size, input logic [63:0] wd,
                            input logic [7:0] strb,
                            output logic [63:0] rd,
                            output logic [1:0] resp);
    @(negedge aclk);
    req_valid = 1; req_write = wr; req_addr = addr; req_size = size;
    req_wdata = wd; req_wstrb = strb;
    do @(posedge aclk); while (!(req_valid && req_ready));
    @(negedge aclk); req_valid = 0;
    wait (rsp_valid === 1'b1);
    @(negedge aclk);
    rd = rsp_rdata; resp = rsp_resp;
    rsp_ready = 1;
    @(posedge aclk);
    @(negedge aclk); rsp_ready = 0;
  endtask

  task automatic expect_blocked_request(input logic wr, input logic [63:0] addr,
                                        input logic [3:0] size,
                                        input string msg);
    @(negedge aclk);
    req_valid = 1; req_write = wr; req_addr = addr; req_size = size;
    req_wdata = 64'hdead; req_wstrb = 8'hff;
    @(posedge aclk);
    check(req_ready == 1'b0, msg);
    @(negedge aclk); req_valid = 0;
  endtask

  initial begin
    logic [63:0] rd;
    logic [1:0] resp;
    logic [31:0] d0, a0;
    if (!$value$plusargs("SHM=%s", shm_path)) begin
      $display("AXI15_ERROR: missing +SHM"); $fatal(1, "missing shm");
    end
    if (!$value$plusargs("RAM=%s", ram_path)) begin
      $display("AXI15_ERROR: missing +RAM"); $fatal(1, "missing ram");
    end
    if (dpi_bridge_attach(shm_path, 0) != 0) begin
      $display("AXI15_ERROR: attach failed"); $fatal(1, "attach");
    end
    dpi_bridge_set_ram(BASE, RAMSZ);
    if (dpi_bridge_ram_map(ram_path) != 0) begin
      $display("AXI15_ERROR: ram map failed"); $fatal(1, "ram map");
    end
    /* Preload an initial pattern through DPI. */
    dpi_bridge_ram_write64(0, 64'h1122_3344_5566_7788, 64'hff);
    dpi_bridge_ram_write64(8, 64'haabb_ccdd_eeff_0011, 64'hff);

    req_valid = 0; req_write = 0; req_addr = 0; req_wdata = 0; req_size = 0;
    req_wstrb = 0; rsp_ready = 0; enable = 1; owner_valid = 1; owner = 2'd1;
    req_owner = 2'd1; barrier_req = 0; drain_req = 0; cancel_req = 0;
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    /* 1. Authorized CPU 8-byte read/write on mapped shared RAM. */
    do_request(1'b0, BASE, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'h1122_3344_5566_7788,
          "CPU 8-byte read preloaded pattern");
    do_request(1'b1, BASE, 4'd8, 64'h0123_4567_89ab_cdef, 8'hff, rd, resp);
    check(resp == 2'b00 && direct_write_count == 1, "CPU 8-byte write OKAY");
    do_request(1'b0, BASE, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'h0123_4567_89ab_cdef,
          "CPU read-after-write direct RAM");
    /* Byte/narrow writes verify byte enables and no outside clobber. */
    do_request(1'b1, BASE + 64'h1, 4'd1, 64'h0000_0000_0000_00aa, 8'h01,
               rd, resp);
    check(resp == 2'b00, "byte write at offset1");
    do_request(1'b1, BASE + 64'h4, 4'd2, 64'h0000_0000_0000_beef, 8'h03,
               rd, resp);
    check(resp == 2'b00, "16-bit write at offset4");
    do_request(1'b1, BASE + 64'h8, 4'd4, 64'h0000_0000_1234_5678, 8'h0f,
               rd, resp);
    check(resp == 2'b00, "32-bit write at offset8");
    do_request(1'b0, BASE, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'h0123_beef_89ab_aaef,
          "narrow writes byte-lane composition");
    do_request(1'b0, BASE + 64'h8, 4'd4, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'h1234_5678,
          "32-bit read after narrow writes");
    /* INC-05: declared range change invalidates old actual mapping; reject
     * whole request without partial write; failed remap stays invalid. */
    dpi_bridge_set_ram(BASE, RAMSZ + 4096);
    check(dpi_bridge_ram_valid(0, 8) == 0,
          "expanded RAM declaration invalidates actual mapping");
    do_request(1'b1, BASE, 4'd8, 64'hffff_ffff_ffff_ffff, 8'hff, rd, resp);
    check(resp == 2'b11, "write through invalidated RAM mapping rejected DECERR");
    check(dpi_bridge_ram_map(ram_path) != 0,
          "oversized remap of 64KiB file rejected");
    dpi_bridge_set_ram(BASE, RAMSZ);
    check(dpi_bridge_ram_map(ram_path) == 0, "restore mapped RAM after valid decl");
    do_request(1'b0, BASE, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'h0123_beef_89ab_aaef,
          "RAM contents preserved across invalidated mapping/remap");

    /* 2. Rejections: disabled, wrong owner, MMIO, proxy, unmapped, shape. */
    d0 = denied_count;
    enable = 0;
    do_request(1'b0, BASE, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b11 && denied_count == d0 + 1,
          "disabled backend rejects DECERR");
    enable = 1;
    owner = 2'd2; req_owner = 2'd1;
    do_request(1'b0, BASE, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b11 && denied_count == d0 + 2,
          "wrong owner rejects DECERR");
    owner = 2'd1; req_owner = 2'd1;
    do_request(1'b0, 64'h0900_0024, 4'd4, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b11, "MMIO PL011 whitelist rejected from direct RAM");
    do_request(1'b0, 64'h0e00_0000, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b11, "proxy window rejected from direct RAM");
    do_request(1'b0, BASE + RAMSZ, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b11, "unmapped beyond RAM rejected DECERR");
    do_request(1'b0, BASE + 64'h1, 4'd4, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b10, "misaligned direct access rejected SLVERR");
    do_request(1'b1, BASE + 64'h20, 4'd8, 64'hffff, 8'h0f, rd, resp);
    check(resp == 2'b10, "sparse WSTRB rejected SLVERR");
    do_request(1'b1, BASE + 64'h20, 4'd8, 64'hfeed_face, 8'h00, rd, resp);
    check(resp == 2'b00, "zero WSTRB direct write no side effect OKAY");
    do_request(1'b0, BASE + 64'h20, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'd0, "rejected/zero writes leave RAM unchanged");
    /* 3. H02 barrier + ownership transfer CPU -> DMA -> CPU. */
    @(negedge aclk);
    barrier_req = 1;
    @(posedge aclk);
    @(negedge aclk);
    check(barrier_ack == 1'b1, "barrier ack when idle");
    expect_blocked_request(1'b0, BASE, 4'd8, "request blocked while barrier held");
    barrier_req = 0;
    owner = 2'd2; req_owner = 2'd2;
    do_request(1'b1, BASE + 64'h40, 4'd8, 64'hdead_beef_0000_0042, 8'hff,
               rd, resp);
    check(resp == 2'b00, "DMA owner write after barrier");
    barrier_req = 1;
    @(posedge aclk);
    @(negedge aclk);
    check(barrier_ack == 1'b1, "barrier ack after DMA write");
    barrier_req = 0;
    owner = 2'd1; req_owner = 2'd1;
    do_request(1'b0, BASE + 64'h40, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'hdead_beef_0000_0042,
          "CPU reuse reads DMA-written RAM after barrier");

    /* 4. Cancel/drain while pending response; block until drained. */
    @(negedge aclk);
    req_valid = 1; req_write = 0; req_addr = BASE; req_size = 4'd8;
    req_wdata = 0; req_wstrb = 0;
    do @(posedge aclk); while (!(req_valid && req_ready));
    @(negedge aclk); req_valid = 0;
    wait (rsp_valid === 1'b1);
    @(negedge aclk);
    drain_req = 1;
    cancel_req = 1;
    @(posedge aclk);
    @(negedge aclk);
    check(rsp_valid == 1'b0 && drain_done == 1'b1,
          "cancel clears pending response and drain_done");
    check(cancel_drain_count == 1, "cancel drain count");
    expect_blocked_request(1'b1, BASE + 64'h80, 4'd8,
                           "new direct access blocked during drain_req");
    cancel_req = 0;
    expect_blocked_request(1'b1, BASE + 64'h80, 4'd8,
                           "drain_req still blocks request until deassert");
    /* deassert drain and reuse */
    @(negedge aclk); drain_req = 0;
    @(posedge aclk);
    do_request(1'b1, BASE + 64'h80, 4'd8, 64'h1234_5678_9abc_def0, 8'hff,
               rd, resp);
    check(resp == 2'b00, "reuse after drain deassert");
    do_request(1'b0, BASE + 64'h80, 4'd8, 64'd0, 8'd0, rd, resp);
    check(resp == 2'b00 && rd == 64'h1234_5678_9abc_def0,
          "RAM content after drain/reuse");

    if (errors) begin
      $display("AXI15_DIRECT_RAM_TEST: FAIL errors=%0d checks=%0d", errors, checks);
      $fatal(1, "AXI-15 test failed");
    end
    $display("AXI15_DIRECT_RAM_TEST: PASS checks=%0d reads=%0d writes=%0d denied=%0d cancels=%0d",
             checks, direct_read_count, direct_write_count, denied_count,
             cancel_drain_count);
    $finish;
  end
endmodule
