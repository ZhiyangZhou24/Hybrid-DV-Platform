/*
 * tlul_mem_shared.sv - TL-UL slave memory responder backed by the shared guest
 *                      RAM (/dev/shm/uvm_ram, mapped via ram_dpi.svh).
 *
 * Connected to the OpenTitan DMA's host_tl_h master port (ASID = OT_INTERNAL).
 * The TL-UL address is a guest physical address (e.g. 0x4000_0000 + offset);
 * it is translated to an offset from dpi_bridge_ram_base().
 *
 * Features:
 *   - Get (read 32-bit word) / PutFullData / PutPartialData (byte mask)
 *   - out-of-range address -> d_error = 1 (DMA reports DmaBusErr)
 *   - programmable error-injection address region -> d_error = 1
 *     (default reserved region 0x40a0_0000..0x40a0_0fff; unused by normal tests;
 *      override/disable with +TLUL_MEM_ERR_BASE/SIZE)
 *   - optional response-delay region (default 0x40b0_0000..0x40b0_0fff,
 *     20000 cycles by default for abort-inflight test; override/disable with
 *     +TLUL_MEM_DELAY_CYCLES / _BASE / _SIZE)
 *   - response integrity generated via tlul_rsp_intg_gen (required because
 *     OpenTitan tlul_adapter_host checks response integrity by default)
 */
