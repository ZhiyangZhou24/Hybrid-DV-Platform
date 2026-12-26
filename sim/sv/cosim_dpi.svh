/*
 * cosim_dpi.svh - all DPI-C imports (SV -> C direction only, no exports).
 * Includes ram_dpi.svh for shared-RAM accessors.
 */
`ifndef COSIM_DPI_SVH
`define COSIM_DPI_SVH

`include "ram_dpi.svh"

import "DPI-C" function int dpi_bridge_reverse_enable();
import "DPI-C" function int dpi_bridge_reverse(
    input longint unsigned addr, input int size, input int is_write,
    input longint unsigned data, output longint unsigned result, input int timeout_ms);
/* Non-blocking reverse API (AXI-06): single owner slot 7, no sleep/wait. */
import "DPI-C" function int dpi_bridge_reverse_try_submit(
    input longint unsigned addr, input int size, input int is_write,
    input longint unsigned data, output longint unsigned seq);
import "DPI-C" function int dpi_bridge_reverse_poll_response(
    input longint unsigned seq, output longint unsigned result, output int resp);
import "DPI-C" function int dpi_bridge_reverse_status();
import "DPI-C" function int dpi_bridge_reverse_abort(input longint unsigned seq);
import "DPI-C" function int dpi_bridge_reverse_set_mmio(input int enable);

/* --- control plane (register window transactions) --- */
import "DPI-C" function int  dpi_bridge_attach(input string path, input int dev);
import "DPI-C" function int  dpi_bridge_ready(input int dev);
import "DPI-C" function int  dpi_bridge_poll(input int dev,
                                             output int seq,
                                             output int addr,
                                             output int size,
                                             output int is_write,
                                             output longint wdata);
import "DPI-C" function void dpi_bridge_rsp(input int dev, input int seq,
                                            input longint rdata, input int resp);

/* ABI v3 extended transaction API (64-bit addr, burst/attrs/wstrb/ts) */
import "DPI-C" function int  dpi_bridge_poll_txn(
                                            input  int dev,
                                            output longint unsigned seq,
                                            output longint unsigned addr,
                                            output int size,
                                            output int len,
                                            output int is_write,
                                            output longint unsigned wdata,
                                            output longint unsigned wstrb,
                                            output int attr,
                                            output int master_id,
                                            output longint unsigned timestamp_ps);
import "DPI-C" function void dpi_bridge_rsp_txn(
                                            input int dev, input longint unsigned seq,
                                            input longint unsigned rdata,
                                            input int resp);

/* ABI v3 bit-signal matrix and simulator virtual time */
import "DPI-C" function void dpi_bridge_set_signal(input int idx, input int level);
import "DPI-C" function int  dpi_bridge_get_signal(input int idx);
import "DPI-C" function int unsigned dpi_bridge_get_signal_events(input int idx);
import "DPI-C" function void dpi_bridge_set_signal_mask(input longint unsigned levels);
import "DPI-C" function longint unsigned dpi_bridge_get_signal_mask();
import "DPI-C" function void dpi_bridge_quantum_control(input int finished);
import "DPI-C" function int dpi_bridge_observe_tick(input longint unsigned time_ps);
import "DPI-C" function void dpi_bridge_set_sim_time(input longint unsigned time_ps);

import "DPI-C" function void dpi_bridge_set_irq(input int dev, input int level);
import "DPI-C" function void dpi_bridge_set_irq_at(input int idx, input int level);
import "DPI-C" function int  dpi_bridge_get_sv_signal(input int idx);
import "DPI-C" function int unsigned dpi_bridge_get_sv_signal_events(input int idx);

`endif
