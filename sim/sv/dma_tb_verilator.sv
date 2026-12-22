/*
 * dma_tb_verilator.sv - non-UVM Verilator testbench for the OpenTitan DMA
 * wrapper (verification helper for environments without VCS).
 *
 * Exercises:
 *   1. 4B width 64B copy + dma_done IRQ/clear
 *   2. 1B width copy
 *   3. 2B width copy
 *   4. FIXED source address copy
 *   5. multi-chunk WRAP source address copy (chunk_done + restart)
 *   6. inline SHA-256 copy + digest check
 *   7. error paths: range_valid, invalid ASID, zero size, invalid opcode,
 *      base>limit, unaligned src for 4B width, bus error (out of mapped RAM)
 */
`include "cosim_dpi.svh"
`include "axi_if.sv"
`include "axi2tlul_bridge.sv"
`include "tlul_mem_shared.sv"
`include "dma_dut_wrapper.sv"

module dma_tb;
  localparam logic [31:0] RAM_BASE = 32'h4000_0000;
  localparam logic [31:0] RAM_SIZE = 32'h0010_0000; /* 1 MiB */

  logic aclk;
  logic aresetn;
  logic irq;

  int errors = 0;

  initial aclk = 1'b0;
  always #5 aclk = ~aclk;

  axi_if s_axi_if(.aclk(aclk), .aresetn(aresetn));

  dma_dut_wrapper dut (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_axi   (s_axi_if),
    .irq     (irq)
  );

  /* ---------------- AXI BFM ---------------- */
  task automatic axi_write(input logic [31:0] addr, input logic [31:0] data);
    int unsigned lane;
    logic [63:0] wdata;
    logic [7:0]  wstrb;
    logic aw_done, w_done, b_done;

    lane  = addr & 7;
    wdata = ({32'd0, data} << (8 * lane));
    wstrb = 8'h0f << lane;

    @(negedge aclk);
    s_axi_if.awid    = 4'd0;
    s_axi_if.awaddr  = addr;
    s_axi_if.awlen   = 8'd0;
    s_axi_if.awsize  = 3'd2;
    s_axi_if.awburst = 2'b01;
    s_axi_if.awvalid = 1'b1;
    s_axi_if.wdata   = wdata;
    s_axi_if.wstrb   = wstrb;
    s_axi_if.wlast   = 1'b1;
    s_axi_if.wvalid  = 1'b1;

    aw_done = 0; w_done = 0;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (s_axi_if.awvalid && s_axi_if.awready) aw_done = 1;
      if (s_axi_if.wvalid  && s_axi_if.wready)  w_done  = 1;
      @(negedge aclk);
      if (aw_done) s_axi_if.awvalid = 1'b0;
      if (w_done)  s_axi_if.wvalid  = 1'b0;
    end

    b_done = 0;
    s_axi_if.bready = 1'b1;
    while (!b_done) begin
      @(posedge aclk);
      if (s_axi_if.bvalid && s_axi_if.bready) begin
        b_done = 1;
        if (s_axi_if.bresp != 2'b00)
          $display("AXI WRITE SLVERR addr=0x%08x bresp=%0d", addr, s_axi_if.bresp);
      end
    end
    @(negedge aclk);
    s_axi_if.bready = 1'b0;
  endtask

  task automatic axi_read(input logic [31:0] addr, output logic [31:0] data);
    int unsigned lane;
    logic [63:0] rdata;
    logic ar_done, r_done;

    lane = addr & 7;
    @(negedge aclk);
    s_axi_if.arid    = 4'd0;
    s_axi_if.araddr  = addr;
    s_axi_if.arlen   = 8'd0;
    s_axi_if.arsize  = 3'd2;
    s_axi_if.arburst = 2'b01;
    s_axi_if.arvalid = 1'b1;
    s_axi_if.rready  = 1'b0;

    ar_done = 0;
    while (!ar_done) begin
      @(posedge aclk);
      if (s_axi_if.arvalid && s_axi_if.arready) ar_done = 1;
    end
    @(negedge aclk);
    s_axi_if.arvalid = 1'b0;

    r_done = 0;
    s_axi_if.rready = 1'b1;
    while (!r_done) begin
      @(posedge aclk);
      if (s_axi_if.rvalid && s_axi_if.rready) begin
        rdata = s_axi_if.rdata;
        if (s_axi_if.rresp != 2'b00)
          $display("AXI READ SLVERR addr=0x%08x rresp=%0d", addr, s_axi_if.rresp);
        r_done = 1;
      end
    end
    @(negedge aclk);
    s_axi_if.rready = 1'b0;
    data = (rdata >> (8 * lane));
  endtask

  task automatic dma_wr(input logic [31:0] off, input logic [31:0] val);
    axi_write(off, val);
  endtask

  task automatic dma_rd(input logic [31:0] off, output logic [31:0] val);
    axi_read(off, val);
  endtask

  /* ---------------- RAM helpers (DPI) ---------------- */
  task automatic ram_wr32(input logic [31:0] off, input logic [31:0] val);
    dpi_bridge_ram_write32(off, val, 32'hf);
  endtask

  function automatic logic [31:0] ram_rd32(input logic [31:0] off);
    ram_rd32 = dpi_bridge_ram_read32(off);
  endfunction

  function automatic logic [7:0] ram_rd8(input logic [31:0] off);
    logic [31:0] w;
    w = dpi_bridge_ram_read32(off & 32'hffff_fffc);
    ram_rd8 = w[8 * off[1:0] +: 8];
  endfunction

  /* ---------------- DMA helpers ---------------- */
  task automatic clear_status();
    dma_wr(32'h50, 32'h2e);
  endtask

  task automatic cfg_dma(input logic [31:0] src_gpa, input logic [31:0] dst_gpa,
                         input logic [31:0] total, input logic [31:0] chunk,
                         input logic [31:0] width, input logic [31:0] src_cfg,
                         input logic [31:0] dst_cfg, input logic [31:0] intr_en);
    dma_wr(32'h24, 32'h4000_0000);
    dma_wr(32'h28, 32'h4fff_ffff);
    dma_wr(32'h2c, 32'h1);
    dma_wr(32'h20, 32'h77);
    dma_wr(32'h04, intr_en);
    clear_status();
    dma_wr(32'h10, src_gpa);
    dma_wr(32'h14, 32'h0);
    dma_wr(32'h18, dst_gpa);
    dma_wr(32'h1c, 32'h0);
    dma_wr(32'h38, total);
    dma_wr(32'h3c, chunk);
    dma_wr(32'h40, width);
    dma_wr(32'h48, src_cfg);
    dma_wr(32'h4c, dst_cfg);
  endtask

  task automatic poll_status(input logic [31:0] stop_mask,
                             output logic [31:0] status, output int polls);
    polls = 0;
    status = 32'h0;
    for (polls = 0; polls < 3000; polls = polls + 1) begin
      dma_rd(32'h50, status);
      if ((status & stop_mask) != 32'h0)
        break;
    end
  endtask

  task automatic check(input string name, input logic cond);
    if (!cond) begin
      $display("DMA_TB FAIL: %s", name);
      errors = errors + 1;
    end
  endtask

  /* ---------------- tests ---------------- */
  initial begin : main
    logic [31:0] v, status, ec;
    logic [31:0] exp_words [0:7];
    int i, polls;
    int ok;

    s_axi_if.awvalid = 1'b0;
    s_axi_if.wvalid  = 1'b0;
    s_axi_if.bready  = 1'b0;
    s_axi_if.arvalid = 1'b0;
    s_axi_if.rready  = 1'b0;

    if (dpi_bridge_attach("/dev/shm/uvm_bridge_dma_vtest", 0) != 0) begin
      $display("DMA_TB FAIL: attach failed");
      $finish;
    end
    dpi_bridge_set_ram(RAM_BASE, RAM_SIZE);
    if (dpi_bridge_ram_map("/dev/shm/uvm_ram") != 0) begin
      $display("DMA_TB FAIL: ram_map failed");
      $finish;
    end

    /* init region 0x000..0x0fff to 0 */
    for (i = 0; i < 1024; i = i + 1)
      ram_wr32(i * 4, 32'h0);

    aresetn = 1'b0;
    repeat (10) @(posedge aclk);
    aresetn = 1'b1;
    repeat (5) @(posedge aclk);

    /* ---- 1. basic 64B copy (4B width) + IRQ ---- */
    for (i = 0; i < 16; i = i + 1) begin
      ram_wr32(i * 4, 32'hA500_0000 + i);
      ram_wr32(32'h800 + i * 4, 32'h0);
    end
    cfg_dma(32'h4000_0000, 32'h4000_0800, 32'd64, 32'd64, 32'd2, 32'h1, 32'h1, 32'h1);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    check("basic copy STATUS.done", (status & 32'h2) != 0);
    check("basic copy IRQ high", irq == 1'b1);
    dma_rd(32'h54, ec);
    check("basic copy ERROR_CODE==0", ec == 32'h0);
    ok = 1;
    for (i = 0; i < 16; i = i + 1)
      if (ram_rd32(32'h800 + i * 4) !== (32'hA500_0000 + i)) ok = 0;
    check("basic copy data", ok);
    clear_status();
    repeat (3) @(posedge aclk);
    check("basic copy IRQ cleared", irq == 1'b0);

    /* ---- 2. 1B width copy (16 bytes, source 4B aligned) ---- */
    for (i = 0; i < 4; i = i + 1) begin
      ram_wr32(32'h100 + i * 4, 32'h0403_0201 + i * 32'h0404_0404);
      ram_wr32(32'h900 + i * 4, 32'h0);
    end
    cfg_dma(32'h4000_0100, 32'h4000_0900, 32'd16, 32'd16, 32'd0, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    check("1B width STATUS.done", (status & 32'h2) != 0);
    ok = 1;
    for (i = 0; i < 4; i = i + 1)
      if (ram_rd32(32'h900 + i * 4) !== ram_rd32(32'h100 + i * 4)) ok = 0;
    check("1B width data", ok);
    clear_status();

    /* ---- 3. 2B width copy (16 bytes), source/dst at +2 offset (2B aligned) ---- */
    for (i = 0; i < 5; i = i + 1) begin
      ram_wr32(32'h200 + i * 4, 32'h4433_2211 + i * 32'h1111_1111);
      ram_wr32(32'h900 + i * 4, 32'h0);
    end
    cfg_dma(32'h4000_0202, 32'h4000_0902, 32'd16, 32'd16, 32'd1, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    check("2B width STATUS.done", (status & 32'h2) != 0);
    ok = 1;
    for (i = 0; i < 16; i = i + 1)
      if (ram_rd8(32'h902 + i) !== ram_rd8(32'h202 + i)) ok = 0;
    check("2B width data (unaligned)", ok);
    clear_status();

    /* ---- 4. FIXED source address ---- */
    ram_wr32(32'h300, 32'hDEAD_BEEF);
    for (i = 0; i < 4; i = i + 1)
      ram_wr32(32'hA00 + i * 4, 32'h0);
    cfg_dma(32'h4000_0300, 32'h4000_0A00, 32'd16, 32'd16, 32'd2, 32'h0, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    check("FIXED src STATUS.done", (status & 32'h2) != 0);
    ok = 1;
    for (i = 0; i < 4; i = i + 1)
      if (ram_rd32(32'hA00 + i * 4) !== 32'hDEAD_BEEF) ok = 0;
    check("FIXED src data", ok);
    clear_status();

    /* ---- 5. multi-chunk WRAP source (2 x 16B chunks) ---- */
    ram_wr32(32'h400, 32'h1111_1111);
    ram_wr32(32'h404, 32'h2222_2222);
    ram_wr32(32'h408, 32'h3333_3333);
    ram_wr32(32'h40c, 32'h4444_4444);
    for (i = 0; i < 8; i = i + 1)
      ram_wr32(32'hB00 + i * 4, 32'h0);
    /* src increment+wrap (0x3), dst increment (0x1), total=32, chunk=16 */
    cfg_dma(32'h4000_0400, 32'h4000_0B00, 32'd32, 32'd16, 32'd2, 32'h3, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h28, status, polls); /* wait chunk_done(bit5) or error(bit3) */
    check("WRAP chunk_done", (status & 32'h20) != 0);
    check("WRAP no error at chunk", (status & 32'h8) == 0);
    /* start second chunk: go without initial_transfer */
    dma_wr(32'h44, 32'h8000_0000);
    poll_status(32'h0A, status, polls); /* wait done or error */
    check("WRAP done", (status & 32'h2) != 0);
    check("WRAP no error at done", (status & 32'h8) == 0);
    ok = 1;
    for (i = 0; i < 4; i = i + 1) begin
      if (ram_rd32(32'hB00 + i * 4) !== (32'h1111_1111 * (i + 1))) ok = 0;
      if (ram_rd32(32'hB10 + i * 4) !== (32'h1111_1111 * (i + 1))) ok = 0;
    end
    check("WRAP data (chunk0 + wrapped chunk1)", ok);
    clear_status();

    /* ---- 6. inline SHA-256 ---- */
    /* bytes 0..63 => little-endian words 0x03020100, 0x07060504, ... */
    for (i = 0; i < 16; i = i + 1) begin
      ram_wr32(32'h500 + i * 4, (32'd4 * i + 32'd3) << 24 |
                                (32'd4 * i + 32'd2) << 16 |
                                (32'd4 * i + 32'd1) << 8  |
                                (32'd4 * i + 32'd0));
      ram_wr32(32'hC00 + i * 4, 32'h0);
    end
    exp_words[0] = 32'hfdea_b9ac;
    exp_words[1] = 32'hf371_0362;
    exp_words[2] = 32'hbd26_58cd;
    exp_words[3] = 32'hc9a2_9e8f;
    exp_words[4] = 32'h9c75_7fcf;
    exp_words[5] = 32'h9811_603a;
    exp_words[6] = 32'h8c44_7cd1;
    exp_words[7] = 32'hd915_1108;
    cfg_dma(32'h4000_0500, 32'h4000_0C00, 32'd64, 32'd64, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0101); /* go|initial|opcode=SHA256 */
    poll_status(32'h0A, status, polls);
    check("SHA256 STATUS.done", (status & 32'h2) != 0);
    check("SHA256 digest_valid", (status & 32'h10) != 0);
    ok = 1;
    for (i = 0; i < 8; i = i + 1) begin
      dma_rd(32'h58 + i * 4, v);
      if (v !== exp_words[i]) begin
        $display("DMA_TB SHA256 digest[%0d] got=0x%08x exp=0x%08x", i, v, exp_words[i]);
        ok = 0;
      end
    end
    check("SHA256 digest", ok);
    ok = 1;
    for (i = 0; i < 16; i = i + 1)
      if (ram_rd32(32'hC00 + i * 4) !== ram_rd32(32'h500 + i * 4)) ok = 0;
    check("SHA256 copy data", ok);
    clear_status();

    /* ---- 7. error paths ---- */
    /* 7a. RANGE_VALID=0 -> range_valid_error (bit6) */
    cfg_dma(32'h4000_0500, 32'h4000_0C00, 32'd16, 32'd16, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h2c, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR range_valid status.error", (status & 32'h8) != 0);
    check("ERR range_valid bit6", (ec & 32'h40) != 0);
    clear_status();

    /* 7b. invalid ASID (src=0) -> asid_error (bit7) */
    cfg_dma(32'h4000_0500, 32'h4000_0C00, 32'd16, 32'd16, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h20, 32'h0000_0070); /* dst_asid=7, src_asid=0 */
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR asid status.error", (status & 32'h8) != 0);
    check("ERR asid bit7", (ec & 32'h80) != 0);
    clear_status();

    /* 7c. TOTAL_DATA_SIZE=0 -> size_error (bit3) */
    cfg_dma(32'h4000_0500, 32'h4000_0C00, 32'd0, 32'd16, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR size_status.error", (status & 32'h8) != 0);
    check("ERR size bit3", (ec & 32'h08) != 0);
    clear_status();

    /* 7d. invalid opcode=4 -> opcode_error (bit2) */
    cfg_dma(32'h4000_0500, 32'h4000_0C00, 32'd16, 32'd16, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0104);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR opcode status.error", (status & 32'h8) != 0);
    check("ERR opcode bit2", (ec & 32'h04) != 0);
    clear_status();

    /* 7e. base > limit -> base_limit_error (bit5) */
    cfg_dma(32'h4000_0500, 32'h4000_0C00, 32'd16, 32'd16, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h24, 32'h4fff_ffff);
    dma_wr(32'h28, 32'h4000_0000);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR base_limit status.error", (status & 32'h8) != 0);
    check("ERR base_limit bit5", (ec & 32'h20) != 0);
    clear_status();

    /* 7f. unaligned source for 4B width -> src_addr_error (bit0) */
    cfg_dma(32'h4000_0502, 32'h4000_0C00, 32'd16, 32'd16, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR src_align status.error", (status & 32'h8) != 0);
    check("ERR src_align bit0", (ec & 32'h01) != 0);
    clear_status();

    /* 7g. address inside range config but outside mapped RAM -> bus error (bit4) */
    cfg_dma(32'h4020_0000, 32'h4000_0C00, 32'd4, 32'd4, 32'd2, 32'h1, 32'h1, 32'h0);
    dma_wr(32'h44, 32'h8000_0100);
    poll_status(32'h0A, status, polls);
    dma_rd(32'h54, ec);
    check("ERR bus status.error", (status & 32'h8) != 0);
    check("ERR bus bit4", (ec & 32'h10) != 0);
    clear_status();

    if (errors == 0)
      $display("DMA_TB: PASS");
    else
      $display("DMA_TB: FAIL (%0d errors)", errors);
    $finish;
  end
endmodule
