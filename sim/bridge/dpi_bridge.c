/*
 * dpi_bridge.c - simulator-side (SV/DPI) implementation of the QEMU <-> UVM
 *                shared-memory bridge.
 *
 * Compiled into simv (VCS) as a plain C file and called from SystemVerilog
 * through `import "DPI-C"`.  Also linked by sim/bridge/test_bridge.c so the
 * whole bridge can be exercised without a simulator.
 */
#include "dpi_bridge.h"
#include "bridge_abi.h"
#include "hdvsoc_address_map.h"

#include <errno.h>
#include <time.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <linux/futex.h>

static uint64_t epoch_ps;
static int epoch_valid, servicing, timing_trace;
static BridgeHeader *g_hdr;
static BridgeDev    *g_slot;
static void         *g_ram;
static size_t        g_ram_mapped;
static uint64_t      g_ram_map_base;
static uint64_t      g_ram_map_size;

static void ram_unmap_internal(void)
{
    if (g_ram && g_ram_mapped)
        munmap(g_ram, g_ram_mapped);
    g_ram = NULL;
    g_ram_mapped = 0;
    g_ram_map_base = 0;
    g_ram_map_size = 0;
}

/* Reverse API ownership and single outstanding async request (AXI-06).
 * ABI v3 slot 7 has no extra fields; this state is per simulator process. */
enum {
    REVERSE_MODE_NONE = 0,
    REVERSE_MODE_BLOCKING = 1,
    REVERSE_MODE_ASYNC = 2,
};
static int g_reverse_mode;
static int g_reverse_pending;
static int g_reverse_mmio_enabled;
static uint64_t g_reverse_pending_seq;

static BridgeDev *slot_of(int dev)
{
    if (!g_hdr || dev < 0 || dev >= BRIDGE_MAX_DEV) {
        return NULL;
    }
    /* The forward poller must never consume its own reverse requests. */
    if (dev == BRIDGE_REVERSE_DEV &&
        (__atomic_load_n(&g_hdr->caps, __ATOMIC_ACQUIRE) & BRIDGE_CAP_REVERSE)) {
        return NULL;
    }
    return &g_hdr->dev[dev];
}

int dpi_bridge_attach(const char *path, int dev)
{
    int fd;
    struct stat st;
    BridgeHeader *h;

    if (dev < 0 || dev >= BRIDGE_MAX_DEV) {
        return -1;
    }
    fd = open(path, O_RDWR | O_CREAT, 0666);
    if (fd < 0) {
        fprintf(stderr, "[dpi_bridge] open(%s) failed: %s\n",
                path, strerror(errno));
        return -2;
    }
    if (fstat(fd, &st) < 0) {
        close(fd);
        return -2;
    }
    if (st.st_size != (off_t)sizeof(BridgeHeader)) {
        if (ftruncate(fd, (off_t)sizeof(BridgeHeader)) < 0) {
            fprintf(stderr, "[dpi_bridge] ftruncate failed: %s\n",
                    strerror(errno));
            close(fd);
            return -3;
        }
        st.st_size = sizeof(BridgeHeader);
    }
    h = (BridgeHeader *)mmap(NULL, sizeof(BridgeHeader), PROT_READ | PROT_WRITE,
                             MAP_SHARED, fd, 0);
    close(fd);
    if (h == MAP_FAILED) {
        return -4;
    }

    /* The simulator side always starts first and initialises the bridge.
     * Reset everything so a stale shm file cannot leak old ring indices or
     * signal state into a new run.  Invalidating a previous RAM mapping too
     * prevents a re-attach from reusing a stale mapping for a new session. */
    ram_unmap_internal();
    memset(h, 0, sizeof(*h));
    h->magic = BRIDGE_MAGIC;
    h->version = BRIDGE_VERSION;
    h->struct_size = sizeof(BridgeHeader);
    h->n_dev = BRIDGE_MAX_DEV;
    h->caps = BRIDGE_CAP_TXN_RING | BRIDGE_CAP_SIGNALS |
              BRIDGE_CAP_TIME | BRIDGE_CAP_RAM |
              BRIDGE_CAP_MASTER_ATTRS;

    epoch_valid = servicing = 0;
    g_reverse_mode = REVERSE_MODE_NONE;
    g_reverse_pending = 0;
    g_reverse_pending_seq = 0;
    timing_trace = getenv("VCORE_TIMING_TRACE") != NULL;
    g_hdr = h;
    g_slot = &h->dev[dev];
    __atomic_store_n(&h->ready, 0, __ATOMIC_RELEASE);
    return 0;
}

