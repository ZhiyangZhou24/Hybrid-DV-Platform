/*
 * axi_master_bridge_tb.sv - AXI2 Master/Bridge integration test.
 * qemu_axi_master polls forward BridgeTxn via DPI, preserves debug/finish,
 * converts address mode/base, and drives a five-channel synthetic AXI slave.
 */
`timescale 1ns/1ps
module axi_master_bridge_tb #(
  parameter bit TEST_ADD_BASE = 1'b0,
  parameter logic [63:0] TEST_BASE = 64'h0000_0000_4000_0000
);
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;

  localparam int AW = 32;
  localparam int DW = 64;
  localparam int IW = 4;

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
  logic enable, finished, busy;
  logic [31:0] finish_code, txn_count, error_count;

  qemu_axi_master #(
    .ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW),
    .ADDR_MODE_SYSTEM_PHYSICAL(1'b0),
    .ADDR_BASE(TEST_BASE),
    .ADD_BASE_TO_BFM(TEST_ADD_BASE),
    .DEBUG_HANDLE(1'b1),
    .DEBUG_BASE(64'hF000)
  ) dut (
    .aclk, .aresetn, .enable, .finished, .finish_code, .txn_count, .error_count,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot, .awmaster_id, .awattr,
    .awvalid, .awready,
    .wdata, .wstrb, .wlast, .wvalid, .wready,
    .bid, .bresp, .bvalid, .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot, .armaster_id, .arattr,
    .arvalid, .arready,
    .rid, .rdata, .rresp, .rlast, .rvalid, .rready,
    .busy
  );

  // Simple AXI slave with small byte memory keyed by low 12 address bits.
  byte unsigned mem [0:4095];
  logic aw_got, w_got, ar_got, b_active, r_active;
  logic [3:0] cap_awid, cap_ar_id;
  logic [31:0] cap_awaddr, cap_araddr;
  logic [7:0] cap_awlen, cap_arlen, cap_wstrb;
  logic [2:0] cap_awsize, cap_arsize;
  logic [1:0] cap_awburst, cap_arburst;
  logic [31:0] cap_awmaster, cap_awattr, cap_armaster, cap_arattr;
  logic [63:0] cap_wdata;
  logic [31:0] aw_addrs [0:7];
  logic [31:0] ar_addrs [0:7];
  int aw_n, ar_n, errors;

  initial for (int i = 0; i < 4096; i++) mem[i] = 8'd0;

  always_ff @(posedge aclk or negedge aresetn) begin
    logic [63:0] rd_tmp;
    if (!aresetn) begin
      aw_got <= 0; w_got <= 0; ar_got <= 0; b_active <= 0; r_active <= 0;
      awready <= 0; wready <= 0; bvalid <= 0; arready <= 0; rvalid <= 0;
      bid <= 0; bresp <= 0; rid <= 0; rdata <= 0; rresp <= 0; rlast <= 0;
      cap_awaddr <= 0; cap_araddr <= 0; cap_awlen <= 0; cap_arlen <= 0;
      cap_awsize <= 0; cap_arsize <= 0; cap_awburst <= 0; cap_arburst <= 0;
      cap_wdata <= 0; cap_wstrb <= 0; cap_awid <= 0; cap_ar_id <= 0;
      aw_n <= 0; ar_n <= 0;
    end else begin
      // AW/W accept always (single outstanding), capture both.
      if (!aw_got && !b_active) begin
        if (awvalid && awready) begin
          cap_awaddr <= awaddr; cap_awlen <= awlen; cap_awsize <= awsize;
          cap_awburst <= awburst; cap_awid <= awid; cap_awmaster <= awmaster_id;
          cap_awattr <= awattr; aw_got <= 1; awready <= 0;
          if (aw_n < 8) aw_addrs[aw_n] <= awaddr;
          aw_n <= aw_n + 1;
        end else if (awvalid && !awready) awready <= 1;
      end else awready <= 0;
      if (!w_got && !b_active) begin
        if (wvalid && wready) begin
          cap_wdata <= wdata; cap_wstrb <= wstrb; w_got <= 1; wready <= 0;
        end else if (wvalid && !wready) wready <= 1;
      end else wready <= 0;
      if (aw_got && w_got && !b_active && !bvalid) begin
        b_active <= 1;
        // Apply lane-strobed bytes for non-debug/non-error offsets.
        if (cap_awaddr[11:0] != 12'hE0) begin
          for (int i = 0; i < 8; i++)
            if (cap_wstrb[i])
              mem[({1'b0, cap_awaddr[11:3], 3'b000} + i) & 12'hfff] = cap_wdata[8*i +: 8];
        end
        bvalid <= 1; bid <= cap_awid;
        bresp <= (cap_awaddr[11:0] == 12'hE0) ? 2'b10 : 2'b00;
      end
      if (bvalid && bready) begin
        bvalid <= 0; b_active <= 0; aw_got <= 0; w_got <= 0;
      end
      if (!r_active) begin
        if (arvalid && arready) begin
          cap_araddr <= araddr; cap_arlen <= arlen; cap_arsize <= arsize;
          cap_arburst <= arburst; cap_ar_id <= arid; cap_armaster <= armaster_id;
          cap_arattr <= arattr; ar_got <= 1; arready <= 0;
          if (ar_n < 8) ar_addrs[ar_n] <= araddr;
          ar_n <= ar_n + 1;
          r_active <= 1;
        end else if (arvalid && !arready) arready <= 1;
      end else arready <= 0;
      if (r_active && !rvalid) begin
        rvalid <= 1; rid <= cap_ar_id;
        rresp <= (cap_araddr[11:0] == 12'hE0) ? 2'b10 : 2'b00;
        rlast <= 1'b1;
        rd_tmp = 64'd0;
        if (cap_araddr[11:0] != 12'hE0) begin
          for (int i = 0; i < 8; i++)
            if (i >= int'(cap_araddr[2:0]) &&
                i < int'(cap_araddr[2:0]) + (1 << cap_arsize))
              rd_tmp[8*i +: 8] =
                mem[({1'b0, cap_araddr[11:3], 3'b000} + i) & 12'hfff];
        end
        rdata <= rd_tmp;
      end
      if (rvalid && rready) begin
        rvalid <= 0; r_active <= 0; ar_got <= 0;
      end
    end
  end

  task automatic check(input bit cond, input string msg);
    if (!cond) begin
      errors++;
      $display("AXI_MASTER_BRIDGE_ERROR: %s", msg);
    end
  endtask

  initial begin
    string shm_path;
    longint unsigned mapped_size;
    logic [31:0] expect_aw [0:1];
    logic [31:0] expect_ar [0:2];
    errors = 0;
    enable = 0;
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (dpi_bridge_attach(shm_path, 0) != 0)
      $fatal(1, "attach failed: %s", shm_path);
    if (!$value$plusargs("DPI_RAM_SIZE=%h", mapped_size)) mapped_size = 64'h1000_0000;
    dpi_bridge_set_ram(64'h4000_0000, mapped_size);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "bridge ready failed");
    enable = 1;
    $display("AXI_MASTER_BRIDGE_READY");
    wait (finished === 1'b1);
    repeat (4) @(posedge aclk);
    check(finish_code == 0, "finish_code");
    check(txn_count == 7, $sformatf("txn_count=%0d expected 7", txn_count));
    check(aw_n == 2 && ar_n == 3, $sformatf("AXI counts aw=%0d ar=%0d", aw_n, ar_n));
    expect_aw[0] = (TEST_ADD_BASE ? (TEST_BASE[31:0] + 32'h20) : 32'h20);
    expect_aw[1] = (TEST_ADD_BASE ? (TEST_BASE[31:0] + 32'h24) : 32'h24);
    expect_ar[0] = (TEST_ADD_BASE ? (TEST_BASE[31:0] + 32'h20) : 32'h20);
    expect_ar[1] = (TEST_ADD_BASE ? (TEST_BASE[31:0] + 32'h24) : 32'h24);
    expect_ar[2] = (TEST_ADD_BASE ? (TEST_BASE[31:0] + 32'he0) : 32'he0);
    for (int i = 0; i < 2; i++)
      check(aw_addrs[i] == expect_aw[i], $sformatf("AW addr[%0d]=0x%08x exp=0x%08x", i, aw_addrs[i], expect_aw[i]));
    for (int i = 0; i < 3; i++)
      check(ar_addrs[i] == expect_ar[i], $sformatf("AR addr[%0d]=0x%08x exp=0x%08x", i, ar_addrs[i], expect_ar[i]));
    if (errors == 0)
      $display("AXI_MASTER_BRIDGE_TB: PASS (add_base=%0d base=0x%08x)", TEST_ADD_BASE, TEST_BASE[31:0]);
    else
      $display("AXI_MASTER_BRIDGE_TB: FAIL errors=%0d", errors);
    $finish;
  end
  initial begin
    #200ms;
    $fatal(1, "AXI_MASTER_BRIDGE_TB watchdog timeout");
  end
endmodule
