/*
 * bridge_abi.h - shared-memory ABI between QEMU (axi-proxy device) and the
 *                UVM/SystemVerilog side (simv, via dpi_bridge.c).
 *
 * ABI v3 (pure shared memory + DPI-C, no SystemC/TLM):
 *   - transaction rings per device: multiple outstanding requests/responses,
 *     64-bit address, burst length/attributes, byte enables, master id,
 *     timestamp (remote-port inspired, but kept flat/simple for DPI-C);
 *   - global bit-signal matrix (64 lines each direction): level bitmaps plus
 *     rising-edge event counters (solves short interrupt pulses);
 *   - basic time-sync metadata (sv_time_ps / qemu_time_ns / quantum).
 *
 * Both processes mmap the same file (default /dev/shm/uvm_bridge) with
 * MAP_SHARED.  Bulk shared RAM uses a separate mapping. With CAP_REVERSE,
 * slot 7 transports scalar SV-initiated accesses to QEMU system memory.
 *
 * Layout is fixed (no implicit padding) and version-checked at attach time.
 */
#ifndef BRIDGE_ABI_H
#define BRIDGE_ABI_H

#include <stdint.h>
#include <string.h>

#define BRIDGE_MAGIC    0x55564D42u   /* 'UVMB' */
#define BRIDGE_VERSION  3u
#define BRIDGE_MAX_DEV  8
#define BRIDGE_MAX_SIGNALS 64
/* SV->QEMU signal lines 56..63 are reserved for per-device irq lines
 * (dev0 -> 56, ..., dev7 -> 63); bits 0..55 are generic signals. */
#define BRIDGE_IRQ_BASE 56
/* generic signal mask (bits 0..55) and reserved IRQ-line mask (bits 56..63) */
#define BRIDGE_GENERIC_SIGNAL_MASK ((1ULL << BRIDGE_IRQ_BASE) - 1ULL)
#define BRIDGE_IRQ_MASK (~BRIDGE_GENERIC_SIGNAL_MASK)

/* Transaction/response ring depths (must be power of two). */
#define BRIDGE_TXN_QDEPTH  16u
#define BRIDGE_RSP_QDEPTH  16u
#define BRIDGE_TXN_QMASK   (BRIDGE_TXN_QDEPTH - 1u)
#define BRIDGE_RSP_QMASK   (BRIDGE_RSP_QDEPTH - 1u)

/* AXI RRESP/BRESP encoding */
enum {
    AXI_RESP_OKAY   = 0,
    AXI_RESP_EXOKAY = 1,
    AXI_RESP_SLVERR = 2,
    AXI_RESP_DECERR = 3,
};

/* Header capability bits */
enum {
    BRIDGE_CAP_TXN_RING   = 1u << 0,
    BRIDGE_CAP_SIGNALS    = 1u << 1,
    BRIDGE_CAP_TIME       = 1u << 2,
    BRIDGE_CAP_RAM        = 1u << 3,
    /* master_id carries requester_id and attr carries QEMU MemTxAttrs bits */
    BRIDGE_CAP_MASTER_ATTRS = 1u << 4,
    BRIDGE_CAP_REVERSE = 1u << 6, /* slot 7 runs SV -> QEMU */
    BRIDGE_CAP_QUANTUM = 1u << 5, /* opt-in by a clocked SV harness */
};

/* Slot ownership. 0 free, 1 forward client, 2/3 reverse handshake. */
#define BRIDGE_REVERSE_DEV (BRIDGE_MAX_DEV - 1)
#define BRIDGE_REVERSE_OFFER 2u
#define BRIDGE_REVERSE_ACTIVE 3u

/* BridgeTxn.flags */
enum {
    BRIDGE_TXN_F_WRITE  = 1u << 0,
    BRIDGE_TXN_F_POSTED = 1u << 1,
};