void dpi_bridge_set_ram(uint64_t base, uint64_t size)
{
    if (!g_hdr) {
        return;
    }
    /* Mapping is bound to the declared base/length at map time; changing
     * either invalidates the old mapping (INC-05). */
    if (g_ram && (base != g_ram_map_base || size != g_ram_map_size))
        ram_unmap_internal();
    g_hdr->ram_base = base;
    g_hdr->ram_size = size;
}

int dpi_bridge_ram_map(const char *path)
{
    int fd;
    struct stat st;
    void *p;
    uint64_t want_base, want_size;

    /* A failed remap must not leave a previous mapping usable under the old
     * declaration. */
    ram_unmap_internal();
    if (!g_hdr || g_hdr->ram_size == 0) {
        return -1;
    }
    want_base = g_hdr->ram_base;
    want_size = g_hdr->ram_size;
    fd = open(path, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "[dpi_bridge] open(%s) failed: %s\n",
                path, strerror(errno));
        return -2;
    }
    if (fstat(fd, &st) < 0 || (uint64_t)st.st_size < want_size) {
        fprintf(stderr, "[dpi_bridge] %s too small: %lld < %llu\n",
                path, (long long)st.st_size, (unsigned long long)want_size);
        close(fd);
        return -3;
    }
    p = mmap(NULL, (size_t)want_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
        return -4;
    }
    g_ram = p;
    g_ram_mapped = (size_t)want_size;
    g_ram_map_base = want_base;
    g_ram_map_size = want_size;
    return 0;
}

void *dpi_bridge_ram_ptr(void)
{
    if (!g_ram || !g_hdr || g_hdr->ram_base != g_ram_map_base ||
        g_hdr->ram_size != g_ram_map_size || g_ram_map_size != g_ram_mapped)
        return NULL;
    return g_ram;
}

uint64_t dpi_bridge_ram_base(void)
{
    if (g_ram && g_hdr && g_hdr->ram_base == g_ram_map_base &&
        g_hdr->ram_size == g_ram_map_size)
        return g_ram_map_base;
    return g_hdr ? g_hdr->ram_base : 0;
}

uint64_t dpi_bridge_ram_size(void)
{
    if (g_ram && g_hdr && g_hdr->ram_base == g_ram_map_base &&
        g_hdr->ram_size == g_ram_map_size)
        return g_ram_map_size;
    return g_hdr ? g_hdr->ram_size : 0;
}

int dpi_bridge_ram_valid(uint64_t off, uint64_t len)
{
    /* Both the actual mapped length and the current declared session range
     * must agree; declaration changes invalidate the old mapping. */
    if (!g_ram || !g_hdr || g_ram_mapped == 0 ||
        g_hdr->ram_base != g_ram_map_base ||
        g_hdr->ram_size != g_ram_map_size ||
        g_ram_map_size != g_ram_mapped)
        return 0;
    if (off > g_ram_mapped || len > g_ram_mapped - off)
        return 0;
    return 1;
}

uint64_t dpi_bridge_ram_read64(uint64_t off)
{
    uint64_t v = 0;

    if (!dpi_bridge_ram_valid(off, 8)) {
        return 0;
    }
    memcpy(&v, (uint8_t *)g_ram + off, 8);
    return v;
}

void dpi_bridge_ram_write64(uint64_t off, uint64_t data, uint64_t strb)
{
    int i;

    if (!dpi_bridge_ram_valid(off, 8)) {
        return;
    }
    for (i = 0; i < 8; i++) {
        if ((strb >> i) & 1) {
            ((uint8_t *)g_ram)[off + i] = (uint8_t)(data >> (8 * i));
        }
    }
}

uint32_t dpi_bridge_ram_read32(uint64_t off)
{
    uint32_t v = 0;

    if (!dpi_bridge_ram_valid(off, 4)) {
        return 0;
    }
    memcpy(&v, (uint8_t *)g_ram + off, 4);
    return v;
}

void dpi_bridge_ram_write32(uint64_t off, uint32_t data, uint32_t strb)
{
    int i;

    if (!dpi_bridge_ram_valid(off, 4)) {
        return;
    }
    for (i = 0; i < 4; i++) {
        if ((strb >> i) & 1) {
            ((uint8_t *)g_ram)[off + i] = (uint8_t)(data >> (8 * i));
        }
    }
}

int dpi_bridge_ram_read_byte(uint64_t off)
{
    if (!dpi_bridge_ram_valid(off, 1)) {
        return -1;
    }
    return (int)((uint8_t *)g_ram)[off];
}

