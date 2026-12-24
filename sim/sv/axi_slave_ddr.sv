/*
 * axi_slave_ddr.sv - AXI4 slave / DDR responder backed by the shared guest RAM
 *                    (/dev/shm/uvm_ram, mapped via dpi_bridge_ram_map()).
 *
 * Features:
 *   - INCR / FIXED / WRAP bursts (single and multi-beat)
 *   - AW and W channels accepted independently (W may arrive before AW)
 *   - wstrb partial writes, 64-bit data bus / byte lanes
 *   - multiple outstanding AR transactions, out-of-order completion by ID
 *     (per-ID latency = DDR_RD_LATENCY + arid * DDR_ID_LAT_STEP)
 *   - 4K boundary crossing -> SLVERR
 *   - address outside shared RAM -> DECERR
 *
 * Plusargs:
 *   +DDR_RD_LATENCY=<cycles>   base read latency (default 2)
 *   +DDR_ID_LAT_STEP=<cycles>  extra latency per ARID (default 4)
 *   +DDR_ERR_BASE=<hex>        error-injection region base (default off)
 *   +DDR_ERR_SIZE=<hex>        error-injection region size
 *   +DDR_ERR_RESP=<0..3>       response for error region (default 2/SLVERR)
 *   +DDR_RO_BASE=<hex>         read-only region base (default off)
 *   +DDR_RO_SIZE=<hex>         read-only region size (writes -> SLVERR)
 */
