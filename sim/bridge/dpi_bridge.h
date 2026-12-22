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
/* Backdoor file load/dump into mapped shared RAM at offset @off. */
int      dpi_bridge_ram_load_file(const char *path, uint64_t off);
int      dpi_bridge_ram_dump_file(const char *path, uint64_t off, uint64_t len);

/* 1 = DUT reset done, start servicing requests. */
int  dpi_bridge_ready(int dev);
/* One synchronous SV producer, right-justified little-endian scalar beats.
 * 0/2/3 are AXI responses; a negative result is a transport failure. */
int dpi_bridge_reverse_enable(void);
int dpi_bridge_reverse(unsigned long long addr, int size, int write,
                       unsigned long long data, unsigned long long *result,
                       int timeout_ms);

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

/* Publish the simulator virtual time (picoseconds) into the bridge header. */
/* 0 advertise, 1 complete, 2 abort after DUT reset. */
void dpi_bridge_quantum_control(int finished);
int dpi_bridge_observe_tick(long long unsigned time_ps);
void dpi_bridge_set_sim_time(long long unsigned time_ps);

#ifdef __cplusplus
}
#endif

#endif /* DPI_BRIDGE_H */