int dpi_bridge_ram_write_byte(uint64_t off, unsigned data)
{
    if (!dpi_bridge_ram_valid(off, 1)) {
        return -1;
    }
    ((uint8_t *)g_ram)[off] = (uint8_t)(data & 0xffu);
    return 0;
}

int dpi_bridge_ram_load_file(const char *path, uint64_t off)
{
    int fd;
    struct stat st;
    uint64_t size, done = 0;

    if (!g_ram || !g_hdr || !path) {
        return -1;
    }
    fd = open(path, O_RDONLY);
    if (fd < 0) {
        return -2;
    }
    if (fstat(fd, &st) < 0) {
        close(fd);
        return -3;
    }
    size = (uint64_t)st.st_size;
    if (off > g_hdr->ram_size || size > g_hdr->ram_size - off) {
        close(fd);
        return -4;
    }
    while (done < size) {
        ssize_t n = read(fd, (uint8_t *)g_ram + off + done, (size_t)(size - done));
        if (n <= 0) {
            close(fd);
            return -5;
        }
        done += (uint64_t)n;
    }
    close(fd);
    return 0;
}

int dpi_bridge_ram_dump_file(const char *path, uint64_t off, uint64_t len)
{
    int fd;
    uint64_t done = 0;

    if (!g_ram || !g_hdr || !path) {
        return -1;
    }
    if (!dpi_bridge_ram_valid(off, len)) {
        return -2;
    }
    fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0666);
    if (fd < 0) {
        return -3;
    }
    while (done < len) {
        ssize_t n = write(fd, (uint8_t *)g_ram + off + done, (size_t)(len - done));
        if (n <= 0) {
            close(fd);
            return -4;
        }
        done += (uint64_t)n;
    }
    close(fd);
    return 0;
}