`include "ram_dpi.svh"

module tlul_mem_shared (
  input  logic clk_i,
  input  logic rst_ni,
  input  tlul_pkg::tl_h2d_t tl_i,
  output tlul_pkg::tl_d2h_t tl_o
);
  import tlul_pkg::*;

  logic        d_valid_q;
  logic [2:0]  d_opcode_q;
  logic [top_pkg::TL_SZW-1:0]  d_size_q;
  logic [top_pkg::TL_AIW-1:0]  d_source_q;
  logic [31:0] d_data_q;
  logic        d_error_q;
  logic        pending_q;
  logic [31:0] delay_cnt_q;

  logic [31:0] err_base = 32'h40a0_0000;
  logic [31:0] err_size = 32'h0000_1000;
  logic [31:0] delay_base = 32'h40b0_0000;
  logic [31:0] delay_size = 32'h0000_1000;
  logic [31:0] delay_cycles = 32'd20000;

  // Optional, non-overlapping half-open windows. Zero size disables a route.
  localparam logic [63:0] LIMIT = 64'h1_0000_0000;
  logic [63:0] qr_base, qr_size, io_base, io_size, local_base, local_size;
  logic [31:0] scratch [0:1023];
  bit trace_routes;

  function automatic bit overlaps(input logic [63:0] a, n, b, m);
    return n != 0 && m != 0 && a < b+m && b < a+n;
  endfunction

  task automatic check_window(input logic [63:0] a, n);
    if ($isunknown({a,n}) || a >= LIMIT || n > LIMIT-a ||
        a[1:0] != 0 || n[1:0] != 0)
      $fatal(1, "TL_ROUTE invalid window base=%h size=%h", a, n);
  endtask

  initial begin
    int tmp;
    bit qr, io;
    qr = $value$plusargs("TLUL_QRAM_BASE=%h", qr_base);
    if (qr != $value$plusargs("TLUL_QRAM_SIZE=%h", qr_size))
      $fatal(1, "TL_ROUTE incomplete QRAM window");
    if (!qr) begin qr_base = 0; qr_size = 0; end
    io = $value$plusargs("TLUL_MMIO_BASE=%h", io_base);
    if (io != $value$plusargs("TLUL_MMIO_SIZE=%h", io_size))
      $fatal(1, "TL_ROUTE incomplete MMIO window");
    if (!io) begin io_base = 0; io_size = 0; end
    if ($value$plusargs("TLUL_LOCAL_BASE=%h", local_base)) local_size = 4096;
    else begin local_base = 0; local_size = 0; end
    trace_routes = $test$plusargs("TLUL_ROUTE_TRACE");
    check_window(qr_base, qr_size);
    check_window(io_base, io_size);
    check_window(local_base, local_size);
    if ((qr_size != 0 || io_size != 0) && !$test$plusargs("VCORE_REVERSE"))
      $fatal(1, "TL_ROUTE requires VCORE_REVERSE");
    if (overlaps(qr_base, qr_size, io_base, io_size) ||
        overlaps(qr_base, qr_size, local_base, local_size) ||
        overlaps(io_base, io_size, local_base, local_size))
      $fatal(1, "TL_ROUTE overlapping windows");
    for (int k = 0; k < 1024; k++) scratch[k] = 0;
    if ($value$plusargs("TLUL_MEM_ERR_BASE=%h", tmp)) err_base = tmp;
    if ($value$plusargs("TLUL_MEM_ERR_SIZE=%h", tmp)) err_size = tmp;
    if ($value$plusargs("TLUL_MEM_DELAY_BASE=%h", tmp)) delay_base = tmp;
    if ($value$plusargs("TLUL_MEM_DELAY_SIZE=%h", tmp)) delay_size = tmp;
    if ($value$plusargs("TLUL_MEM_DELAY_CYCLES=%d", tmp)) delay_cycles = tmp;
  end

  function automatic logic in_range(input logic [63:0] a,
                                    input logic [31:0] base,
                                    input logic [31:0] size);
    in_range = (size != 32'd0) &&
               (a >= {32'd0, base}) &&
               (a < ({32'd0, base} + {32'd0, size}));
  endfunction

  // The host adapter presents aligned 32-bit words even for narrow DMA.
  // Translate contiguous lanes into one scalar beat. Never read-modify-write
  // an MMIO device. Sparse and three-byte RAM writes use byte transactions.
  task automatic reverse_word(input logic [63:0] addr, input bit wr, mmio,
                              input logic [3:0] mask, input logic [31:0] data,
                              output logic [31:0] value, output bit failed);
    longint unsigned result;
    int rc;
    value = 0;
    rc = 0;
    if (!wr || mask == 4'hf) begin
      rc = dpi_bridge_reverse(addr, 4, int'(wr), {32'd0, data}, result, 2000);
      value = result[31:0];
    end else if (mmio || mask == 0) begin
      rc = 3;
    end else if (mask == 4'h3 || mask == 4'hc) begin
      rc = dpi_bridge_reverse(addr + (mask[2] ? 64'd2 : 64'd0), 2, 1,
                              {48'd0, mask[2] ? data[31:16] : data[15:0]}, result, 2000);
    end else begin
      for (int lane = 0; lane < 4; lane++)
        if (mask[lane] && rc == 0)
          rc = dpi_bridge_reverse(addr + 64'(lane), 1, 1,
                                  {56'd0, data[8*lane +: 8]}, result, 2000);
    end
    if (rc < 0) $fatal(1, "TL_ROUTE reverse transport failed addr=%h", addr);
    failed = rc != 0;
  endtask

  // RAM mapping is published by the harness before reset release.
  initial begin : validate_ram
    logic [63:0] a, n;
    wait (rst_ni === 1'b1);
    a = dpi_bridge_ram_base();
    n = dpi_bridge_ram_size();
    check_window(a, n);
    if (overlaps(a, n, qr_base, qr_size) || overlaps(a, n, io_base, io_size) ||
        overlaps(a, n, local_base, local_size))
      $fatal(1, "TL_ROUTE overlapping shared RAM");
  end

  tl_d2h_t d2h_raw;

  always_comb begin
    d2h_raw          = '0;
    d2h_raw.a_ready  = !d_valid_q && !pending_q;
    d2h_raw.d_valid  = d_valid_q;
    d2h_raw.d_opcode = tl_d_op_e'(d_opcode_q);
    d2h_raw.d_size   = d_size_q;
    d2h_raw.d_source = d_source_q;
    d2h_raw.d_data   = d_data_q;
    d2h_raw.d_error  = d_error_q;
  end

  tlul_rsp_intg_gen #(
    .EnableRspIntgGen  (1),
    .EnableDataIntgGen (1)
  ) u_rsp_intg_gen (
    .tl_i (d2h_raw),
    .tl_o (tl_o)
  );

  always @(posedge clk_i or negedge rst_ni) begin : mem_rsp
    logic [63:0] raddr;
    logic [63:0] base;
    logic [63:0] size;
    logic [63:0] off;
    bit          bad, wr;
    logic [31:0] value;
    logic [9:0]  idx;
    string       route;

    if (!rst_ni) begin
      d_valid_q  <= 1'b0;
      d_opcode_q <= 3'd0;
      d_size_q   <= '0;
      d_source_q <= '0;
      d_data_q   <= 32'd0;
      d_error_q  <= 1'b0;
      pending_q  <= 1'b0;
      delay_cnt_q <= 32'd0;
    end else begin
      if (d_valid_q && tl_i.d_ready) d_valid_q <= 1'b0;
      if (pending_q) begin
        if (delay_cnt_q <= 32'd1) begin
          pending_q   <= 1'b0;
          delay_cnt_q <= 32'd0;
          d_valid_q   <= 1'b1;
        end else begin
          delay_cnt_q <= delay_cnt_q - 32'd1;
        end
      end
      if (!pending_q && !d_valid_q && tl_i.a_valid && d2h_raw.a_ready) begin
        base  = dpi_bridge_ram_base();
        size  = dpi_bridge_ram_size();
        raddr = {32'd0, tl_i.a_address};
        off = raddr - base;
        value = 0;
        wr = tl_i.a_opcode != tlul_pkg::Get;
        if (trace_routes) route = "reject";
        bad = $isunknown({tl_i.a_address, tl_i.a_mask, tl_i.a_size, tl_i.a_opcode}) ||
              raddr[1:0] != 0 || tl_i.a_size != 2 ||
              (wr && tl_i.a_opcode != tlul_pkg::PutFullData &&
               tl_i.a_opcode != tlul_pkg::PutPartialData) ||
              (tl_i.a_opcode != tlul_pkg::PutPartialData && tl_i.a_mask != 4'hf) ||
              tl_i.a_mask == 0 || in_range(raddr, err_base, err_size);
        if (!bad) begin
          if (raddr >= base && off < size) begin
            if (trace_routes) route = "shared";
            if (dpi_bridge_ram_valid(off, 64'd4) == 0) bad = 1;
            else if (wr) dpi_bridge_ram_write32(off, tl_i.a_data, {28'd0, tl_i.a_mask});
            else value = dpi_bridge_ram_read32(off);
          end else if (raddr >= local_base && raddr-local_base < local_size) begin
            if (trace_routes) route = "local";
            idx = 10'((raddr-local_base) >> 2);
            if (wr) begin
              for (int k = 0; k < 4; k++)
                if (tl_i.a_mask[k]) scratch[idx][8*k +: 8] <= tl_i.a_data[8*k +: 8];
            end else value = scratch[idx];
          end else if (raddr >= qr_base && raddr-qr_base < qr_size) begin
            if (trace_routes) route = "qram";
            reverse_word(raddr, wr, 0, tl_i.a_mask, tl_i.a_data, value, bad);
          end else if (raddr >= io_base && raddr-io_base < io_size) begin
            if (trace_routes) route = "mmio";
            reverse_word(raddr, wr, 1, tl_i.a_mask, tl_i.a_data, value, bad);
          end else bad = 1;
        end
        if (trace_routes)
          $display("TL_ROUTE path=%s addr=%08h wr=%0d mask=%h err=%0d",
                   route, tl_i.a_address, wr, tl_i.a_mask, bad);
        d_size_q   <= tl_i.a_size;
        d_source_q <= tl_i.a_source;
        d_error_q  <= bad;
        d_opcode_q <= wr ? 3'(tlul_pkg::AccessAck) : 3'(tlul_pkg::AccessAckData);
        d_data_q   <= bad || wr ? 32'd0 : value;

        if ((delay_cycles != 32'd0) &&
            in_range(raddr, delay_base, delay_size)) begin
          pending_q   <= 1'b1;
          delay_cnt_q <= delay_cycles;
        end else begin
          d_valid_q <= 1'b1;
        end
      end
    end
  end

endmodule
