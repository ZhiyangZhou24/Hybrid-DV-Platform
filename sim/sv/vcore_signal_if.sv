/*
 * vcore_signal_if.sv - generic 64-line bit signal interface for the vcore.
 *
 *   sv_to_qemu : driven by SV/DUT (e.g. interrupts/GPIO), observed by QEMU
 *   qemu_to_sv : driven by QEMU/virtual platform (reset/GPIO), observed by SV
 *
 * Lines 0..55 are generic; lines 56..63 are reserved in the ABI for
 * per-device IRQ lines (dev0 -> 56, ... dev7 -> 63), driven via set_irq.
 * dpi_bridge.sv can optionally bind this interface and mirror the generic
 * lines through the ABI v3 signal matrix (enabled with +DPI_SIGNAL_LOOP to
 * avoid per-clock DPI calls in latency-sensitive perf runs).
 */
`ifndef VCORE_SIGNAL_IF_SV
`define VCORE_SIGNAL_IF_SV
interface vcore_signal_if(input logic aclk);
  logic [63:0] sv_to_qemu;
  logic [63:0] qemu_to_sv;
  initial begin
    sv_to_qemu = 64'd0;
    qemu_to_sv = 64'd0;
  end
endinterface
`endif