int dpi_bridge_reverse_enable(void)
{
    if (!g_hdr || g_hdr->ready || g_slot != &g_hdr->dev[0]) return -1;
    BridgeDev *d = &g_hdr->dev[BRIDGE_REVERSE_DEV];
    uint32_t expected = 0;
    if (d->last_seq || d->rsp_fault || d->req_head || d->req_tail ||
        d->rsp_head || d->rsp_tail ||
        !__atomic_compare_exchange_n(&d->client_active, &expected, BRIDGE_REVERSE_OFFER,
                                     0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return -1;
    __atomic_fetch_or(&g_hdr->caps, BRIDGE_CAP_REVERSE, __ATOMIC_RELEASE);
    return 0;
}

static int64_t reverse_now_ns(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
}

static int reverse_args_valid(unsigned long long addr, int size, int write)
{
    if ((size != 1 && size != 2 && size != 4 && size != 8) ||
        (addr & (unsigned long long)(size - 1)) ||
        (write != 0 && write != 1)) {
        return 0;
    }
    /* Reject address/size wrap at the top of the 64-bit space. */
    if (addr > UINT64_MAX - (unsigned long long)(size - 1)) return 0;
    return 1;
}

/* First-round async reverse address policy (AXI-02): system-physical
 * guest RAM only; reject proxy re-entry (any overlap), cross-range/size
 * overflow and unlisted MMIO/GIC/secure addresses locally as DECERR. */
static int reverse_async_policy_valid(unsigned long long addr, int size,
                                       int is_write)
{
    if (!reverse_args_valid(addr, size, is_write)) return 0;
    /* Single-source policy generated from platform/address-map.json. */
    if (hdvsoc_reverse_async_policy_allowed((uint64_t)addr, (uint32_t)size)) return 1;
    return hdvsoc_reverse_mmio_policy_allowed((uint64_t)addr, (uint32_t)size,
                                              is_write, g_reverse_mmio_enabled);
}

static void reverse_fault(BridgeDev *d, unsigned long long seq,
                          unsigned long long addr)
{
    fprintf(stderr, "[dpi_bridge] reverse transport failed seq=%llu addr=0x%llx\n",
            seq, addr);
    __atomic_store_n(&d->rsp_fault, 1u, __ATOMIC_RELEASE);
    __atomic_store_n(&g_hdr->dev[0].rsp_fault, 1u, __ATOMIC_RELEASE);
    __atomic_fetch_or(&g_hdr->sync_flags, BRIDGE_SYNC_FAILED, __ATOMIC_RELEASE);
    g_reverse_pending = 0;
}

/* Single session-health predicate shared by status/submit/poll/blocking.
 * bridge_client publishes BRIDGE_SYNC_FAILED and rsp_fault separately, so a
 * healthy session requires ALL failure indicators clear with acquire loads. */
static int reverse_session_faulted(void)
{
    if (!g_hdr) return 1;
    if (__atomic_load_n(&g_hdr->sync_flags, __ATOMIC_ACQUIRE) & BRIDGE_SYNC_FAILED)
        return 1;
    if (__atomic_load_n(&g_hdr->dev[BRIDGE_REVERSE_DEV].rsp_fault, __ATOMIC_ACQUIRE))
        return 1;
    if (__atomic_load_n(&g_hdr->dev[0].rsp_fault, __ATOMIC_ACQUIRE))
        return 1;
    return 0;
}

static int reverse_session_ok(void)
{
    if (!g_hdr ||
        !(__atomic_load_n(&g_hdr->caps, __ATOMIC_ACQUIRE) & BRIDGE_CAP_REVERSE)) {
        return 0;
    }
    if (__atomic_load_n(&g_hdr->dev[BRIDGE_REVERSE_DEV].client_active,
                         __ATOMIC_ACQUIRE) != BRIDGE_REVERSE_ACTIVE) {
        return 0;
    }
    return !reverse_session_faulted();
}

int dpi_bridge_reverse_try_submit(unsigned long long addr, int size, int is_write,
                                  unsigned long long data,
                                  unsigned long long *seq_out)
{
    BridgeDev *d;
    BridgeTxn t;

    if (!seq_out) return DPI_REVERSE_ERR_ARG;
    *seq_out = 0;
    if (!g_hdr ||
        !(__atomic_load_n(&g_hdr->caps, __ATOMIC_ACQUIRE) & BRIDGE_CAP_REVERSE)) {
        return DPI_REVERSE_ERR_ARG;
    }
    /* Known session fault takes precedence over busy. */
    if (reverse_session_faulted()) return DPI_REVERSE_ERR_FAULT;
    if (!reverse_session_ok()) return DPI_REVERSE_ERR_ARG;
    if (g_reverse_mode == REVERSE_MODE_BLOCKING) return DPI_REVERSE_ERR_ARG;
    if (g_reverse_pending) return DPI_REVERSE_BUSY; /* no seq/ring change */
    if (!reverse_async_policy_valid(addr, size, is_write)) {
        return AXI_RESP_DECERR;
    }
    d = &g_hdr->dev[BRIDGE_REVERSE_DEV];
    g_reverse_mode = REVERSE_MODE_ASYNC;
    if (d->last_seq == UINT64_MAX) {
        reverse_fault(d, UINT64_MAX, addr);
        return DPI_REVERSE_ERR_FAULT;
    }
    memset(&t, 0, sizeof(t));
    t.seq = ++d->last_seq;
    t.addr = addr;
    t.len = 1;
    t.size = size;
    t.flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
    t.wdata = data;
    t.wstrb = is_write ? (1u << size) - 1 : 0;
    if (bridge_dev_req_push(d, &t)) {
        reverse_fault(d, t.seq, addr);
        return DPI_REVERSE_ERR_FAULT;
    }
    g_reverse_pending = 1;
    g_reverse_pending_seq = t.seq;
    *seq_out = t.seq;
    return DPI_REVERSE_OK;
}

int dpi_bridge_reverse_poll_response(unsigned long long seq,
                                     unsigned long long *result, int *resp)
{
    BridgeDev *d;
    BridgeRsp r;

    if (!result || !resp) return DPI_REVERSE_ERR_ARG;
    *result = 0;
    *resp = 0;
    if (!g_hdr || g_reverse_mode != REVERSE_MODE_ASYNC)
        return DPI_REVERSE_ERR_ARG;
    /* A known session fault takes precedence over pending/seq checks. */
    if (reverse_session_faulted()) {
        g_reverse_pending = 0;
        return DPI_REVERSE_ERR_FAULT;
    }
    if (!g_reverse_pending) return DPI_REVERSE_ERR_ARG;
    if (seq != g_reverse_pending_seq) return DPI_REVERSE_ERR_ARG;
    d = &g_hdr->dev[BRIDGE_REVERSE_DEV];
    if (!bridge_dev_rsp_pop(d, &r)) return 0;
    if (r.seq != seq || (r.resp != AXI_RESP_OKAY &&
        r.resp != AXI_RESP_DECERR && r.resp != AXI_RESP_SLVERR)) {
        reverse_fault(d, seq, 0);
        return DPI_REVERSE_ERR_FAULT;
    }
    *result = r.rdata;
    *resp = (int)r.resp;
    g_reverse_pending = 0;
    return 1;
}

int dpi_bridge_reverse_set_mmio(int enable)
{
    if (enable != 0 && enable != 1) return DPI_REVERSE_ERR_ARG;
    g_reverse_mmio_enabled = enable;
    return DPI_REVERSE_OK;
}

int dpi_bridge_reverse_status(void)
{
    int status = 0;
    if (!g_hdr) return 0;
    if (reverse_session_ok()) status |= DPI_REVERSE_STATUS_ENABLED;
    if (reverse_session_faulted()) {
        status |= DPI_REVERSE_STATUS_FAULT;
    } else if (g_reverse_pending) {
        status |= DPI_REVERSE_STATUS_PENDING;
    }
    if (g_reverse_mode == REVERSE_MODE_BLOCKING) status |= DPI_REVERSE_STATUS_BLOCKING;
    if (g_reverse_mode == REVERSE_MODE_ASYNC) status |= DPI_REVERSE_STATUS_ASYNC;
    return status;
}

int dpi_bridge_reverse_abort(unsigned long long seq)
{
    BridgeDev *d;
    if (!g_hdr || g_reverse_mode != REVERSE_MODE_ASYNC ||
        !g_reverse_pending || seq != g_reverse_pending_seq) {
        return DPI_REVERSE_ERR_ARG;
    }
    if (reverse_session_faulted()) {
        g_reverse_pending = 0;
        return DPI_REVERSE_ERR_FAULT;
    }
    d = &g_hdr->dev[BRIDGE_REVERSE_DEV];
    reverse_fault(d, seq, 0);
    return 0;
}

int dpi_bridge_reverse(unsigned long long addr, int size, int write,
                       unsigned long long data, unsigned long long *result,
                       int timeout_ms)
{
    if (!result) return DPI_REVERSE_ERR_ARG;
    *result = 0;
    if (!g_hdr || timeout_ms < 1 || timeout_ms > 60000 ||
        !(__atomic_load_n(&g_hdr->caps, __ATOMIC_ACQUIRE) & BRIDGE_CAP_REVERSE)) return DPI_REVERSE_ERR_ARG;
    if (reverse_session_faulted()) return DPI_REVERSE_ERR_FAULT;
    if (g_reverse_mode == REVERSE_MODE_ASYNC) return DPI_REVERSE_ERR_ARG;
    if (!reverse_session_ok()) return DPI_REVERSE_ERR_ARG;
    if (!reverse_args_valid(addr, size, write)) return AXI_RESP_DECERR;
    g_reverse_mode = REVERSE_MODE_BLOCKING;
    BridgeDev *d = &g_hdr->dev[BRIDGE_REVERSE_DEV];
    BridgeTxn t;
    BridgeRsp r;
    int64_t end = reverse_now_ns() + (int64_t)timeout_ms * 1000000;
    memset(&t, 0, sizeof(t));
    if (d->last_seq == UINT64_MAX) goto fault;
    t.seq = ++d->last_seq;
    t.addr = addr;
    t.len = 1;
    t.size = size;
    t.flags = write ? BRIDGE_TXN_F_WRITE : 0;
    t.wdata = data;
    t.wstrb = write ? (1u << size) - 1 : 0;
    if (bridge_dev_req_push(d, &t)) goto fault;
    for (;;) {
        if (reverse_session_faulted()) goto fault;
        if (bridge_dev_rsp_pop(d, &r)) {
            if (r.seq != t.seq || (r.resp != AXI_RESP_OKAY &&
                r.resp != AXI_RESP_DECERR && r.resp != AXI_RESP_SLVERR)) goto fault;
            *result = r.rdata;
            return (int)r.resp;
        }
        if (reverse_now_ns() >= end) break;
        usleep(20);
    }
fault:
    reverse_fault(d, t.seq, addr);
    return DPI_REVERSE_ERR_FAULT;
}

int dpi_bridge_ready(int dev)
{
    BridgeDev *d = slot_of(dev);

    if (!d) {
        return -1;
    }
    __atomic_store_n(&g_hdr->ready, 1, __ATOMIC_RELEASE);
    return 0;
}

int dpi_bridge_poll_txn(int dev, unsigned long long *seq, long long unsigned *addr,
                        int *size, int *len, int *is_write,
                        long long unsigned *wdata,
                        long long unsigned *wstrb,
                        int *attr, int *master_id,
                        long long unsigned *timestamp_ps)
{
    BridgeDev *d = slot_of(dev);
    BridgeTxn t;

    if (!d || __atomic_load_n(&d->rsp_fault, __ATOMIC_ACQUIRE)) {
        return 0;
    }
    do {
        if (!bridge_dev_req_pop(d, &t)) {
            return 0;
        }
    } while (t.seq && t.seq <= __atomic_load_n(&d->cancel_through, __ATOMIC_ACQUIRE));
    if (!dev) servicing = 1;
    /* Single synchronous vCPU is blocked until this request completes. */
    if (timing_trace && !dev && t.addr == 0x50 && (t.flags & BRIDGE_TXN_F_WRITE)) {
        printf("TIMING_CPU id=%llu ns=%llu\n", (unsigned long long)t.wdata,
               (unsigned long long)__atomic_load_n(&g_hdr->qemu_time_ns, __ATOMIC_ACQUIRE));
    }
    if (seq)          *seq = t.seq;
    if (addr)         *addr = (long long unsigned)t.addr;
    if (size)         *size = (int)t.size;
    if (len)          *len = (int)t.len;
    if (is_write)     *is_write = (t.flags & BRIDGE_TXN_F_WRITE) ? 1 : 0;
    if (wdata)        *wdata = (long long unsigned)t.wdata;
    if (wstrb)        *wstrb = (long long unsigned)t.wstrb;
    if (attr)         *attr = (int)t.attr;
    if (master_id)    *master_id = (int)t.master_id;
    if (timestamp_ps) *timestamp_ps = (long long unsigned)t.timestamp_ps;
    return 1;
}

int dpi_bridge_poll(int dev, int *seq, int *addr, int *size,
                    int *is_write, long long *wdata)
{
    long long unsigned id = 0, a = 0, wd = 0;
    int wr = 0;

    if (!dpi_bridge_poll_txn(dev, &id, &a, size, NULL, &wr, &wd,
                             NULL, NULL, NULL, NULL)) {
        return 0;
    }
    if (id > UINT32_MAX) {
        dpi_bridge_rsp_txn(dev, id, 0, AXI_RESP_DECERR);
        return 0;
    }
    if (seq)      *seq = (int)id;
    if (addr)     *addr = (int)a;
    if (is_write) *is_write = wr;
    if (wdata)    *wdata = (long long)wd;
    return 1;
}

void dpi_bridge_rsp_txn(int dev, unsigned long long seq, long long unsigned rdata, int resp)
{
    BridgeDev *d = slot_of(dev);
    BridgeRsp r;

    if (!d) {
        return;
    }
    if (!dev) servicing = 0;
    memset(&r, 0, sizeof(r));
    r.seq = seq;
    r.resp = (uint32_t)resp;
    r.rdata = (uint64_t)rdata;
    r.timestamp_ps = __atomic_load_n(&g_hdr->sv_time_ps, __ATOMIC_ACQUIRE);
    /* A stop can race the last push. Retire known cancellations before they
     * consume credit, and allow a live dispatcher to drain a full ring. A
     * permanently stalled peer must not block the simulator indefinitely. */
    for (unsigned retry = 0; ; ++retry) {
        if ((seq && seq <= __atomic_load_n(&d->cancel_through, __ATOMIC_ACQUIRE)) ||
            __atomic_load_n(&d->rsp_fault, __ATOMIC_ACQUIRE)) {
            return;
        }
        if (bridge_dev_rsp_push(d, &r) == 0) {
            break;
        }
        if (retry == 1000) {
            fprintf(stderr, "[dpi_bridge] stalled response ring dev=%d seq=%llu; "
                    "slot failed, reattach required\n", dev, seq);
            __atomic_store_n(&d->rsp_fault, 1u, __ATOMIC_RELEASE);
            break;
        }
        usleep(1000);
    }
    __atomic_add_fetch(&d->rsp_wake, 1u, __ATOMIC_RELEASE);
    syscall(SYS_futex, (uint32_t *)&d->rsp_wake, FUTEX_WAKE, 1, NULL, NULL, 0);
}

void dpi_bridge_rsp(int dev, int seq, long long rdata, int resp)
{
    dpi_bridge_rsp_txn(dev, (uint32_t)seq, (long long unsigned)rdata, resp);
}

void dpi_bridge_set_signal(int idx, int level)
{
    uint64_t mask;
    uint64_t old;
    int changed;

    if (!g_hdr || idx < 0 || idx >= BRIDGE_IRQ_BASE) {
        /* bits 56..63 are reserved for per-device IRQ lines (set_irq API) */
        return;
    }
    mask = 1ULL << idx;
    if (level) {
        old = __atomic_fetch_or(&g_hdr->signals.sv_to_qemu_level, mask,
                                __ATOMIC_ACQ_REL);
        changed = !(old & mask);
        if (changed) {
            __atomic_fetch_add(&g_hdr->signals.sv_to_qemu_events[idx], 1u,
                               __ATOMIC_RELEASE);
        }
    } else {
        old = __atomic_fetch_and(&g_hdr->signals.sv_to_qemu_level, ~mask,
                                 __ATOMIC_ACQ_REL);
        changed = (old & mask) ? 1 : 0;
    }
    if (changed) {
        __atomic_fetch_add(&g_hdr->signals.sv_to_qemu_seq, 1u,
                           __ATOMIC_RELEASE);
    }
}

void dpi_bridge_set_signal_mask(long long unsigned levels)
{
    uint64_t want = (uint64_t)levels & BRIDGE_GENERIC_SIGNAL_MASK;
    uint64_t old, newv, diff;

    if (!g_hdr) {
        return;
    }
    old = __atomic_load_n(&g_hdr->signals.sv_to_qemu_level, __ATOMIC_ACQUIRE);
    for (;;) {
        newv = (old & ~BRIDGE_GENERIC_SIGNAL_MASK) | want;
        if (__atomic_compare_exchange_n(&g_hdr->signals.sv_to_qemu_level,
                                        &old, newv, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            break;
        }
    }
    diff = (old ^ newv) & BRIDGE_GENERIC_SIGNAL_MASK;
    if (diff == 0) {
        return;
    }
    while (diff) {
        int idx = __builtin_ctzll(diff);
        if (newv & (1ULL << idx)) {
            __atomic_fetch_add(&g_hdr->signals.sv_to_qemu_events[idx], 1u,
                               __ATOMIC_RELEASE);
        }
        diff &= diff - 1;
    }
    __atomic_fetch_add(&g_hdr->signals.sv_to_qemu_seq, 1u, __ATOMIC_RELEASE);
}

long long unsigned dpi_bridge_get_signal_mask(void)
{
    if (!g_hdr) {
        return 0;
    }
    return (long long unsigned)__atomic_load_n(
                &g_hdr->signals.qemu_to_sv_level, __ATOMIC_ACQUIRE);
}

void dpi_bridge_set_irq_at(int idx, int level)
{
    uint64_t mask, old;

    if (!g_hdr || idx < 0 || idx >= BRIDGE_MAX_SIGNALS) {
        return;
    }
    mask = 1ULL << idx;
    if (level) {
        old = __atomic_fetch_or(&g_hdr->signals.sv_to_qemu_level, mask,
                                __ATOMIC_ACQ_REL);
        if (!(old & mask)) {
            __atomic_fetch_add(&g_hdr->signals.sv_to_qemu_events[idx], 1u,
                               __ATOMIC_RELEASE);
        }
    } else {
        old = __atomic_fetch_and(&g_hdr->signals.sv_to_qemu_level, ~mask,
                                 __ATOMIC_ACQ_REL);
    }
    if ((!!(old & mask)) != (!!level)) {
        __atomic_fetch_add(&g_hdr->signals.sv_to_qemu_seq, 1u,
                           __ATOMIC_RELEASE);
    }
}

void dpi_bridge_set_irq(int dev, int level)
{
    if (!g_hdr || dev < 0 || dev >= BRIDGE_MAX_DEV) {
        return;
    }
    dpi_bridge_set_irq_at(BRIDGE_IRQ_BASE + dev, level);
}

int dpi_bridge_get_sv_signal(int idx)
{
    if (!g_hdr || idx < 0 || idx >= BRIDGE_MAX_SIGNALS) {
        return 0;
    }
    return (int)((__atomic_load_n(&g_hdr->signals.sv_to_qemu_level,
                                  __ATOMIC_ACQUIRE) >> idx) & 1ULL);
}

unsigned dpi_bridge_get_sv_signal_events(int idx)
{
    if (!g_hdr || idx < 0 || idx >= BRIDGE_MAX_SIGNALS) {
        return 0;
    }
    return (unsigned)__atomic_load_n(&g_hdr->signals.sv_to_qemu_events[idx],
                                     __ATOMIC_ACQUIRE);
}

int dpi_bridge_get_signal(int idx)
{
    if (!g_hdr || idx < 0 || idx >= BRIDGE_MAX_SIGNALS) {
        return 0;
    }
    return (int)((__atomic_load_n(&g_hdr->signals.qemu_to_sv_level,
                                  __ATOMIC_ACQUIRE) >> idx) & 1ULL);
}

unsigned dpi_bridge_get_signal_events(int idx)
{
    if (!g_hdr || idx < 0 || idx >= BRIDGE_MAX_SIGNALS) {
        return 0;
    }
    return (unsigned)__atomic_load_n(&g_hdr->signals.qemu_to_sv_events[idx],
                                     __ATOMIC_ACQUIRE);
}

/* A peer without a running clock process must never advertise this. */
static int quantum_error(const char *why);

void dpi_bridge_quantum_control(int finished)
{
    if (!g_hdr) return;
    if (!finished) {
        __atomic_fetch_or(&g_hdr->caps, BRIDGE_CAP_QUANTUM, __ATOMIC_RELEASE);
    } else if (__atomic_load_n(&g_hdr->sync_flags, __ATOMIC_ACQUIRE)
               & BRIDGE_SYNC_QUANTUM) {
        if (finished == 2) {
            quantum_error("DUT reset requires fresh session");
            return;
        }
        __atomic_fetch_or(&g_hdr->sync_flags, BRIDGE_SYNC_DONE, __ATOMIC_RELEASE);
    }
}

static int quantum_error(const char *why)
{
    BridgeDev *d = &g_hdr->dev[0];
    fprintf(stderr, "[dpi_bridge] quantum: %s\n", why);
    __atomic_fetch_or(&g_hdr->sync_flags, BRIDGE_SYNC_FAILED, __ATOMIC_RELEASE);
    __atomic_store_n(&d->rsp_fault, 1u, __ATOMIC_RELEASE);
    __atomic_add_fetch(&d->rsp_wake, 1u, __ATOMIC_RELEASE);
    syscall(SYS_futex, (uint32_t *)&d->rsp_wake, FUTEX_WAKE, 1, NULL, NULL, 0);
    return -1;
}

int dpi_bridge_observe_tick(long long unsigned time_ps)
{
    if (!g_hdr) return 0;
    uint32_t flags = __atomic_load_n(&g_hdr->sync_flags, __ATOMIC_ACQUIRE);
    if (!(flags & BRIDGE_SYNC_QUANTUM)) {
        if (flags & BRIDGE_SYNC_OBSERVE) dpi_bridge_set_sim_time(time_ps);
        return 0;
    }
    if (!epoch_valid) {
        epoch_ps = time_ps;
        epoch_valid = 1;
    }
    uint64_t q = g_hdr->sync_quantum_ns;
    if (q < BRIDGE_QUANTUM_MIN_NS || q > BRIDGE_QUANTUM_MAX_NS ||
        time_ps < epoch_ps) return quantum_error("invalid window or time");
    uint64_t sv = (time_ps - epoch_ps) / 1000;
    dpi_bridge_set_sim_time(time_ps - epoch_ps);
    BridgeDev *d = &g_hdr->dev[0];
    struct timespec start, now;
    int waiting = 0;
    for (;;) {
        flags = __atomic_load_n(&g_hdr->sync_flags, __ATOMIC_ACQUIRE);
        if (flags & BRIDGE_SYNC_FAILED) return quantum_error("peer failed");
        if (flags & BRIDGE_SYNC_DONE) return 0;
        uint64_t cpu = __atomic_load_n(&g_hdr->qemu_time_ns, __ATOMIC_ACQUIRE);
        uint64_t lead = sv > cpu ? sv - cpu : 0;
        if (lead > q) return quantum_error("MMIO exceeded time budget");
        if (lead > __atomic_load_n(&g_hdr->sv_lead_ns, __ATOMIC_RELAXED))
            __atomic_store_n(&g_hdr->sv_lead_ns, (uint32_t)lead, __ATOMIC_RELEASE);
        /* Reserve half the window for a synchronous request. Blocking
         * the SV kernel while its CPU waits for B/R would deadlock. */
        if (lead < q / 2 || servicing ||
            __atomic_load_n(&d->req_tail, __ATOMIC_ACQUIRE) != d->req_head)
            return 0;
        clock_gettime(CLOCK_MONOTONIC, &now);
        if (!waiting) {
            start = now;
            waiting = 1;
        } else if (now.tv_sec - start.tv_sec > 10 ||
                   (now.tv_sec - start.tv_sec == 10 && now.tv_nsec >= start.tv_nsec)) {
            return quantum_error("CPU progress timeout");
        }
        usleep(20);
    }
}

void dpi_bridge_set_sim_time(long long unsigned time_ps)
{
    if (!g_hdr) {
        return;
    }
    __atomic_store_n(&g_hdr->sv_time_ps, (uint64_t)time_ps,
                     __ATOMIC_RELEASE);
}
