/*
 * ddr_tb.sv - standalone VCS testbench for axi_slave_ddr (M4 part 1).
 *
 * Backed by /dev/shm/uvm_ram (file created by the test script), mapped via
 * dpi_bridge_ram_map().  Exercises:
 *   1. single 8B write/read
 *   2. narrow + wstrb partial write
 *   3. INCR burst (4 beats)
 *   4. WRAP burst (4 beats, mid-block start)
 *   5. FIXED burst
 *   6. outstanding AR with out-of-order completion by ID
 *   7. 4K boundary crossing -> SLVERR
 *   8. out-of-range address -> DECERR
 *   9. direct C accessor consistency with the mmap'ed RAM
 */
`include "cosim_dpi.svh"
`include "axi_if.sv"
`include "axi_slave_ddr.sv"

module ddr_tb;

  localparam logic [63:0] RAM_BASE = 64'h0000_0000_4000_0000;
  localparam logic [63:0] RAM_SIZE = 64'h0000_0000_0010_0000;   /* 1 MiB */

  logic aclk;
  logic aresetn;

  int errors = 0;

  initial aclk = 1'b0;
  always #2 aclk = ~aclk;

  axi_if m_axi(.aclk(aclk), .aresetn(aresetn));

  axi_slave_ddr #(
    .MAX_AW(16), .MAX_W(32), .MAX_AR(16)
  ) dut (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_axi   (m_axi)
  );

  /* ---------------- AXI master BFM tasks ---------------- */

  // Portable synchronous BFM: drive on negedge with blocking assignments,
  // sample handshake on posedge, and release valid/ready on the following
  // negedge.  This avoids nonblocking assignments inside tasks called from
  // initial blocks (Verilator INITIALDLY converts those to blocking and can
  // otherwise race the DUT's posedge sampling of single-cycle B/R responses).
  task automatic aw_send(input logic [3:0] id, input logic [31:0] addr,
                         input logic [7:0] len, input logic [2:0] size,
                         input logic [1:0] burst);
    bit done;
    @(negedge aclk);
    m_axi.awid    = id;
    m_axi.awaddr  = addr;
    m_axi.awlen   = len;
    m_axi.awsize  = size;
    m_axi.awburst = burst;
    m_axi.awvalid = 1'b1;
    done = 0;
    while (!done) begin
      @(posedge aclk);
      if (m_axi.awvalid && m_axi.awready) done = 1;
    end
    @(negedge aclk);
    m_axi.awvalid = 1'b0;
  endtask

  task automatic w_send(input logic [63:0] data, input logic [7:0] strb,
                        input logic last);
    bit done;
    @(negedge aclk);
    m_axi.wdata  = data;
    m_axi.wstrb  = strb;
    m_axi.wlast  = last;
    m_axi.wvalid = 1'b1;
    done = 0;
    while (!done) begin
      @(posedge aclk);
      if (m_axi.wvalid && m_axi.wready) done = 1;
    end
    @(negedge aclk);
    m_axi.wvalid = 1'b0;
  endtask

  task automatic b_recv(output logic [3:0] id, output logic [1:0] resp);
    bit done;
    @(negedge aclk);
    m_axi.bready = 1'b1;
    done = 0;
    while (!done) begin
      @(posedge aclk);
      if (m_axi.bvalid && m_axi.bready) begin
        id   = m_axi.bid;
        resp = m_axi.bresp;
        done = 1;
      end
    end
    @(negedge aclk);
    m_axi.bready = 1'b0;
  endtask

  task automatic ar_send(input logic [3:0] id, input logic [31:0] addr,
                         input logic [7:0] len, input logic [2:0] size,
                         input logic [1:0] burst);
    bit done;
    @(negedge aclk);
    m_axi.arid    = id;
    m_axi.araddr  = addr;
    m_axi.arlen   = len;
    m_axi.arsize  = size;
    m_axi.arburst = burst;
    m_axi.arvalid = 1'b1;
    done = 0;
    while (!done) begin
      @(posedge aclk);
      if (m_axi.arvalid && m_axi.arready) done = 1;
    end
    @(negedge aclk);
    m_axi.arvalid = 1'b0;
  endtask

  task automatic r_recv(output logic [3:0] id, output logic [63:0] data,
                        output logic [1:0] resp, output logic last);
    bit done;
    @(negedge aclk);
    m_axi.rready = 1'b1;
    done = 0;
    while (!done) begin
      @(posedge aclk);
      if (m_axi.rvalid && m_axi.rready) begin
        id   = m_axi.rid;
        data = m_axi.rdata;
        resp = m_axi.rresp;
        last = m_axi.rlast;
        done = 1;
      end
    end
    @(negedge aclk);
    m_axi.rready = 1'b0;
  endtask

  /* ---------------- helper functions ---------------- */

  function automatic logic [7:0] lane_strb(input logic [31:0] addr,
                                           input logic [2:0] size);
    int unsigned nbytes;
    int unsigned lane;
    nbytes = 1 << size;
    lane   = addr & 7;
    lane_strb = ((((32'd1 << nbytes) - 1) & 32'hff) << lane);
  endfunction

  function automatic logic [63:0] lane_data(input logic [31:0] addr,
                                            input logic [63:0] val);
    int unsigned lane;
    lane = addr & 7;
    lane_data = val << (8 * lane);
  endfunction

  function automatic logic [63:0] unlane_data(input logic [31:0] addr,
                                              input logic [2:0] size,
                                              input logic [63:0] raw);
    int unsigned nbytes;
    int unsigned lane;
    logic [63:0] mask;
    nbytes = 1 << size;
    lane   = addr & 7;
    if (nbytes >= 8)
      mask = 64'hffff_ffff_ffff_ffff;
    else
      mask = (64'd1 << (8 * nbytes)) - 64'd1;
    unlane_data = (raw >> (8 * lane)) & mask;
  endfunction

  task automatic check64(input string what, input logic [63:0] got,
                         input logic [63:0] exp);
    if (got !== exp) begin
      $display("DDR_TB FAIL: %s got=0x%016h exp=0x%016h", what, got, exp);
      errors++;
    end
  endtask

  task automatic check32(input string what, input logic [31:0] got,
                         input logic [31:0] exp);
    if (got !== exp) begin
      $display("DDR_TB FAIL: %s got=0x%08h exp=0x%08h", what, got, exp);
      errors++;
    end
  endtask

  /* single-beat write helper (size in bytes) */
  task automatic single_write(input logic [3:0] id, input logic [31:0] addr,
                              input logic [2:0] size, input logic [63:0] val,
                              input logic [7:0] strb,
                              output logic [1:0] resp);
    logic [3:0] rid;
    aw_send(id, addr, 8'd0, size, 2'b01);
    w_send(lane_data(addr, val), strb, 1'b1);
    b_recv(rid, resp);
  endtask

  /* single-beat read helper */
  task automatic single_read(input logic [3:0] id, input logic [31:0] addr,
                             input logic [2:0] size,
                             output logic [63:0] val, output logic [1:0] resp);
    logic [3:0] rid;
    logic [63:0] raw;
    logic last;
    ar_send(id, addr, 8'd0, size, 2'b01);
    r_recv(rid, raw, resp, last);
    val = unlane_data(addr, size, raw);
    if (last !== 1'b1) begin
      $display("DDR_TB FAIL: single_read last != 1");
      errors++;
    end
  endtask

  /* ---------------- main test sequence ---------------- */

  initial begin : main_test
    logic [3:0] id;
    logic [1:0] resp;
    logic [63:0] rdata;
    logic [63:0] v;
    logic last;
    int i;
    int b;
    int k;
    int exp_resp;

    aresetn = 1'b0;
    repeat (10) @(posedge aclk);
    aresetn = 1'b1;
    repeat (5) @(posedge aclk);

    begin : paths
      string shm_path, ram_path;
      shm_path = "/dev/shm/uvm_bridge_ddr";
      ram_path = "/dev/shm/uvm_ram";
      void'($value$plusargs("DPI_SHM=%s", shm_path));
      void'($value$plusargs("DPI_RAM=%s", ram_path));
      if (dpi_bridge_attach(shm_path, 0) != 0) begin
        $display("DDR_TB FAIL: dpi_bridge_attach(%s) failed", shm_path);
        $finish;
      end
      dpi_bridge_set_ram(RAM_BASE, RAM_SIZE);
      if (dpi_bridge_ram_map(ram_path) != 0) begin
        $display("DDR_TB FAIL: dpi_bridge_ram_map(%s) failed", ram_path);
        $finish;
      end
    end
    $display("DDR_TB: ram mapped base=0x%016h size=0x%016h",
             dpi_bridge_ram_base(), dpi_bridge_ram_size());

    /* ---- 1. single 8B write/read ---- */
    single_write(4'd1, 32'h4000_0100, 3'd3, 64'h1122_3344_5566_7788,
                 8'hff, resp);
    check32("single write resp", {30'd0, resp}, 0);
    single_read(4'd1, 32'h4000_0100, 3'd3, v, resp);
    check64("single read data", v, 64'h1122_3344_5566_7788);
    check32("single read resp", {30'd0, resp}, 0);
    check64("mmap content after AXI write", dpi_bridge_ram_read64(64'h100),
            64'h1122_3344_5566_7788);

    /* ---- 2. narrow 4B write with wstrb lanes ---- */
    single_write(4'd1, 32'h4000_0110, 3'd3, 64'h0102_0304_0506_0708,
                 8'hff, resp);
    check32("prefill resp", {30'd0, resp}, 0);
    single_write(4'd1, 32'h4000_0114, 3'd2, 64'h0000_0000_aabb_ccdd,
                 8'hf0, resp);
    check32("partial write resp", {30'd0, resp}, 0);
    single_read(4'd1, 32'h4000_0110, 3'd3, v, resp);
    check64("partial write merged", v, 64'haabb_ccdd_0506_0708);

    /* ---- 3. INCR burst, 4 beats x 8B ---- */
    aw_send(4'd2, 32'h4000_0200, 8'd3, 3'd3, 2'b01);
    for (i = 0; i < 4; i++)
      w_send(64'h1000_0000_0000_0000 + i, 8'hff, (i == 3));
    b_recv(id, resp);
    check32("incr write resp", {30'd0, resp}, 0);
    ar_send(4'd2, 32'h4000_0200, 8'd3, 3'd3, 2'b01);
    for (i = 0; i < 4; i++) begin
      r_recv(id, rdata, resp, last);
      check64("incr read data", rdata, 64'h1000_0000_0000_0000 + i);
      check32("incr read resp", {30'd0, resp}, 0);
      if (last !== (i == 3)) begin
        $display("DDR_TB FAIL: incr read last beat %0d last=%0b", i, last);
        errors++;
      end
    end

    /* ---- 4. WRAP burst, 4 beats x 8B, wrap block 0x200..0x21f ---- */
    aw_send(4'd3, 32'h4000_0210, 8'd3, 3'd3, 2'b10);
    w_send(64'hbbbb_0000_0000_0000, 8'hff, 1'b0);   /* -> 0x210 */
    w_send(64'hbbbb_0001_0000_0000, 8'hff, 1'b0);   /* -> 0x218 */
    w_send(64'hbbbb_0002_0000_0000, 8'hff, 1'b0);   /* -> 0x200 */
    w_send(64'hbbbb_0003_0000_0000, 8'hff, 1'b1);   /* -> 0x208 */
    b_recv(id, resp);
    check32("wrap write resp", {30'd0, resp}, 0);
    ar_send(4'd3, 32'h4000_0200, 8'd3, 3'd3, 2'b01);
    for (i = 0; i < 4; i++) begin
      r_recv(id, rdata, resp, last);
      /* INCR read order: 0x200=beat2, 0x208=beat3, 0x210=beat0, 0x218=beat1 */
      check64("wrap read data", rdata,
              (i == 0) ? 64'hbbbb_0002_0000_0000 :
              (i == 1) ? 64'hbbbb_0003_0000_0000 :
              (i == 2) ? 64'hbbbb_0000_0000_0000 :
                         64'hbbbb_0001_0000_0000);
    end

    /* ---- 5. FIXED burst ---- */
    aw_send(4'd4, 32'h4000_0300, 8'd3, 3'd3, 2'b00);
    for (i = 0; i < 4; i++)
      w_send(64'hf000_0000_0000_0000 + i, 8'hff, (i == 3));
    b_recv(id, resp);
    check32("fixed write resp", {30'd0, resp}, 0);
    ar_send(4'd4, 32'h4000_0300, 8'd3, 3'd3, 2'b00);
    for (i = 0; i < 4; i++) begin
      r_recv(id, rdata, resp, last);
      check64("fixed read data", rdata, 64'hf000_0000_0000_0003);
    end

    /* ---- 6. outstanding AR, out-of-order by ID ---- */
    single_write(4'd5, 32'h4000_0400, 3'd3, 64'h0000_0000_0000_00aa,
                 8'hff, resp);
    check32("oor prefill a resp", {30'd0, resp}, 0);
    single_write(4'd5, 32'h4000_0408, 3'd3, 64'h0000_0000_0000_00bb,
                 8'hff, resp);
    check32("oor prefill b resp", {30'd0, resp}, 0);
    ar_send(4'd1, 32'h4000_0400, 8'd0, 3'd3, 2'b01);  /* higher ID first */
    ar_send(4'd0, 32'h4000_0408, 8'd0, 3'd3, 2'b01);  /* lower ID second */
    r_recv(id, rdata, resp, last);
    check32("oord first id", {28'd0, id}, 0);
    check64("oord first data", rdata, 64'hbb);
    r_recv(id, rdata, resp, last);
    check32("oord second id", {28'd0, id}, 1);
    check64("oord second data", rdata, 64'haa);

    /* ---- 7. 4K boundary crossing -> SLVERR ---- */
    ar_send(4'd6, 32'h4000_0ff0, 8'd3, 3'd3, 2'b01);
    for (i = 0; i < 4; i++) begin
      r_recv(id, rdata, resp, last);
      check32("4k read slverr", {30'd0, resp}, 2);
    end
    aw_send(4'd6, 32'h4000_0ff0, 8'd3, 3'd3, 2'b01);
    for (i = 0; i < 4; i++)
      w_send(64'hDEAD_0000_0000_0000 + i, 8'hff, (i == 3));
    b_recv(id, resp);
    check32("4k write slverr", {30'd0, resp}, 2);

    /* ---- 8. out-of-range -> DECERR ---- */
    single_read(4'd7, 32'h4010_0000, 3'd3, v, resp);
    check32("oor read decerr", {30'd0, resp}, 3);
    single_write(4'd7, 32'h4010_0000, 3'd3, 64'h1234, 8'hff, resp);
    check32("oor write decerr", {30'd0, resp}, 3);

    /* ---- 9. C accessor write, AXI read (shared mmap consistency) ---- */
    dpi_bridge_ram_write64(64'h500, 64'hcafe_babe_dead_beef, 64'hff);
    single_read(4'd8, 32'h4000_0500, 3'd3, v, resp);
    check64("C write -> AXI read", v, 64'hcafe_babe_dead_beef);
    check32("C write read resp", {30'd0, resp}, 0);

    if ($test$plusargs("DDR_MULTIREGION_TEST")) begin
      /* ---- 10. error-injection region (base 0x4000_8000, size 0x1000) ---- */
      dpi_bridge_ram_write64(64'h8000, 64'h1111_2222_3333_4444, 64'hff);
      single_write(4'd9, 32'h4000_8000, 3'd3, 64'hdead_beef_dead_beef,
                   8'hff, resp);
      check32("err region write resp", {30'd0, resp}, 2);
      single_read(4'd9, 32'h4000_8000, 3'd3, v, resp);
      check32("err region read resp", {30'd0, resp}, 2);
      check64("err region read data zero", v, 64'h0);
      check64("err region RAM unchanged",
              dpi_bridge_ram_read64(64'h8000), 64'h1111_2222_3333_4444);

      /* ---- 11. read-only region (base 0x4000_9000, size 0x1000) ---- */
      dpi_bridge_ram_write64(64'h9000, 64'hfeed_face_cafe_beef, 64'hff);
      single_write(4'd10, 32'h4000_9000, 3'd3, 64'h0bad, 8'hff, resp);
      check32("RO region write resp", {30'd0, resp}, 2);
      check64("RO region RAM unchanged",
              dpi_bridge_ram_read64(64'h9000), 64'hfeed_face_cafe_beef);
      single_read(4'd10, 32'h4000_9000, 3'd3, v, resp);
      check32("RO region read resp", {30'd0, resp}, 0);
      check64("RO region read data", v, 64'hfeed_face_cafe_beef);

      /* ---- 12. burst-type-aware 4K boundary at 0x4000_0ff8 ----
       * FIXED/WRAP stay inside page (OKAY); INCR crosses -> SLVERR. */
      for (b = 0; b < 3; b++) begin
        exp_resp = (b == 1) ? 2 : 0;
        aw_send(4'd11, 32'h4000_0ff8, 8'd3, 3'd3, b[1:0]);
        for (k = 0; k < 4; k++)
          w_send(64'h1200_0000_0000_0000 + k, 8'hff, (k == 3));
        b_recv(id, resp);
        check32($sformatf("4k-boundary wr burst=%0d resp", b),
                {30'd0, resp}, exp_resp);
        ar_send(4'd11, 32'h4000_0ff8, 8'd3, 3'd3, b[1:0]);
        for (k = 0; k < 4; k++) begin
          r_recv(id, rdata, resp, last);
          check32($sformatf("4k-boundary rd burst=%0d beat=%0d resp", b, k),
                  {30'd0, resp}, exp_resp);
        end
      end
    end

    // Some simulators round their final time report to whole microseconds.
    $display("DDR_SIM_TIME_PS=%0d", longint'($realtime / 1ps));
    if (errors == 0)
      $display("DDR TEST: PASS");
    else
      $display("DDR TEST: FAIL (%0d errors)", errors);
    $finish;
  end

  /* watchdog */
  initial begin : watchdog
    #200us;
    $display("DDR_TB FAIL: TIMEOUT");
    $finish;
  end

endmodule
