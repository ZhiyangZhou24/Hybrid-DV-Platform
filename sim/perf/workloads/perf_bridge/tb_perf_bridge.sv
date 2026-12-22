/*
 * tb_perf_bridge.sv - P1 bridge/DPI performance micro-benchmark (no QEMU/RTL).
 *
 * Polls one bridge request per clock (same cadence as dpi_bridge.sv), responds
 * immediately with a deterministic checksum value, and calls $finish after a
 * fixed number of transactions.  No UVM, no DUT, no host-time dependency.
 */
`timescale 1ns/1ps
module tb_perf_bridge;

  `include "cosim_dpi.svh"

  logic clk = 1'b0;
  always #2 clk = ~clk;  // 250 MHz

  int              dev_id = 0;
  int              n_txns = 100000;
  int              got    = 0;
  longint unsigned cycles = 0;
  longint unsigned start_cycle = 0;
  longint unsigned start_time  = 0;
  bit              started = 1'b0;
  string           shm_path;

  initial begin
    if (!$value$plusargs("PERF_TXNS=%d", n_txns))
      n_txns = 100000;
    if (!$value$plusargs("DPI_SHM=%s", shm_path))
      shm_path = "/dev/shm/uvm_bridge";

    if (dpi_bridge_attach(shm_path, dev_id) != 0) begin
      $display("PERF_BRIDGE_FAIL attach failed: %s", shm_path);
      $fatal(1);
    end
    void'(dpi_bridge_ready(dev_id));
    $display("PERF_BRIDGE_READY txns=%0d shm=%s", n_txns, shm_path);
    started = 1'b1;
  end

  always @(posedge clk) begin
    if (started) begin
      longint unsigned seq;
      longint unsigned addr;
      int              size;
      int              len;
      int              is_write;
      longint unsigned wdata;
      longint unsigned wstrb;
      int              attr;
      int              master_id;
      longint unsigned ts_ps;
      longint unsigned rdata;

      cycles = cycles + 1;
      if (got < n_txns &&
          dpi_bridge_poll_txn(dev_id, seq, addr, size, len, is_write,
                              wdata, wstrb, attr, master_id, ts_ps) != 0) begin
        if (got == 0) begin
          start_cycle = cycles;
          start_time  = $time;
        end
        rdata = wdata ^ 64'hDEAD_BEEF_CAFE_0000 ^ (longint'(seq));
        dpi_bridge_rsp_txn(dev_id, seq, rdata, 0 /* OKAY */);
        got = got + 1;
        if (got == n_txns) begin
          $display("PERF_BRIDGE_DONE txns=%0d cycles=%0d service_cycles=%0d sim_time_raw=%0d service_time_raw=%0d",
                   got, cycles, cycles - start_cycle, $time, $time - start_time);
          $finish;
        end
      end
    end
  end

endmodule
