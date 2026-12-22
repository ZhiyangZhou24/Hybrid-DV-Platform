/*
 * axi2tlul_bridge.sv - AXI4 slave (single-beat, 64-bit) to TL-UL host bridge.
 *
 * Used to present the OpenTitan DMA register port (TL-UL, 32-bit, 512 B) as
 * the platform-standard S_AXI slave interface.  Features:
 *   - single-beat AXI4 reads/writes (len ignored, platform master is 1 beat)
 *   - 1/2/4/8-byte transfers; 8-byte accesses are split into two TL-UL word ops
 *   - AXI byte strobes/wstrb mapped to TL-UL word-aligned PutPartialData mask
 *   - TL-UL command/data integrity generated via tlul_cmd_intg_gen
 *     (required by OpenTitan's dma_reg_top tlul_cmd_intg_chk)
 *   - TL-UL d_error mapped to AXI SLVERR (2'b10)
 */
module axi2tlul_bridge #(
  /* 0 = no limit; e.g. 512 for OpenTitan DMA CSR space. Out-of-range
   * accesses are rejected locally with AXI DECERR (no TL-UL request). */
  parameter int unsigned ADDR_LIMIT = 0,
  parameter bit SRAM_WINDOW = 0
) (
  input  logic aclk,
  input  logic aresetn,
  axi_if       s_axi,
  output tlul_pkg::tl_h2d_t tl_o,
  input  tlul_pkg::tl_d2h_t tl_i
);
  import tlul_pkg::*;

  typedef enum logic [2:0] {
    S_IDLE,
    S_WR_ISSUE,
    S_WR_WAIT,
    S_BRESP,
    S_RD_ISSUE,
    S_RD_WAIT,
    S_RRESP
  } state_e;

  state_e state;

  /* captured AXI requests */
  logic        aw_have;
  logic        w_have;
  logic        ar_have;
  logic [3:0]  awid_q;
  logic [31:0] awaddr_q;
  logic [2:0]  awsize_q;
  logic [7:0]  awlen_q;
  logic [1:0]  awburst_q;
  logic [63:0] wdata_q;
  logic [7:0]  wstrb_q;
  logic [3:0]  arid_q;
  logic [31:0] araddr_q;
  logic [2:0]  arsize_q;
  logic [7:0]  arlen_q;
  logic [1:0]  arburst_q;

  /* write split into up to two 32-bit TL-UL word operations */
  logic [31:0] wr_waddr0;
  logic [31:0] wr_waddr1;
  logic [3:0]  wr_mask0;
  logic [3:0]  wr_mask1;
  logic [31:0] wr_data0;
  logic [31:0] wr_data1;
  logic        wr_use1;
  logic        wr_idx_q;
  logic        wr_err_q;
  logic        wr_dec_q;

  /* read split into one or two 32-bit TL-UL word operations */
  logic [31:0] rd_waddr0;
  logic [31:0] rd_waddr1;
  logic        rd_use1;
  logic        rd_idx_q;
  logic        rd_err_q;
  logic        rd_dec_q;
  logic [31:0] rd_word0_q;
  logic [31:0] rd_word1_q;
  logic [63:0] rd_rdata_assembled;

  /* ---------------- write byte-lane mapping ---------------- */
  always_comb begin : wr_map
    integer i;
    logic [31:0] byte_addr;
    wr_waddr0 = {awaddr_q[31:2], 2'b00};
    wr_waddr1 = wr_waddr0 + 32'd4;
    wr_mask0  = 4'h0;
    wr_mask1  = 4'h0;
    wr_data0  = 32'h0;
    wr_data1  = 32'h0;
    wr_use1   = 1'b0;
    for (i = 0; i < 8; i = i + 1) begin
      if (wstrb_q[i]) begin
        byte_addr = {awaddr_q[31:3], 3'b000} + i;
        if (byte_addr[31:2] == wr_waddr0[31:2]) begin
          wr_mask0[byte_addr[1:0]] = 1'b1;
          wr_data0[8 * byte_addr[1:0] +: 8] = wdata_q[8 * i +: 8];
        end else if (byte_addr[31:2] == wr_waddr1[31:2]) begin
          wr_mask1[byte_addr[1:0]] = 1'b1;
          wr_data1[8 * byte_addr[1:0] +: 8] = wdata_q[8 * i +: 8];
          wr_use1 = 1'b1;
        end
      end
    end
  end

  /* ---------------- read word mapping ---------------- */
  assign rd_waddr0 = {araddr_q[31:2], 2'b00};
  assign rd_waddr1 = rd_waddr0 + 32'd4;
  assign rd_use1   = (arsize_q == 3'd3);   /* 8-byte AXI access */

  always_comb begin : rd_assemble
    rd_rdata_assembled = 64'd0;
    rd_rdata_assembled = rd_rdata_assembled |
                         ({32'd0, rd_word0_q} << (8 * rd_waddr0[2:0]));
    if (rd_use1)
      rd_rdata_assembled = rd_rdata_assembled |
                           ({32'd0, rd_word1_q} << (8 * rd_waddr1[2:0]));
  end

  /* ---------------- TL-UL request generation ---------------- */
  tl_h2d_t tl_raw;

  always_comb begin : tl_req
    tl_raw = '0;
    tl_raw.d_ready = 1'b1;
    tl_raw.a_user.instr_type = prim_mubi_pkg::MuBi4False;
    tl_raw.a_user.rsvd       = '0;
    tl_raw.a_user.cmd_intg   = '0;   /* overwritten by tlul_cmd_intg_gen */
    tl_raw.a_user.data_intg  = '0;
    tl_raw.a_param           = 3'd0;
    tl_raw.a_source          = '0;
    case (state)
      S_WR_ISSUE: begin
        tl_raw.a_valid   = 1'b1;
        tl_raw.a_opcode  = tlul_pkg::PutPartialData;
        tl_raw.a_size    = 3'd2;
        tl_raw.a_address = wr_idx_q ? wr_waddr1 : wr_waddr0;
        tl_raw.a_mask    = wr_idx_q ? wr_mask1  : wr_mask0;
        tl_raw.a_data    = wr_idx_q ? wr_data1  : wr_data0;
      end
      S_RD_ISSUE: begin
        tl_raw.a_valid   = 1'b1;
        tl_raw.a_opcode  = tlul_pkg::Get;
        tl_raw.a_size    = 3'd2;
        tl_raw.a_address = rd_idx_q ? rd_waddr1 : rd_waddr0;
        tl_raw.a_mask    = 4'hf;
        tl_raw.a_data    = 32'd0;
      end
      default: begin
        tl_raw.a_valid = 1'b0;
      end
    endcase
  end

  tlul_cmd_intg_gen #(.EnableDataIntgGen(1)) u_cmd_intg (
    .tl_i (tl_raw),
    .tl_o (tl_o)
  );

  function automatic bit addr_bad(input logic [31:0] addr,
                                  input logic [2:0] size,
                                  input logic [7:0] len);
    logic [63:0] endp;
    endp = {32'd0, addr} + (({56'd0, len} + 64'd1) << size);
    addr_bad = (ADDR_LIMIT != 0) && (endp > ADDR_LIMIT) &&
               !(SRAM_WINDOW && addr >= 32'h1000 && endp <= 64'h2000);
  endfunction

  /* ---------------- AXI slave outputs ---------------- */
  assign s_axi.awready = (state == S_IDLE) && !aw_have && !ar_have;
  assign s_axi.wready  = (state == S_IDLE) && !w_have  && !ar_have;
  assign s_axi.arready = (state == S_IDLE) && !ar_have && !aw_have && !w_have;

  assign s_axi.bvalid = (state == S_BRESP);
  assign s_axi.bid    = awid_q;
  assign s_axi.bresp  = wr_dec_q ? 2'b11 : (wr_err_q ? 2'b10 : 2'b00);

  assign s_axi.rvalid = (state == S_RRESP);
  assign s_axi.rid    = arid_q;
  assign s_axi.rdata  = rd_rdata_assembled;
  assign s_axi.rresp  = rd_dec_q ? 2'b11 : (rd_err_q ? 2'b10 : 2'b00);
  assign s_axi.rlast  = 1'b1;

  /* ---------------- FSM ---------------- */
  always_ff @(posedge aclk or negedge aresetn) begin : fsm
    if (!aresetn) begin
      state      <= S_IDLE;
      aw_have    <= 1'b0;
      w_have     <= 1'b0;
      ar_have    <= 1'b0;
      awid_q     <= 4'd0;
      awaddr_q   <= 32'd0;
      awsize_q   <= 3'd0;
      awlen_q    <= 8'd0;
      awburst_q  <= 2'b00;
      wdata_q    <= 64'd0;
      wstrb_q    <= 8'd0;
      arid_q     <= 4'd0;
      araddr_q   <= 32'd0;
      arsize_q   <= 3'd0;
      arlen_q    <= 8'd0;
      arburst_q  <= 2'b00;
      wr_idx_q   <= 1'b0;
      wr_err_q   <= 1'b0;
      wr_dec_q   <= 1'b0;
      rd_idx_q   <= 1'b0;
      rd_err_q   <= 1'b0;
      rd_dec_q   <= 1'b0;
      rd_word0_q <= 32'd0;
      rd_word1_q <= 32'd0;
    end else begin
      case (state)
        S_IDLE: begin
          if (s_axi.awvalid && s_axi.awready) begin
            aw_have   <= 1'b1;
            awid_q    <= s_axi.awid;
            awaddr_q  <= s_axi.awaddr;
            awsize_q  <= s_axi.awsize;
            awlen_q   <= s_axi.awlen;
            awburst_q <= s_axi.awburst;
          end
          if (s_axi.wvalid && s_axi.wready) begin
            w_have  <= 1'b1;
            wdata_q <= s_axi.wdata;
            wstrb_q <= s_axi.wstrb;
          end
          if (s_axi.arvalid && s_axi.arready) begin
            ar_have   <= 1'b1;
            arid_q    <= s_axi.arid;
            araddr_q  <= s_axi.araddr;
            arsize_q  <= s_axi.arsize;
            arlen_q   <= s_axi.arlen;
            arburst_q <= s_axi.arburst;
          end

          if ((aw_have || (s_axi.awvalid && s_axi.awready)) &&
              (w_have  || (s_axi.wvalid  && s_axi.wready))) begin
            wr_idx_q <= 1'b0;
            wr_err_q <= 1'b0;
            if (addr_bad(aw_have ? awaddr_q : s_axi.awaddr,
                         aw_have ? awsize_q : s_axi.awsize,
                         aw_have ? awlen_q  : s_axi.awlen)) begin
              wr_dec_q <= 1'b1;
              state    <= S_BRESP;
            end else begin
              wr_dec_q <= 1'b0;
              state    <= S_WR_ISSUE;
            end
          end else if (ar_have || (s_axi.arvalid && s_axi.arready)) begin
            rd_idx_q <= 1'b0;
            rd_err_q <= 1'b0;
            rd_word0_q <= 32'd0;
            rd_word1_q <= 32'd0;
            if (addr_bad(ar_have ? araddr_q : s_axi.araddr,
                         ar_have ? arsize_q : s_axi.arsize,
                         ar_have ? arlen_q  : s_axi.arlen)) begin
              rd_dec_q <= 1'b1;
              state    <= S_RRESP;
            end else begin
              rd_dec_q <= 1'b0;
              state    <= S_RD_ISSUE;
            end
          end
        end

        S_WR_ISSUE: begin
          if (tl_i.a_ready)
            state <= S_WR_WAIT;
        end

        S_WR_WAIT: begin
          if (tl_i.d_valid) begin
            if (tl_i.d_error)
              wr_err_q <= 1'b1;
            if (!wr_idx_q && wr_use1) begin
              wr_idx_q <= 1'b1;
              state    <= S_WR_ISSUE;
            end else begin
              state <= S_BRESP;
            end
          end
        end

        S_BRESP: begin
          if (s_axi.bready) begin
            state   <= S_IDLE;
            aw_have <= 1'b0;
            w_have  <= 1'b0;
            wr_idx_q <= 1'b0;
            wr_err_q <= 1'b0;
            wr_dec_q <= 1'b0;
          end
        end

        S_RD_ISSUE: begin
          if (tl_i.a_ready)
            state <= S_RD_WAIT;
        end

        S_RD_WAIT: begin
          if (tl_i.d_valid) begin
            if (tl_i.d_error)
              rd_err_q <= 1'b1;
            if (!rd_idx_q)
              rd_word0_q <= tl_i.d_data;
            else
              rd_word1_q <= tl_i.d_data;
            if (!rd_idx_q && rd_use1) begin
              rd_idx_q <= 1'b1;
              state    <= S_RD_ISSUE;
            end else begin
              state <= S_RRESP;
            end
          end
        end

        S_RRESP: begin
          if (s_axi.rready) begin
            state   <= S_IDLE;
            ar_have <= 1'b0;
            rd_idx_q <= 1'b0;
            rd_err_q <= 1'b0;
            rd_dec_q <= 1'b0;
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end

endmodule
