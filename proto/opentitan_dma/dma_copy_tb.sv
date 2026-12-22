module dma_copy_tb;
  import tlul_pkg::*;
  import dma_pkg::*;

  logic clk;
  logic rst_n;
  logic [31:0] rdata;
  logic        rerr;

  initial clk = 1'b0;
  always #5 clk = ~clk;

  /* ---------------- register port (TL-UL master) ---------------- */
  tl_h2d_t tl_i_raw;
  tl_h2d_t tl_i_gen;
  tl_d2h_t tl_d_o;

  tlul_cmd_intg_gen #(.EnableDataIntgGen(1)) u_intg_gen (
    .tl_i(tl_i_raw),
    .tl_o(tl_i_gen)
  );

  /* ---------------- memory port (TL-UL slave responder) ---------------- */
  localparam logic [31:0] MEM_BASE = 32'h4000_0000;
  localparam int unsigned MEM_WORDS = 1024;
  logic [31:0] mem [0:MEM_WORDS-1];

  tl_h2d_t host_h2d;
  tl_d2h_t host_d2h_raw;
  tl_d2h_t host_d2h;

  tlul_rsp_intg_gen #(.EnableRspIntgGen(1), .EnableDataIntgGen(1)) u_rsp_gen (
    .tl_i(host_d2h_raw),
    .tl_o(host_d2h)
  );

  logic        d_valid_q;
  logic [2:0]  d_opcode_q;
  logic [2:0]  d_size_q;
  logic [2:0]  d_source_q;
  logic [31:0] d_data_q;
  logic        d_error_q;

  always_comb begin
    host_d2h_raw          = '0;
    host_d2h_raw.a_ready  = 1'b1;
    host_d2h_raw.d_valid  = d_valid_q;
    host_d2h_raw.d_opcode = tl_d_op_e'(d_opcode_q);
    host_d2h_raw.d_size   = d_size_q;
    host_d2h_raw.d_source = d_source_q;
    host_d2h_raw.d_data   = d_data_q;
    host_d2h_raw.d_error  = d_error_q;
  end

  wire intr_done, intr_chunk, intr_err;
  wire irq_any = intr_done | intr_chunk | intr_err;

  prim_alert_pkg::alert_rx_t [dma_reg_pkg::NumAlerts-1:0] alert_rx;
  prim_alert_pkg::alert_tx_t [dma_reg_pkg::NumAlerts-1:0] alert_tx;
  assign alert_rx[0] = prim_alert_pkg::ALERT_RX_DEFAULT;

  dma dut (
    .clk_i                 (clk),
    .rst_ni                (rst_n),
    .scanmode_i            (prim_mubi_pkg::MuBi4False),
    .lsio_trigger_i        ('0),
    .intr_dma_done_o       (intr_done),
    .intr_dma_chunk_done_o (intr_chunk),
    .intr_dma_error_o      (intr_err),
    .alert_rx_i            (alert_rx),
    .alert_tx_o            (alert_tx),
    .racl_policies_i       (top_racl_pkg::RACL_POLICY_VEC_DEFAULT),
    .racl_error_o          (),
    .tl_d_i                (tl_i_gen),
    .tl_d_o                (tl_d_o),
    .ctn_tl_d2h_i          (tlul_pkg::TL_D2H_DEFAULT),
    .ctn_tl_h2d_o          (),
    .host_tl_h_i           (host_d2h),
    .host_tl_h_o           (host_h2d),
    .sys_i                 (dma_pkg::SYS_RSP_DEFAULT),
    .sys_o                 ()
  );

  /* memory responder */
  int unsigned wr_idx;
  always @(posedge clk or negedge rst_n) begin : mem_rsp
    logic [31:0] waddr;
    logic [31:0] off;
    int i;
    if (!rst_n) begin
      d_valid_q  <= 1'b0;
      d_opcode_q <= 3'd0;
      d_size_q   <= 3'd0;
      d_source_q <= 3'd0;
      d_data_q   <= 32'd0;
      d_error_q  <= 1'b0;
    end else begin
      d_valid_q <= 1'b0;
      if (host_h2d.a_valid && host_d2h_raw.a_ready) begin
        waddr = {host_h2d.a_address[31:2], 2'b00};
        off   = waddr - MEM_BASE;
        d_valid_q  <= 1'b1;
        d_size_q   <= host_h2d.a_size;
        d_source_q <= host_h2d.a_source;
        if (waddr < MEM_BASE || (off >> 2) >= MEM_WORDS) begin
          d_opcode_q <= (host_h2d.a_opcode == tlul_pkg::Get) ? tlul_pkg::AccessAckData
                                                             : tlul_pkg::AccessAck;
          d_error_q  <= 1'b1;
          d_data_q   <= 32'd0;
        end else if (host_h2d.a_opcode == tlul_pkg::Get) begin
          d_opcode_q <= tlul_pkg::AccessAckData;
          d_error_q  <= 1'b0;
          d_data_q   <= mem[off >> 2];
        end else begin
          for (i = 0; i < 4; i = i + 1) begin
            if (host_h2d.a_mask[i])
              mem[off >> 2][8*i +: 8] <= host_h2d.a_data[8*i +: 8];
          end
          d_opcode_q <= tlul_pkg::AccessAck;
          d_error_q  <= 1'b0;
          d_data_q   <= 32'd0;
        end
      end
    end
  end

  /* ---------------- TL-UL master tasks ---------------- */
  task automatic tl_read(input logic [31:0] addr, output logic [31:0] data, output logic err);
    @(negedge clk);
    tl_i_raw.a_valid   = 1'b1;
    tl_i_raw.a_opcode  = tlul_pkg::Get;
    tl_i_raw.a_param   = 3'd0;
    tl_i_raw.a_size    = 3'd2;
    tl_i_raw.a_source  = '0;
    tl_i_raw.a_address = addr;
    tl_i_raw.a_mask    = 4'hf;
    tl_i_raw.a_data    = 32'd0;
    tl_i_raw.d_ready   = 1'b1;
    @(posedge clk);
    while (!tl_d_o.a_ready) @(posedge clk);
    @(negedge clk);
    tl_i_raw.a_valid = 1'b0;
    @(posedge clk);
    while (!tl_d_o.d_valid) @(posedge clk);
    data = tl_d_o.d_data;
    err  = tl_d_o.d_error;
  endtask

  task automatic tl_write(input logic [31:0] addr, input logic [31:0] data, output logic err);
    @(negedge clk);
    tl_i_raw.a_valid   = 1'b1;
    tl_i_raw.a_opcode  = tlul_pkg::PutFullData;
    tl_i_raw.a_param   = 3'd0;
    tl_i_raw.a_size    = 3'd2;
    tl_i_raw.a_source  = '0;
    tl_i_raw.a_address = addr;
    tl_i_raw.a_mask    = 4'hf;
    tl_i_raw.a_data    = data;
    tl_i_raw.d_ready   = 1'b1;
    @(posedge clk);
    while (!tl_d_o.a_ready) @(posedge clk);
    @(negedge clk);
    tl_i_raw.a_valid = 1'b0;
    @(posedge clk);
    while (!tl_d_o.d_valid) @(posedge clk);
    err = tl_d_o.d_error;
  endtask

  task automatic wr(input logic [31:0] addr, input logic [31:0] data);
    logic e;
    tl_write(addr, data, e);
    if (e) $display("WRITE ERR addr=0x%0h data=0x%0h", addr, data);
  endtask

  task automatic rd(input logic [31:0] addr, output logic [31:0] data);
    logic e;
    tl_read(addr, data, e);
    if (e) $display("READ ERR addr=0x%0h", addr);
  endtask

  initial begin : main
    logic [31:0] v;
    int i;
    int ok;

    tl_i_raw = '0;
    tl_i_raw.a_user.instr_type = prim_mubi_pkg::MuBi4False;
    tl_i_raw.d_ready = 1'b1;

    for (i = 0; i < MEM_WORDS; i = i + 1)
      mem[i] = 32'h0;
    for (i = 0; i < 16; i = i + 1)
      mem[i] = 32'hA500_0000 + i;

    rst_n = 1'b0;
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    repeat (3) @(posedge clk);

    /* Range config: 0x4000_0000 .. 0x4000_0fff */
    wr(32'h24, 32'h4000_0000);
    wr(32'h28, 32'h4000_0fff);
    wr(32'h2c, 32'h1);
    /* interrupt enable dma_done */
    wr(32'h04, 32'h1);
    /* src = 0x4000_0000, dst = 0x4000_0800 */
    wr(32'h10, 32'h4000_0000);
    wr(32'h14, 32'h0);
    wr(32'h18, 32'h4000_0800);
    wr(32'h1c, 32'h0);
    /* ADDR_SPACE_ID reset 0x77 (src=dst=OT internal) */
    /* sizes: 64 bytes total and chunk */
    wr(32'h38, 32'd64);
    wr(32'h3c, 32'd64);
    wr(32'h40, 32'd2);   /* 4 bytes per txn */
    wr(32'h48, 32'h1);   /* src increment */
    wr(32'h4c, 32'h1);   /* dst increment */
    /* go (bit31) + initial_transfer (bit8) + opcode COPY */
    wr(32'h44, 32'h8000_0100);

    /* poll STATUS.done (bit1) or error (bit3) */
    ok = 0;
    for (i = 0; i < 2000; i = i + 1) begin
      rd(32'h50, v);
      if (v[3]) begin
        $display("STATUS error=1 v=0x%08h", v);
        rd(32'h54, v);
        $display("ERROR_CODE=0x%08h", v);
        break;
      end
      if (v[1]) begin
        $display("STATUS done v=0x%08h after %0d polls", v, i);
        ok = 1;
        break;
      end
    end
    if (!ok) $display("DMA TIMEOUT / FAIL");

    rd(32'h54, v);
    $display("ERROR_CODE=0x%08h", v);
    $display("irq lines: done=%0b chunk=%0b err=%0b irq_any=%0b", intr_done, intr_chunk, intr_err, irq_any);
    rd(32'h00, v);
    $display("INTR_STATE=0x%08h", v);
    wr(32'h50, 32'h2); /* STATUS.done is W1C -> clears dma_done status/irq */
    repeat (3) @(posedge clk);
    $display("after STATUS clear irq_any=%0b", irq_any);
    rd(32'h00, v);
    $display("INTR_STATE after clear=0x%08h", v);

    ok = 1;
    for (i = 0; i < 16; i = i + 1) begin
      if (mem[512 + i] !== (32'hA500_0000 + i)) begin
        $display("DATA MISMATCH idx=%0d got=0x%08h exp=0x%08h", i, mem[512+i], 32'hA500_0000 + i);
        ok = 0;
      end
    end
    if (ok) $display("DMA COPY TEST PASS");
    else $display("DMA COPY TEST FAIL");
    $finish;
  end
endmodule