`include "cosim_dpi.svh"

module axi_slave_ddr #(
  parameter int unsigned MAX_AW = 16,
  parameter int unsigned MAX_W  = 32,
  parameter int unsigned MAX_AR = 16
) (
  input  logic aclk,
  input  logic aresetn,
  axi_if       s_axi
);

  typedef struct packed {
    logic [3:0]  id;
    logic [31:0] addr;
    logic [7:0]  len;
    logic [2:0]  size;
    logic [1:0]  burst;
  } ax_t;

  typedef struct packed {
    logic [63:0] data;
    logic [7:0]  strb;
    logic        last;
  } wbeat_t;

  typedef struct packed {
    logic [3:0]  id;
    logic [1:0]  resp;
  } bresp_t;

  typedef struct packed {
    logic [3:0]  id;
    logic [31:0] addr;
    logic [7:0]  len;
    logic [2:0]  size;
    logic [1:0]  burst;
    logic [31:0] delay;
  } ar_t;

  int unsigned rd_latency  = 2;
  int unsigned id_lat_step = 4;
  logic [31:0] err_base = 32'hffff_ffff;
  logic [31:0] err_size = 32'd0;
  logic [1:0]  err_resp = 2'b10;
  logic [31:0] ro_base  = 32'hffff_ffff;
  logic [31:0] ro_size  = 32'd0;

  initial begin
    int tmp;
    if ($bits(s_axi.awaddr) != 32 || $bits(s_axi.araddr) != 32 ||
        $bits(s_axi.wdata) != 64 || $bits(s_axi.rdata) != 64)
      $fatal(1, "axi_slave_ddr legacy DDR model supports ADDR_WIDTH=32/DATA_WIDTH=64 only; use qemu_axi_slave for 64-bit address mode");
    if ($value$plusargs("DDR_RD_LATENCY=%d", tmp))
      rd_latency = tmp;
    if ($value$plusargs("DDR_ID_LAT_STEP=%d", tmp))
      id_lat_step = tmp;
    if ($value$plusargs("DDR_ERR_BASE=%h", tmp))
      err_base = tmp;
    if ($value$plusargs("DDR_ERR_SIZE=%h", tmp))
      err_size = tmp;
    if ($value$plusargs("DDR_ERR_RESP=%d", tmp))
      err_resp = tmp[1:0];
    if ($value$plusargs("DDR_RO_BASE=%h", tmp))
      ro_base = tmp;
    if ($value$plusargs("DDR_RO_SIZE=%h", tmp))
      ro_size = tmp;
  end

  function automatic bit in_region(input logic [31:0] addr,
                                   input logic [31:0] base,
                                   input logic [31:0] size);
    in_region = (size != 32'd0) &&
                ({32'd0, addr} >= {32'd0, base}) &&
                ({32'd0, addr} < ({32'd0, base} + {32'd0, size}));
  endfunction

  /* Burst-type-aware AXI 4KiB boundary rule:
   *  FIXED: each beat accesses the same address (check one beat range)
   *  WRAP : all beats stay in the aligned wrap block
   *  INCR : start..start+nbytes-1 must be in one page */
  function automatic bit bad4k_calc(input logic [31:0] addr,
                                    input logic [2:0] size,
                                    input logic [7:0] len,
                                    input logic [1:0] burst);
    int unsigned nbytes, block, off;
    logic [31:0] start, enda, base;
    start = addr;
    if (burst == 2'b00) begin
      enda = start + (32'd1 << size) - 32'd1;
      bad4k_calc = (start[31:12] != enda[31:12]);
    end else if (burst == 2'b10) begin
      block = (int'(len) + 1) * (1 << size);
      if (block == 0) block = (1 << size);
      off = start % block;
      base = start - off;
      enda = base + block - 1;
      bad4k_calc = (base[31:12] != enda[31:12]);
    end else begin
      nbytes = (int'(len) + 1) * (1 << size);
      enda = start + nbytes - 1;
      bad4k_calc = (start[31:12] != enda[31:12]);
    end
  endfunction

  /* queues */
  ax_t    aw_q[$];
  wbeat_t w_q[$];
  bresp_t b_q[$];
  ar_t    ar_q[$];

  /* output registers */
  logic        awready_q;
  logic        wready_q;
  logic        bvalid_q;
  logic [3:0]  bid_q;
  logic [1:0]  bresp_q;
  logic        arready_q;
  logic        rvalid_q;
  logic [3:0]  rid_q;
  logic [63:0] rdata_q;
  logic [1:0]  rresp_q;
  logic        rlast_q;

  /* write engine state */
  logic        wr_active;
  ax_t         wr_cur;
  logic [31:0] wr_addr;
  logic [7:0]  wr_left;
  logic [63:0] wr_ram_base;
  logic [63:0] wr_ram_size;
  logic        wr_bad4k;
  logic        wr_bad_oor;
  logic [31:0] wr_wrap_mask;
  logic        wr_wrap_ok;
  logic        wr_bad_err;
  logic        wr_bad_ro;

  /* read engine state */
  logic        rd_active;
  ar_t         rd_cur;
  logic [31:0] rd_addr;
  logic [7:0]  rd_left;
  logic [63:0] rd_ram_base;
  logic [63:0] rd_ram_size;
  logic        rd_bad4k;
  logic [31:0] rd_wrap_mask;
  logic        rd_wrap_ok;

  assign s_axi.awready = awready_q;
  assign s_axi.wready  = wready_q;
  assign s_axi.bvalid  = bvalid_q;
  assign s_axi.bid     = bid_q;
  assign s_axi.bresp   = bresp_q;
  assign s_axi.arready = arready_q;
  assign s_axi.rvalid  = rvalid_q;
  assign s_axi.rid     = rid_q;
  assign s_axi.rdata   = rdata_q;
  assign s_axi.rresp   = rresp_q;
  assign s_axi.rlast   = rlast_q;

  always @(posedge aclk or negedge aresetn) begin : ddr_seq
    ax_t         aw_in;
    wbeat_t      w_in;
    wbeat_t      wb;
    bresp_t      b_out;
    ar_t         ar_in;
    ar_t         ar_tmp;
    int          i;
    int          pick;
    int unsigned nbytes;
    logic [31:0] end_addr;
    logic [31:0] beat_addr;
    logic [31:0] beat_base;
    logic [31:0] step;
    logic [63:0] beat_off;
    logic        oor;

    if (!aresetn) begin
      aw_q.delete();
      w_q.delete();
      b_q.delete();
      ar_q.delete();

      awready_q <= 1'b0;
      wready_q  <= 1'b0;
      bvalid_q  <= 1'b0;
      bid_q     <= 4'd0;
      bresp_q   <= 2'b00;
      arready_q <= 1'b0;
      rvalid_q  <= 1'b0;
      rid_q     <= 4'd0;
      rdata_q   <= 64'd0;
      rresp_q   <= 2'b00;
      rlast_q   <= 1'b0;

      wr_active   <= 1'b0;
      wr_cur      <= '0;
      wr_addr     <= 32'd0;
      wr_left     <= 8'd0;
      wr_ram_base <= 64'd0;
      wr_ram_size <= 64'd0;
      wr_bad4k    <= 1'b0;
      wr_bad_oor  <= 1'b0;
      wr_wrap_mask <= 32'd0;
      wr_wrap_ok  <= 1'b0;
      wr_bad_err  <= 1'b0;
      wr_bad_ro   <= 1'b0;

      rd_active   <= 1'b0;
      rd_cur      <= '0;
      rd_addr     <= 32'd0;
      rd_left     <= 8'd0;
      rd_ram_base <= 64'd0;
      rd_ram_size <= 64'd0;
      rd_bad4k    <= 1'b0;
      rd_wrap_mask <= 32'd0;
      rd_wrap_ok  <= 1'b0;
    end else begin
      /* ---------------- capture incoming channels ---------------- */
      if (s_axi.awvalid && awready_q) begin
        aw_in.id    = s_axi.awid;
        aw_in.addr  = s_axi.awaddr;
        aw_in.len   = s_axi.awlen;
        aw_in.size  = s_axi.awsize;
        aw_in.burst = s_axi.awburst;
        aw_q.push_back(aw_in);
      end

      if (s_axi.wvalid && wready_q) begin
        w_in.data = s_axi.wdata;
        w_in.strb = s_axi.wstrb;
        w_in.last = s_axi.wlast;
        w_q.push_back(w_in);
      end

      if (s_axi.arvalid && arready_q) begin
        ar_in.id    = s_axi.arid;
        ar_in.addr  = s_axi.araddr;
        ar_in.len   = s_axi.arlen;
        ar_in.size  = s_axi.arsize;
        ar_in.burst = s_axi.arburst;
        ar_in.delay = rd_latency + (int'(s_axi.arid) * id_lat_step);
        ar_q.push_back(ar_in);
      end

      /* ===================== WRITE ENGINE ===================== */
      if (!wr_active) begin
        if (aw_q.size() > 0 && w_q.size() > 0) begin
          wr_cur     = aw_q.pop_front();
          wr_active  = 1'b1;
          wr_addr    = wr_cur.addr;
          wr_left    = wr_cur.len;
          nbytes     = (int'(wr_cur.len) + 1) * (1 << wr_cur.size);
          end_addr   = wr_cur.addr + nbytes - 1;
          wr_bad4k   = bad4k_calc(wr_cur.addr, wr_cur.size,
                                  wr_cur.len, wr_cur.burst);
          wr_bad_oor = 1'b0;
          wr_bad_err = 1'b0;
          wr_bad_ro  = 1'b0;
          if (wr_cur.burst == 2'b10 && nbytes != 0 &&
              ((nbytes & (nbytes - 1)) == 0)) begin
            wr_wrap_ok   = 1'b1;
            wr_wrap_mask = nbytes - 1;
          end else begin
            wr_wrap_ok   = 1'b0;
            wr_wrap_mask = 32'd0;
          end
          wr_ram_base = dpi_bridge_ram_base();
          wr_ram_size = dpi_bridge_ram_size();
        end
      end

      if (wr_active && w_q.size() > 0) begin
        wb        = w_q.pop_front();
        beat_addr = wr_addr;
        beat_base = beat_addr & 32'hffff_fff8;
        if ({32'd0, beat_addr} < wr_ram_base)
          oor = 1'b1;
        else begin
          beat_off = {32'd0, beat_base} - wr_ram_base;
          oor = (dpi_bridge_ram_valid(beat_off, 64'd8) == 0);
        end
        if (oor)
          wr_bad_oor = 1'b1;
        if (in_region(beat_addr, err_base, err_size))
          wr_bad_err = 1'b1;
        if (in_region(beat_addr, ro_base, ro_size))
          wr_bad_ro = 1'b1;

        if (!oor && !wr_bad4k &&
            !in_region(beat_addr, err_base, err_size) &&
            !in_region(beat_addr, ro_base, ro_size))
          dpi_bridge_ram_write64({32'd0, beat_base} - wr_ram_base,
                                 wb.data, wb.strb);

        if (wr_left == 8'd0) begin
          b_out.id = wr_cur.id;
          if (wr_bad4k)
            b_out.resp = 2'b10;        /* SLVERR */
          else if (wr_bad_err)
            b_out.resp = err_resp;
          else if (wr_bad_ro)
            b_out.resp = 2'b10;        /* read-only -> SLVERR */
          else if (wr_bad_oor)
            b_out.resp = 2'b11;        /* DECERR */
          else
            b_out.resp = 2'b00;        /* OKAY */
          b_q.push_back(b_out);
          wr_active = 1'b0;
        end else begin
          wr_left = wr_left - 8'd1;
          step = 32'd1 << wr_cur.size;
          if (wr_cur.burst == 2'b00) begin
            /* FIXED */
          end else if (wr_cur.burst == 2'b10 && wr_wrap_ok) begin
            wr_addr = (wr_addr & ~wr_wrap_mask) |
                      ((wr_addr + step) & wr_wrap_mask);
          end else begin
            wr_addr = wr_addr + step;
          end
        end
      end

      /* ===================== B CHANNEL ===================== */
      if (bvalid_q && s_axi.bready)
        bvalid_q <= 1'b0;
      if ((!bvalid_q || s_axi.bready) && b_q.size() > 0) begin
        b_out    = b_q.pop_front();
        bvalid_q <= 1'b1;
        bid_q    <= b_out.id;
        bresp_q  <= b_out.resp;
      end

      /* ===================== READ ENGINE ===================== */
      for (i = 0; i < ar_q.size(); i = i + 1) begin
        if (ar_q[i].delay != 32'd0) begin
          ar_tmp = ar_q[i];
          ar_tmp.delay = ar_tmp.delay - 32'd1;
          ar_q[i] = ar_tmp;
        end
      end

      if (!rd_active && !rvalid_q) begin
        pick = -1;
        for (i = 0; i < ar_q.size(); i = i + 1) begin
          if (pick < 0 && ar_q[i].delay == 32'd0)
            pick = i;
        end
        if (pick >= 0) begin
          rd_cur    = ar_q[pick];
          ar_q.delete(pick);
          rd_active = 1'b1;
          rd_addr   = rd_cur.addr;
          rd_left   = rd_cur.len;
          nbytes    = (int'(rd_cur.len) + 1) * (1 << rd_cur.size);
          end_addr  = rd_cur.addr + nbytes - 1;
          rd_bad4k  = bad4k_calc(rd_cur.addr, rd_cur.size,
                                 rd_cur.len, rd_cur.burst);
          if (rd_cur.burst == 2'b10 && nbytes != 0 &&
              ((nbytes & (nbytes - 1)) == 0)) begin
            rd_wrap_ok   = 1'b1;
            rd_wrap_mask = nbytes - 1;
          end else begin
            rd_wrap_ok   = 1'b0;
            rd_wrap_mask = 32'd0;
          end
          rd_ram_base = dpi_bridge_ram_base();
          rd_ram_size = dpi_bridge_ram_size();
        end
      end

      if (rd_active && !rvalid_q) begin
        beat_addr = rd_addr;
        beat_base = beat_addr & 32'hffff_fff8;
        if (rd_bad4k) begin
          rdata_q <= 64'd0;
          rresp_q <= 2'b10;            /* SLVERR */
        end else if (in_region(beat_addr, err_base, err_size)) begin
          rdata_q <= 64'd0;
          rresp_q <= err_resp;
        end else if ({32'd0, beat_addr} < rd_ram_base ||
                     dpi_bridge_ram_valid({32'd0, beat_base} - rd_ram_base,
                                          64'd8) == 0) begin
          rdata_q <= 64'd0;
          rresp_q <= 2'b11;            /* DECERR */
        end else begin
          rdata_q <= dpi_bridge_ram_read64({32'd0, beat_base} - rd_ram_base);
          rresp_q <= 2'b00;
        end
        rid_q    <= rd_cur.id;
        rlast_q  <= (rd_left == 8'd0);
        rvalid_q <= 1'b1;
        if (rd_left != 8'd0) begin
          rd_left = rd_left - 8'd1;
          step = 32'd1 << rd_cur.size;
          if (rd_cur.burst == 2'b00) begin
            /* FIXED */
          end else if (rd_cur.burst == 2'b10 && rd_wrap_ok) begin
            rd_addr = (rd_addr & ~rd_wrap_mask) |
                      ((rd_addr + step) & rd_wrap_mask);
          end else begin
            rd_addr = rd_addr + step;
          end
        end
      end

      if (rvalid_q && s_axi.rready) begin
        rvalid_q <= 1'b0;
        if (rlast_q)
          rd_active = 1'b0;
      end

      /* ---------------- ready updates ---------------- */
      awready_q <= (aw_q.size() < MAX_AW);
      wready_q  <= (w_q.size() < MAX_W);
      arready_q <= (ar_q.size() < MAX_AR);
    end
  end

endmodule
