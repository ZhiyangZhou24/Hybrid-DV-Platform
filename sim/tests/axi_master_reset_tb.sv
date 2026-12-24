/*
 * axi_master_reset_tb.sv - S2-R1-01 Bridge wrapper reset scenarios.
 * Real qemu_axi_master + controllable AXI slave + C forward peer:
 *   1 cancel (dequeued, before AXI handshake)
 *   2 only AW handshake
 *   3 only W handshake
 *   4 both AW/W handshake waiting B
 *   5 AR handshake waiting R
 *   6 AXI response completed, Bridge reply not yet sent (Q_REPLY window)
 *   7 late stale AXI response after reset
 *   8 new-session recovery + subsequent legal transaction
 *   9 R handshake completed, reset on first falling edge
 *  10 B handshake completed, reset on first falling edge
 *  11 same-ID two reads across reset, old R overlaps new read (S2-R2-02)
 *  12 same-ID two writes across reset, old B overlaps new write (S2-R2-02)
 *  13 cross-master_id two reads, old R overlaps new read (S2-R3-01)
 *  14 cross-master_id two writes, old B overlaps new write (S2-R3-01)
 *  15 consecutive read aborts (stale ID set), old Rs drained, ID probing
 *  16 ID exhaustion/wrap read (IDW=1), block reuse then drain/recover
 *  17 ID exhaustion/wrap write (IDW=1), block reuse then drain/recover
 */
