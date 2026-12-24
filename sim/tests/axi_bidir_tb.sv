/*
 * axi_bidir_tb.sv - AXI2-BIDIR-001 five-channel bidirectional closed loop.
 * QEMU CPU -> M_AXI -> DUT -> S_AXI -> qemu_axi_slave -> async reverse DPI ->
 * QEMU RAM descriptor -> S_AXI R -> DUT -> M_AXI B -> guest result check.
 */
`timescale 1ns/1ps
module axi_bidir_tb;
  logic aclk = 1'b0, aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int IDW = 4;

  // Forward M_AXI wires (32-bit proxy offset)
  logic [IDW-1:0] f_awid, f_bid, f_arid, f_rid;
  logic [31:0] f_awaddr, f_araddr, f_awmaster_id, f_awattr, f_armaster_id, f_arattr;
  logic [7:0] f_awlen, f_arlen;
  logic [2:0] f_awsize, f_arsize, f_awprot, f_arprot;
  logic [1:0] f_awburst, f_arburst, f_bresp, f_rresp;
  logic f_awvalid, f_awready, f_wvalid, f_wready, f_wlast, f_bvalid, f_bready;
  logic f_arvalid, f_arready, f_rvalid, f_rready, f_rlast;
  logic [63:0] f_wdata, f_rdata;
  logic [7:0] f_wstrb;
  // Reverse S_AXI wires (64-bit system physical)
  logic [IDW-1:0] r_awid, r_bid, r_arid, r_rid;
  logic [63:0] r_awaddr, r_araddr;
  logic [7:0] r_awlen, r_arlen;
  logic [2:0] r_awsize, r_arsize, r_awprot, r_arprot;
  logic [1:0] r_awburst, r_arburst, r_bresp, r_rresp;
  logic [31:0] r_awmaster_id, r_awattr, r_armaster_id, r_arattr;
  logic r_awvalid, r_awready, r_wvalid, r_wready, r_wlast, r_bvalid, r_bready;
  logic r_arvalid, r_arready, r_rvalid, r_rready, r_rlast;
  logic [63:0] r_wdata, r_rdata;
  logic [7:0] r_wstrb;
  logic enable, finished, busy;
  logic [31:0] finish_code, txn_count, error_count;
  logic dut_irq;
  logic [31:0] dut_result, dut_rev_reads;

  qemu_axi_master #(
    .ADDR_WIDTH(32), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .ADDR_BASE(64'h0),
    .ADD_BASE_TO_BFM(1'b0), .DEBUG_HANDLE(1'b1), .DEBUG_BASE(64'hF000)
  ) u_master (
    .aclk, .aresetn, .enable, .finished, .finish_code, .txn_count, .error_count,
    .awid(f_awid), .awaddr(f_awaddr), .awlen(f_awlen), .awsize(f_awsize),
    .awburst(f_awburst), .awprot(f_awprot), .awmaster_id(f_awmaster_id),
    .awattr(f_awattr), .awvalid(f_awvalid), .awready(f_awready),
    .wdata(f_wdata), .wstrb(f_wstrb), .wlast(f_wlast), .wvalid(f_wvalid), .wready(f_wready),
    .bid(f_bid), .bresp(f_bresp), .bvalid(f_bvalid), .bready(f_bready),
    .arid(f_arid), .araddr(f_araddr), .arlen(f_arlen), .arsize(f_arsize),
    .arburst(f_arburst), .arprot(f_arprot), .armaster_id(f_armaster_id),
    .arattr(f_arattr), .arvalid(f_arvalid), .arready(f_arready),
    .rid(f_rid), .rdata(f_rdata), .rresp(f_rresp), .rlast(f_rlast),
    .rvalid(f_rvalid), .rready(f_rready), .busy(busy)
  );

  axi_bidir_dut #(.DESC_ADDR(64'h0000_0000_4000_0000), .ID_WIDTH(IDW)) dut (
    .aclk, .aresetn,
    .awid(f_awid), .awaddr(f_awaddr), .awlen(f_awlen), .awsize(f_awsize),
    .awburst(f_awburst), .awprot(f_awprot), .awmaster_id(f_awmaster_id),
    .awattr(f_awattr), .awvalid(f_awvalid), .awready(f_awready),
    .wdata(f_wdata), .wstrb(f_wstrb), .wlast(f_wlast), .wvalid(f_wvalid), .wready(f_wready),
    .bid(f_bid), .bresp(f_bresp), .bvalid(f_bvalid), .bready(f_bready),
    .arid(f_arid), .araddr(f_araddr), .arlen(f_arlen), .arsize(f_arsize),
    .arburst(f_arburst), .arprot(f_arprot), .armaster_id(f_armaster_id),
    .arattr(f_arattr), .arvalid(f_arvalid), .arready(f_arready),
    .rid(f_rid), .rdata(f_rdata), .rresp(f_rresp), .rlast(f_rlast),
    .rvalid(f_rvalid), .rready(f_rready),
    .rev_arid(r_arid), .rev_araddr(r_araddr), .rev_arlen(r_arlen),
    .rev_arsize(r_arsize), .rev_arburst(r_arburst), .rev_arprot(r_arprot),
    .rev_armaster_id(r_armaster_id), .rev_arattr(r_arattr),
    .rev_arvalid(r_arvalid), .rev_arready(r_arready),
    .rev_rid(r_rid), .rev_rdata(r_rdata), .rev_rresp(r_rresp),
    .rev_rlast(r_rlast), .rev_rvalid(r_rvalid), .rev_rready(r_rready),
    .irq(dut_irq), .result_value(dut_result), .reverse_read_count(dut_rev_reads)
  );

  logic be_req_valid, be_req_ready, be_req_write;
  logic [63:0] be_req_addr, be_req_wdata, be_rsp_rdata;
  logic [3:0] be_req_size;
  logic [7:0] be_req_wstrb;
  logic be_rsp_valid, be_rsp_ready, be_rsp_fault;
  logic [1:0] be_rsp_resp;
  logic slv_fault;
  logic [31:0] slv_wd, slv_rd, slv_brq, slv_pec;

  qemu_axi_slave #(.ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW)) u_slave (
    .aclk, .aresetn,
    .awid(r_awid), .awaddr(r_awaddr), .awlen(r_awlen), .awsize(r_awsize),
    .awburst(r_awburst), .awprot(r_awprot), .awmaster_id(r_awmaster_id),
    .awattr(r_awattr), .awvalid(r_awvalid), .awready(r_awready),
    .wdata(r_wdata), .wstrb(r_wstrb), .wlast(r_wlast), .wvalid(r_wvalid), .wready(r_wready),
    .bid(r_bid), .bresp(r_bresp), .bvalid(r_bvalid), .bready(r_bready),
    .arid(r_arid), .araddr(r_araddr), .arlen(r_arlen), .arsize(r_arsize),
    .arburst(r_arburst), .arprot(r_arprot), .armaster_id(r_armaster_id),
    .arattr(r_arattr), .arvalid(r_arvalid), .arready(r_arready),
    .rid(r_rid), .rdata(r_rdata), .rresp(r_rresp), .rlast(r_rlast),
    .rvalid(r_rvalid), .rready(r_rready),
    .be_req_valid, .be_req_ready, .be_req_write, .be_req_addr, .be_req_size,
    .be_req_wdata, .be_req_wstrb, .be_rsp_valid, .be_rsp_ready,
    .be_rsp_rdata, .be_rsp_resp, .be_rsp_fault, .fault(slv_fault),
    .write_done_count(slv_wd), .read_done_count(slv_rd),
    .backend_req_count(slv_brq), .protocol_error_count(slv_pec)
  );
  axi_qemu_backend #(.DEV_ID(0)) u_backend (
    .aclk, .aresetn, .req_valid(be_req_valid), .req_ready(be_req_ready),
    .req_write(be_req_write), .req_addr(be_req_addr), .req_size(be_req_size),
    .req_wdata(be_req_wdata), .req_wstrb(be_req_wstrb),
    .rsp_valid(be_rsp_valid), .rsp_ready(be_rsp_ready), .rsp_rdata(be_rsp_rdata),
    .rsp_resp(be_rsp_resp), .rsp_fault(be_rsp_fault),
    .mmio_enable(1'b0), .timeout_cycles(32'd0)
  );
  // Unused forward/reverse write channel pins tied idle (DUT only reads).
  assign r_awid = '0; assign r_awaddr = '0; assign r_awlen = 0; assign r_awsize = 0;
  assign r_awburst = 1; assign r_awprot = 0; assign r_awmaster_id = 0;
  assign r_awattr = 0; assign r_awvalid = 0;
  assign r_wdata = 0; assign r_wstrb = 0; assign r_wlast = 0;
  assign r_wvalid = 0; assign r_bready = 0;

  // Cycle/handshake monitors and scoreboard counters.
  longint unsigned cycles;
  int f_aw_hs, f_w_hs, f_b_hs, f_ar_hs, f_r_hs;
  int r_ar_hs, r_r_hs;
  longint unsigned f_aw_cyc, f_w_cyc, f_b_cyc, r_ar_cyc, r_r_cyc;
  longint unsigned f_ar_cyc, f_r_cyc;
  logic [63:0] r_ar_addr_cap, r_rdata_cap;
  logic [1:0] r_rresp_cap, f_bresp_cap;
  logic [63:0] f_rdata_cap;
  int irq_rises, irq_falls;
  logic last_irq;

  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      cycles <= 0;
      f_aw_hs <= 0; f_w_hs <= 0; f_b_hs <= 0; f_ar_hs <= 0; f_r_hs <= 0;
      r_ar_hs <= 0; r_r_hs <= 0;
      f_aw_cyc <= 0; f_w_cyc <= 0; f_b_cyc <= 0;
      r_ar_cyc <= 0; r_r_cyc <= 0; f_ar_cyc <= 0; f_r_cyc <= 0;
      r_ar_addr_cap <= 0; r_rdata_cap <= 0; r_rresp_cap <= 0;
      f_bresp_cap <= 0; f_rdata_cap <= 0;
      irq_rises <= 0; irq_falls <= 0; last_irq <= 0;
    end else begin
      cycles <= cycles + 1;
      if (f_awvalid && f_awready) begin
        if (f_aw_hs == 0) f_aw_cyc <= cycles;
        f_aw_hs <= f_aw_hs + 1;
      end
      if (f_wvalid && f_wready) begin
        if (f_w_hs == 0) f_w_cyc <= cycles;
        f_w_hs <= f_w_hs + 1;
      end
      if (f_bvalid && f_bready) begin
        if (f_b_hs == 0) begin f_b_cyc <= cycles; f_bresp_cap <= f_bresp; end
        f_b_hs <= f_b_hs + 1;
      end
      if (f_arvalid && f_arready) begin
        if (f_ar_hs == 0) f_ar_cyc <= cycles;
        f_ar_hs <= f_ar_hs + 1;
      end
      if (f_rvalid && f_rready) begin
        if (f_r_hs == 0) begin f_r_cyc <= cycles; f_rdata_cap <= f_rdata; end
        f_r_hs <= f_r_hs + 1;
      end
      if (r_arvalid && r_arready) begin
        if (r_ar_hs == 0) begin r_ar_cyc <= cycles; r_ar_addr_cap <= r_araddr; end
        r_ar_hs <= r_ar_hs + 1;
      end
      if (r_rvalid && r_rready) begin
        if (r_r_hs == 0) begin
          r_r_cyc <= cycles; r_rdata_cap <= r_rdata; r_rresp_cap <= r_rresp;
        end
        r_r_hs <= r_r_hs + 1;
      end
      if (dut_irq !== last_irq) begin
        last_irq <= dut_irq;
        if (dut_irq) irq_rises <= irq_rises + 1;
        else irq_falls <= irq_falls + 1;
        dpi_bridge_set_irq(0, dut_irq ? 1 : 0);
      end
    end
  end

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI2_BIDIR_ERROR: %s", msg); end
  endtask

  initial begin
    string shm_path;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    enable = 0;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1;
    $display("AXI2_BIDIR_READY");
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    wait (finished === 1'b1);
    repeat (6) @(posedge aclk);

    check(f_aw_hs == 1 && f_w_hs == 1 && f_b_hs == 1,
          $sformatf("forward write/B counts aw=%0d w=%0d b=%0d", f_aw_hs, f_w_hs, f_b_hs));
    check(f_ar_hs == 1 && f_r_hs == 1,
          $sformatf("forward result read counts ar=%0d r=%0d", f_ar_hs, f_r_hs));
    check(r_ar_hs == 1 && r_r_hs == 1,
          $sformatf("reverse read counts ar=%0d r=%0d", r_ar_hs, r_r_hs));
    check(r_ar_addr_cap == 64'h0000_0000_4000_0000, "reverse AR descriptor address");
    check(r_rdata_cap == 64'h1234_5678_9abc_def0, "reverse R descriptor data");
    check(r_rresp_cap == 2'b00 && f_bresp_cap == 2'b00, "AXI OKAY responses");
    check(r_ar_cyc > f_aw_cyc && r_ar_cyc > f_w_cyc,
          "forward AW/W handshake before reverse AR");
    check(r_r_cyc < f_b_cyc, "reverse R completed before forward B");
    check(f_b_cyc > r_r_cyc && f_ar_cyc > f_b_cyc,
          "forward B completed before guest result read AR");
    check(f_r_cyc > f_ar_cyc, "result read R completed");
    check(((f_rdata_cap >> 32) & 32'hffff_ffff) == 32'h8888_8888 ||
          (f_rdata_cap & 32'hffff_ffff) == 32'h8888_8888,
          $sformatf("forward result R data 0x%016x", f_rdata_cap));
    check(dut_result == 32'h8888_8888, "DUT result register");
    check(dut_rev_reads == 1 && slv_brq == 1 && slv_rd == 1 && slv_wd == 0,
          "single reverse backend request/read");
    check(irq_rises >= 1 && irq_falls >= 1, "IRQ monitor observed rise/fall");
    check(cycles > r_r_cyc && cycles > f_b_cyc, "SV clock advancing");
    check(!slv_fault, "no session fault");
    if (errors == 0)
      $display("AXI2_BIDIR_001: PASS cycles=%0d fwd_aw=%0d fwd_w=%0d fwd_b=%0d rev_ar=%0d rev_r=%0d fwd_r=%0d irq_rises=%0d result=0x%08x",
               cycles, f_aw_hs, f_w_hs, f_b_hs, r_ar_hs, r_r_hs, f_r_hs,
               irq_rises, dut_result);
    else
      $display("AXI2_BIDIR_001: FAIL errors=%0d", errors);
    $finish;
  end

  initial begin
    wait (dpi_bridge_reverse_status() & 32'h1);
    #200ms;
    $fatal(1, "AXI2_BIDIR_001 watchdog timeout");
  end
endmodule
