/*
 * dpi_bridge.h - simulator-side (SV/DPI) accessor API for the QEMU <-> UVM
 *                shared-memory bridge.
 *
 * All functions here are called from SystemVerilog through
 *   import "DPI-C" function ...;
 * (SV -> C direction only; no "export" is used anywhere).
 */
#ifndef DPI_BRIDGE_H
#define DPI_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Open (or create) the bridge shared-memory file and bind to device slot
 * @dev.  Returns 0 on success, negative on error.
 */
int  dpi_bridge_attach(const char *path, int dev);

/* Publish the shared guest RAM description (guest physical base and size). */
void dpi_bridge_set_ram(uint64_t base, uint64_t size);

/* Map the shared guest RAM file (e.g. /dev/shm/uvm_ram) for the DDR model. */
int  dpi_bridge_ram_map(const char *path);
void *dpi_bridge_ram_ptr(void);
uint64_t dpi_bridge_ram_base(void);
uint64_t dpi_bridge_ram_size(void);

/* Byte-level accessors used by the SV AXI DDR responder.  Offsets are
 * relative to the start of the shared guest RAM. */
int      dpi_bridge_ram_valid(uint64_t off, uint64_t len);
uint64_t dpi_bridge_ram_read64(uint64_t off);
void     dpi_bridge_ram_write64(uint64_t off, uint64_t data, uint64_t strb);
uint32_t dpi_bridge_ram_read32(uint64_t off);
void     dpi_bridge_ram_write32(uint64_t off, uint32_t data, uint32_t strb);
/* Byte-level shared RAM access for AXI-15 direct RAM backend (SV -> C only).
 * read returns 0..255, or -1 if unmapped/out of range; write returns 0 on
 * success or -1 on invalid range. */
int      dpi_bridge_ram_read_byte(uint64_t off);
int      dpi_bridge_ram_write_byte(uint64_t off, unsigned data);
/* Backdoor file load/dump into mapped shared RAM at offset @off. */
int      dpi_bridge_ram_load_file(const char *path, uint64_t off);
int      dpi_bridge_ram_dump_file(const char *path, uint64_t off, uint64_t len);

/* 1 = DUT reset done, start servicing requests. */
int  dpi_bridge_ready(int dev);
/* One synchronous SV producer, right-justified little-endian scalar beats.
 * 0/2/3 are AXI responses; DPI_REVERSE_ERR_FAULT (-1) is a transport/session
 * fault and DPI_REVERSE_ERR_ARG (-2) is an API argument/ownership error. */
int dpi_bridge_reverse_enable(void);
int dpi_bridge_reverse(unsigned long long addr, int size, int write,
                       unsigned long long data, unsigned long long *result,
                       int timeout_ms);

/*
 * Non-blocking reverse API (HDVP AXI-06, ABI v3 slot 7, single owner).
 * These calls never sleep or wait for the peer.  A slot may use either the
 * blocking API above or this async API, never both in one session.
 *
 * Return-code contract (Sprint 1 R2 / S1-R1-04):
 *   DPI_REVERSE_OK (0), DPI_REVERSE_BUSY (1), and AXI_RESP_DECERR (3) are
 *   normal non-negative results.  Negative results are split:
 *     DPI_REVERSE_ERR_ARG   (-2): caller/API argument or state error (wrong
 *       seq, null pointer, no pending async request, wrong owner/mode,
 *       inactive slot).  No pending/seq/ring/fault state is changed; caller
 *       may fix the call and retry (e.g. poll again with the correct seq).
 *     DPI_REVERSE_ERR_FAULT (-1): transport/session protocol fault (already
 *       faulted session, sync_flags BRIDGE_SYNC_FAILED, rsp_fault either
 *       side, ring response seq mismatch/malformed response, seq exhausted,
 *       ring push failure, blocking timeout/transport failure).  Session is
 *       sticky-failed; pending cleared; late responses cannot match a new
 *       request; recovery requires a fresh attach/restart.
 *
 * dpi_bridge_reverse_try_submit():
 *   0  accepted; *seq_out set and exactly one request published into slot 7.
 *   1  busy: async request pending while session healthy; no seq change, no
 *      push/retry, no request-data mutation.
 *   3  AXI_RESP_DECERR: invalid/unaligned/overflowing/out-of-policy request
 *      or unsupported width; no seq change, no push (caller completes DECERR
 *      locally); session stays healthy.
 *  -1  DPI_REVERSE_ERR_FAULT: session already faulty or protocol failure
 *      while publishing; pre-existing fault causes no seq/ring mutation.
 *  -2  DPI_REVERSE_ERR_ARG: null seq pointer, reverse not enabled/active,
 *      wrong API owner/mode; no state change.
 * Known session fault takes precedence over busy.
 *
 * dpi_bridge_reverse_poll_response(seq, result, resp):
 *   1  matching valid response ready; result/resp populated, pending cleared.
 *   0  still pending (no state change; caller may advance SV clock/IRQ/forward
 *      progress and poll again).
 *  -2  DPI_REVERSE_ERR_ARG: null output, no pending async request, wrong API
 *      mode, or caller passed wrong seq while session healthy; pending/seq/
 *      ring stay intact so the correct seq can still be polled.
 *  -1  DPI_REVERSE_ERR_FAULT: session sync/rsp fault, wrong-seq or malformed
 *      response popped from the ring, or late/stale poll on failed session;
 *      session sticky-failed, pending cleared where present, no mixing with a
 *      new transaction.
 *
 * dpi_bridge_reverse_status(): bitmask of DPI_REVERSE_STATUS_* below.
 *   ENABLED requires reverse capability, ACTIVE slot and healthy session;
 *   PENDING only while a healthy async request is in flight; FAULT when
 *   sync_flags BRIDGE_SYNC_FAILED or either rsp_fault is set.
 * dpi_bridge_reverse_abort(seq): caller-side timeout/cancel; requires current
 *   pending async seq; clears pending and marks session failed (returns 0).
 *   Wrong/missing seq/mode returns DPI_REVERSE_ERR_ARG without state change;
 *   already-failed session returns DPI_REVERSE_ERR_FAULT after clearing
 *   pending.  Late responses cannot match a new request.
 */