`timescale 1ns/1ps
module axi_master_reset_tb #(parameter int IDW = 4);
  logic aclk = 1'b0, aresetn = 1'b0;
  always #2 aclk = ~aclk;
  logic [IDW-1:0] awid, bid, arid, rid;
  logic [31:0] awaddr, araddr, awmaster_id, awattr, armaster_id, arattr;
  logic [7:0] awlen, arlen;
  logic [2:0] awsize, arsize, awprot, arprot;
  logic [1:0] awburst, arburst, bresp, rresp;
  logic awvalid, awready, wvalid, wready, wlast, bvalid, bready;
  logic arvalid, arready, rvalid, rready, rlast;
  logic [63:0] wdata, rdata;
  logic [7:0] wstrb;
  logic enable, finished, busy;
  logic [31:0] finish_code, txn_count, error_count;
  logic bridge_inflight, reply_pending, session_fault;
  logic [31:0] stale_response_count, reset_cancel_count, reset_session_fault_count,
               reset_complete_count;

  qemu_axi_master #(.ADDR_WIDTH(32), .DATA_WIDTH(64), .ID_WIDTH(IDW)) dut (
    .aclk, .aresetn, .enable, .finished, .finish_code, .txn_count, .error_count,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .busy, .bridge_inflight, .reply_pending, .session_fault,
    .stale_response_count, .reset_cancel_count, .reset_session_fault_count,
    .reset_complete_count
  );

  // Controllable slave model.
  logic en_awready, en_wready, en_arready, en_bvalid, en_rvalid;
  logic late_rvalid, late_bvalid;
  logic [IDW-1:0] late_rid, late_bid;
  logic [63:0] late_rdata;
  logic [1:0] late_rresp, late_bresp;
  logic late_r_active, late_b_active;
  logic aw_got, w_got, b_pending, ar_got, r_pending;
  logic [31:0] cap_awaddr, cap_araddr;
  logic [IDW-1:0] cap_awid, cap_arid;
  logic [31:0] total_aw_hs, total_w_hs, total_b_hs, total_ar_hs, total_r_hs;
  logic [31:0] total_wr_side_effect;
  logic [IDW-1:0] first_awid, latest_awid, first_arid, latest_arid;
  logic [IDW-1:0] aw_id_hist [0:7];
  logic [IDW-1:0] ar_id_hist [0:7];
  logic [31:0] aw_addr_hist [0:7];
  logic [31:0] ar_addr_hist [0:7];
  logic [31:0] first_awaddr, latest_awaddr, first_araddr, latest_araddr;
  logic [31:0] first_awmaster, latest_awmaster, first_armaster, latest_armaster;
  logic [63:0] latest_wdata;
  logic [7:0] latest_wstrb;
  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_MASTER_RESET_ERROR: %s", msg); end
  endtask

  always_ff @(posedge aclk or negedge aresetn) begin
    logic [63:0] rv;
    if (!aresetn) begin
      aw_got <= 0; w_got <= 0; b_pending <= 0; ar_got <= 0; r_pending <= 0;
      awready <= 0; wready <= 0; bvalid <= 0; arready <= 0; rvalid <= 0;
      bid <= 0; bresp <= 0; rid <= 0; rdata <= 0; rresp <= 0; rlast <= 0;
      cap_awaddr <= 0; cap_araddr <= 0; cap_awid <= 0; cap_arid <= 0;
      late_r_active <= 0; late_b_active <= 0;
    end else begin
      // Ready controls (hold low for scenario 1/2/3/4/5 as configured).
      awready <= en_awready && !aw_got && !b_pending;
      wready  <= en_wready  && !w_got  && !b_pending;
      arready <= en_arready && !ar_got && !r_pending;
      if (awvalid && awready) begin
        aw_got <= 1; cap_awaddr <= awaddr; cap_awid <= awid;
      end
      if (wvalid && wready) begin
        w_got <= 1;
      end
      if (aw_got && w_got && en_bvalid && !b_pending && !bvalid && !late_b_active) begin
        bvalid <= 1; bid <= cap_awid; bresp <= 2'b00; b_pending <= 1;
      end
      if (bvalid && bready) begin
        bvalid <= 0;
        if (late_b_active) begin
          late_b_active <= 0;
        end else begin
          b_pending <= 0; aw_got <= 0; w_got <= 0;
        end
      end
      if (arvalid && arready) begin
        ar_got <= 1; cap_araddr <= araddr; cap_arid <= arid;
      end
      if (ar_got && en_rvalid && !r_pending && !rvalid && !late_r_active) begin
        rvalid <= 1; rid <= cap_arid; rresp <= 2'b00; rlast <= 1'b1; r_pending <= 1;
        rv = (cap_araddr == 32'h24) ? (64'h55667788 << 32) :
             (cap_araddr == 32'h28) ? 64'h12345678 :
             (cap_araddr == 32'h20) ? 64'h11223344 : 64'h0;
        rdata <= rv;
      end
      if (rvalid && rready) begin
        rvalid <= 0;
        if (late_r_active) begin
          late_r_active <= 0;
        end else begin
          r_pending <= 0; ar_got <= 0;
        end
      end
      // Late stale response injection (idle drain or overlap tests).
      if (late_rvalid && !rvalid && !late_r_active) begin
        rvalid <= 1; rid <= late_rid; rdata <= late_rdata;
        rresp <= late_rresp; rlast <= 1'b1; late_r_active <= 1;
      end
      if (late_bvalid && !bvalid && !late_b_active) begin
        bvalid <= 1; bid <= late_bid; bresp <= late_bresp; late_b_active <= 1;
      end
    end
  end

  // Persistent handshake counters (not cleared by reset) and reset monitor.
  initial begin
    total_aw_hs = 0; total_w_hs = 0; total_b_hs = 0;
    total_ar_hs = 0; total_r_hs = 0; total_wr_side_effect = 0;
    first_awid = 0; latest_awid = 0; first_arid = 0; latest_arid = 0;
    first_awaddr = 0; latest_awaddr = 0; first_araddr = 0; latest_araddr = 0;
    first_awmaster = 0; latest_awmaster = 0; first_armaster = 0; latest_armaster = 0;
    latest_wdata = 0; latest_wstrb = 0;
    for (int i = 0; i < 8; i++) begin
      aw_id_hist[i] = '0; ar_id_hist[i] = '0;
      aw_addr_hist[i] = 0; ar_addr_hist[i] = 0;
    end
  end
  always @(posedge aclk) begin
    if (!aresetn) begin end
    else begin
      if (awvalid && awready) begin
        if (total_aw_hs == 0) begin
          first_awid <= awid; first_awaddr <= awaddr; first_awmaster <= awmaster_id;
        end
        latest_awid <= awid; latest_awaddr <= awaddr; latest_awmaster <= awmaster_id;
        aw_id_hist[total_aw_hs[2:0]] <= awid;
        aw_addr_hist[total_aw_hs[2:0]] <= awaddr;
        total_aw_hs <= total_aw_hs + 1;
      end
      if (wvalid && wready) begin
        latest_wdata <= wdata; latest_wstrb <= wstrb;
        total_w_hs <= total_w_hs + 1; total_wr_side_effect <= total_wr_side_effect + 1;
      end
      if (bvalid && bready) total_b_hs <= total_b_hs + 1;
      if (arvalid && arready) begin
        if (total_ar_hs == 0) begin
          first_arid <= arid; first_araddr <= araddr; first_armaster <= armaster_id;
        end
        latest_arid <= arid; latest_araddr <= araddr; latest_armaster <= armaster_id;
        ar_id_hist[total_ar_hs[2:0]] <= arid;
        ar_addr_hist[total_ar_hs[2:0]] <= araddr;
        total_ar_hs <= total_ar_hs + 1;
      end
      if (rvalid && rready) total_r_hs <= total_r_hs + 1;
    end
  end

  int scenario;
  task automatic do_reset(input int clocks);
    @(negedge aclk);
    aresetn = 0;
    repeat (clocks) @(negedge aclk);
    aresetn = 1;
    repeat (2) @(posedge aclk);
  endtask

  initial begin
    string shm_path;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (!$value$plusargs("SCENARIO=%d", scenario)) scenario = 1;
    enable = 0;
    en_awready = 0; en_wready = 0; en_arready = 0; en_bvalid = 0; en_rvalid = 0;
    late_rvalid = 0; late_bvalid = 0;
    late_rid = IDW'(5); late_bid = IDW'(5);
    late_rdata = 64'hdead_beef_dead_beef;
    late_rresp = 2'b00; late_bresp = 2'b00;
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1;
    $display("AXI_MASTER_RESET_READY scenario=%0d", scenario);

    // Configure slave response controls per scenario.
    case (scenario)
      1: begin en_awready = 0; en_wready = 0; en_arready = 0; end
      2: begin en_awready = 1; en_wready = 0; en_arready = 0; end
      3: begin en_awready = 0; en_wready = 1; en_arready = 0; end
      4: begin en_awready = 1; en_wready = 1; en_arready = 0; en_bvalid = 0; end
      5: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 0; end
      6: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 1; end
      7: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 0; end
      8: begin en_awready = 1; en_wready = 1; en_arready = 0; en_bvalid = 0; end
      9: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 1; end
      10: begin en_awready = 1; en_wready = 1; en_arready = 0; en_bvalid = 1; end
      11: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 0; end
      12: begin en_awready = 1; en_wready = 1; en_arready = 0; en_bvalid = 0; end
      13: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 0; end
      14: begin en_awready = 1; en_wready = 1; en_arready = 0; en_bvalid = 0; end
      15: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 0; end
      16: begin en_awready = 0; en_wready = 0; en_arready = 1; en_rvalid = 0; end
      17: begin en_awready = 1; en_wready = 1; en_arready = 0; en_bvalid = 0; end
    endcase

    case (scenario)
      1: begin
        wait (bridge_inflight === 1'b1 && total_aw_hs == 0 && total_ar_hs == 0);
        do_reset(3);
        repeat (8) @(posedge aclk);
        check(reset_cancel_count == 1, "scenario1 cancel count");
        check(reset_session_fault_count == 0, "scenario1 not session fault");
        check(session_fault == 0, "scenario1 no sticky session fault");
        check(total_aw_hs == 0 && total_w_hs == 0, "scenario1 no AXI handshake");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=1 cancel");
      end
      2: begin
        wait (total_aw_hs == 1 && total_w_hs == 0);
        do_reset(3);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario2 session fault count");
        check(session_fault == 1, "scenario2 session fault sticky");
        check(total_aw_hs == 1 && total_w_hs == 0, "scenario2 no replay/extra handshake");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=2 aw-only");
      end
      3: begin
        wait (total_w_hs == 1 && total_aw_hs == 0);
        do_reset(3);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario3 session fault count");
        check(session_fault == 1, "scenario3 session fault sticky");
        check(total_w_hs == 1 && total_aw_hs == 0, "scenario3 no replay/extra handshake");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=3 w-only");
      end
      4: begin
        wait (total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 0);
        do_reset(3);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario4 session fault count");
        check(session_fault == 1, "scenario4 session fault sticky");
        check(total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 0,
              "scenario4 no duplicate write/B at reset");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=4 aw-w-wait-b");
      end
      5: begin
        wait (total_ar_hs == 1 && total_r_hs == 0);
        do_reset(3);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario5 session fault count");
        check(session_fault == 1, "scenario5 session fault sticky");
        check(total_ar_hs == 1 && total_r_hs == 0, "scenario5 no replay/extra handshake");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=5 ar-wait-r");
      end
      6: begin
        wait (reply_pending === 1'b1);
        // Reset exactly after AXI response captured, before BridgeRsp send.
        @(negedge aclk); aresetn = 0;
        repeat (3) @(negedge aclk); aresetn = 1;
        repeat (6) @(posedge aclk);
        check(reset_complete_count == 1, "scenario6 completion delivered on reset");
        check(reset_cancel_count == 0 && reset_session_fault_count == 0,
              "scenario6 not cancel/fault");
        check(total_ar_hs == 1 && total_r_hs == 1, "scenario6 single AXI read");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=6 complete-before-bridge");
      end
      7: begin
        wait (total_ar_hs == 1 && total_r_hs == 0);
        do_reset(3);
        repeat (4) @(posedge aclk);
        late_rvalid = 1;
        wait (stale_response_count >= 1);
        @(negedge aclk); late_rvalid = 0;
        repeat (3) @(posedge aclk);
        late_bvalid = 1;
        wait (stale_response_count >= 2);
        @(negedge aclk); late_bvalid = 0;
        repeat (8) @(posedge aclk);
        check(session_fault == 1, "scenario7 session fault retained");
        check(stale_response_count >= 2, "scenario7 stale R/B drained");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=7 late-response");
      end
      8: begin
        wait (total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 0);
        do_reset(3);
        // New session: enable normal response for the subsequent read.
        en_awready = 1; en_wready = 1; en_arready = 1; en_rvalid = 1; en_bvalid = 1;
        wait (total_ar_hs == 1 && total_r_hs == 1);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario8 session fault count");
        check(session_fault == 0, "scenario8 session_fault clears on new transaction");
        check(total_aw_hs == 1 && total_w_hs == 1, "scenario8 no write replay");
        check(total_ar_hs == 1 && total_r_hs == 1, "scenario8 new read completed once");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=8 new-session-recovery");
      end
      9: begin
        // S2-R2-01: reset on the first falling edge after the R handshake.
        wait (total_r_hs == 1);
        @(negedge aclk); aresetn = 0;
        repeat (3) @(negedge aclk); aresetn = 1;
        repeat (6) @(posedge aclk);
        check(reset_complete_count == 1, "scenario9 completion delivered on R-edge reset");
        check(reset_cancel_count == 0 && reset_session_fault_count == 0,
              "scenario9 not cancel/fault");
        check(total_ar_hs == 1 && total_r_hs == 1, "scenario9 single AXI read");
        check(session_fault == 0, "scenario9 no sticky session fault");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=9 r-handshake-edge-complete");
      end
      10: begin
        // S2-R2-01: reset on the first falling edge after the B handshake.
        wait (total_b_hs == 1);
        @(negedge aclk); aresetn = 0;
        repeat (3) @(negedge aclk); aresetn = 1;
        repeat (6) @(posedge aclk);
        check(reset_complete_count == 1, "scenario10 completion delivered on B-edge reset");
        check(reset_cancel_count == 0 && reset_session_fault_count == 0,
              "scenario10 not cancel/fault");
        check(total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 1,
              "scenario10 single AXI write/B");
        check(session_fault == 0, "scenario10 no sticky session fault");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=10 b-handshake-edge-complete");
      end
      11: begin
        // S2-R2-02: same master_id consecutive reads across reset; old R arrives
        // while the new read is waiting and must not satisfy the second seq.
        wait (total_ar_hs == 1 && total_r_hs == 0);
        do_reset(3);
        wait (total_ar_hs == 2);
        @(negedge aclk);
        check(latest_arid != first_arid, "scenario11 stale-set ARID isolates old R");
        check(latest_armaster == first_armaster, "scenario11 same master_id");
        check(latest_araddr == 32'h24, "scenario11 new read address");
        late_rid = first_arid;
        late_rdata = 64'h11223344;
        late_rresp = 2'b00;
        late_rvalid = 1;
        wait (total_r_hs == 1);
        @(negedge aclk); late_rvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        en_rvalid = 1;
        wait (total_r_hs == 2);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario11 session fault count");
        check(session_fault == 0, "scenario11 session_fault clears on new read");
        check(total_ar_hs == 2 && total_r_hs == 2, "scenario11 two AR + two R handshakes");
        check(stale_response_count >= 1, "scenario11 old R dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=11 same-id-read-overlap");
      end
      12: begin
        // S2-R2-02: same master_id consecutive writes across reset; old B
        // arrives while the new write waits and must not satisfy the second seq.
        wait (total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 0);
        do_reset(3);
        wait (total_aw_hs == 2 && total_w_hs == 2);
        @(negedge aclk);
        check(latest_awid != first_awid, "scenario12 stale-set AWID isolates old B");
        check(latest_awmaster == first_awmaster, "scenario12 same master_id");
        check(latest_awaddr == 32'h24, "scenario12 new write address");
        check(latest_wstrb == 8'hf0 && latest_wdata == (64'haabbccdd << 32),
              "scenario12 new write WDATA/WSTRB");
        late_bid = first_awid;
        late_bresp = 2'b10;
        late_bvalid = 1;
        wait (total_b_hs == 1);
        @(negedge aclk); late_bvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        en_bvalid = 1;
        wait (total_b_hs == 2);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario12 session fault count");
        check(session_fault == 0, "scenario12 session_fault clears on new write");
        check(total_aw_hs == 2 && total_w_hs == 2 && total_b_hs == 2,
              "scenario12 two AW/W/B handshakes");
        check(stale_response_count >= 1, "scenario12 old B dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=12 same-id-write-overlap");
      end
      13: begin
        // S2-R3-01: cross-master_id two reads across reset; old master=5 ID
        // stays stale, new master=4 must avoid collision (not XOR-tagged).
        wait (total_ar_hs == 1 && total_r_hs == 0);
        do_reset(3);
        wait (total_ar_hs == 2);
        @(negedge aclk);
        check(first_arid == IDW'(5), "scenario13 old ARID=5");
        check(latest_arid == IDW'(4), "scenario13 new ARID=4 avoids stale/collision");
        check(first_armaster == 32'h5 && latest_armaster == 32'h4,
              "scenario13 cross master_id 5 -> 4 preserved");
        check(latest_araddr == 32'h24, "scenario13 new read address");
        late_rid = first_arid;
        late_rdata = 64'h11223344;
        late_rresp = 2'b00;
        late_rvalid = 1;
        wait (total_r_hs == 1);
        @(negedge aclk); late_rvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        en_rvalid = 1;
        wait (total_r_hs == 2);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario13 session fault count");
        check(session_fault == 0, "scenario13 session_fault clears on new read");
        check(total_ar_hs == 2 && total_r_hs == 2, "scenario13 two AR + two R handshakes");
        check(stale_response_count >= 1, "scenario13 old R dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=13 cross-master-read-overlap");
      end
      14: begin
        // S2-R3-01: cross-master_id two writes across reset; old master=5 ID
        // stays stale, new master=4 must avoid collision.
        wait (total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 0);
        do_reset(3);
        wait (total_aw_hs == 2 && total_w_hs == 2);
        @(negedge aclk);
        check(first_awid == IDW'(5), "scenario14 old AWID=5");
        check(latest_awid == IDW'(4), "scenario14 new AWID=4 avoids stale/collision");
        check(first_awmaster == 32'h5 && latest_awmaster == 32'h4,
              "scenario14 cross master_id 5 -> 4 preserved");
        check(latest_awaddr == 32'h24, "scenario14 new write address");
        check(latest_wstrb == 8'hf0 && latest_wdata == (64'haabbccdd << 32),
              "scenario14 new write WDATA/WSTRB");
        late_bid = first_awid;
        late_bresp = 2'b10;
        late_bvalid = 1;
        wait (total_b_hs == 1);
        @(negedge aclk); late_bvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        en_bvalid = 1;
        wait (total_b_hs == 2);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 1, "scenario14 session fault count");
        check(session_fault == 0, "scenario14 session_fault clears on new write");
        check(total_aw_hs == 2 && total_w_hs == 2 && total_b_hs == 2,
              "scenario14 two AW/W/B handshakes");
        check(stale_response_count >= 1, "scenario14 old B dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=14 cross-master-write-overlap");
      end
      15: begin
        // Consecutive aborts accumulate two stale read IDs (5 then 6); new
        // read probes to 7, drops both old Rs, then gets its own response.
        wait (total_ar_hs == 1 && total_r_hs == 0);
        do_reset(3);
        wait (total_ar_hs == 2);
        do_reset(3);
        wait (total_ar_hs == 3);
        @(negedge aclk);
        check(ar_id_hist[0] == IDW'(5) && ar_id_hist[1] == IDW'(6),
              "scenario15 consecutive stale IDs 5 then 6");
        check(latest_arid == IDW'(7), "scenario15 new read probes to ID 7");
        check(first_armaster == 32'h5 && latest_armaster == 32'h5,
              "scenario15 same master_id across aborts");
        check(ar_addr_hist[2] == 32'h28, "scenario15 new read address");
        late_rid = ar_id_hist[0];
        late_rdata = 64'h11223344;
        late_rresp = 2'b00;
        late_rvalid = 1;
        wait (total_r_hs == 1);
        @(negedge aclk); late_rvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        late_rid = ar_id_hist[1];
        late_rdata = (64'h55667788 << 32);
        late_rresp = 2'b00;
        late_rvalid = 1;
        wait (total_r_hs == 2);
        @(negedge aclk); late_rvalid = 0;
        wait (stale_response_count >= 2);
        repeat (2) @(posedge aclk);
        en_rvalid = 1;
        wait (total_r_hs == 3);
        repeat (8) @(posedge aclk);
        check(reset_session_fault_count == 2, "scenario15 two aborts session fault count");
        check(session_fault == 0, "scenario15 session_fault clears on new read");
        check(total_ar_hs == 3 && total_r_hs == 3, "scenario15 three AR + three R");
        check(stale_response_count >= 2, "scenario15 two old Rs dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=15 consecutive-abort-read-stale-set");
      end
      16: begin
        // IDW=1: both read IDs become stale after two aborts; third read must
        // be safely rejected (no AR handshake, no ID reuse); after both stale
        // Rs drain, a new read reuses a freed ID and completes (wrap/recovery).
        wait (total_ar_hs == 1 && total_r_hs == 0);
        do_reset(3);
        wait (total_ar_hs == 2);
        do_reset(3);
        wait (txn_count >= 1 && error_count >= 1 && busy == 0);
        repeat (2) @(posedge aclk);
        check(total_ar_hs == 2, "scenario16 exhausted read did not issue AR");
        check(ar_id_hist[0] == IDW'(0) && ar_id_hist[1] == IDW'(1),
              "scenario16 both IDs allocated uniquely before exhaustion");
        late_rid = ar_id_hist[0];
        late_rdata = 64'h11223344;
        late_rresp = 2'b00;
        late_rvalid = 1;
        wait (total_r_hs == 1);
        @(negedge aclk); late_rvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        late_rid = ar_id_hist[1];
        late_rdata = (64'h55667788 << 32);
        late_rresp = 2'b00;
        late_rvalid = 1;
        wait (total_r_hs == 2);
        @(negedge aclk); late_rvalid = 0;
        wait (stale_response_count >= 2);
        repeat (2) @(posedge aclk);
        en_rvalid = 1;
        wait (total_ar_hs == 3 && total_r_hs == 3);
        repeat (8) @(posedge aclk);
        check(ar_id_hist[2] == IDW'(0), "scenario16 freed read ID reused after wrap");
        check(reset_session_fault_count == 2, "scenario16 two abort faults");
        check(session_fault == 0, "scenario16 session_fault clears on new read");
        check(total_ar_hs == 3 && total_r_hs == 3, "scenario16 three AR + three R");
        check(stale_response_count >= 2, "scenario16 two old Rs dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=16 id-exhaustion-read-recover");
      end
      17: begin
        // IDW=1: same exhaustion/wrap/recovery on the write direction.
        wait (total_aw_hs == 1 && total_w_hs == 1 && total_b_hs == 0);
        do_reset(3);
        wait (total_aw_hs == 2 && total_w_hs == 2);
        do_reset(3);
        wait (txn_count >= 1 && error_count >= 1 && busy == 0);
        repeat (2) @(posedge aclk);
        check(total_aw_hs == 2 && total_w_hs == 2 && total_b_hs == 0,
              "scenario17 exhausted write did not issue AW/W/B");
        check(aw_id_hist[0] == IDW'(0) && aw_id_hist[1] == IDW'(1),
              "scenario17 both write IDs allocated uniquely before exhaustion");
        late_bid = aw_id_hist[0];
        late_bresp = 2'b10;
        late_bvalid = 1;
        wait (total_b_hs == 1);
        @(negedge aclk); late_bvalid = 0;
        wait (stale_response_count >= 1);
        repeat (2) @(posedge aclk);
        late_bid = aw_id_hist[1];
        late_bresp = 2'b10;
        late_bvalid = 1;
        wait (total_b_hs == 2);
        @(negedge aclk); late_bvalid = 0;
        wait (stale_response_count >= 2);
        repeat (2) @(posedge aclk);
        en_bvalid = 1;
        wait (total_aw_hs == 3 && total_w_hs == 3);
        wait (total_b_hs == 3);
        repeat (8) @(posedge aclk);
        check(latest_awid == IDW'(0), "scenario17 freed write ID reused after wrap");
        check(latest_awaddr == 32'h24, "scenario17 new write address");
        check(latest_wstrb == 8'hf0 && latest_wdata == (64'haabbccdd << 32),
              "scenario17 new write WDATA/WSTRB");
        check(reset_session_fault_count == 2, "scenario17 two abort faults");
        check(session_fault == 0, "scenario17 session_fault clears on new write");
        check(total_aw_hs == 3 && total_w_hs == 3 && total_b_hs == 3,
              "scenario17 three AW/W/B handshakes");
        check(stale_response_count >= 2, "scenario17 two old Bs dropped as stale");
        if (errors == 0) $display("AXI_MASTER_RESET_TB: PASS scenario=17 id-exhaustion-write-recover");
      end
      default: $fatal(1, "unknown scenario %0d", scenario);
    endcase
    if (errors != 0) $display("AXI_MASTER_RESET_TB: FAIL scenario=%0d errors=%0d", scenario, errors);
    $finish;
  end

  initial begin
    wait (enable === 1'b1);
    #200ms;
    $fatal(1, "AXI_MASTER_RESET_TB watchdog timeout scenario=%0d", scenario);
  end
endmodule
