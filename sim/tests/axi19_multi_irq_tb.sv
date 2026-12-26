/*
 * axi19_multi_irq_tb.sv - AXI-19 multi-line IRQ bridge unit/integration test.
 * Drives qemu_soc IRQ_LINES=4 with independent level lines, concurrent
 * triggers, repeated rises (event counters), per-line clear/isolation and
 * asynchronous reset clearing only this instance's bridge signals.
 * Cycle-level behavior uses the real DPI shm signal matrix (no QEMU needed).
 */
`timescale 1ns/1ps
`include "cosim_dpi.svh"
module axi19_multi_irq_tb;
  parameter int IRQ_LINES = 4;
  parameter int SIGNAL_BASE = 56;
  localparam int IDW = 4;
  localparam int UNRELATED_SIG = 55;

  logic aclk = 1'b0;
  always #2 aclk = ~aclk;
  logic aresetn = 1'b0;
  logic enable = 1'b0;
  logic [IRQ_LINES-1:0] irq_in = '0;
  logic [IRQ_LINES-1:0] irq_level;

  logic [IDW-1:0] m_awid, m_bid, m_arid, m_rid;
  logic [31:0] m_awaddr, m_araddr;
  logic [7:0] m_awlen, m_arlen;
  logic [2:0] m_awsize, m_arsize, m_awprot, m_arprot;
  logic [1:0] m_awburst, m_arburst, m_bresp, m_rresp;
  logic [31:0] m_awmaster_id, m_awattr, m_armaster_id, m_arattr;
  logic [63:0] m_wdata, m_rdata;
  logic [7:0] m_wstrb;
  logic m_awvalid, m_awready, m_wlast, m_wvalid, m_wready;
  logic m_bvalid, m_bready, m_arvalid, m_arready, m_rlast, m_rvalid, m_rready;

  logic [IDW-1:0] s_awid, s_bid, s_arid, s_rid;
  logic [63:0] s_awaddr, s_araddr, s_wdata, s_rdata;
  logic [7:0] s_awlen, s_arlen, s_wstrb;
  logic [2:0] s_awsize, s_arsize, s_awprot, s_arprot;
  logic [1:0] s_awburst, s_arburst, s_bresp, s_rresp;
  logic [31:0] s_awmaster_id, s_awattr, s_armaster_id, s_arattr;
  logic s_awvalid, s_awready, s_wvalid, s_wready, s_wlast, s_bvalid, s_bready;
  logic s_arvalid, s_arready, s_rvalid, s_rready, s_rlast;

  logic finished, master_session_fault, master_bridge_inflight;
  logic master_reply_pending, slave_fault;
  logic [31:0] finish_code, txn_count, error_count, stale_count;
  logic [31:0] wd_count, rd_count, backend_count, pe_count;

  qemu_soc #(
    .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .M_ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .M_ADDR_BASE(64'h0),
    .M_ADD_BASE_TO_BFM(1'b0), .M_DEBUG_HANDLE(1'b1),
    .M_DEBUG_BASE(64'hF000), .S_MMIO_ENABLE(1'b0),
    .S_TIMEOUT_CYCLES(32'd0), .DEV_ID(0),
    .IRQ_LINES(IRQ_LINES), .IRQ_SIGNAL_BASE(SIGNAL_BASE)
  ) soc (
    .aclk, .aresetn, .enable,
    .m_awid, .m_awaddr, .m_awlen, .m_awsize, .m_awburst, .m_awprot,
    .m_awmaster_id, .m_awattr, .m_awvalid, .m_awready,
    .m_wdata, .m_wstrb, .m_wlast, .m_wvalid, .m_wready,
    .m_bid, .m_bresp, .m_bvalid, .m_bready,
    .m_arid, .m_araddr, .m_arlen, .m_arsize, .m_arburst, .m_arprot,
    .m_armaster_id, .m_arattr, .m_arvalid, .m_arready,
    .m_rid, .m_rdata, .m_rresp, .m_rlast, .m_rvalid, .m_rready,
    .s_awid, .s_awaddr, .s_awlen, .s_awsize, .s_awburst, .s_awprot,
    .s_awmaster_id, .s_awattr, .s_awvalid, .s_awready,
    .s_wdata, .s_wstrb, .s_wlast, .s_wvalid, .s_wready,
    .s_bid, .s_bresp, .s_bvalid, .s_bready,
    .s_arid, .s_araddr, .s_arlen, .s_arsize, .s_arburst, .s_arprot,
    .s_armaster_id, .s_arattr, .s_arvalid, .s_arready,
    .s_rid, .s_rdata, .s_rresp, .s_rlast, .s_rvalid, .s_rready,
    .irq(irq_in), .irq_level(irq_level),
    .finished, .finish_code, .txn_count, .error_count,
    .master_session_fault, .master_bridge_inflight, .master_reply_pending,
    .stale_response_count(stale_count), .slave_fault,
    .write_done_count(wd_count), .read_done_count(rd_count),
    .backend_req_count(backend_count), .slave_protocol_error_count(pe_count)
  );

  // Unused AXI ports are tied off; this test only exercises the IRQ bridge.
  assign m_awready = 1'b0; assign m_wready = 1'b0; assign m_bvalid = 1'b0;
  assign m_arready = 1'b0; assign m_rvalid = 1'b0; assign m_rlast = 1'b0;
  assign m_bid = '0; assign m_bresp = 2'b00; assign m_rid = '0;
  assign m_rdata = '0; assign m_rresp = 2'b00;
  assign s_awvalid = 1'b0; assign s_awid = '0; assign s_awaddr = '0;
  assign s_awlen = '0; assign s_awsize = '0; assign s_awburst = 2'b01;
  assign s_awprot = '0; assign s_awmaster_id = '0; assign s_awattr = '0;
  assign s_wvalid = 1'b0; assign s_wdata = '0; assign s_wstrb = '0;
  assign s_wlast = 1'b0; assign s_bready = 1'b0; assign s_arvalid = 1'b0;
  assign s_arid = '0; assign s_araddr = '0; assign s_arlen = '0;
  assign s_arsize = '0; assign s_arburst = 2'b01; assign s_arprot = '0;
  assign s_armaster_id = '0; assign s_arattr = '0; assign s_rready = 1'b0;

  int errors = 0;
  int checks = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      $display("AXI19_ERROR: %s", msg);
    end
  endtask

  task automatic wait_cycles(input int n);
    repeat (n) @(posedge aclk);
    @(negedge aclk);
  endtask

  initial begin
    string shm_path;
    int unsigned ev_before, ev_after;
    shm_path = "/tmp/axi19-multi-irq-bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    // Clear unrelated signal and verify reset doesn't touch it.
    dpi_bridge_set_signal(UNRELATED_SIG, 1);
    // Initial reset.
    aresetn = 1'b0;
    wait_cycles(4);
    aresetn = 1'b1;
    wait_cycles(4);
    check(irq_level == '0, "reset clears irq_level");
    for (int i = 0; i < IRQ_LINES; i++)
      check(dpi_bridge_get_sv_signal(SIGNAL_BASE + i) == 0,
            $sformatf("initial signal[%0d] low", i));

    // Independent line assertion and deassertion.
    for (int i = 0; i < IRQ_LINES; i++) begin
      irq_in = '0; irq_in[i] = 1'b1;
      wait_cycles(4);
      checks++;
      check(irq_level[i] == 1'b1, $sformatf("line%0d irq_level rise", i));
      check(dpi_bridge_get_sv_signal(SIGNAL_BASE + i) == 1,
            $sformatf("line%0d signal rise", i));
      check(dpi_bridge_get_sv_signal_events(SIGNAL_BASE + i) == 1,
            $sformatf("line%0d event count=1", i));
      for (int j = 0; j < IRQ_LINES; j++) begin
        if (j != i) begin
          check(irq_level[j] == 1'b0, $sformatf("line%0d isolated from line%0d", j, i));
          check(dpi_bridge_get_sv_signal(SIGNAL_BASE + j) == 0,
                $sformatf("line%0d bridge isolated from line%0d", j, i));
        end
      end
      irq_in[i] = 1'b0;
      wait_cycles(4);
      check(irq_level[i] == 1'b0, $sformatf("line%0d irq_level fall", i));
      check(dpi_bridge_get_sv_signal(SIGNAL_BASE + i) == 0,
            $sformatf("line%0d signal fall", i));
      check(dpi_bridge_get_sv_signal_events(SIGNAL_BASE + i) == 1,
            $sformatf("line%0d fall does not increment events", i));
    end

    // Concurrent lines 0 and 2; clearing one keeps the other high.
    ev_before = dpi_bridge_get_sv_signal_events(SIGNAL_BASE);
    irq_in[0] = 1'b1; irq_in[2] = 1'b1;
    wait_cycles(4);
    checks++;
    check(irq_level[0] && irq_level[2] && !irq_level[1] && !irq_level[3],
          "concurrent lines0/2 levels");
    check(dpi_bridge_get_sv_signal(SIGNAL_BASE) == 1 &&
          dpi_bridge_get_sv_signal(SIGNAL_BASE + 2) == 1,
          "concurrent lines0/2 bridge signals");
    check(dpi_bridge_get_sv_signal_events(SIGNAL_BASE) == ev_before + 1,
          "line0 concurrent rise increments events");
    irq_in[0] = 1'b0;
    wait_cycles(4);
    check(irq_level[0] == 0 && irq_level[2] == 1 &&
          dpi_bridge_get_sv_signal(SIGNAL_BASE) == 0 &&
          dpi_bridge_get_sv_signal(SIGNAL_BASE + 2) == 1,
          "per-line clear line0 keeps line2 high");
    irq_in[2] = 1'b0;
    wait_cycles(4);
    check(dpi_bridge_get_sv_signal(SIGNAL_BASE + 2) == 0,
          "line2 cleared after line0");
    check(dpi_bridge_get_sv_signal_events(SIGNAL_BASE) == ev_before + 1,
          "line0 clear does not increment events");

    // Repeated triggers on line1 twice.
    for (int k = 0; k < 2; k++) begin
      ev_before = dpi_bridge_get_sv_signal_events(SIGNAL_BASE + 1);
      irq_in[1] = 1'b1; wait_cycles(4);
      check(dpi_bridge_get_sv_signal(SIGNAL_BASE + 1) == 1,
            $sformatf("repeat trigger line1 rise %0d", k));
      irq_in[1] = 1'b0; wait_cycles(4);
      ev_after = dpi_bridge_get_sv_signal_events(SIGNAL_BASE + 1);
      check(ev_after == ev_before + 1,
            $sformatf("repeat trigger line1 events %0d -> %0d", ev_before, ev_after));
    end
    checks++;

    // All lines concurrent high; reset must clear our lines only.
    irq_in = '1; wait_cycles(4);
    check(irq_level == '1, "all lines high before reset");
    check(dpi_bridge_get_sv_signal(UNRELATED_SIG) == 1,
          "unrelated generic signal set before reset");
    // async reset while lines still high
    aresetn = 1'b0;
    #1; // asynchronous reset before next clock edge
    check(irq_level == '0, "async reset clears irq_level immediately");
    wait_cycles(3);
    for (int i = 0; i < IRQ_LINES; i++)
      check(dpi_bridge_get_sv_signal(SIGNAL_BASE + i) == 0,
            $sformatf("reset clears DPI signal[%0d]", i));
    // Unrelated generic signal must survive qemu_soc reset.
    check(dpi_bridge_get_sv_signal(UNRELATED_SIG) == 1,
          "unrelated generic signal survives qemu_soc reset");
    dpi_bridge_set_signal(UNRELATED_SIG, 0);
    irq_in = '0;
    aresetn = 1'b1;
    wait_cycles(4);

    // After reset, line3 can be triggered and event count advances from old.
    ev_before = dpi_bridge_get_sv_signal_events(SIGNAL_BASE + 3);
    irq_in[3] = 1'b1; wait_cycles(4);
    check(irq_level[3] == 1 && dpi_bridge_get_sv_signal(SIGNAL_BASE + 3) == 1,
          "post-reset line3 re-trigger works");
    check(dpi_bridge_get_sv_signal_events(SIGNAL_BASE + 3) == ev_before + 1,
          "post-reset line3 event advances");
    irq_in[3] = 1'b0; wait_cycles(4);
    check(dpi_bridge_get_sv_signal(SIGNAL_BASE + 3) == 0,
          "post-reset line3 clears");
    checks++;

    if (errors == 0)
      $display("AXI19_MULTI_IRQ: PASS checks=%0d irq_lines=%0d signal_base=%0d",
               checks, IRQ_LINES, SIGNAL_BASE);
    else
      $display("AXI19_MULTI_IRQ: FAIL errors=%0d checks=%0d", errors, checks);
    $finish;
  end

  initial begin
    #10ms;
    $fatal(1, "AXI19_MULTI_IRQ watchdog timeout");
  end
endmodule