/*
 * BridgeTxn.master_id / .attr layout (ABI v2.1 semantic extension, layout
 * unchanged from v2; BRIDGE_CAP_MASTER_ATTRS advertises it):
 *   master_id[15:0] : requester_id (QEMU MemTxAttrs.requester_id, e.g. PCI
 *                     bus/device/function ID or platform master ID; 0 if
 *                     unspecified).  Upper bits reserved for future
 *                     StreamID / wider master IDs.
 *   attr            : packed QEMU MemTxAttrs, used by future TZC400/IOMMU:
 *                     [0]     secure (AXI AxPROT[1] = ~secure)
 *                     [1]     user (1=unprivileged; AXI AxPROT[0] privileged =
 *                             ~user)
 *                     [2]     memory (normal memory vs device)
 *                     [3]     debug
 *                     [4]     address_type (PCI ATS/translated)
 *                     [5]     unspecified
 *                     [7:6]   space (ArmSecuritySpace, 2 bits)
 *                     [15:8]  pid (PCI PASID, 8 bits)
 *                     [31:16] reserved
 */
#define BRIDGE_MASTER_ID_MASK      0xffffu
#define BRIDGE_ATTR_SECURE         (1u << 0)
#define BRIDGE_ATTR_USER           (1u << 1)
#define BRIDGE_ATTR_MEMORY         (1u << 2)
#define BRIDGE_ATTR_DEBUG          (1u << 3)
#define BRIDGE_ATTR_ADDR_TYPE      (1u << 4)
#define BRIDGE_ATTR_UNSPECIFIED    (1u << 5)
#define BRIDGE_ATTR_SPACE_SHIFT    6u
#define BRIDGE_ATTR_SPACE_MASK     (3u << BRIDGE_ATTR_SPACE_SHIFT)
#define BRIDGE_ATTR_PID_SHIFT      8u
#define BRIDGE_ATTR_PID_MASK       (0xffu << BRIDGE_ATTR_PID_SHIFT)

static inline uint32_t bridge_attr_pack(unsigned secure, unsigned space,
                                        unsigned user, unsigned memory,
                                        unsigned debug, unsigned pid,
                                        unsigned address_type,
                                        unsigned unspecified)
{
    return ((secure & 1u) ? BRIDGE_ATTR_SECURE : 0u) |
           (((space & 3u) << BRIDGE_ATTR_SPACE_SHIFT) &
            BRIDGE_ATTR_SPACE_MASK) |
           ((user & 1u) ? BRIDGE_ATTR_USER : 0u) |
           ((memory & 1u) ? BRIDGE_ATTR_MEMORY : 0u) |
           ((debug & 1u) ? BRIDGE_ATTR_DEBUG : 0u) |
           (((pid & 0xffu) << BRIDGE_ATTR_PID_SHIFT) &
            BRIDGE_ATTR_PID_MASK) |
           ((address_type & 1u) ? BRIDGE_ATTR_ADDR_TYPE : 0u) |
           ((unspecified & 1u) ? BRIDGE_ATTR_UNSPECIFIED : 0u);
}

/*
 * One transaction request (QEMU -> SV), 64 bytes.
 * seq: nonzero per-slot identity, independent of ring cursors and client lifetime.
 *   size: bytes per beat (1/2/4/8), len: number of beats (currently 1)
 *   addr: 64-bit address (device-relative offset in the current axi-proxy)
 *   wstrb: byte enables within the 8-byte lane (bit i = byte i)
 *   master_id: requester_id (low 16 bits) + reserved future StreamID bits
 *   attr: packed QEMU MemTxAttrs (see layout above)
 *   timestamp_ps: optional virtual timestamp (0 if unknown)
 */
typedef struct BridgeTxn {
    uint64_t seq;
    uint32_t flags;
    uint32_t size;
    uint32_t len;
    uint32_t attr;          /* packed MemTxAttrs, see BRIDGE_ATTR_* */
    uint32_t master_id;     /* requester_id[15:0] + reserved upper bits */
    uint32_t reserved;
    uint64_t addr;
    uint64_t wdata;
    uint64_t wstrb;
    uint64_t timestamp_ps;
} BridgeTxn;

