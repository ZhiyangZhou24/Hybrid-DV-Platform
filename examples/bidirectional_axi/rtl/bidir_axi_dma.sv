/*
 * bidir_axi_dma.sv - AXI-11 minimal native AXI4 DMA reference DUT.
 *
 * Native AXI4 slave (forward QEMU CPU -> CSR/local SRAM) + native AXI4 master
 * (DMA -> QEMU RAM via qemu_soc S_AXI reverse path) + single IRQ.
 *
 * CSR map (32-bit aligned, single beat):
 *   0x00 CTRL      W: bit0 START (when idle); R: {31'b0,busy}
 *   0x04 STATUS    R: [0]busy [1]done [2]error [3]irq
 *   0x10 DESC_LO   RW: low 32 bits of DDR descriptor address
 *   0x14 DESC_HI   RW: high 32 bits of DDR descriptor address
 *   0x1C SCRATCH   RW: MMIO scratch register (independent MMIO test)
 *   0x20 LAST_LEN  R: bytes moved by last DMA
 *   0x2C IRQ_DELAY RW: test/verification IRQ delay cycles (0 = immediate IRQ)
 *   0x40 IRQ_CLEAR W: any write clears DUT IRQ (irq_support.h compatible)
 *   0x1000..0x1fff Local SRAM window (4 KiB, 4/8-byte aligned single beat)
 *
 * DDR descriptor at DESC_ADDR (4 x 64-bit, little-endian):
 *   [0] src_addr, [1] dst_addr, [2] byte_len (8..256, multiple of 8),
 *   [3] flags (reserved/ignored)
 * DMA flow: read 4 descriptor words, read source to local SRAM and internal
 * buffer, write destination from buffer, raise IRQ, set DONE.  Only aligned
 * single-beat 4/8-byte forward accesses are accepted; unsupported forward
 * requests return SLVERR without side effects.
 */
