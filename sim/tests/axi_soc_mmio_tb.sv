/*
 * axi_soc_mmio_tb.sv - CORE-03 qemu_soc reverse RAM/MMIO policy integration.
 * Real paused QEMU supplies reverse RAM and PL011 UARTIBRD qemu side; TB drives
 * qemu_soc S_AXI and checks RAM, UARTIBRD whitelist opt-in, wrong width/register,
 * GIC/proxy/out-of-RAM/unaligned denial and recovery.  Compiled with
 * -GMMIO_EN=0/1 and run against QEMU reverse-mmio off/on.
 */
`timescale 1ns/1ps
module axi_soc_mmio_tb;
  parameter bit MMIO_EN = 1'b0;
  localparam int IDW = 4;
  logic aclk = 1'b0, aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam logic [63:0] RAM = 64'h0000_0000_4000_0000;

  // Forward M_AXI inputs tied idle (QEMU is paused; no CPU requests).
  logic [IDW-1:0] f_awid = '0, f_bid = '0, f_arid = '0, f_rid = '0;
  logic [31:0] f_awaddr = 0, f_araddr = 0, f_awmaster_id = 0, f_awattr = 0;
  logic [31:0] f_armaster_id = 0, f_arattr = 0;
  logic [7:0] f_awlen = 0, f_arlen = 0;
  logic [2:0] f_awsize = 0, f_arsize = 0, f_awprot = 0, f_arprot = 0;
  logic [1:0] f_awburst = 1, f_arburst = 1, f_bresp = 0, f_rresp = 0;
  logic f_awvalid = 0, f_awready, f_wvalid = 0, f_wready, f_wlast = 0;
  logic f_bvalid = 0, f_bready, f_arvalid = 0, f_arready, f_rvalid = 0;
  logic f_rready, f_rlast = 0;
  logic [63:0] f_wdata = 0, f_rdata = 0;
  logic [7:0] f_wstrb = 0;

  // Reverse S_AXI driven by TB master tasks.
  logic [IDW-1:0] s_awid = '0, s_bid, s_arid = '0, s_rid;
  logic [63:0] s_awaddr = 0, s_araddr = 0, s_wdata = 0, s_rdata;
  logic [7:0] s_awlen = 0, s_arlen = 0, s_wstrb = 0;
  logic [2:0] s_awsize = 3, s_arsize = 3, s_awprot = 3'b011, s_arprot = 3'b011;
  logic [1:0] s_awburst = 1, s_arburst = 1, s_bresp, s_rresp;
  logic [31:0] s_awmaster_id = 0, s_awattr = 0, s_armaster_id = 0, s_arattr = 0;
  logic s_awvalid = 0, s_awready, s_wvalid = 0, s_wready, s_wlast = 0;
  logic s_bvalid, s_bready = 0, s_arvalid = 0, s_arready, s_rvalid, s_rready = 0;
  logic s_rlast;

  logic enable = 0, irq = 0, irq_level, finished;
  logic [31:0] finish_code, txn_count, error_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic [31:0] stale_response_count;
  logic slave_fault;
  logic [31:0] wd_count, rd_count, brq_count, pec_count;

  qemu_soc #(
    .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .S_MMIO_ENABLE(MMIO_EN), .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0)
  ) soc (
    .aclk, .aresetn, .enable,
    .m_awid(f_awid), .m_awaddr(f_awaddr), .m_awlen(f_awlen), .m_awsize(f_awsize),
    .m_awburst(f_awburst), .m_awprot(f_awprot), .m_awmaster_id(f_awmaster_id),
    .m_awattr(f_awattr), .m_awvalid(f_awvalid), .m_awready(f_awready),
    .m_wdata(f_wdata), .m_wstrb(f_wstrb), .m_wlast(f_wlast), .m_wvalid(f_wvalid),
    .m_wready(f_wready),
    .m_bid(f_bid), .m_bresp(f_bresp), .m_bvalid(f_bvalid), .m_bready(f_bready),
    .m_arid(f_arid), .m_araddr(f_araddr), .m_arlen(f_arlen), .m_arsize(f_arsize),
    .m_arburst(f_arburst), .m_arprot(f_arprot), .m_armaster_id(f_armaster_id),
    .m_arattr(f_arattr), .m_arvalid(f_arvalid), .m_arready(f_arready),
    .m_rid(f_rid), .m_rdata(f_rdata), .m_rresp(f_rresp), .m_rlast(f_rlast),
    .m_rvalid(f_rvalid), .m_rready(f_rready),
    .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize),
    .s_awburst(s_awburst), .s_awprot(s_awprot), .s_awmaster_id(s_awmaster_id),
    .s_awattr(s_awattr), .s_awvalid(s_awvalid), .s_awready(s_awready),
    .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid),
    .s_wready(s_wready),
    .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
    .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize),
    .s_arburst(s_arburst), .s_arprot(s_arprot), .s_armaster_id(s_armaster_id),
    .s_arattr(s_arattr), .s_arvalid(s_arvalid), .s_arready(s_arready),
    .s_rid(s_rid), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast),
    .s_rvalid(s_rvalid), .s_rready(s_rready),
    .irq(irq), .irq_level(irq_level),
    .finished(finished), .finish_code(finish_code),
    .txn_count(txn_count), .error_count(error_count),
    .master_session_fault(master_session_fault),
    .master_bridge_inflight(master_bridge_inflight),
    .master_reply_pending(master_reply_pending),
    .stale_response_count(stale_response_count),
    .slave_fault(slave_fault),
    .write_done_count(wd_count), .read_done_count(rd_count),
    .backend_req_count(brq_count), .slave_protocol_error_count(pec_count)
  );

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_SOC_MMIO_ERROR: %s", msg); end
  endtask

  function automatic logic [2:0] axsize(input logic [3:0] bytes);
    case (bytes)
      4'd1: axsize = 3'd0;
      4'd2: axsize = 3'd1;
      4'd4: axsize = 3'd2;
      default: axsize = 3'd3;
    endcase
  endfunction

  task automatic wr(input logic [63:0] addr, input logic [3:0] bytes,
                    input logic [63:0] data, input logic [7:0] strb,
                    input logic [IDW-1:0] id, output logic [1:0] resp);
    logic aw_done, w_done;
    aw_done = 0; w_done = 0;
    @(negedge aclk);
    s_awid = id; s_awaddr = addr; s_awlen = 0; s_awsize = axsize(bytes);
    s_awburst = 1; s_awprot = 3'b011; s_awvalid = 1;
    s_wdata = data << (8 * addr[2:0]); s_wstrb = strb; s_wlast = 1; s_wvalid = 1;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (s_awvalid && s_awready) aw_done = 1;
      if (s_wvalid && s_wready) w_done = 1;
      @(negedge aclk);
      if (aw_done) s_awvalid = 0;
      if (w_done) s_wvalid = 0;
    end
    wait (s_bvalid === 1'b1);
    @(negedge aclk); s_bready = 1;
    do @(posedge aclk); while (!(s_bvalid && s_bready));
    resp = s_bresp;
    check(s_bid == id, "BID mismatch");
    @(negedge aclk); s_bready = 0;
  endtask

  task automatic rd(input logic [63:0] addr, input logic [3:0] bytes,
                    input logic [IDW-1:0] id, output logic [63:0] raw,
                    output logic [1:0] resp);
    @(negedge aclk);
    s_arid = id; s_araddr = addr; s_arlen = 0; s_arsize = axsize(bytes);
    s_arburst = 1; s_arprot = 3'b011; s_arvalid = 1;
    do @(posedge aclk); while (!(s_arvalid && s_arready));
    @(negedge aclk); s_arvalid = 0;
    wait (s_rvalid === 1'b1);
    @(negedge aclk); s_rready = 1;
    do @(posedge aclk); while (!(s_rvalid && s_rready));
    raw = s_rdata; resp = s_rresp;
    check(s_rid == id && s_rlast, "RID/RLAST mismatch");
    @(negedge aclk); s_rready = 0;
  endtask

  logic [63:0] raw;
  logic [1:0] resp;
  bit expect_allowed;
  int expected_brq;

  initial begin
    string shm_path;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (!$value$plusargs("EXPECT_ALLOWED=%d", expect_allowed)) expect_allowed = 0;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1;
    $display("AXI_SOC_MMIO_READY mmio_enable=%0d expect_allowed=%0d", MMIO_EN, expect_allowed);
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    repeat (2) @(posedge aclk);

    // Reverse RAM write/read through qemu_soc S_AXI + backend -> QEMU.
    wr(RAM, 8, 64'h1122334455667788, 8'hff, 4'h1, resp);
    check(resp == 2'b00, "RAM 8B write OKAY");
    rd(RAM, 8, 4'h2, raw, resp);
    check(resp == 2'b00 && raw == 64'h1122334455667788, "RAM 8B readback");
    wr(RAM + 64'h24, 4, 64'haabbccdd, 8'hf0, 4'h3, resp);
    check(resp == 2'b00, "RAM narrow lane4 write OKAY");
    rd(RAM + 64'h24, 4, 4'h4, raw, resp);
    check(resp == 2'b00 && raw == (64'haabbccdd << 32), "RAM narrow lane4 readback");

    // MMIO policy matrix.
    wr(64'h09000024, 4, 64'h1234, 8'hf0, 4'h5, resp);
    if (!MMIO_EN) begin
      check(resp == 2'b11, "SV MMIO disabled write -> DECERR");
      rd(64'h09000024, 4, 4'h6, raw, resp);
      check(resp == 2'b11, "SV MMIO disabled read -> DECERR");
    end else if (!expect_allowed) begin
      check(resp == 2'b11, "QEMU reverse-mmio off write -> DECERR");
      rd(64'h09000024, 4, 4'h6, raw, resp);
      check(resp == 2'b11, "QEMU reverse-mmio off read -> DECERR");
    end else begin
      check(resp == 2'b00, "UARTIBRD opt-in write OKAY");
      rd(64'h09000024, 4, 4'h6, raw, resp);
      check(resp == 2'b00 && raw == (64'h1234 << 32), "UARTIBRD opt-in readback");
    end

    // Denied addresses/widths never reach backend (local DECERR).
    rd(64'h09000028, 4, 4'h7, raw, resp);
    check(resp == 2'b11, "UARTFBRD denied");
    rd(64'h09000024, 2, 4'h8, raw, resp);
    check(resp == 2'b11, "UARTIBRD wrong width denied");
    rd(64'h09000000, 4, 4'h9, raw, resp);
    check(resp == 2'b11, "PL011 other register denied");
    rd(64'h08000000, 4, 4'ha, raw, resp);
    check(resp == 2'b11, "GIC denied");
    rd(64'h0e000000, 4, 4'hb, raw, resp);
    check(resp == 2'b11, "proxy reentry denied");
    rd(64'h50000000, 4, 4'hc, raw, resp);
    check(resp == 2'b11, "out-of-RAM denied");
    rd(RAM + 64'h02, 4, 4'hd, raw, resp);
    check(resp == 2'b11, "unaligned denied");
    rd(RAM, 8, 4'he, raw, resp);
    check(resp == 2'b00 && raw == 64'h1122334455667788, "RAM recovery after denials");

    // 4 RAM + 2 UARTIBRD + 6 backend-policy denials + 1 RAM recovery;
    // unaligned read is rejected in qemu_axi_slave before backend submit.
    expected_brq = 13;
    check(brq_count == expected_brq,
          $sformatf("backend_req_count=%0d expected=%0d", brq_count, expected_brq));
    check(!slave_fault && !master_session_fault && stale_response_count == 0 &&
          pec_count == 0, "no fault/stale/protocol error");
    if (errors == 0)
      $display("AXI_SOC_MMIO: PASS mmio_enable=%0d expect_allowed=%0d backend=%0d rd=%0d wd=%0d",
               MMIO_EN, expect_allowed, brq_count, rd_count, wd_count);
    else
      $display("AXI_SOC_MMIO: FAIL errors=%0d mmio_enable=%0d expect_allowed=%0d",
               errors, MMIO_EN, expect_allowed);
    $finish;
  end
  initial begin
    #2000ms;
    $fatal(1, "AXI_SOC_MMIO watchdog timeout");
  end
endmodule
