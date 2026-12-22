/*
 * regbank_dut.sv - placeholder DUT for M2 platform bring-up.
 *
 * A 4 KiB register bank behind a 64-bit AXI4 slave port (S_AXI):
 *   offset 0x000 : ID register, reads 0xdeadbeef (read-only in practice,
 *                  writes go to mem but read-back of offset 0 is 0xdeadbeef
 *                  only until overwritten; no special protection)
 *   offset 0x040 : IRQ control, bit0 drives irq (visible to QEMU via the bridge)
 *   offset < 0x1000 : general read/write register space
 *   offset >= 0x1000 : SLVERR response (tests QEMU abort path)
 *
 * Supports single-beat and INCR/WRAP-agnostic multi-beat transfers; only
 * 1/2/4/8-byte aligned accesses are expected (QEMU MMIO is single-beat).
 */
module regbank_dut (
  input  logic aclk,
  input  logic aresetn,
  axi_if       s_axi,
  output logic irq
);

  localparam int unsigned MEM_SIZE = 4096;

  logic [7:0] mem [0:MEM_SIZE-1];

  /* ---------------- write path state ---------------- */
  logic        aw_pending;
  logic [3:0]  aw_id_q;
  logic [31:0] aw_addr_q;
  logic [2:0]  aw_size_q;
  logic [7:0]  aw_len_q;
  logic [31:0] w_addr_q;
  logic [7:0]  w_left_q;

  logic        bvalid_q;
  logic [3:0]  bid_q;
  logic [1:0]  bresp_q;

  /* ---------------- read path state ---------------- */
  logic        ar_pending;
  logic [3:0]  ar_id_q;
  logic [31:0] ar_addr_q;
  logic [2:0]  ar_size_q;
  logic [7:0]  ar_len_q;
  logic [31:0] r_addr_q;
  logic [7:0]  r_left_q;

  logic        rvalid_q;
  logic [3:0]  rid_q;
  logic [63:0] rdata_q;
  logic [1:0]  rresp_q;
  logic        rlast_q;

  logic        irq_q;
  logic [31:0] irq_delay_q;   /* countdown for delayed irq (register 0x48) */

  // Optional fault injection for quantum regressions.
  int unsigned ar_stall, stalled;
  // +VCORE_TIMING enables test-only registers. Units are AXI clocks.
  bit reverse_mode;
  logic [63:0] reverse_result;
  logic [1:0] reverse_resp;
  bit timing_mode;
  logic [31:0] ready_left, watchdog_left;
  logic [4:0] burst_left;
  bit pulse_mode;
  logic pulse_clear;
  initial begin
    if (!$value$plusargs("VCORE_AR_STALL=%d", ar_stall)) ar_stall = 0;
    reverse_mode = $test$plusargs("VCORE_REVERSE");
    timing_mode = $test$plusargs("VCORE_TIMING");
    pulse_mode = $test$plusargs("VCORE_IRQ_PULSE");
  end

  assign irq = irq_q;

  /* ---------------- channel outputs ---------------- */
  assign s_axi.awready = !aw_pending && !bvalid_q;
  assign s_axi.wready  = aw_pending && !bvalid_q;
  assign s_axi.arready = !ar_pending && !rvalid_q && stalled >= ar_stall;

  assign s_axi.bvalid = bvalid_q && burst_left == 0;
  assign s_axi.bid    = bid_q;
  assign s_axi.bresp  = bresp_q;

  assign s_axi.rvalid = rvalid_q;
  assign s_axi.rid    = rid_q;
  assign s_axi.rdata  = rdata_q;
  assign s_axi.rresp  = rresp_q;
  assign s_axi.rlast  = rlast_q;

  /* ---------------- reset contents ---------------- */
  initial begin : mem_init
    integer k;
    for (k = 0; k < MEM_SIZE; k = k + 1)
      mem[k] = 8'h00;
    mem[0] = 8'hef;
    mem[1] = 8'hbe;
    mem[2] = 8'had;
    mem[3] = 8'hde;
  end

  always @(posedge aclk or negedge aresetn) begin : dut_seq
    logic [31:0] base;
    logic        bad;
    int          i;

    if (!aresetn) begin
      aw_pending <= 1'b0;
      aw_id_q    <= '0;
      aw_addr_q  <= '0;
      aw_size_q  <= '0;
      aw_len_q   <= '0;
      w_addr_q   <= '0;
      w_left_q   <= '0;
      bvalid_q   <= 1'b0;
      bid_q      <= '0;
      bresp_q    <= 2'b00;

      ar_pending <= 1'b0;
      ar_id_q    <= '0;
      ar_addr_q  <= '0;
      ar_size_q  <= '0;
      ar_len_q   <= '0;
      r_addr_q   <= '0;
      r_left_q   <= '0;
      rvalid_q   <= 1'b0;
      rid_q      <= '0;
      rdata_q    <= '0;
      rresp_q    <= 2'b00;
      rlast_q    <= 1'b0;

      reverse_result <= 0;
      reverse_resp <= 0;
      ready_left <= 0;
      watchdog_left <= 0;
      burst_left <= 0;
      stalled <= 0;
      pulse_clear <= 0;
      irq_q      <= 1'b0;
      irq_delay_q <= 32'd0;
    end else begin
      if (!s_axi.arvalid || s_axi.arready) stalled <= 0;
      else if (stalled < ar_stall) stalled <= stalled + 1;
      if (pulse_clear) irq_q <= 0;
      pulse_clear <= 0;
      if (timing_mode) begin
        if (ready_left != 0) ready_left <= ready_left - 1;
        if (watchdog_left != 0) begin
          watchdog_left <= watchdog_left - 1;
          if (watchdog_left == 1) begin
            irq_q <= 1;
            $display("TIMING_EXPIRE ns=%0d", $time);
          end
        end
        // Hold the B response until all eight edges have reached SV.
        if (burst_left != 0) begin
          irq_q <= !burst_left[0];
          burst_left <= burst_left - 1;
        end
      end
      /* ---------------- delayed irq countdown ---------------- */
      if (irq_delay_q != 32'd0) begin
        if (irq_delay_q == 32'd1) begin
          irq_q       <= 1'b1;
          pulse_clear <= pulse_mode;
          if (pulse_mode) $display("VCORE_IRQ_PULSE one cycle");
          irq_delay_q <= 32'd0;
        end else begin
          irq_delay_q <= irq_delay_q - 32'd1;
        end
      end

      /* ---------------- write address ---------------- */
      if (s_axi.awvalid && s_axi.awready) begin
        aw_pending <= 1'b1;
        aw_id_q    <= s_axi.awid;
        aw_addr_q  <= s_axi.awaddr;
        aw_size_q  <= s_axi.awsize;
        aw_len_q   <= s_axi.awlen;
        w_addr_q   <= s_axi.awaddr;
        w_left_q   <= s_axi.awlen;
      end

      /* ---------------- write data ---------------- */
      if (s_axi.wvalid && s_axi.wready) begin
        base = {w_addr_q[31:3], 3'b000};
        bad  = (base >= MEM_SIZE);
        if (!bad) begin
          for (i = 0; i < 8; i = i + 1) begin
            if (s_axi.wstrb[i])
              mem[base + i] <= s_axi.wdata[8*i +: 8];
          end
          // The CPU is still waiting for B. Issue a nested SV master beat
          // before accepting the command, so a circular wait fails this test.
          if (reverse_mode && base == 'h90 && s_axi.wstrb[3:0] == 4'hf) begin
            longint unsigned target, payload, value;
            int rc;
            for (int k = 0; k < 8; k++) begin
              target[8*k +: 8] = mem[128+k];
              payload[8*k +: 8] = mem[136+k];
            end
            rc = dpi_bridge_reverse(target, int'(s_axi.wdata[7:0]),
                                    int'(s_axi.wdata[8]), payload, value, 2000);
            if (rc < 0) $fatal(1, "reverse transport failed");
            reverse_result <= value;
            reverse_resp <= rc[1:0];
            $display("VCORE_REVERSE addr=%h write=%b size=%0d resp=%0d data=%h",
                     target, s_axi.wdata[8], s_axi.wdata[7:0], rc, value);
          end
          if (timing_mode && s_axi.wstrb[3:0] == 4'hf) begin
            case (base)
              'h50: $display("TIMING_DUT id=%0d ns=%0d", s_axi.wdata[31:0], $time);
              'h58: ready_left <= s_axi.wdata[31:0];
              'h60: begin
                watchdog_left <= s_axi.wdata[31:0];
                $display("TIMING_FEED ns=%0d", $time);
              end
              'h68: burst_left <= 16;
              default: ;
            endcase
          end
          /* irq control register at offset 0x40: bit0 = irq level */
          if (base == 32'h40 && s_axi.wstrb[0])
            irq_q <= s_axi.wdata[0];
          /* delayed irq register at offset 0x48: raise irq after N clocks */
          if (base == 32'h48 && s_axi.wstrb[0])
            irq_delay_q <= s_axi.wdata[31:0];
        end

        if (w_left_q == 8'd0 || s_axi.wlast) begin
          aw_pending <= 1'b0;
          bvalid_q   <= 1'b1;
          bid_q      <= aw_id_q;
          bresp_q    <= bad ? 2'b10 : 2'b00;   /* SLVERR / OKAY */
        end else begin
          w_left_q <= w_left_q - 8'd1;
          w_addr_q <= w_addr_q + (32'd1 << aw_size_q);
        end
      end

      /* ---------------- write response ---------------- */
      if (s_axi.bvalid && s_axi.bready)
        bvalid_q <= 1'b0;

      /* ---------------- read address ---------------- */
      if (s_axi.arvalid && s_axi.arready) begin
        ar_pending <= 1'b1;
        ar_id_q    <= s_axi.arid;
        ar_addr_q  <= s_axi.araddr;
        ar_size_q  <= s_axi.arsize;
        ar_len_q   <= s_axi.arlen;
        r_addr_q   <= s_axi.araddr;
        r_left_q   <= s_axi.arlen;
      end

      /* ---------------- prepare a read beat ---------------- */
      if (ar_pending && !rvalid_q) begin
        base = {r_addr_q[31:3], 3'b000};
        bad  = (base >= MEM_SIZE);
        if (!bad) begin
          for (i = 0; i < 8; i = i + 1)
            rdata_q[8*i +: 8] <= mem[base + i];
          if (reverse_mode && base == 'h98) rdata_q <= reverse_result;
          if (reverse_mode && base == 'ha0) rdata_q <= {62'd0, reverse_resp};
          if (timing_mode && base == 'h58)
            rdata_q <= {63'd0, ready_left == 0};
          rresp_q <= 2'b00;
        end else begin
          rdata_q <= 64'h0;
          rresp_q <= 2'b10;
        end
        rid_q    <= ar_id_q;
        rlast_q  <= (r_left_q == 8'd0);
        rvalid_q <= 1'b1;
      end

      /* ---------------- read data handshake ---------------- */
      if (rvalid_q && s_axi.rready) begin
        rvalid_q <= 1'b0;
        if (rlast_q) begin
          ar_pending <= 1'b0;
        end else begin
          r_left_q <= r_left_q - 8'd1;
          r_addr_q <= r_addr_q + (32'd1 << ar_size_q);
        end
      end
    end
  end

endmodule
