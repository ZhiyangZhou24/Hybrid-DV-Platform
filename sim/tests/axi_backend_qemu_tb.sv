/*
 * axi_backend_qemu_tb.sv - AXI2 QEMU_TRANSACTION_BACKEND real QEMU test.
 * qemu_axi_slave + axi_qemu_backend over async reverse DPI, with paused QEMU.
 * Modes (+MMIO_ENABLE/+EXPECT_MMIO_ALLOWED):
 *   - RAM read/write/boundary/error recovery
 *   - MMIO disabled/opt-in, UARTIBRD whitelist, QEMU-side reverse-mmio denial
 */
`timescale 1ns/1ps
module axi_backend_qemu_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int AW = 64, DW = 64, IW = 4;
  localparam logic [63:0] RAM = 64'h0000_0000_4000_0000;

  logic [IW-1:0] awid, bid, arid, rid;
  logic [AW-1:0] awaddr, araddr;
  logic [7:0] awlen, arlen;
  logic [2:0] awsize, arsize, awprot, arprot;
  logic [1:0] awburst, arburst, bresp, rresp;
  logic [31:0] awmaster_id, awattr, armaster_id, arattr;
  logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic arvalid, arready, rvalid, rready, rlast;
  logic [DW-1:0] wdata, rdata;
  logic [7:0] wstrb;

  logic be_req_valid, be_req_ready, be_req_write;
  logic [63:0] be_req_addr, be_req_wdata, be_rsp_rdata;
  logic [3:0] be_req_size;
  logic [7:0] be_req_wstrb;
  logic be_rsp_valid, be_rsp_ready, be_rsp_fault;
  logic [1:0] be_rsp_resp;
  logic fault;
  logic [31:0] wd_count, rd_count, brq_count, pec_count;
  logic mmio_enable;
  logic [31:0] timeout_cycles;

  qemu_axi_slave #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW)) dut (
    .aclk, .aresetn,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .be_req_valid, .be_req_ready, .be_req_write, .be_req_addr, .be_req_size,
    .be_req_wdata, .be_req_wstrb,
    .be_rsp_valid, .be_rsp_ready, .be_rsp_rdata, .be_rsp_resp, .be_rsp_fault,
    .fault,
    .write_done_count(wd_count), .read_done_count(rd_count),
    .backend_req_count(brq_count), .protocol_error_count(pec_count)
  );

  axi_qemu_backend #(.DEV_ID(0)) backend (
    .aclk, .aresetn,
    .req_valid(be_req_valid), .req_ready(be_req_ready), .req_write(be_req_write),
    .req_addr(be_req_addr), .req_size(be_req_size), .req_wdata(be_req_wdata),
    .req_wstrb(be_req_wstrb),
    .rsp_valid(be_rsp_valid), .rsp_ready(be_rsp_ready), .rsp_rdata(be_rsp_rdata),
    .rsp_resp(be_rsp_resp), .rsp_fault(be_rsp_fault),
    .mmio_enable(mmio_enable), .timeout_cycles(timeout_cycles)
  );

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      $display("AXI_BACKEND_ERROR: %s", msg);
    end
  endtask

  task automatic init_inputs();
    awid = 0; awaddr = 0; awlen = 0; awsize = 0; awburst = 1; awprot = 0;
    awmaster_id = 0; awattr = 0; awvalid = 0;
    wdata = 0; wstrb = 0; wlast = 0; wvalid = 0; bready = 0;
    arid = 0; araddr = 0; arlen = 0; arsize = 0; arburst = 1; arprot = 0;
    armaster_id = 0; arattr = 0; arvalid = 0; rready = 0;
  endtask

  task automatic send_aw_w(input logic [63:0] addr, input logic [3:0] bytes,
                           input logic [63:0] data, input logic [7:0] strb,
                           input logic [3:0] id);
    logic [2:0] sz;
    logic [63:0] lane_data;
    logic aw_done, w_done;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    lane_data = data << (8 * addr[2:0]);
    aw_done = 0; w_done = 0;
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = sz; awlen = 8'd0; awburst = 2'b01;
    awid = id; awprot = 3'b011; awmaster_id = 32'h1; awattr = 32'h2; awvalid = 1;
    wdata = lane_data; wstrb = strb; wlast = 1; wvalid = 1;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (awvalid && awready) aw_done = 1;
      if (wvalid && wready) w_done = 1;
      @(negedge aclk);
      if (aw_done) awvalid = 0;
      if (w_done) wvalid = 0;
    end
  endtask

  task automatic wait_b(output logic [3:0] id_o, output logic [1:0] resp_o);
    wait (bvalid === 1'b1);
    @(negedge aclk);
    id_o = bid; resp_o = bresp;
    bready = 1;
    @(posedge aclk);
    @(negedge aclk); bready = 0;
  endtask

  task automatic send_ar(input logic [63:0] addr, input logic [3:0] bytes,
                         input logic [3:0] id);
    logic [2:0] sz;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    @(negedge aclk);
    araddr = addr[AW-1:0]; arsize = sz; arlen = 8'd0; arburst = 2'b01;
    arid = id; arprot = 3'b011; armaster_id = 32'h3; arattr = 32'h4; arvalid = 1;
    do @(posedge aclk); while (!(arvalid && arready));
    @(negedge aclk); arvalid = 0;
  endtask

  task automatic wait_r(output logic [63:0] data_raw, output logic [1:0] resp,
                        output logic [3:0] id_o, output logic last);
    wait (rvalid === 1'b1);
    @(negedge aclk);
    data_raw = rdata; resp = rresp; id_o = rid; last = rlast;
    rready = 1;
    @(posedge aclk);
    @(negedge aclk); rready = 0;
  endtask

  task automatic wr(input logic [63:0] addr, input logic [3:0] bytes,
                    input logic [63:0] data, input logic [7:0] strb,
                    input logic [3:0] id, output logic [1:0] resp);
    logic [3:0] bi;
    send_aw_w(addr, bytes, data, strb, id);
    wait_b(bi, resp);
    check(bi == id, "write BID mismatch");
  endtask

  task automatic rd(input logic [63:0] addr, input logic [3:0] bytes,
                    input logic [3:0] id, output logic [63:0] raw,
                    output logic [1:0] resp);
    logic [3:0] ri; logic ll;
    send_ar(addr, bytes, id);
    wait_r(raw, resp, ri, ll);
    check(ri == id && ll, "read RID/RLAST mismatch");
  endtask

  logic [1:0] resp;
  logic [63:0] raw;
  bit mmio_cfg, expect_mmio_allowed;
  int ret;

  initial begin
    string shm_path;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    ret = $value$plusargs("MMIO_ENABLE=%d", mmio_cfg); if (ret == 0) mmio_cfg = 0;
    ret = $value$plusargs("EXPECT_MMIO_ALLOWED=%d", expect_mmio_allowed); if (ret == 0) expect_mmio_allowed = 0;
    ret = $value$plusargs("TIMEOUT_CYCLES=%d", timeout_cycles); if (ret == 0) timeout_cycles = 0;
    mmio_enable = mmio_cfg;
    init_inputs();
    aresetn = 0;
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed: %s", shm_path);
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "bridge ready failed");
    $display("AXI_BACKEND_READY");
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    repeat (2) @(posedge aclk);

    // 1. RAM write/read including narrow lane4 and 8-byte boundary.
    wr(RAM + 'h00, 4'd4, 64'h11223344, 8'h0f, 4'h1, resp);
    check(resp == 2'b00, "RAM 4B write OKAY");
    rd(RAM + 'h00, 4'd4, 4'h2, raw, resp);
    check(resp == 2'b00 && raw == 64'h11223344, "RAM 4B readback");
    wr(RAM + 'h10, 4'd8, 64'h1122334455667788, 8'hff, 4'h3, resp);
    check(resp == 2'b00, "RAM 8B write OKAY");
    rd(RAM + 'h10, 4'd8, 4'h4, raw, resp);
    check(resp == 2'b00 && raw == 64'h1122334455667788, "RAM 8B readback");
    wr(RAM + 'h24, 4'd4, 64'haabbccdd, 8'hf0, 4'h5, resp);
    check(resp == 2'b00, "RAM lane4 write OKAY");
    rd(RAM + 'h24, 4'd4, 4'h6, raw, resp);
    check(resp == 2'b00 && raw == (64'haabbccdd << 32), "RAM lane4 readback");
    wr(RAM + 'h0ffc, 4'd4, 64'h5a5aa5a5, 8'hf0, 4'h7, resp);
    check(resp == 2'b00, "RAM last word write OKAY");
    rd(RAM + 'h0ffc, 4'd4, 4'h8, raw, resp);
    check(resp == 2'b00 && raw == (64'h5a5aa5a5 << 32), "RAM last word readback");

    // 2. Address/permission denial and recovery.
    rd(64'h50000000, 4'd4, 4'h9, raw, resp);
    check(resp == 2'b11, "out-of-RAM -> DECERR");
    rd(64'h0e000000, 4'd4, 4'ha, raw, resp);
    check(resp == 2'b11, "proxy reentry -> DECERR");
    rd(64'h08000000, 4'd4, 4'hb, raw, resp);
    check(resp == 2'b11, "GIC -> DECERR");
    rd(64'h10000000, 4'd4, 4'hc, raw, resp);
    check(resp == 2'b11, "PCIe MMIO -> DECERR");
    rd(RAM + 'h02, 4'd4, 4'hd, raw, resp);
    check(resp == 2'b11, "unaligned -> DECERR");
    rd(RAM + 'h00, 4'd4, 4'he, raw, resp);
    check(resp == 2'b00 && raw == 64'h11223344, "recovery after denied accesses");

    // 3. PL011 MMIO policy (disabled/opt-in; QEMU side also enforced).
    wr(64'h09000024, 4'd4, 64'h1234, 8'hf0, 4'hf, resp);
    if (!mmio_cfg) begin
      check(resp == 2'b11, "MMIO disabled -> DECERR");
      rd(64'h09000024, 4'd4, 4'h1, raw, resp);
      check(resp == 2'b11, "MMIO disabled read -> DECERR");
    end else if (!expect_mmio_allowed) begin
      check(resp == 2'b11, "SV opt-in but QEMU reverse-mmio off -> QEMU DECERR");
      rd(64'h09000024, 4'd4, 4'h1, raw, resp);
      check(resp == 2'b11, "QEMU-side MMIO denial read");
    end else begin
      check(resp == 2'b00, "UARTIBRD opt-in write OKAY");
      rd(64'h09000024, 4'd4, 4'h1, raw, resp);
      check(resp == 2'b00 && raw == (64'h1234 << 32), "UARTIBRD opt-in readback");
    end
    // Non-whitelisted UARTFBRD and wrong width always DECERR.
    rd(64'h09000028, 4'd4, 4'h2, raw, resp);
    check(resp == 2'b11, "UARTFBRD not in whitelist -> DECERR");
    rd(64'h09000024, 4'd2, 4'h3, raw, resp);
    check(resp == 2'b11, "UARTIBRD wrong width -> DECERR");
    rd(64'h09000000, 4'd4, 4'h4, raw, resp);
    check(resp == 2'b11, "PL011 other register -> DECERR");
    rd(RAM + 'h00, 4'd4, 4'h5, raw, resp);
    check(resp == 2'b00 && raw == 64'h11223344, "final RAM recovery");

    if (errors == 0)
      $display("AXI_BACKEND_QEMU: PASS mmio_enable=%0d expect_allowed=%0d", mmio_cfg, expect_mmio_allowed);
    else
      $display("AXI_BACKEND_QEMU: FAIL errors=%0d", errors);
    $finish;
  end
  initial begin
    #2000ms;
    $fatal(1, "AXI_BACKEND_QEMU watchdog timeout");
  end
endmodule