/* One transaction response (SV -> QEMU), 32 bytes. */
typedef struct BridgeRsp {
    uint64_t seq;
    uint32_t resp;
    uint32_t reserved;
    uint64_t rdata;
    uint64_t timestamp_ps;
} BridgeRsp;

/*
 * Per-device transaction queues (SPSC):
 *   req_q: QEMU producer -> SV consumer
 *   rsp_q: SV producer   -> QEMU consumer
 * Ring indices are free-running uint32 counters; slot = index & mask.
 * rsp_wake is a futex word bumped by SV after pushing a response.
 */
typedef struct BridgeDev {
    volatile uint32_t req_head;     /* consumer index (SV) */
    volatile uint32_t req_tail;     /* producer index (QEMU) */
    volatile uint32_t rsp_head;     /* consumer index (QEMU) */
    volatile uint32_t rsp_tail;     /* producer index (SV) */
    volatile uint32_t rsp_wake;     /* futex wake counter (SV bumps) */
    uint32_t client_active;         /* forward owner or BRIDGE_REVERSE_* */
    uint64_t last_seq;              /* persisted before publication, never wraps */
    uint64_t cancel_through;        /* stop retires all seq <= this value */
    uint32_t rsp_fault;             /* sticky publication failure, reattach required */
    uint32_t reserved;
    BridgeTxn req_q[BRIDGE_TXN_QDEPTH];
    BridgeRsp rsp_q[BRIDGE_RSP_QDEPTH];
} BridgeDev;

/*
 * Global bit-signal matrix:
 *   sv_to_qemu_*: driven by SV/DUT, observed by QEMU (e.g. interrupts)
 *   qemu_to_sv_*: driven by QEMU/virtual platform, observed by SV
 *   events[]: rising-edge (0->1) counters, saturating/wrapping uint32
 *   *_seq: bumped on any change, useful for change detection / futex
 */
typedef struct BridgeSignals {
    volatile uint64_t sv_to_qemu_level;
    volatile uint64_t qemu_to_sv_level;
    volatile uint32_t sv_to_qemu_events[BRIDGE_MAX_SIGNALS];
    volatile uint32_t qemu_to_sv_events[BRIDGE_MAX_SIGNALS];
    volatile uint32_t sv_to_qemu_seq;
    volatile uint32_t qemu_to_sv_seq;
} BridgeSignals;

/* The quantum clock pair is elapsed from launch, not SV power-on time.
 * Single clock owner (slot 0), one vCPU, fresh mapping per run. */
#define BRIDGE_SYNC_QUANTUM (1u << 1)
#define BRIDGE_SYNC_DONE    (1u << 2)
#define BRIDGE_SYNC_FAILED  (1u << 3)
#define BRIDGE_QUANTUM_MIN_NS  1000u
#define BRIDGE_QUANTUM_MAX_NS  1000000u
#define BRIDGE_SYNC_OBSERVE (1u << 0)

typedef struct BridgeHeader {
    uint32_t magic;                 /* +0  BRIDGE_MAGIC */
    uint32_t version;               /* +4  BRIDGE_VERSION */
    uint32_t struct_size;           /* +8  sizeof(BridgeHeader) */
    uint32_t n_dev;                 /* +12 BRIDGE_MAX_DEV */
    volatile uint32_t ready;        /* +16 set to 1 by SV once DUT is out of reset */
    uint32_t caps;                  /* +20 capability bits */
    uint64_t ram_base;              /* +24 guest physical base of shared RAM */
    uint64_t ram_size;              /* +32 size of shared RAM (0 = none) */
    uint64_t sv_time_ps;            /* +40 simulator virtual time (ps) */
    uint64_t qemu_time_ns;          /* +48 QEMU virtual time (ns, optional) */
    uint64_t sync_quantum_ns;       /* +56 time-sync quantum (0 = off) */
    uint32_t sync_flags;            /* +64 BRIDGE_SYNC_* bits */
    uint32_t sv_lead_ns;            /* +68 peak SV lead, quantum only */
    BridgeSignals signals;          /* +72 */
    BridgeDev dev[BRIDGE_MAX_DEV];
} BridgeHeader;