#define DPI_REVERSE_OK              0
#define DPI_REVERSE_BUSY            1
#define DPI_REVERSE_ERR_FAULT       (-1)
#define DPI_REVERSE_ERR_ARG         (-2)
#define DPI_REVERSE_STATUS_ENABLED   0x1
#define DPI_REVERSE_STATUS_PENDING   0x2
#define DPI_REVERSE_STATUS_FAULT     0x4
#define DPI_REVERSE_STATUS_BLOCKING  0x8
#define DPI_REVERSE_STATUS_ASYNC     0x10
int dpi_bridge_reverse_try_submit(unsigned long long addr, int size, int is_write,
                                  unsigned long long data,
                                  unsigned long long *seq_out);
int dpi_bridge_reverse_poll_response(unsigned long long seq,
                                     unsigned long long *result, int *resp);
int dpi_bridge_reverse_status(void);
int dpi_bridge_reverse_abort(unsigned long long seq);
/* Sprint 2 AXI-07/08 explicit MMIO opt-in (process-global, default off).
 * 0=success, -2=invalid argument. Only the generated PL011 UARTIBRD whitelist
 * is eligible; QEMU independently enforces axi-proxy.reverse-mmio and the
 * same whitelist. */
int dpi_bridge_reverse_set_mmio(int enable);

/*
 * Legacy polling API for 32-bit IDs. Larger IDs receive DECERR.
 * Use poll_txn/rsp_txn for long-running clients.
 * Pops one transaction from the device ring queue; returns 1 if a request
 * was available, 0 when idle.
 */
int  dpi_bridge_poll(int dev, int *seq, int *addr, int *size,
                     int *is_write, long long *wdata);

/*
 * Extended ABI v3 transaction API (64-bit addr, burst len/attrs, wstrb,
 * master_id, timestamp).  Returns 1 if a request was popped, 0 if idle.
 */
int  dpi_bridge_poll_txn(int dev, unsigned long long *seq, long long unsigned *addr,
                         int *size, int *len, int *is_write,
                         long long unsigned *wdata,
                         long long unsigned *wstrb,
                         int *attr, int *master_id,
                         long long unsigned *timestamp_ps);

/*
 * Publish response and wake the blocked QEMU vCPU (futex wake).
 * dpi_bridge_rsp() is the legacy single-beat wrapper for rsp_txn().
 */
void dpi_bridge_rsp(int dev, int seq, long long rdata, int resp);
void dpi_bridge_rsp_txn(int dev, unsigned long long seq, long long unsigned rdata, int resp);

/*
 * Bit-signal IO (ABI v3).  SV -> QEMU: set_signal(); QEMU -> SV:
 * get_signal() / get_signal_events().  set_signal accepts generic outputs 0..55. Input idx
 * (0..BRIDGE_MAX_SIGNALS-1).  Events count rising transitions (0->1).
 */
void     dpi_bridge_set_signal(int idx, int level);
int      dpi_bridge_get_signal(int idx);
unsigned dpi_bridge_get_signal_events(int idx);
/* Batched 64-line signal access (SV->QEMU levels; QEMU->SV levels). */
void     dpi_bridge_set_signal_mask(long long unsigned levels);
long long unsigned dpi_bridge_get_signal_mask(void);

/* SV IRQ for device N uses reserved signal line 56 + N. */
void dpi_bridge_set_irq(int dev, int level);
/* Explicit bridge signal index IRQ setter (AXI-19 multi-line IRQ). */
void dpi_bridge_set_irq_at(int idx, int level);
int dpi_bridge_get_sv_signal(int idx);
unsigned dpi_bridge_get_sv_signal_events(int idx);

/* Publish the simulator virtual time (picoseconds) into the bridge header. */
/* 0 advertise, 1 complete, 2 abort after DUT reset. */
void dpi_bridge_quantum_control(int finished);
int dpi_bridge_observe_tick(long long unsigned time_ps);
void dpi_bridge_set_sim_time(long long unsigned time_ps);

#ifdef __cplusplus
}
#endif

#endif /* DPI_BRIDGE_H */
