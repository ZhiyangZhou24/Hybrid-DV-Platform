/*
 * axi_backend_fault_tb.sv - AXI2 backend protocol fault / timeout tests.
 * With mock reverse responder: wrong-seq -> backend fault; no-response +
 * timeout_cycles -> abort and sticky fault (no normal B/R).
 */
`timescale 1ns/1ps
module axi_backend_fault_tb;
  logic aclk = 1'b0, aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int AW = 64, DW = 64, IW = 4;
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
  logic [31:0] wd, rd, brq, pec;
  logic [31:0] timeout_cycles;

  qemu_axi_slave #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW)) dut (
    .aclk, .aresetn,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready, .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready, .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .be_req_valid, .be_req_ready, .be_req_write, .be_req_addr, .be_req_size,
    .be_req_wdata, .be_req_wstrb, .be_rsp_valid, .be_rsp_ready, .be_rsp_rdata,
    .be_rsp_resp, .be_rsp_fault, .fault, .write_done_count(wd),
    .read_done_count(rd), .backend_req_count(brq), .protocol_error_count(pec)
  );
  axi_qemu_backend backend (
    .aclk, .aresetn, .req_valid(be_req_valid), .req_ready(be_req_ready),
    .req_write(be_req_write), .req_addr(be_req_addr), .req_size(be_req_size),
    .req_wdata(be_req_wdata), .req_wstrb(be_req_wstrb),
    .rsp_valid(be_rsp_valid), .rsp_ready(be_rsp_ready), .rsp_rdata(be_rsp_rdata),
    .rsp_resp(be_rsp_resp), .rsp_fault(be_rsp_fault),
    .mmio_enable(1'b0), .timeout_cycles(timeout_cycles)
  );

  int errors;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_BACKEND_FAULT_ERROR: %s", msg); end
  endtask

  initial begin
    string shm; int ret; int tc;
    shm = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm));
    ret = $value$plusargs("TIMEOUT_CYCLES=%d", tc); if (ret == 0) tc = 0;
    timeout_cycles = tc;
    errors = 0;
    awid = 0; awaddr = 0; awlen = 0; awsize = 0; awburst = 1; awprot = 0;
    awmaster_id = 0; awattr = 0; awvalid = 0;
    wdata = 0; wstrb = 0; wlast = 0; wvalid = 0; bready = 0;
    arid = 4'ha; araddr = 64'h4000_0000; arlen = 0; arsize = 3'd2; arburst = 1;
    arprot = 3'b011; armaster_id = 0; arattr = 0; arvalid = 0; rready = 0;
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    if (dpi_bridge_attach(shm, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    $display("AXI_BACKEND_FAULT_READY");
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    repeat (2) @(posedge aclk);
    // Submit one read through S_AXI -> backend -> DPI.
    @(negedge aclk); arvalid = 1;
    do @(posedge aclk); while (!(arvalid && arready));
    @(negedge aclk); arvalid = 0;
    // Wait for sticky frontend fault; must not produce normal R response.
    wait (fault === 1'b1);
    check(rvalid === 1'b0 && bvalid === 1'b0, "fault produces no normal B/R");
    check(arready === 1'b0 && awready === 1'b0 && wready === 1'b0, "fault blocks channels");
    check(brq >= 32'd1, "backend request was submitted once");
    if (errors == 0)
      $display("AXI_BACKEND_FAULT: PASS timeout_cycles=%0d", tc);
    else
      $display("AXI_BACKEND_FAULT: FAIL errors=%0d", errors);
    $finish;
  end
  initial begin
    #500ms;
    $fatal(1, "AXI_BACKEND_FAULT watchdog timeout");
  end
endmodule