/* Static layout checks */
#define BRIDGE_STATIC_ASSERT(cond, name) \
    typedef char bridge_static_assert_##name[(cond) ? 1 : -1]
BRIDGE_STATIC_ASSERT(sizeof(BridgeTxn) == 64, bridgetxn_size);
BRIDGE_STATIC_ASSERT(sizeof(BridgeRsp) == 32, bridgersp_size);
BRIDGE_STATIC_ASSERT(sizeof(BridgeDev) == 1584, bridgedev_size);
BRIDGE_STATIC_ASSERT(sizeof(BridgeSignals) == 536, bridgesignals_size);
BRIDGE_STATIC_ASSERT(sizeof(BridgeHeader) == 13280, bridgeheader_size);

/* ---- SPSC ring helpers (usable from both QEMU and the SV C side) ---- */

static inline int bridge_dev_req_push(BridgeDev *d, const BridgeTxn *t)
{
    uint32_t tail = __atomic_load_n(&d->req_tail, __ATOMIC_RELAXED);
    uint32_t head = __atomic_load_n(&d->req_head, __ATOMIC_ACQUIRE);

    if ((uint32_t)(tail - head) >= BRIDGE_TXN_QDEPTH) {
        return -1;
    }
    memcpy(&d->req_q[tail & BRIDGE_TXN_QMASK], t, sizeof(*t));
    __atomic_store_n(&d->req_tail, tail + 1u, __ATOMIC_RELEASE);
    return 0;
}

static inline int bridge_dev_req_pop(BridgeDev *d, BridgeTxn *t)
{
    uint32_t head = __atomic_load_n(&d->req_head, __ATOMIC_RELAXED);
    uint32_t tail = __atomic_load_n(&d->req_tail, __ATOMIC_ACQUIRE);

    if (head == tail) {
        return 0;
    }
    if (t) {
        memcpy(t, &d->req_q[head & BRIDGE_TXN_QMASK], sizeof(*t));
    }
    __atomic_store_n(&d->req_head, head + 1u, __ATOMIC_RELEASE);
    return 1;
}

static inline int bridge_dev_rsp_push(BridgeDev *d, const BridgeRsp *r)
{
    uint32_t tail = __atomic_load_n(&d->rsp_tail, __ATOMIC_RELAXED);
    uint32_t head = __atomic_load_n(&d->rsp_head, __ATOMIC_ACQUIRE);

    if ((uint32_t)(tail - head) >= BRIDGE_RSP_QDEPTH) {
        return -1;
    }
    memcpy(&d->rsp_q[tail & BRIDGE_RSP_QMASK], r, sizeof(*r));
    __atomic_store_n(&d->rsp_tail, tail + 1u, __ATOMIC_RELEASE);
    return 0;
}

static inline int bridge_dev_rsp_peek(BridgeDev *d, BridgeRsp *r)
{
    uint32_t head = __atomic_load_n(&d->rsp_head, __ATOMIC_RELAXED);
    uint32_t tail = __atomic_load_n(&d->rsp_tail, __ATOMIC_ACQUIRE);

    if (head == tail) {
        return 0;
    }
    if (r) {
        memcpy(r, &d->rsp_q[head & BRIDGE_RSP_QMASK], sizeof(*r));
    }
    return 1;
}

static inline int bridge_dev_rsp_pop(BridgeDev *d, BridgeRsp *r)
{
    if (!bridge_dev_rsp_peek(d, r)) {
        return 0;
    }
    __atomic_add_fetch(&d->rsp_head, 1u, __ATOMIC_RELEASE);
    return 1;
}

#endif /* BRIDGE_ABI_H */