module bidir_axi_dma #(
  parameter int ID_WIDTH = 4,
  parameter int SRAM_WORDS = 512,       /* 512 x 64-bit = 4 KiB */
  parameter int MAX_XFER_BYTES = 256
) (
  input  logic aclk,
  input  logic aresetn,

  /* Forward AXI4 slave port (QEMU CPU M_AXI, 32-bit proxy offset). */
  input  logic [ID_WIDTH-1:0] awid,
  input  logic [31:0]         awaddr,
  input  logic [7:0]          awlen,
  input  logic [2:0]          awsize,
  input  logic [1:0]          awburst,
  input  logic [2:0]          awprot,
  input  logic [31:0]         awmaster_id,
  input  logic [31:0]         awattr,
  input  logic                awvalid,
  output logic                awready,
  input  logic [63:0]         wdata,
  input  logic [7:0]          wstrb,
  input  logic                wlast,
  input  logic                wvalid,
  output logic                wready,
  output logic [ID_WIDTH-1:0] bid,
  output logic [1:0]          bresp,
  output logic                bvalid,
  input  logic                bready,
  input  logic [ID_WIDTH-1:0] arid,
  input  logic [31:0]         araddr,
  input  logic [7:0]          arlen,
  input  logic [2:0]          arsize,
  input  logic [1:0]          arburst,
  input  logic [2:0]          arprot,
  input  logic [31:0]         armaster_id,
  input  logic [31:0]         arattr,
  input  logic                arvalid,
  output logic                arready,
  output logic [ID_WIDTH-1:0] rid,
  output logic [63:0]         rdata,
  output logic [1:0]          rresp,
  output logic                rlast,
  output logic                rvalid,
  input  logic                rready,

  /* Native AXI4 master port (DUT DMA -> qemu_soc S_AXI reverse path). */
  output logic [ID_WIDTH-1:0] m_awid,
  output logic [63:0]         m_awaddr,
  output logic [7:0]          m_awlen,
  output logic [2:0]          m_awsize,
  output logic [1:0]          m_awburst,
  output logic [2:0]          m_awprot,
  output logic [31:0]         m_awmaster_id,
  output logic [31:0]         m_awattr,
  output logic                m_awvalid,
  input  logic                m_awready,
  output logic [63:0]         m_wdata,
  output logic [7:0]          m_wstrb,
  output logic                m_wlast,
  output logic                m_wvalid,
  input  logic                m_wready,
  input  logic [ID_WIDTH-1:0] m_bid,
  input  logic [1:0]          m_bresp,
  input  logic                m_bvalid,
  output logic                m_bready,
  output logic [ID_WIDTH-1:0] m_arid,
  output logic [63:0]         m_araddr,
  output logic [7:0]          m_arlen,
  output logic [2:0]          m_arsize,
  output logic [1:0]          m_arburst,
  output logic [2:0]          m_arprot,
  output logic [31:0]         m_armaster_id,
  output logic [31:0]         m_arattr,
  output logic                m_arvalid,
  input  logic                m_arready,
  input  logic [ID_WIDTH-1:0] m_rid,
  input  logic [63:0]         m_rdata,
  input  logic [1:0]          m_rresp,
  input  logic                m_rlast,
  input  logic                m_rvalid,
  output logic                m_rready,

  output logic                irq,
  output logic                busy,
  output logic                done,
  output logic                error,
  output logic [31:0]         last_len,
  output logic [31:0]         scratch_o,
  output logic [31:0]         protocol_error_count
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [ID_WIDTH-1:0] DMA_ID = ID_WIDTH'(5);
  localparam logic [31:0] DMA_MASTER_ID = 32'h15;

  function automatic logic [31:0] merge32(input logic [31:0] old_v,
                                          input logic [31:0] new_v,
                                          input logic [3:0] strb);
    logic [31:0] r;
    for (int i = 0; i < 4; i++)
      r[8*i +: 8] = strb[i] ? new_v[8*i +: 8] : old_v[8*i +: 8];
    return r;
  endfunction

  /* CSR / status registers. */
  logic [31:0] desc_lo_q, desc_hi_q, scratch_q, last_len_q;
  logic [31:0] irq_delay_q, irq_delay_cnt_q;
  logic busy_q, done_q, error_q, irq_q;
  logic start_pending_q;

  /* Forward slave channel buffers. */
  logic aw_buf_valid, w_buf_valid, ar_buf_valid;
  logic [ID_WIDTH-1:0] aw_buf_id, ar_buf_id;
  logic [31:0] aw_buf_addr, ar_buf_addr;
  logic [7:0] aw_buf_len, ar_buf_len;
  logic [2:0] aw_buf_size, ar_buf_size;
  logic [1:0] aw_buf_burst, ar_buf_burst;
  logic [63:0] w_buf_data;
  logic [7:0] w_buf_strb;
  logic w_buf_last;
  logic [ID_WIDTH-1:0] bid_q, rid_q;
  logic [1:0] bresp_q, rresp_q;
  logic [63:0] rdata_q;
  logic bvalid_q, rvalid_q, rlast_q;
  logic wr_draining_q;
  logic [8:0] wr_drain_left_q;
  logic [ID_WIDTH-1:0] wr_drain_id_q;
  logic rd_burst_q;
  logic [8:0] rd_beats_left_q;
  logic [31:0] protocol_error_count_q;

  /* Local SRAM (64-bit words, byte write strobes). */
  logic [63:0] local_sram [0:SRAM_WORDS-1];

  /* DMA descriptor/read/write scratch. */
  logic [63:0] desc_words [0:3];
  logic [63:0] dma_buf [0:63];
  logic [63:0] src_addr_q, dst_addr_q, desc_addr_q;
  logic [31:0] beat_count_q, beat_idx_q, desc_idx_q, last_len_q2;
  logic dma_aw_done_q, dma_w_done_q;

  typedef enum logic [3:0] {
    D_IDLE, D_DESC_AR, D_DESC_R, D_DESC_PARSE,
    D_RD_AR, D_RD_R, D_WR_START, D_WR_SEND, D_WR_B, D_DONE, D_ERROR,
    D_IRQ_DELAY
  } dma_state_t;
  dma_state_t dma_state;

  assign awready = aresetn && !aw_buf_valid && !bvalid_q && !wr_draining_q;
  assign wready  = aresetn && (wr_draining_q ? 1'b1 : (!w_buf_valid && !bvalid_q));
  assign arready = aresetn && !ar_buf_valid && !rvalid_q;
  assign bid = bid_q;
  assign bresp = bresp_q;
  assign bvalid = bvalid_q;
  assign rid = rid_q;
  assign rdata = rdata_q;
  assign rresp = rresp_q;
  assign rlast = rlast_q;
  assign rvalid = rvalid_q;
  assign m_rready = aresetn && (dma_state == D_DESC_R || dma_state == D_RD_R);
  assign m_bready = aresetn && (dma_state == D_WR_B);
  assign irq = irq_q;
  assign busy = busy_q;
  assign done = done_q;
  assign error = error_q;
  assign last_len = last_len_q;
  assign scratch_o = scratch_q;
  assign protocol_error_count = protocol_error_count_q;

  initial begin
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "bidir_axi_dma: unsupported ID_WIDTH=%0d", ID_WIDTH);
    if (MAX_XFER_BYTES > 64 * 8)
      $fatal(1, "bidir_axi_dma: MAX_XFER_BYTES exceeds dma_buf capacity");
  end

  always_ff @(posedge aclk or negedge aresetn) begin
    logic [31:0] wval;
    logic [63:0] rval;
    logic [1:0] wresp;
    logic [31:0] sram_off;
    logic [8:0] widx;
    logic sram_ok, csr_ok;
    logic [31:0] len_t;
    logic [31:0] next_idx;
    logic aw_hit, w_hit;
    logic [1:0] err;
    logic beat_last;
    logic [7:0] lane_mask;
    logic [3:0] wstrb32;
    logic [63:0] shifted_data;
    logic [31:0] wdata32;
    if (!aresetn) begin
      desc_lo_q <= 32'd0; desc_hi_q <= 32'd0; scratch_q <= 32'd0;
      last_len_q <= 32'd0; busy_q <= 1'b0; done_q <= 1'b0; error_q <= 1'b0;
      irq_delay_q <= 32'd0; irq_delay_cnt_q <= 32'd0;
      irq_q <= 1'b0; start_pending_q <= 1'b0;
      aw_buf_valid <= 1'b0; w_buf_valid <= 1'b0; ar_buf_valid <= 1'b0;
      aw_buf_id <= '0; ar_buf_id <= '0;
      aw_buf_addr <= 32'd0; ar_buf_addr <= 32'd0;
      aw_buf_len <= 8'd0; ar_buf_len <= 8'd0;
      aw_buf_size <= 3'd0; ar_buf_size <= 3'd0;
      aw_buf_burst <= 2'b01; ar_buf_burst <= 2'b01;
      w_buf_data <= 64'd0; w_buf_strb <= 8'd0; w_buf_last <= 1'b0;
      bid_q <= '0; bresp_q <= RESP_OKAY; bvalid_q <= 1'b0;
      rid_q <= '0; rdata_q <= 64'd0; rresp_q <= RESP_OKAY;
      rlast_q <= 1'b0; rvalid_q <= 1'b0;
      wr_draining_q <= 1'b0; wr_drain_left_q <= 9'd0; wr_drain_id_q <= '0;
      rd_burst_q <= 1'b0; rd_beats_left_q <= 9'd0;
      protocol_error_count_q <= 32'd0;
      dma_state <= D_IDLE;
      src_addr_q <= 64'd0; dst_addr_q <= 64'd0; desc_addr_q <= 64'd0;
      beat_count_q <= 32'd0; beat_idx_q <= 32'd0; desc_idx_q <= 32'd0;
      last_len_q2 <= 32'd0; dma_aw_done_q <= 1'b0; dma_w_done_q <= 1'b0;
      m_awid <= '0; m_awaddr <= 64'd0; m_awlen <= 8'd0; m_awsize <= 3'd3;
      m_awburst <= 2'b01; m_awprot <= 3'b011; m_awmaster_id <= DMA_MASTER_ID;
      m_awattr <= 32'd0; m_awvalid <= 1'b0;
      m_wdata <= 64'd0; m_wstrb <= 8'd0; m_wlast <= 1'b0; m_wvalid <= 1'b0;
      m_arid <= DMA_ID; m_araddr <= 64'd0; m_arlen <= 8'd0; m_arsize <= 3'd3;
      m_arburst <= 2'b01; m_arprot <= 3'b011; m_armaster_id <= DMA_MASTER_ID;
      m_arattr <= 32'd0; m_arvalid <= 1'b0;
      for (int i = 0; i < 4; i++) desc_words[i] <= 64'd0;
      for (int i = 0; i < 64; i++) dma_buf[i] <= 64'd0;
    end else begin
      /* ---------------- Forward AXI slave captures ---------------- */
      if (awvalid && awready) begin
        aw_buf_valid <= 1'b1; aw_buf_id <= awid; aw_buf_addr <= awaddr;
        aw_buf_len <= awlen; aw_buf_size <= awsize; aw_buf_burst <= awburst;
      end
      if (wvalid && wready && !wr_draining_q) begin
        w_buf_valid <= 1'b1; w_buf_data <= wdata; w_buf_strb <= wstrb;
        w_buf_last <= wlast;
      end
      if (arvalid && arready) begin
        ar_buf_valid <= 1'b1; ar_buf_id <= arid; ar_buf_addr <= araddr;
        ar_buf_len <= arlen; ar_buf_size <= arsize; ar_buf_burst <= arburst;
      end
      if (bvalid_q && bready) begin
        bvalid_q <= 1'b0;
      end
      if (rvalid_q && rready) begin
        if (rd_burst_q) begin
          if (rd_beats_left_q <= 9'd1) begin
            rvalid_q <= 1'b0; rlast_q <= 1'b0; rd_burst_q <= 1'b0;
          end else begin
            rd_beats_left_q <= rd_beats_left_q - 9'd1;
            rlast_q <= (rd_beats_left_q == 9'd2);
          end
        end else begin
          rvalid_q <= 1'b0; rlast_q <= 1'b0;
        end
      end

      /* Drain unsupported write burst beats; exactly one B SLVERR at end. */
      if (wr_draining_q && wvalid && wready) begin
        beat_last = (wr_drain_left_q <= 9'd1);
        if (beat_last || wlast) begin
          if (!(beat_last && wlast))
            protocol_error_count_q <= protocol_error_count_q + 32'd1;
          bid_q <= wr_drain_id_q; bresp_q <= RESP_SLVERR; bvalid_q <= 1'b1;
          wr_draining_q <= 1'b0;
        end else begin
          wr_drain_left_q <= wr_drain_left_q - 9'd1;
        end
      end

      /* Process one complete buffered forward write (AW+W). */
      if (aw_buf_valid && w_buf_valid && !bvalid_q && !wr_draining_q) begin
        if (aw_buf_len != 8'd0) begin
          /* Unsupported write burst: never execute side effects; absorb all
           * remaining W beats (or WLAST if earlier) then one B SLVERR. */
          wr_drain_id_q <= aw_buf_id;
          aw_buf_valid <= 1'b0; w_buf_valid <= 1'b0;
          if (w_buf_last) begin
            protocol_error_count_q <= protocol_error_count_q + 32'd1;
            bid_q <= aw_buf_id; bresp_q <= RESP_SLVERR; bvalid_q <= 1'b1;
          end else begin
            wr_drain_left_q <= {1'b0, aw_buf_len};
            wr_draining_q <= 1'b1;
          end
        end else begin
          wresp = RESP_OKAY;
          err = RESP_OKAY;
          if (!w_buf_last) begin
            err = RESP_SLVERR;
            protocol_error_count_q <= protocol_error_count_q + 32'd1;
          end
          if (!(aw_buf_burst == 2'b00 || aw_buf_burst == 2'b01))
            err = RESP_SLVERR;
          if (err != RESP_OKAY) begin
            wresp = err;
          end else begin
            sram_off = aw_buf_addr - 32'h1000;
            sram_ok = (aw_buf_addr >= 32'h1000) && (aw_buf_addr < 32'h2000) &&
                      ((aw_buf_size == 3'd3 && aw_buf_addr[2:0] == 3'd0) ||
                       (aw_buf_size == 3'd2 && aw_buf_addr[1:0] == 2'd0)) &&
                      ({1'b0, sram_off} + (aw_buf_size == 3'd3 ? 33'd8 : 33'd4) <= 33'd4096);
            csr_ok = (aw_buf_size == 3'd2 && aw_buf_addr[1:0] == 2'd0);
            if (sram_ok) begin
              lane_mask = (aw_buf_size == 3'd3) ? 8'hff : (8'h0f << aw_buf_addr[2:0]);
              if (w_buf_strb == 8'd0) begin
                wresp = RESP_OKAY; /* legal zero mask: no side effect */
              end else if ((w_buf_strb & ~lane_mask) != 8'd0) begin
                wresp = RESP_SLVERR;
              end else begin
                widx = sram_off[11:3];
                for (int i = 0; i < 8; i++)
                  if (w_buf_strb[i])
                    local_sram[widx][8*i +: 8] <= w_buf_data[8*i +: 8];
                wresp = RESP_OKAY;
              end
            end else if (csr_ok &&
                         (aw_buf_addr == 32'h00 || aw_buf_addr == 32'h04 ||
                          aw_buf_addr == 32'h10 || aw_buf_addr == 32'h14 ||
                          aw_buf_addr == 32'h1c || aw_buf_addr == 32'h2c ||
                          aw_buf_addr == 32'h40)) begin
              lane_mask = 8'h0f << aw_buf_addr[2:0];
              if (w_buf_strb == 8'd0) begin
                wresp = RESP_OKAY; /* zero mask: no CSR side effects */
              end else if ((w_buf_strb & ~lane_mask) != 8'd0) begin
                wresp = RESP_SLVERR;
              end else begin
                wstrb32 = (w_buf_strb >> aw_buf_addr[2:0]);
                shifted_data = w_buf_data >> (8 * aw_buf_addr[2:0]);
                wdata32 = shifted_data[31:0];
                case (aw_buf_addr)
                  32'h0000_0000: begin
                    if (wstrb32[0] && wdata32[0] && !busy_q)
                      start_pending_q <= 1'b1;
                    wresp = RESP_OKAY;
                  end
                  32'h0000_0004: wresp = RESP_OKAY;
                  32'h0000_0010: begin
                    desc_lo_q <= merge32(desc_lo_q, wdata32, wstrb32);
                    wresp = RESP_OKAY;
                  end
                  32'h0000_0014: begin
                    desc_hi_q <= merge32(desc_hi_q, wdata32, wstrb32);
                    wresp = RESP_OKAY;
                  end
                  32'h0000_001c: begin
                    scratch_q <= merge32(scratch_q, wdata32, wstrb32);
                    wresp = RESP_OKAY;
                  end
                  32'h0000_002c: begin
                    irq_delay_q <= merge32(irq_delay_q, wdata32, wstrb32);
                    wresp = RESP_OKAY;
                  end
                  32'h0000_0040: begin
                    if (wstrb32[0]) irq_q <= 1'b0;
                    wresp = RESP_OKAY;
                  end
                  default: wresp = RESP_SLVERR;
                endcase
              end
            end else begin
              wresp = RESP_SLVERR;
            end
          end
          bid_q <= aw_buf_id; bresp_q <= wresp; bvalid_q <= 1'b1;
          aw_buf_valid <= 1'b0; w_buf_valid <= 1'b0;
        end
      end

      /* Process one buffered forward read (AR). */
      if (ar_buf_valid && !rvalid_q) begin
        if (ar_buf_len != 8'd0) begin
          /* Unsupported read burst: AxLEN+1 SLVERR beats, RLAST on final. */
          rid_q <= ar_buf_id; rdata_q <= 64'd0; rresp_q <= RESP_SLVERR;
          rlast_q <= 1'b0; rvalid_q <= 1'b1;
          rd_burst_q <= 1'b1;
          rd_beats_left_q <= {1'b0, ar_buf_len} + 9'd1;
          ar_buf_valid <= 1'b0;
        end else begin
          rval = 64'd0;
          wresp = RESP_SLVERR;
          if (ar_buf_burst == 2'b00 || ar_buf_burst == 2'b01) begin
            sram_off = ar_buf_addr - 32'h1000;
            sram_ok = (ar_buf_addr >= 32'h1000) && (ar_buf_addr < 32'h2000) &&
                      ((ar_buf_size == 3'd3 && ar_buf_addr[2:0] == 3'd0) ||
                       (ar_buf_size == 3'd2 && ar_buf_addr[1:0] == 2'd0)) &&
                      ({1'b0, sram_off} + (ar_buf_size == 3'd3 ? 33'd8 : 33'd4) <= 33'd4096);
            csr_ok = (ar_buf_size == 3'd2 && ar_buf_addr[1:0] == 2'd0);
            if (sram_ok) begin
              widx = sram_off[11:3];
              rval = local_sram[widx];
              wresp = RESP_OKAY;
            end else if (csr_ok) begin
              wresp = RESP_OKAY;
              case (ar_buf_addr)
                32'h0000_0000: rval = {32'd0, 31'd0, busy_q};
                32'h0000_0004: rval = {32'd0, 28'd0, irq_q, error_q, done_q, busy_q};
                32'h0000_0010: rval = {32'd0, desc_lo_q};
                32'h0000_0014: rval = {32'd0, desc_hi_q};
                32'h0000_001c: rval = {32'd0, scratch_q};
                32'h0000_0020: rval = {32'd0, last_len_q};
                32'h0000_002c: rval = {32'd0, irq_delay_q};
                32'h0000_0040: rval = 64'd0;
                default: wresp = RESP_SLVERR;
              endcase
              rval = rval << (8 * ar_buf_addr[2:0]);
            end
          end
          rid_q <= ar_buf_id; rdata_q <= rval; rresp_q <= wresp;
          rlast_q <= 1'b1; rvalid_q <= 1'b1;
          rd_burst_q <= 1'b0;
          ar_buf_valid <= 1'b0;
        end
      end

      /* ---------------- DMA engine ---------------- */
      case (dma_state)
        D_IDLE: begin
          m_awvalid <= 1'b0; m_wvalid <= 1'b0; m_arvalid <= 1'b0;
          if (start_pending_q) begin
            start_pending_q <= 1'b0;
            busy_q <= 1'b1; done_q <= 1'b0; error_q <= 1'b0;
            last_len_q <= 32'd0;
            desc_idx_q <= 32'd0;
            desc_addr_q <= {desc_hi_q, desc_lo_q};
            m_arid <= DMA_ID; m_araddr <= {desc_hi_q, desc_lo_q};
            m_arlen <= 8'd0; m_arsize <= 3'd3; m_arburst <= 2'b01;
            m_arprot <= 3'b011; m_armaster_id <= DMA_MASTER_ID; m_arattr <= 32'd0;
            m_arvalid <= 1'b1;
            dma_state <= D_DESC_AR;
          end
        end

        D_DESC_AR: begin
          if (m_arvalid && m_arready) begin
            m_arvalid <= 1'b0;
            dma_state <= D_DESC_R;
          end
        end

        D_DESC_R: begin
          if (m_rvalid && m_rready) begin
            if (m_rresp != RESP_OKAY || m_rid != DMA_ID || !m_rlast) begin
              m_arvalid <= 1'b0;
              dma_state <= D_ERROR;
            end else begin
              desc_words[desc_idx_q[1:0]] <= m_rdata;
              if (desc_idx_q == 32'd3) begin
                dma_state <= D_DESC_PARSE;
              end else begin
                desc_idx_q <= desc_idx_q + 32'd1;
                m_araddr <= desc_addr_q + ({32'd0, desc_idx_q} + 64'd1) * 64'd8;
                m_arvalid <= 1'b1;
                dma_state <= D_DESC_AR;
              end
            end
          end
        end

        D_DESC_PARSE: begin
          len_t = desc_words[2][31:0];
          if (desc_words[2][63:32] != 32'd0 || len_t == 32'd0 ||
              len_t > MAX_XFER_BYTES || len_t[2:0] != 3'd0 ||
              desc_words[0][2:0] != 3'd0 || desc_words[1][2:0] != 3'd0) begin
            dma_state <= D_ERROR;
          end else begin
            src_addr_q <= desc_words[0];
            dst_addr_q <= desc_words[1];
            beat_count_q <= len_t >> 3;
            beat_idx_q <= 32'd0;
            last_len_q <= len_t;
            m_araddr <= desc_words[0];
            m_arvalid <= 1'b1;
            dma_state <= D_RD_AR;
          end
        end

        D_RD_AR: begin
          if (m_arvalid && m_arready) begin
            m_arvalid <= 1'b0;
            dma_state <= D_RD_R;
          end
        end

        D_RD_R: begin
          if (m_rvalid && m_rready) begin
            if (m_rresp != RESP_OKAY || m_rid != DMA_ID || !m_rlast) begin
              dma_state <= D_ERROR;
            end else begin
              dma_buf[beat_idx_q[5:0]] <= m_rdata;
              local_sram[beat_idx_q[8:0]] <= m_rdata;
              if (beat_idx_q + 32'd1 == beat_count_q) begin
                beat_idx_q <= 32'd0;
                dma_state <= D_WR_START;
              end else begin
                beat_idx_q <= beat_idx_q + 32'd1;
                m_araddr <= src_addr_q + (beat_idx_q + 32'd1) * 64'd8;
                m_arvalid <= 1'b1;
                dma_state <= D_RD_AR;
              end
            end
          end
        end

        D_WR_START: begin
          m_awaddr <= dst_addr_q + {32'd0, beat_idx_q} * 64'd8;
          m_awlen <= 8'd0; m_awsize <= 3'd3; m_awburst <= 2'b01;
          m_awprot <= 3'b011; m_awmaster_id <= DMA_MASTER_ID; m_awattr <= 32'd0;
          m_awid <= DMA_ID; m_awvalid <= 1'b1;
          m_wdata <= dma_buf[beat_idx_q[5:0]]; m_wstrb <= 8'hff;
          m_wlast <= 1'b1; m_wvalid <= 1'b1;
          dma_aw_done_q <= 1'b0; dma_w_done_q <= 1'b0;
          dma_state <= D_WR_SEND;
        end

        D_WR_SEND: begin
          aw_hit = m_awvalid && m_awready;
          w_hit  = m_wvalid && m_wready;
          if (aw_hit) begin m_awvalid <= 1'b0; dma_aw_done_q <= 1'b1; end
          if (w_hit)  begin m_wvalid <= 1'b0; dma_w_done_q <= 1'b1; end
          if ((dma_aw_done_q || aw_hit) && (dma_w_done_q || w_hit)) begin
            dma_state <= D_WR_B;
          end
        end

        D_WR_B: begin
          if (m_bvalid && m_bready) begin
            if (m_bresp != RESP_OKAY || m_bid != DMA_ID) begin
              dma_state <= D_ERROR;
            end else if (beat_idx_q + 32'd1 == beat_count_q) begin
              dma_state <= D_DONE;
            end else begin
              beat_idx_q <= beat_idx_q + 32'd1;
              dma_state <= D_WR_START;
            end
          end
        end

        D_DONE: begin
          m_awvalid <= 1'b0; m_wvalid <= 1'b0; m_arvalid <= 1'b0;
          done_q <= 1'b1; error_q <= 1'b0;
          if (irq_delay_q != 32'd0) begin
            irq_delay_cnt_q <= irq_delay_q;
            busy_q <= 1'b1;
            irq_q <= 1'b0;
            dma_state <= D_IRQ_DELAY;
          end else begin
            busy_q <= 1'b0; irq_q <= 1'b1;
            dma_state <= D_IDLE;
          end
        end

        D_IRQ_DELAY: begin
          m_awvalid <= 1'b0; m_wvalid <= 1'b0; m_arvalid <= 1'b0;
          if (irq_delay_cnt_q <= 32'd1) begin
            irq_delay_cnt_q <= 32'd0;
            busy_q <= 1'b0; done_q <= 1'b1; error_q <= 1'b0; irq_q <= 1'b1;
            dma_state <= D_IDLE;
          end else begin
            irq_delay_cnt_q <= irq_delay_cnt_q - 32'd1;
          end
        end

        D_ERROR: begin
          m_awvalid <= 1'b0; m_wvalid <= 1'b0; m_arvalid <= 1'b0;
          busy_q <= 1'b0; done_q <= 1'b1; error_q <= 1'b1; irq_q <= 1'b1;
          irq_delay_cnt_q <= 32'd0;
          dma_state <= D_IDLE;
        end

        default: begin
          m_awvalid <= 1'b0; m_wvalid <= 1'b0; m_arvalid <= 1'b0;
          busy_q <= 1'b0;
          dma_state <= D_IDLE;
        end
      endcase
    end
  end
endmodule
