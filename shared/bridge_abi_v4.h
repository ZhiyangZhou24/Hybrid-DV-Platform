/*
 * bridge_abi_v4.h - opt-in ABI v4 shared-memory protocol for HDVP.
 *
 * Design goals (AXI-12):
 *   - independent forward and reverse request/response queues;
 *   - explicit version / capability / endianness negotiation;
 *   - credit-based flow control with a bounded descriptor ring;
 *   - restart generation with explicit quiesce/drain/ack lifecycle so a
 *     producer cannot publish after restart clears state;
 *   - burst payload pool with exclusive transition states and explicit
 *     producer -> queue -> consumer -> return ownership/publication ordering;
 *   - memory-order contract and ordered IRQ / synchronisation events.
 *
 * Trust model (R5-01): HDVP assumes QEMU, DPI/SV bridge and test/coordinator
 * are cooperative trusted participants in one shared-memory domain.  Lease
 * and consumer token values are lifecycle/old-lease/descriptor-misuse guards,
 * not caller authentication or cross-process permission isolation.  A producer
 * MUST NOT synthesize/alter consumer tokens (payload_lease bit31) or call
 * return on behalf of a consumer; only the consumer that popped a descriptor
 * returns that original descriptor/token after reading.  Any participant that
 * can write shared memory can deliberately forge control state; that is
 * outside the supported cooperative contract (see docs/abi-v4.md).
 *
 * ABI v4 is an additive protocol in its own shared-memory file.  The existing
 * bridge_abi.h v3 layout and v3 regression stay byte-for-byte unchanged; a
 * peer opens this header only after explicitly selecting v4.  All shared
 * fields are accessed with C11 atomics; wire data is little-endian.
 */
#ifndef BRIDGE_ABI_V4_H
#define BRIDGE_ABI_V4_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BRIDGE_V4_MAGIC   0x34564D42u /* 'BVM4' */
#define BRIDGE_V4_VERSION 4u
#define BRIDGE_V4_MIN_PEER_VERSION 4u
#define BRIDGE_V4_MAX_PEER_VERSION 4u

#define BRIDGE_V4_QUEUE_DEPTH        16u
#define BRIDGE_V4_QUEUE_MASK         (BRIDGE_V4_QUEUE_DEPTH - 1u)
#define BRIDGE_V4_CREDIT_LIMIT       16u
#define BRIDGE_V4_PAYLOAD_SLOTS      8u
#define BRIDGE_V4_MAX_BURST_BEATS    256u
#define BRIDGE_V4_EVENT_DEPTH        64u
#define BRIDGE_V4_MAX_IRQ_LINES      64u
#define BRIDGE_V4_NO_PAYLOAD         0xffffffffu

/* Endianness identifiers stored in the header and in every descriptor. */
enum {
    BRIDGE_V4_ENDIAN_LITTLE = 0u,
    BRIDGE_V4_ENDIAN_BIG    = 1u,
};

/* Memory-order contract for a transaction / barrier. */
enum {
    BRIDGE_V4_ORDER_RELAXED       = 0u,
    BRIDGE_V4_ORDER_ACQUIRE_RELEASE = 1u,
    BRIDGE_V4_ORDER_SEQ_CST       = 2u,
};

/* Capability bits negotiable between the QEMU/peer and SV side. */
enum {
    BRIDGE_V4_CAP_FORWARD_QUEUE    = 1u << 0,
    BRIDGE_V4_CAP_REVERSE_QUEUE    = 1u << 1,
    BRIDGE_V4_CAP_BURST            = 1u << 2,
    BRIDGE_V4_CAP_MULTI_OUTSTANDING = 1u << 3,
    BRIDGE_V4_CAP_PAYLOAD_POOL     = 1u << 4,
    BRIDGE_V4_CAP_IRQ_EVENTS       = 1u << 5,
    BRIDGE_V4_CAP_SYNC_EVENTS      = 1u << 6,
    BRIDGE_V4_CAP_ALL              = 0x7fu,
    BRIDGE_V4_CAP_REQUIRED         = BRIDGE_V4_CAP_FORWARD_QUEUE |
                                     BRIDGE_V4_CAP_REVERSE_QUEUE |
                                     BRIDGE_V4_CAP_BURST |
                                     BRIDGE_V4_CAP_MULTI_OUTSTANDING |
                                     BRIDGE_V4_CAP_PAYLOAD_POOL |
                                     BRIDGE_V4_CAP_IRQ_EVENTS |
                                     BRIDGE_V4_CAP_SYNC_EVENTS,
};

/* Session quiesce participants (bitmask). */
enum {
    BRIDGE_V4_SIDE_QEMU = 1u << 0,
    BRIDGE_V4_SIDE_SV   = 1u << 1,
    BRIDGE_V4_SIDE_ALL  = BRIDGE_V4_SIDE_QEMU | BRIDGE_V4_SIDE_SV,
};

/* Transaction flags. */
enum {
    BRIDGE_V4_TXN_F_WRITE  = 1u << 0,
    BRIDGE_V4_TXN_F_BURST  = 1u << 1,
    BRIDGE_V4_TXN_F_POSTED = 1u << 2,
};

/* Event types. */
enum {
    BRIDGE_V4_EV_IRQ_RISE    = 1u,
    BRIDGE_V4_EV_IRQ_FALL    = 2u,
    BRIDGE_V4_EV_SYNC_BARRIER = 3u,
    BRIDGE_V4_EV_FINISH      = 4u,
    BRIDGE_V4_EV_RESTART     = 5u,
};

/* Payload slot states.  RECLAIM is an exclusive transition owned by the
 * releaser; no producer may allocate the slot until release finishes clearing
 * metadata and publishes FREE. */
enum {
    BRIDGE_V4_PAYLOAD_FREE     = 0u,
    BRIDGE_V4_PAYLOAD_ALLOC    = 1u,
    BRIDGE_V4_PAYLOAD_READY    = 2u,
    BRIDGE_V4_PAYLOAD_RECLAIM  = 3u,
};
/* payload.state layout:
 *   bit31       transient cross-process slot spinlock (LOCK_BIT)
 *   bit30       payload ownership queued on one descriptor queue (QUEUED_BIT)
 *   bit29       payload ownership transferred to a consumer after pop (CONSUMER_BIT)
 *   bits1..0    base state FREE/ALLOC/READY/RECLAIM
 * Unlocked producer-owned states retain exact values 0..3.  QUEUED/CONSUMER
 * are mutually exclusive ownership phases attached to READY.  Allocation
 * leases are bounded to 1..0x7fffffff (bit31 clear); pop derives a distinct
 * consumer handoff token (bit31 | lease) so an UNMODIFIED producer descriptor
 * copy is rejected.  This is a cooperative misuse/old-lease guard, not caller
 * authentication; producers are forbidden from synthesizing tokens. */
#define BRIDGE_V4_PAYLOAD_LOCK_BIT          0x80000000u
#define BRIDGE_V4_PAYLOAD_QUEUED_BIT        0x40000000u
#define BRIDGE_V4_PAYLOAD_CONSUMER_BIT      0x20000000u
#define BRIDGE_V4_PAYLOAD_OWNER_FLAGS_MASK  0x60000000u
#define BRIDGE_V4_PAYLOAD_BASE_MASK         0x00000003u
#define BRIDGE_V4_PAYLOAD_STATE_MASK        0x7fffffffu
#define BRIDGE_V4_MAX_PAYLOAD_LEASE         0x7fffffffu
#define BRIDGE_V4_PAYLOAD_TOKEN_BIT         0x80000000u

#ifdef BRIDGE_V4_TEST_HOOK
extern void bridge_v4_test_hook(uint32_t point, uint32_t value);
#define BRIDGE_V4_TEST_HOOK_CALL(point, value) \
    bridge_v4_test_hook((uint32_t)(point), (uint32_t)(value))
#else
#define BRIDGE_V4_TEST_HOOK_CALL(point, value) ((void)0)
#endif

/* Return codes. */
enum {
    BRIDGE_V4_OK              = 0,
    BRIDGE_V4_ERR_FULL        = -1,
    BRIDGE_V4_ERR_NO_CREDIT   = -2,
    BRIDGE_V4_ERR_ARG         = -3,
    BRIDGE_V4_ERR_VERSION     = -4,
    BRIDGE_V4_ERR_ENDIAN      = -5,
    BRIDGE_V4_ERR_CAPS        = -6,
    BRIDGE_V4_ERR_STALE_GEN   = -7,
    BRIDGE_V4_ERR_PAYLOAD     = -8,
    BRIDGE_V4_ERR_ORDER       = -9,
    BRIDGE_V4_ERR_EMPTY       = -10,
    BRIDGE_V4_ERR_EVENT_FULL  = -11,
    BRIDGE_V4_ERR_GENERATION  = -12,
    BRIDGE_V4_ERR_NOT_NEGOTIATED = -13,
    BRIDGE_V4_ERR_BUSY        = -14,
    BRIDGE_V4_ERR_NOT_DRAINED = -15,
    BRIDGE_V4_ERR_STALE_LEASE = -16,
    BRIDGE_V4_ERR_LEASE_EXHAUSTED = -17,
    BRIDGE_V4_ERR_PAYLOAD_IN_USE = -18,
};

/* Negotiation states. */
enum {
    BRIDGE_V4_NEG_INIT     = 0u,
    BRIDGE_V4_NEG_ACCEPTED = 1u,
    BRIDGE_V4_NEG_REJECTED = 2u,
};

/* op_gate encoding: high 16 bits phase, low 16 bits active operation count.
 * Producers may enter only in ACTIVE; consumers (pop/release/cancel/event_pop)
 * may drain during ACTIVE/QUIESCING.  PREPARING publishes quiesce metadata
 * before QUIESCING becomes visible; FINALIZING blocks new operations once both
 * sides have acknowledged and waits for active ops/resources to drain before
 * QUIESCED.  Restart requires QUIESCED, both acks and zero active ops. */
enum {
    BRIDGE_V4_GATE_PHASE_INIT       = 0u,
    BRIDGE_V4_GATE_PHASE_ACTIVE     = 1u,
    BRIDGE_V4_GATE_PHASE_QUIESCING  = 2u,
    BRIDGE_V4_GATE_PHASE_QUIESCED   = 3u,
    BRIDGE_V4_GATE_PHASE_RESTARTING = 4u,
    BRIDGE_V4_GATE_PHASE_PREPARING  = 5u,
    BRIDGE_V4_GATE_PHASE_FINALIZING = 6u,
};
#define BRIDGE_V4_GATE_COUNT_MASK   0xffffu
#define BRIDGE_V4_GATE_PHASE_SHIFT  16u
#define BRIDGE_V4_GATE_PHASE_MASK   0xffff0000u
#define BRIDGE_V4_GATE_MAKE(phase, count) \
    ((((uint32_t)(phase)) << BRIDGE_V4_GATE_PHASE_SHIFT) | \
     ((uint32_t)(count) & BRIDGE_V4_GATE_COUNT_MASK))

typedef struct BridgeV4Txn {
    uint64_t seq;
    uint64_t generation;
    uint32_t flags;
    uint32_t endian;
    uint32_t mem_order;
    uint32_t size;          /* bytes per beat: 1/2/4/8 */
    uint32_t len;           /* number of beats, 1..BRIDGE_V4_MAX_BURST_BEATS */
    uint32_t id;            /* AXI ID */
    uint32_t requester_id;  /* QEMU MemTxAttrs.requester_id / master id */
    uint32_t port_id;
    uint32_t payload_slot;  /* slot for burst beats, or BRIDGE_V4_NO_PAYLOAD */
    uint32_t attr;
    uint32_t payload_lease; /* allocation lease (push); pop overwrites output with
                               consumer token, producer MUST NOT forge token */
    uint64_t addr;
    uint64_t wdata;         /* inline single-beat write data */
    uint64_t wstrb;         /* inline single-beat byte strobes */
    uint64_t timestamp_ps;
} BridgeV4Txn;

typedef struct BridgeV4Rsp {
    uint64_t seq;
    uint64_t generation;
    uint32_t resp;          /* AXI_RESP_* encoding */
    uint32_t flags;
    uint32_t port_id;
    uint32_t requester_id;
    uint32_t payload_slot;  /* read burst payload, or BRIDGE_V4_NO_PAYLOAD */
    uint32_t payload_lease; /* allocation lease (push); pop overwrites output with
                               consumer token, producer MUST NOT forge token */
    uint64_t rdata;         /* inline single-beat read data */
    uint64_t timestamp_ps;
} BridgeV4Rsp;

typedef struct BridgeV4Payload {
    volatile uint32_t state;  /* BRIDGE_V4_PAYLOAD_* */
    uint32_t owner;           /* cooperative holder token bound by alloc, nonzero
                                 (not an authenticated security identity) */
    uint64_t generation;
    uint64_t seq;
    uint32_t beats;
    uint32_t lease;           /* per-allocation lease token, nonzero */
    uint8_t  strb[BRIDGE_V4_MAX_BURST_BEATS];
    uint64_t data[BRIDGE_V4_MAX_BURST_BEATS];
} BridgeV4Payload;

/* Lease handle returned by payload_alloc.  The full handle (generation +
 * slot + owner + lease) must match the slot metadata for commit/release/cancel;
 * a stale handle from a previous allocation of the same slot is rejected even
 * if generation/seq are reused. */
typedef struct BridgeV4PayloadHandle {
    uint64_t generation;
    uint32_t slot;
    uint32_t owner;
    uint32_t lease;
    uint32_t reserved;
} BridgeV4PayloadHandle;

typedef struct BridgeV4Queue {
    uint64_t head;            /* consumer free-running index */
    uint64_t tail;            /* producer free-running index */
    uint32_t depth;           /* power-of-two descriptor slots */
    uint32_t credit_limit;    /* initial credits */
    volatile uint32_t credits;
    volatile uint32_t pushes;
    volatile uint32_t pops;
    uint32_t reserved;
} BridgeV4Queue;

typedef struct BridgeV4Event {
    uint64_t seq;
    uint64_t generation;
    uint64_t data;
    uint64_t timestamp_ps;
    uint32_t type;
    uint32_t line;
    uint32_t level;
    uint32_t order;
} BridgeV4Event;

typedef struct BridgeV4PeerInfo {
    uint32_t min_version;
    uint32_t max_version;
    uint32_t caps;
    uint32_t endian;
    uint64_t generation;
} BridgeV4PeerInfo;

typedef struct BridgeV4Negotiated {
    uint32_t version;
    uint32_t caps;
    uint32_t endian;
    uint64_t generation;
} BridgeV4Negotiated;

typedef struct BridgeV4Header {
    uint32_t magic;
    uint32_t version;
    uint32_t struct_size;
    uint32_t endian;
    uint32_t offered_caps;
    uint32_t required_caps;
    uint32_t agreed_caps;
    uint32_t negotiation_state;
    uint64_t generation;
    uint64_t restart_count;
    uint32_t peer_version;
    uint32_t peer_caps;
    uint32_t peer_endian;
    uint32_t rejection_code;
    uint64_t peer_generation;

    /* Session gate and restart quiesce/drain/ack handshake. */
    volatile uint32_t op_gate;
    uint32_t quiesce_acks;
    uint64_t quiesce_generation;

    /* Four independent queues: forward (QEMU->SV), reverse (SV->QEMU). */
    BridgeV4Queue fwd_req_q;
    BridgeV4Queue fwd_rsp_q;
    BridgeV4Queue rev_req_q;
    BridgeV4Queue rev_rsp_q;
    BridgeV4Txn fwd_req[BRIDGE_V4_QUEUE_DEPTH];
    BridgeV4Rsp fwd_rsp[BRIDGE_V4_QUEUE_DEPTH];
    BridgeV4Txn rev_req[BRIDGE_V4_QUEUE_DEPTH];
    BridgeV4Rsp rev_rsp[BRIDGE_V4_QUEUE_DEPTH];

    /* Shared burst payload pool. */
    volatile uint32_t payload_alloc_count;
    volatile uint32_t payload_release_count;
    BridgeV4Payload payload[BRIDGE_V4_PAYLOAD_SLOTS];

    /* Ordered IRQ/sync event ring plus level/event summary counters. */
    uint64_t event_head;
    uint64_t event_tail;
    uint64_t event_seq;
    uint32_t event_depth;
    volatile uint32_t control_lock; /* serializes begin/ack/restart control state */
    uint32_t sync_flags;
    uint32_t irq_reserved;
    uint64_t irq_levels;
    uint64_t irq_rise_count[BRIDGE_V4_MAX_IRQ_LINES];
    uint32_t irq_change_seq;
    uint32_t event_reserved2;
    BridgeV4Event events[BRIDGE_V4_EVENT_DEPTH];
} BridgeV4Header;

#define BRIDGE_V4_STATIC_ASSERT(cond, name) \
    typedef char bridge_v4_static_assert_##name[(cond) ? 1 : -1]
BRIDGE_V4_STATIC_ASSERT(sizeof(BridgeV4Txn) == 96, txn_size);
BRIDGE_V4_STATIC_ASSERT(sizeof(BridgeV4Rsp) == 56, rsp_size);
BRIDGE_V4_STATIC_ASSERT(sizeof(BridgeV4Payload) == 2336, payload_size);
BRIDGE_V4_STATIC_ASSERT(sizeof(BridgeV4PayloadHandle) == 24, payload_handle_size);
BRIDGE_V4_STATIC_ASSERT(sizeof(BridgeV4Event) == 48, event_size);
BRIDGE_V4_STATIC_ASSERT((BRIDGE_V4_QUEUE_DEPTH & BRIDGE_V4_QUEUE_MASK) == 0, qdepth_pow2);

static inline int bridge_v4_endian_is_valid(uint32_t endian)
{
    return endian == BRIDGE_V4_ENDIAN_LITTLE || endian == BRIDGE_V4_ENDIAN_BIG;
}

static inline int bridge_v4_order_is_valid(uint32_t order)
{
    return order == BRIDGE_V4_ORDER_RELAXED ||
           order == BRIDGE_V4_ORDER_ACQUIRE_RELEASE ||
           order == BRIDGE_V4_ORDER_SEQ_CST;
}

static inline uint32_t bridge_v4_gate_phase(uint32_t gate)
{
    return gate >> BRIDGE_V4_GATE_PHASE_SHIFT;
}

static inline uint32_t bridge_v4_gate_count(uint32_t gate)
{
    return gate & BRIDGE_V4_GATE_COUNT_MASK;
}

static inline int bridge_v4_op_enter(BridgeV4Header *h, int allow_quiescing)
{
    uint32_t gate;
    if (!h)
        return BRIDGE_V4_ERR_ARG;
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    for (;;) {
        uint32_t phase = bridge_v4_gate_phase(gate);
        uint32_t count = bridge_v4_gate_count(gate);
        int phase_ok = (phase == BRIDGE_V4_GATE_PHASE_ACTIVE) ||
                       (allow_quiescing &&
                        phase == BRIDGE_V4_GATE_PHASE_QUIESCING);
        if (!phase_ok) {
            if (phase == BRIDGE_V4_GATE_PHASE_INIT)
                return BRIDGE_V4_ERR_NOT_NEGOTIATED;
            return BRIDGE_V4_ERR_BUSY;
        }
        if (count >= BRIDGE_V4_GATE_COUNT_MASK - 1u)
            return BRIDGE_V4_ERR_BUSY;
        uint32_t next = BRIDGE_V4_GATE_MAKE(phase, count + 1u);
        if (__atomic_compare_exchange_n(&h->op_gate, &gate, next, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
            return BRIDGE_V4_OK;
    }
}

static inline void bridge_v4_op_leave(BridgeV4Header *h)
{
    uint32_t gate;
    if (!h)
        return;
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    for (;;) {
        uint32_t phase = bridge_v4_gate_phase(gate);
        uint32_t count = bridge_v4_gate_count(gate);
        if (count == 0u)
            return;
        uint32_t next = BRIDGE_V4_GATE_MAKE(phase, count - 1u);
        if (__atomic_compare_exchange_n(&h->op_gate, &gate, next, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
            return;
    }
}

static inline int bridge_v4_session_ready(const BridgeV4Header *h)
{
    return h && h->magic == BRIDGE_V4_MAGIC &&
           h->version == BRIDGE_V4_VERSION &&
           h->struct_size == (uint32_t)sizeof(BridgeV4Header) &&
           h->negotiation_state == BRIDGE_V4_NEG_ACCEPTED;
}

static inline void bridge_v4_queue_reset(BridgeV4Queue *q, uint32_t depth)
{
    q->head = 0;
    q->tail = 0;
    q->depth = depth;
    q->credit_limit = depth;
    __atomic_store_n(&q->credits, depth, __ATOMIC_RELEASE);
    __atomic_store_n(&q->pushes, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&q->pops, 0, __ATOMIC_RELAXED);
    q->reserved = 0;
}

static inline uint32_t bridge_v4_queue_credits(const BridgeV4Queue *q)
{
    return __atomic_load_n(&q->credits, __ATOMIC_ACQUIRE);
}

static inline int bridge_v4_queue_credit_take(BridgeV4Queue *q)
{
    uint32_t cur = __atomic_load_n(&q->credits, __ATOMIC_ACQUIRE);
    for (;;) {
        if (cur == 0)
            return BRIDGE_V4_ERR_NO_CREDIT;
        if (__atomic_compare_exchange_n(&q->credits, &cur, cur - 1u, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
            return BRIDGE_V4_OK;
    }
}

static inline void bridge_v4_queue_credit_give(BridgeV4Queue *q)
{
    __atomic_fetch_add(&q->credits, 1u, __ATOMIC_RELEASE);
}

static inline void bridge_v4_clear_state(BridgeV4Header *h, uint64_t generation)
{
    bridge_v4_queue_reset(&h->fwd_req_q, BRIDGE_V4_QUEUE_DEPTH);
    bridge_v4_queue_reset(&h->fwd_rsp_q, BRIDGE_V4_QUEUE_DEPTH);
    bridge_v4_queue_reset(&h->rev_req_q, BRIDGE_V4_QUEUE_DEPTH);
    bridge_v4_queue_reset(&h->rev_rsp_q, BRIDGE_V4_QUEUE_DEPTH);
    memset(h->fwd_req, 0, sizeof(h->fwd_req));
    memset(h->fwd_rsp, 0, sizeof(h->fwd_rsp));
    memset(h->rev_req, 0, sizeof(h->rev_req));
    memset(h->rev_rsp, 0, sizeof(h->rev_rsp));
    for (uint32_t i = 0; i < BRIDGE_V4_PAYLOAD_SLOTS; i++) {
        memset(&h->payload[i], 0, sizeof(h->payload[i]));
        __atomic_store_n(&h->payload[i].generation, generation,
                         __ATOMIC_RELAXED);
        __atomic_store_n(&h->payload[i].state, BRIDGE_V4_PAYLOAD_FREE,
                         __ATOMIC_RELEASE);
    }
    __atomic_store_n(&h->payload_alloc_count, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&h->payload_release_count, 0, __ATOMIC_RELAXED);
    h->event_head = 0;
    h->event_tail = 0;
    h->event_seq = 0;
    h->event_depth = BRIDGE_V4_EVENT_DEPTH;
    /* control_lock is preserved: restart calls clear_state while holding it. */
    h->event_reserved2 = 0;
    h->sync_flags = 0;
    h->irq_levels = 0;
    memset(h->irq_rise_count, 0, sizeof(h->irq_rise_count));
    h->irq_change_seq = 0;
    memset(h->events, 0, sizeof(h->events));
}

static inline int bridge_v4_init(BridgeV4Header *h, uint64_t generation,
                                 uint32_t caps, uint32_t endian)
{
    if (!h || generation == 0 || !bridge_v4_endian_is_valid(endian))
        return BRIDGE_V4_ERR_ARG;
    if ((caps & BRIDGE_V4_CAP_REQUIRED) != BRIDGE_V4_CAP_REQUIRED)
        return BRIDGE_V4_ERR_CAPS;
    memset(h, 0, sizeof(*h));
    __atomic_store_n(&h->control_lock, 0u, __ATOMIC_RELEASE);
    h->magic = BRIDGE_V4_MAGIC;
    h->version = BRIDGE_V4_VERSION;
    h->struct_size = (uint32_t)sizeof(BridgeV4Header);
    h->endian = endian;
    h->offered_caps = caps & BRIDGE_V4_CAP_ALL;
    h->required_caps = BRIDGE_V4_CAP_REQUIRED;
    h->agreed_caps = 0;
    h->negotiation_state = BRIDGE_V4_NEG_INIT;
    __atomic_store_n(&h->generation, generation, __ATOMIC_RELAXED);
    __atomic_store_n(&h->restart_count, 0u, __ATOMIC_RELAXED);
    h->peer_version = 0;
    h->peer_caps = 0;
    h->peer_endian = 0;
    h->rejection_code = 0;
    __atomic_store_n(&h->peer_generation, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&h->quiesce_acks, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&h->quiesce_generation, 0u, __ATOMIC_RELAXED);
    bridge_v4_clear_state(h, generation);
    __atomic_store_n(&h->op_gate,
                     BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_INIT, 0u),
                     __ATOMIC_RELEASE);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_negotiate(BridgeV4Header *h,
                                      const BridgeV4PeerInfo *peer,
                                      BridgeV4Negotiated *out)
{
    uint32_t common;
    if (!h || !peer || !out)
        return BRIDGE_V4_ERR_ARG;
    if (h->magic != BRIDGE_V4_MAGIC || h->version != BRIDGE_V4_VERSION ||
        h->struct_size != (uint32_t)sizeof(BridgeV4Header))
        return BRIDGE_V4_ERR_VERSION;
    if (!bridge_v4_endian_is_valid(h->endian) ||
        !bridge_v4_endian_is_valid(peer->endian))
        return BRIDGE_V4_ERR_ENDIAN;
    if (h->negotiation_state == BRIDGE_V4_NEG_ACCEPTED)
        return BRIDGE_V4_ERR_ARG;
    if (peer->min_version > BRIDGE_V4_VERSION ||
        peer->max_version < BRIDGE_V4_VERSION ||
        peer->min_version > peer->max_version) {
        h->negotiation_state = BRIDGE_V4_NEG_REJECTED;
        h->rejection_code = (uint32_t)(-BRIDGE_V4_ERR_VERSION);
        return BRIDGE_V4_ERR_VERSION;
    }
    if (peer->endian != h->endian) {
        h->negotiation_state = BRIDGE_V4_NEG_REJECTED;
        h->rejection_code = (uint32_t)(-BRIDGE_V4_ERR_ENDIAN);
        return BRIDGE_V4_ERR_ENDIAN;
    }
    if (peer->generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        h->negotiation_state = BRIDGE_V4_NEG_REJECTED;
        h->rejection_code = (uint32_t)(-BRIDGE_V4_ERR_GENERATION);
        return BRIDGE_V4_ERR_GENERATION;
    }
    common = h->offered_caps & peer->caps & BRIDGE_V4_CAP_ALL;
    if ((common & h->required_caps) != h->required_caps) {
        h->negotiation_state = BRIDGE_V4_NEG_REJECTED;
        h->rejection_code = (uint32_t)(-BRIDGE_V4_ERR_CAPS);
        return BRIDGE_V4_ERR_CAPS;
    }
    /* Publish negotiated metadata before opening the operation gate. */
    h->agreed_caps = common;
    h->peer_version = BRIDGE_V4_VERSION;
    h->peer_caps = peer->caps;
    h->peer_endian = peer->endian;
    h->peer_generation = peer->generation;
    h->rejection_code = 0;
    h->negotiation_state = BRIDGE_V4_NEG_ACCEPTED;
    {
        uint32_t expected = BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_INIT, 0u);
        if (!__atomic_compare_exchange_n(&h->op_gate, &expected,
                                         BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_ACTIVE, 0u),
                                         0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            h->negotiation_state = BRIDGE_V4_NEG_REJECTED;
            h->agreed_caps = 0;
            h->rejection_code = (uint32_t)(-BRIDGE_V4_ERR_BUSY);
            return BRIDGE_V4_ERR_BUSY;
        }
    }
    out->version = BRIDGE_V4_VERSION;
    out->caps = common;
    out->endian = h->endian;
    out->generation = __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_queues_empty(const BridgeV4Header *h)
{
    return h->fwd_req_q.head == h->fwd_req_q.tail &&
           h->fwd_rsp_q.head == h->fwd_rsp_q.tail &&
           h->rev_req_q.head == h->rev_req_q.tail &&
           h->rev_rsp_q.head == h->rev_rsp_q.tail;
}

static inline int bridge_v4_events_empty(const BridgeV4Header *h)
{
    return h->event_head == h->event_tail;
}

static inline void bridge_v4_control_lock(BridgeV4Header *h)
{
    uint32_t expected;
    for (;;) {
        expected = 0u;
        if (__atomic_compare_exchange_n(&h->control_lock, &expected, 1u, 0,
                                        __ATOMIC_ACQUIRE, __ATOMIC_ACQUIRE))
            return;
    }
}

static inline void bridge_v4_control_unlock(BridgeV4Header *h)
{
    __atomic_store_n(&h->control_lock, 0u, __ATOMIC_RELEASE);
}

/* Nonblocking slot lock for allocator scan; skips busy/locked slots. */
static inline int bridge_v4_payload_trylock(BridgeV4Payload *p,
                                            uint32_t *base_state)
{
    uint32_t s = __atomic_load_n(&p->state, __ATOMIC_ACQUIRE);
    if (s & BRIDGE_V4_PAYLOAD_LOCK_BIT)
        return 0;
    if (!__atomic_compare_exchange_n(&p->state, &s,
            s | BRIDGE_V4_PAYLOAD_LOCK_BIT, 0,
            __ATOMIC_ACQUIRE, __ATOMIC_ACQUIRE))
        return 0;
    if (base_state)
        *base_state = s & BRIDGE_V4_PAYLOAD_STATE_MASK;
    return 1;
}

/* Blocking slot lock used by commit/release/cancel after handle bounds check.
 * Returns the base state observed atomically with lock acquisition. */
static inline uint32_t bridge_v4_payload_lock(BridgeV4Payload *p)
{
    for (;;) {
        uint32_t s = __atomic_load_n(&p->state, __ATOMIC_ACQUIRE);
        if (s & BRIDGE_V4_PAYLOAD_LOCK_BIT)
            continue;
        if (__atomic_compare_exchange_n(&p->state, &s,
                s | BRIDGE_V4_PAYLOAD_LOCK_BIT, 0,
                __ATOMIC_ACQUIRE, __ATOMIC_ACQUIRE))
            return s & BRIDGE_V4_PAYLOAD_STATE_MASK;
    }
}

/* Release slot lock and publish base state + all metadata writes in one
 * release store. */
static inline void bridge_v4_payload_unlock(BridgeV4Payload *p,
                                            uint32_t base_state)
{
    __atomic_store_n(&p->state, base_state & BRIDGE_V4_PAYLOAD_STATE_MASK,
                     __ATOMIC_RELEASE);
}

static inline int bridge_v4_payloads_free(const BridgeV4Header *h)
{
    for (uint32_t i = 0; i < BRIDGE_V4_PAYLOAD_SLOTS; i++) {
        if (__atomic_load_n(&h->payload[i].state, __ATOMIC_ACQUIRE) !=
            BRIDGE_V4_PAYLOAD_FREE)
            return 0;
    }
    return 1;
}

/* Begin stop-producer phase.  All control transitions are serialized by the
 * cross-process control_lock, so a delayed begin/ack/restart from an older
 * generation cannot mutate a new session.  Under the lock, begin enters
 * PREPARING, revalidates the requested generation, and on mismatch restores
 * ACTIVE preserving the live op_gate count (R3-02).  On success it publishes
 * quiesce_generation/quiesce_acks before QUIESCING becomes visible. */
static inline int bridge_v4_quiesce_begin(BridgeV4Header *h, uint64_t generation)
{
    uint32_t gate, next, phase;
    int rc;
    if (!h || !bridge_v4_session_ready(h))
        return h && h->negotiation_state != BRIDGE_V4_NEG_ACCEPTED ?
               BRIDGE_V4_ERR_NOT_NEGOTIATED : BRIDGE_V4_ERR_ARG;
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        return BRIDGE_V4_ERR_STALE_GEN;
    BRIDGE_V4_TEST_HOOK_CALL(20u, 0u);
    bridge_v4_control_lock(h);
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    for (;;) {
        phase = bridge_v4_gate_phase(gate);
        if (phase != BRIDGE_V4_GATE_PHASE_ACTIVE) {
            rc = BRIDGE_V4_ERR_BUSY;
            goto out;
        }
        next = BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_PREPARING,
                                   bridge_v4_gate_count(gate));
        if (__atomic_compare_exchange_n(&h->op_gate, &gate, next, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
            break;
    }
    /* Exclusive PREPARING: revalidate generation after acquiring control.
     * A delayed old begin must restore ACTIVE preserving the live count. */
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
        for (;;) {
            phase = bridge_v4_gate_phase(gate);
            if (phase != BRIDGE_V4_GATE_PHASE_PREPARING)
                break;
            next = BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_ACTIVE,
                                       bridge_v4_gate_count(gate));
            if (__atomic_compare_exchange_n(&h->op_gate, &gate, next, 0,
                                            __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
                break;
        }
        rc = BRIDGE_V4_ERR_STALE_GEN;
        goto out;
    }
    __atomic_store_n(&h->quiesce_acks, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&h->quiesce_generation, generation, __ATOMIC_RELAXED);
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    for (;;) {
        phase = bridge_v4_gate_phase(gate);
        if (phase != BRIDGE_V4_GATE_PHASE_PREPARING) {
            rc = BRIDGE_V4_ERR_BUSY;
            goto out;
        }
        next = BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_QUIESCING,
                                   bridge_v4_gate_count(gate));
        if (__atomic_compare_exchange_n(&h->op_gate, &gate, next, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            rc = BRIDGE_V4_OK;
            goto out;
        }
    }
out:
    bridge_v4_control_unlock(h);
    return rc;
}

/* Each side acknowledges only after local producers stopped and all queues,
 * events and payload slots (including uncommitted ALLOC leases, which must be
 * cancelled) have drained.  Only exact SIDE_QEMU or SIDE_SV is accepted in one
 * call; SIDE_ALL/composite masks are rejected (R3-05).
 *
 * Control state mutations are serialized by control_lock and revalidate the
 * generation/phase/quiesce_generation under that lock, so a delayed ack from a
 * prior generation returns STALE_GEN and cannot set bits in a new session
 * (R3-02).  Once both side bits are set, the gate moves to FINALIZING to block
 * new consumer operations, then rechecks active count and resources before
 * CAS-transitioning to QUIESCED; ack retries continue the final transition. */
static inline int bridge_v4_quiesce_ack(BridgeV4Header *h, uint64_t generation,
                                        uint32_t side)
{
    uint32_t gate, phase, acks;
    int rc;
    if (!h || !bridge_v4_session_ready(h) || generation == 0u ||
        (side != BRIDGE_V4_SIDE_QEMU && side != BRIDGE_V4_SIDE_SV))
        return BRIDGE_V4_ERR_ARG;
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        return BRIDGE_V4_ERR_STALE_GEN;
    BRIDGE_V4_TEST_HOOK_CALL(21u, side);
    bridge_v4_control_lock(h);
    /* Delayed call across restart: revalidate generation inside the lock. */
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        rc = BRIDGE_V4_ERR_STALE_GEN;
        goto out;
    }
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    phase = bridge_v4_gate_phase(gate);
    if (phase == BRIDGE_V4_GATE_PHASE_QUIESCED) {
        acks = __atomic_load_n(&h->quiesce_acks, __ATOMIC_ACQUIRE);
        rc = (acks & side) == side ? BRIDGE_V4_OK : BRIDGE_V4_ERR_BUSY;
        goto out;
    }
    if (phase != BRIDGE_V4_GATE_PHASE_QUIESCING &&
        phase != BRIDGE_V4_GATE_PHASE_FINALIZING) {
        rc = BRIDGE_V4_ERR_BUSY;
        goto out;
    }
    if (__atomic_load_n(&h->quiesce_generation, __ATOMIC_ACQUIRE) != generation) {
        rc = BRIDGE_V4_ERR_ARG;
        goto out;
    }

    acks = __atomic_load_n(&h->quiesce_acks, __ATOMIC_ACQUIRE);
    if (phase == BRIDGE_V4_GATE_PHASE_QUIESCING) {
        if ((acks & side) == 0u) {
            if (bridge_v4_gate_count(gate) != 0u || !bridge_v4_queues_empty(h) ||
                !bridge_v4_events_empty(h) || !bridge_v4_payloads_free(h)) {
                rc = BRIDGE_V4_ERR_NOT_DRAINED;
                goto out;
            }
            acks = __atomic_fetch_or(&h->quiesce_acks, side, __ATOMIC_ACQ_REL) | side;
        }
        if ((acks & BRIDGE_V4_SIDE_ALL) != BRIDGE_V4_SIDE_ALL) {
            rc = (acks & side) == side ? BRIDGE_V4_OK : BRIDGE_V4_ERR_BUSY;
            goto out;
        }
        /* Both sides acked: block new drain operations before final checks. */
        gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
        for (;;) {
            phase = bridge_v4_gate_phase(gate);
            if (phase == BRIDGE_V4_GATE_PHASE_FINALIZING)
                break;
            if (phase == BRIDGE_V4_GATE_PHASE_QUIESCED) {
                acks = __atomic_load_n(&h->quiesce_acks, __ATOMIC_ACQUIRE);
                rc = (acks & side) == side ? BRIDGE_V4_OK : BRIDGE_V4_ERR_BUSY;
                goto out;
            }
            if (phase != BRIDGE_V4_GATE_PHASE_QUIESCING) {
                rc = BRIDGE_V4_ERR_BUSY;
                goto out;
            }
            if (__atomic_compare_exchange_n(
                    &h->op_gate, &gate,
                    BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_FINALIZING,
                                        bridge_v4_gate_count(gate)),
                    0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE))
                break;
        }
    } else if ((acks & BRIDGE_V4_SIDE_ALL) != BRIDGE_V4_SIDE_ALL) {
        rc = BRIDGE_V4_ERR_BUSY;
        goto out;
    }

    /* FINALIZING: new operations are blocked by op_enter; wait for any active
     * op to leave and recheck resources before publishing QUIESCED.  Any ack
     * retry for either side may drive this transition. */
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    for (;;) {
        phase = bridge_v4_gate_phase(gate);
        if (phase == BRIDGE_V4_GATE_PHASE_QUIESCED) {
            acks = __atomic_load_n(&h->quiesce_acks, __ATOMIC_ACQUIRE);
            rc = (acks & side) == side ? BRIDGE_V4_OK : BRIDGE_V4_ERR_BUSY;
            goto out;
        }
        if (phase != BRIDGE_V4_GATE_PHASE_FINALIZING) {
            rc = BRIDGE_V4_ERR_BUSY;
            goto out;
        }
        if (bridge_v4_gate_count(gate) != 0u || !bridge_v4_queues_empty(h) ||
            !bridge_v4_events_empty(h) || !bridge_v4_payloads_free(h)) {
            rc = BRIDGE_V4_ERR_NOT_DRAINED;
            goto out;
        }
        if (__atomic_compare_exchange_n(
                &h->op_gate, &gate,
                BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_QUIESCED, 0u),
                0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            rc = BRIDGE_V4_OK;
            goto out;
        }
    }
out:
    bridge_v4_control_unlock(h);
    return rc;
}

/* Restart requires explicit expected_generation (R3-02): a delayed restart
 * from an older generation returns STALE_GEN after revalidating under
 * control_lock.  Only QUIESCED + both acks + matching quiesce_generation +
 * zero active count + empty resources may transition; CAS guarantees at most
 * one successful restart even under concurrency. */
static inline int bridge_v4_restart(BridgeV4Header *h,
                                    uint64_t expected_generation,
                                    uint64_t *new_generation)
{
    uint32_t expected, gate;
    uint64_t gen;
    int rc;
    if (!h || !bridge_v4_session_ready(h))
        return BRIDGE_V4_ERR_NOT_NEGOTIATED;
    if (expected_generation == 0u ||
        expected_generation !=
            __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        return BRIDGE_V4_ERR_STALE_GEN;
    BRIDGE_V4_TEST_HOOK_CALL(22u, 0u);
    bridge_v4_control_lock(h);
    if (expected_generation !=
        __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        rc = BRIDGE_V4_ERR_STALE_GEN;
        goto out;
    }
    gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
    if (bridge_v4_gate_phase(gate) != BRIDGE_V4_GATE_PHASE_QUIESCED ||
        __atomic_load_n(&h->quiesce_acks, __ATOMIC_ACQUIRE) != BRIDGE_V4_SIDE_ALL ||
        __atomic_load_n(&h->quiesce_generation, __ATOMIC_ACQUIRE) !=
            expected_generation) {
        rc = BRIDGE_V4_ERR_NOT_DRAINED;
        goto out;
    }
    if (bridge_v4_gate_count(gate) != 0u) {
        rc = BRIDGE_V4_ERR_BUSY;
        goto out;
    }
    if (!bridge_v4_queues_empty(h) || !bridge_v4_events_empty(h) ||
        !bridge_v4_payloads_free(h)) {
        rc = BRIDGE_V4_ERR_NOT_DRAINED;
        goto out;
    }
    if (expected_generation == UINT64_MAX) {
        rc = BRIDGE_V4_ERR_GENERATION;
        goto out;
    }
    expected = BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_QUIESCED, 0u);
    if (!__atomic_compare_exchange_n(
            &h->op_gate, &expected,
            BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_RESTARTING, 0u), 0,
            __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        rc = BRIDGE_V4_ERR_BUSY;
        goto out;
    }
    gen = expected_generation + 1u;
    bridge_v4_clear_state(h, gen);
    __atomic_store_n(&h->generation, gen, __ATOMIC_RELEASE);
    __atomic_fetch_add(&h->restart_count, 1u, __ATOMIC_RELAXED);
    __atomic_store_n(&h->peer_generation, gen, __ATOMIC_RELEASE);
    __atomic_store_n(&h->quiesce_acks, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&h->quiesce_generation, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&h->op_gate,
                     BRIDGE_V4_GATE_MAKE(BRIDGE_V4_GATE_PHASE_ACTIVE, 0u),
                     __ATOMIC_RELEASE);
    if (new_generation)
        *new_generation = gen;
    rc = BRIDGE_V4_OK;
out:
    bridge_v4_control_unlock(h);
    return rc;
}

/* Handle bounds/argument validation (no state access). */
static inline int bridge_v4_payload_handle_args_ok(
    const BridgeV4Header *h, const BridgeV4PayloadHandle *handle)
{
    if (!h || !handle || handle->owner == 0u || handle->lease == 0u ||
        handle->generation == 0u ||
        handle->slot >= BRIDGE_V4_PAYLOAD_SLOTS)
        return 0;
    return 1;
}

/* Validate handle identity/generation while holding the slot lock.
 * unlocked_state is the full unlocked state word (base state + ownership
 * flags) observed atomically with lock acquisition. */
static inline int bridge_v4_payload_check_locked(
    const BridgeV4Header *h, const BridgeV4PayloadHandle *handle,
    const BridgeV4Payload *p, uint32_t unlocked_state)
{
    uint32_t base = unlocked_state & BRIDGE_V4_PAYLOAD_BASE_MASK;
    if (handle->generation !=
        __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        return BRIDGE_V4_ERR_STALE_GEN;
    if (base != BRIDGE_V4_PAYLOAD_ALLOC &&
        base != BRIDGE_V4_PAYLOAD_READY)
        return BRIDGE_V4_ERR_STALE_LEASE;
    if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) != handle->generation)
        return BRIDGE_V4_ERR_STALE_GEN;
    if (__atomic_load_n(&p->owner, __ATOMIC_ACQUIRE) != handle->owner ||
        __atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) != handle->lease)
        return BRIDGE_V4_ERR_STALE_LEASE;
    return BRIDGE_V4_OK;
}

/* Allocate a producer payload lease.  A transient slot spinlock serializes
 * allocation, handle validation and metadata modification.  Allocation leases
 * are bounded to 1..BRIDGE_V4_MAX_PAYLOAD_LEASE (bit31 clear); consumption
 * handoff tokens use bit31 | lease.  At exhaustion allocation returns
 * ERR_LEASE_EXHAUSTED instead of wrapping and re-enabling old handles; a
 * restart/new generation resets the lease space. */
static inline int bridge_v4_payload_alloc(BridgeV4Header *h, uint64_t generation,
                                          uint32_t beats, uint32_t owner,
                                          BridgeV4PayloadHandle *out_handle)
{
    int rc;
    uint32_t lease;
    if (!h || !out_handle || owner == 0u || beats == 0 ||
        beats > BRIDGE_V4_MAX_BURST_BEATS)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 0);
    if (rc != BRIDGE_V4_OK)
        return rc;
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_STALE_GEN;
    }
    if (__atomic_load_n(&h->payload_alloc_count, __ATOMIC_ACQUIRE) ==
        BRIDGE_V4_MAX_PAYLOAD_LEASE) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_LEASE_EXHAUSTED;
    }
    for (uint32_t i = 0; i < BRIDGE_V4_PAYLOAD_SLOTS; i++) {
        BridgeV4Payload *p = &h->payload[i];
        uint32_t unlocked_state = 0u;
        uint32_t cur, next;
        if (!bridge_v4_payload_trylock(p, &unlocked_state))
            continue;
        if (unlocked_state != BRIDGE_V4_PAYLOAD_FREE) {
            bridge_v4_payload_unlock(p, unlocked_state);
            continue;
        }
        /* Exclusive slot lock held; reserve bounded monotonic lease. */
        for (;;) {
            cur = __atomic_load_n(&h->payload_alloc_count, __ATOMIC_ACQUIRE);
            if (cur == BRIDGE_V4_MAX_PAYLOAD_LEASE) {
                bridge_v4_payload_unlock(p, BRIDGE_V4_PAYLOAD_FREE);
                bridge_v4_op_leave(h);
                return BRIDGE_V4_ERR_LEASE_EXHAUSTED;
            }
            next = cur + 1u;
            if (__atomic_compare_exchange_n(&h->payload_alloc_count, &cur,
                                            next, 0, __ATOMIC_ACQ_REL,
                                            __ATOMIC_ACQUIRE)) {
                lease = next;
                break;
            }
        }
        __atomic_store_n(&p->generation, generation, __ATOMIC_RELAXED);
        __atomic_store_n(&p->seq, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->beats, beats, __ATOMIC_RELAXED);
        __atomic_store_n(&p->owner, owner, __ATOMIC_RELAXED);
        __atomic_store_n(&p->lease, lease, __ATOMIC_RELAXED);
        memset(p->strb, 0, sizeof(p->strb));
        memset(p->data, 0, sizeof(p->data));
        /* Unlock publishes complete ALLOC metadata + base state release. */
        bridge_v4_payload_unlock(p, BRIDGE_V4_PAYLOAD_ALLOC);
        out_handle->generation = generation;
        out_handle->slot = i;
        out_handle->owner = owner;
        out_handle->lease = lease;
        out_handle->reserved = 0;
        bridge_v4_op_leave(h);
        return BRIDGE_V4_OK;
    }
    bridge_v4_op_leave(h);
    return BRIDGE_V4_ERR_PAYLOAD;
}

static inline int bridge_v4_payload_commit(BridgeV4Header *h,
                                           const BridgeV4PayloadHandle *handle,
                                           uint64_t seq)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state;
    int rc;
    if (!h || !handle || seq == 0 ||
        !bridge_v4_payload_handle_args_ok(h, handle))
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 0);
    if (rc != BRIDGE_V4_OK)
        return rc;
    p = &h->payload[handle->slot];
    unlocked_state = bridge_v4_payload_lock(p);
    rc = bridge_v4_payload_check_locked(h, handle, p, unlocked_state);
    if (rc == BRIDGE_V4_OK) {
        if (unlocked_state & BRIDGE_V4_PAYLOAD_OWNER_FLAGS_MASK)
            rc = BRIDGE_V4_ERR_PAYLOAD_IN_USE;
        else if ((unlocked_state & BRIDGE_V4_PAYLOAD_BASE_MASK) !=
                 BRIDGE_V4_PAYLOAD_ALLOC)
            rc = BRIDGE_V4_ERR_PAYLOAD;
    }
    if (rc == BRIDGE_V4_OK) {
        BRIDGE_V4_TEST_HOOK_CALL(10u, handle->slot);
        /* Exclusive slot lock held: write seq only after identity/state check. */
        __atomic_store_n(&p->seq, seq, __ATOMIC_RELAXED);
        unlocked_state = BRIDGE_V4_PAYLOAD_READY;
    }
    bridge_v4_payload_unlock(p, unlocked_state);
    bridge_v4_op_leave(h);
    return rc;
}

/* Producer-side release of a committed payload that has NOT been handed to a
 * descriptor queue.  Any QUEUED/CONSUMER ownership rejects early release with
 * ERR_PAYLOAD_IN_USE; only the consumer return API may reclaim in-flight
 * payloads. */
static inline int bridge_v4_payload_release(BridgeV4Header *h,
                                            const BridgeV4PayloadHandle *handle,
                                            uint64_t seq)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state, base, flags;
    int rc;
    if (!h || !handle || seq == 0 ||
        !bridge_v4_payload_handle_args_ok(h, handle))
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 1);
    if (rc != BRIDGE_V4_OK)
        return rc;
    p = &h->payload[handle->slot];
    unlocked_state = bridge_v4_payload_lock(p);
    base = unlocked_state & BRIDGE_V4_PAYLOAD_BASE_MASK;
    flags = unlocked_state & BRIDGE_V4_PAYLOAD_OWNER_FLAGS_MASK;
    rc = BRIDGE_V4_OK;
    if (handle->generation !=
        __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (base == BRIDGE_V4_PAYLOAD_FREE)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (flags != 0u)
        rc = BRIDGE_V4_ERR_PAYLOAD_IN_USE;
    else if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) !=
             handle->generation)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (__atomic_load_n(&p->owner, __ATOMIC_ACQUIRE) != handle->owner ||
             __atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) != handle->lease)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (base != BRIDGE_V4_PAYLOAD_READY)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    else if (__atomic_load_n(&p->seq, __ATOMIC_ACQUIRE) != seq)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    if (rc == BRIDGE_V4_OK) {
        BRIDGE_V4_TEST_HOOK_CALL(11u, handle->slot);
        __atomic_store_n(&p->state,
            BRIDGE_V4_PAYLOAD_RECLAIM | BRIDGE_V4_PAYLOAD_LOCK_BIT,
            __ATOMIC_RELAXED);
        __atomic_store_n(&p->seq, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->beats, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->owner, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->lease, 0, __ATOMIC_RELAXED);
        __atomic_fetch_add(&h->payload_release_count, 1u, __ATOMIC_RELAXED);
        unlocked_state = BRIDGE_V4_PAYLOAD_FREE;
    }
    bridge_v4_payload_unlock(p, unlocked_state);
    bridge_v4_op_leave(h);
    return rc;
}

/* Cancel an allocated but uncommitted producer lease (ALLOC only). */
static inline int bridge_v4_payload_cancel(BridgeV4Header *h,
                                           const BridgeV4PayloadHandle *handle)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state, base, flags;
    int rc;
    if (!h || !handle || !bridge_v4_payload_handle_args_ok(h, handle))
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 1);
    if (rc != BRIDGE_V4_OK)
        return rc;
    p = &h->payload[handle->slot];
    unlocked_state = bridge_v4_payload_lock(p);
    base = unlocked_state & BRIDGE_V4_PAYLOAD_BASE_MASK;
    flags = unlocked_state & BRIDGE_V4_PAYLOAD_OWNER_FLAGS_MASK;
    rc = BRIDGE_V4_OK;
    if (handle->generation !=
        __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (base == BRIDGE_V4_PAYLOAD_FREE)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (flags != 0u)
        rc = BRIDGE_V4_ERR_PAYLOAD_IN_USE;
    else if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) !=
             handle->generation)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (__atomic_load_n(&p->owner, __ATOMIC_ACQUIRE) != handle->owner ||
             __atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) != handle->lease)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (base != BRIDGE_V4_PAYLOAD_ALLOC)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    if (rc == BRIDGE_V4_OK) {
        BRIDGE_V4_TEST_HOOK_CALL(12u, handle->slot);
        __atomic_store_n(&p->state,
            BRIDGE_V4_PAYLOAD_RECLAIM | BRIDGE_V4_PAYLOAD_LOCK_BIT,
            __ATOMIC_RELAXED);
        __atomic_store_n(&p->seq, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->beats, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->owner, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->lease, 0, __ATOMIC_RELAXED);
        __atomic_fetch_add(&h->payload_release_count, 1u, __ATOMIC_RELAXED);
        unlocked_state = BRIDGE_V4_PAYLOAD_FREE;
    }
    bridge_v4_payload_unlock(p, unlocked_state);
    bridge_v4_op_leave(h);
    return rc;
}

/* Producer -> queue ownership acquisition.  Validates the descriptor-bound
 * allocation lease and transitions producer-owned READY to READY|QUEUED while
 * holding the slot lock.  Only one descriptor may own a payload at a time.
 *
 * len is only supplied by request descriptors (BridgeV4Txn.len) and checks
 * payload capacity beats >= len.  BridgeV4Rsp has no len field and rsp_push
 * passes len=0, so ABI v4 does NOT validate response beat count or correlate
 * it with the original request: that remains the responsibility of the
 * higher-level request/response correlation layer (not implemented in ABI v4). */
static inline int bridge_v4_payload_acquire_queued(
    BridgeV4Header *h, uint32_t slot, uint64_t generation, uint64_t seq,
    uint32_t lease, uint32_t len)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state, base, flags;
    int rc = BRIDGE_V4_OK;
    if (!h || slot >= BRIDGE_V4_PAYLOAD_SLOTS || generation == 0u ||
        seq == 0u || lease == 0u || (lease & BRIDGE_V4_PAYLOAD_TOKEN_BIT))
        return BRIDGE_V4_ERR_ARG;
    p = &h->payload[slot];
    unlocked_state = bridge_v4_payload_lock(p);
    base = unlocked_state & BRIDGE_V4_PAYLOAD_BASE_MASK;
    flags = unlocked_state & BRIDGE_V4_PAYLOAD_OWNER_FLAGS_MASK;
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (base == BRIDGE_V4_PAYLOAD_FREE)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (flags != 0u)
        rc = BRIDGE_V4_ERR_PAYLOAD_IN_USE;
    else if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) != generation)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (__atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) != lease)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (base != BRIDGE_V4_PAYLOAD_READY)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    else if (__atomic_load_n(&p->seq, __ATOMIC_ACQUIRE) != seq)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    else if (len != 0u &&
             __atomic_load_n(&p->beats, __ATOMIC_ACQUIRE) < len)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    if (rc == BRIDGE_V4_OK) {
        bridge_v4_payload_unlock(
            p, BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT);
    } else {
        bridge_v4_payload_unlock(p, unlocked_state);
    }
    return rc;
}

/* Roll back a queue-ownership acquisition after enqueue failure (credit/full).
 * Restores producer-owned READY exactly; no payload metadata/data is modified. */
static inline int bridge_v4_payload_rollback_queued(
    BridgeV4Header *h, uint32_t slot, uint64_t generation, uint64_t seq,
    uint32_t lease)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state;
    int rc = BRIDGE_V4_OK;
    if (!h || slot >= BRIDGE_V4_PAYLOAD_SLOTS || generation == 0u ||
        seq == 0u || lease == 0u)
        return BRIDGE_V4_ERR_ARG;
    p = &h->payload[slot];
    unlocked_state = bridge_v4_payload_lock(p);
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (unlocked_state !=
             (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT))
        rc = BRIDGE_V4_ERR_PAYLOAD;
    else if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) != generation ||
             __atomic_load_n(&p->seq, __ATOMIC_ACQUIRE) != seq)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (__atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) != lease)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    if (rc == BRIDGE_V4_OK)
        bridge_v4_payload_unlock(p, BRIDGE_V4_PAYLOAD_READY);
    else
        bridge_v4_payload_unlock(p, unlocked_state);
    return rc;
}

/* Queue -> consumer ownership transfer at pop.  Validates the queued lease
 * binding, rotates payload.owner and the popped descriptor payload_lease to a
 * distinct consumer token (bit31 | allocation lease), and transitions
 * READY|QUEUED -> READY|CONSUMER.  An unmodified producer descriptor copy
 * retains the old low-bit lease and is rejected.  In the cooperative trust
 * model producers MUST NOT synthesize or alter tokens; this check is lifecycle
 * misuse/old-lease isolation, not caller authentication. */
static inline int bridge_v4_payload_claim_consumer(
    BridgeV4Header *h, uint32_t slot, uint64_t generation, uint64_t seq,
    uint32_t lease, uint32_t *token_out)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state, token;
    int rc = BRIDGE_V4_OK;
    if (!h || !token_out || slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
        generation == 0u || seq == 0u ||
        lease == 0u || (lease & BRIDGE_V4_PAYLOAD_TOKEN_BIT))
        return BRIDGE_V4_ERR_ARG;
    p = &h->payload[slot];
    unlocked_state = bridge_v4_payload_lock(p);
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (unlocked_state == BRIDGE_V4_PAYLOAD_FREE)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (unlocked_state ==
             (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_CONSUMER_BIT))
        rc = BRIDGE_V4_ERR_PAYLOAD_IN_USE;
    else if (unlocked_state !=
             (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT))
        rc = BRIDGE_V4_ERR_PAYLOAD;
    else if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) != generation)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (__atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) != lease)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (__atomic_load_n(&p->seq, __ATOMIC_ACQUIRE) != seq)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    token = BRIDGE_V4_PAYLOAD_TOKEN_BIT | lease;
    if (rc == BRIDGE_V4_OK) {
        __atomic_store_n(&p->owner, token, __ATOMIC_RELAXED);
        bridge_v4_payload_unlock(
            p, BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_CONSUMER_BIT);
        *token_out = token;
    } else {
        bridge_v4_payload_unlock(p, unlocked_state);
    }
    return rc;
}

/* Consumer return after reading: requires READY|CONSUMER and the exact
 * consumer token/descriptor returned by pop; frees the slot and clears all
 * metadata.  The cooperative consumer owns this return responsibility; the
 * token is a contract marker, not cryptographic/process identity proof. */
static inline int bridge_v4_payload_return(BridgeV4Header *h, uint32_t slot,
                                           uint64_t generation, uint64_t seq,
                                           uint32_t token)
{
    BridgeV4Payload *p;
    uint32_t unlocked_state, base, flags;
    int rc;
    if (!h || slot >= BRIDGE_V4_PAYLOAD_SLOTS || generation == 0u ||
        seq == 0u || token == 0u)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 1);
    if (rc != BRIDGE_V4_OK)
        return rc;
    p = &h->payload[slot];
    unlocked_state = bridge_v4_payload_lock(p);
    base = unlocked_state & BRIDGE_V4_PAYLOAD_BASE_MASK;
    flags = unlocked_state & BRIDGE_V4_PAYLOAD_OWNER_FLAGS_MASK;
    rc = BRIDGE_V4_OK;
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (base == BRIDGE_V4_PAYLOAD_FREE)
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (flags == BRIDGE_V4_PAYLOAD_QUEUED_BIT)
        rc = BRIDGE_V4_ERR_PAYLOAD_IN_USE;
    else if (base != BRIDGE_V4_PAYLOAD_READY ||
             flags != BRIDGE_V4_PAYLOAD_CONSUMER_BIT)
        rc = BRIDGE_V4_ERR_PAYLOAD;
    else if (__atomic_load_n(&p->generation, __ATOMIC_ACQUIRE) != generation)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    else if (__atomic_load_n(&p->owner, __ATOMIC_ACQUIRE) != token ||
             __atomic_load_n(&p->lease, __ATOMIC_ACQUIRE) !=
                 (token & BRIDGE_V4_MAX_PAYLOAD_LEASE))
        rc = BRIDGE_V4_ERR_STALE_LEASE;
    else if (__atomic_load_n(&p->seq, __ATOMIC_ACQUIRE) != seq)
        rc = BRIDGE_V4_ERR_STALE_GEN;
    if (rc == BRIDGE_V4_OK) {
        __atomic_store_n(&p->state,
            BRIDGE_V4_PAYLOAD_RECLAIM | BRIDGE_V4_PAYLOAD_LOCK_BIT,
            __ATOMIC_RELAXED);
        __atomic_store_n(&p->seq, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->beats, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->owner, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&p->lease, 0, __ATOMIC_RELAXED);
        __atomic_fetch_add(&h->payload_release_count, 1u, __ATOMIC_RELAXED);
        unlocked_state = BRIDGE_V4_PAYLOAD_FREE;
    }
    bridge_v4_payload_unlock(p, unlocked_state);
    bridge_v4_op_leave(h);
    return rc;
}

static inline int bridge_v4_payload_return_txn(BridgeV4Header *h,
                                               const BridgeV4Txn *t)
{
    if (!h || !t || !(t->flags & BRIDGE_V4_TXN_F_BURST) ||
        t->payload_slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
        t->payload_lease == 0u)
        return BRIDGE_V4_ERR_ARG;
    return bridge_v4_payload_return(h, t->payload_slot, t->generation,
                                    t->seq, t->payload_lease);
}

static inline int bridge_v4_payload_return_rsp(BridgeV4Header *h,
                                               const BridgeV4Rsp *r)
{
    if (!h || !r || r->payload_slot == BRIDGE_V4_NO_PAYLOAD ||
        r->payload_slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
        r->payload_lease == 0u)
        return BRIDGE_V4_ERR_ARG;
    return bridge_v4_payload_return(h, r->payload_slot, r->generation,
                                    r->seq, r->payload_lease);
}

static inline int bridge_v4_txn_validate(BridgeV4Header *h,
                                         const BridgeV4Txn *t)
{
    int has_payload;
    if (!h || !t || t->seq == 0)
        return BRIDGE_V4_ERR_ARG;
    if (!bridge_v4_session_ready(h))
        return BRIDGE_V4_ERR_NOT_NEGOTIATED;
    if (t->generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE))
        return BRIDGE_V4_ERR_STALE_GEN;
    if (t->endian != h->endian)
        return BRIDGE_V4_ERR_ENDIAN;
    if (!bridge_v4_order_is_valid(t->mem_order))
        return BRIDGE_V4_ERR_ORDER;
    if (t->size != 1 && t->size != 2 && t->size != 4 && t->size != 8)
        return BRIDGE_V4_ERR_ARG;
    if (t->len == 0 || t->len > BRIDGE_V4_MAX_BURST_BEATS)
        return BRIDGE_V4_ERR_ARG;
    has_payload = (t->flags & BRIDGE_V4_TXN_F_BURST) != 0u;
    if (has_payload && t->len < 2)
        return BRIDGE_V4_ERR_ARG;
    if (!has_payload && t->len != 1)
        return BRIDGE_V4_ERR_ARG;
    if (has_payload) {
        if (t->payload_slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
            t->payload_lease == 0u ||
            (t->payload_lease & BRIDGE_V4_PAYLOAD_TOKEN_BIT))
            return BRIDGE_V4_ERR_PAYLOAD;
    } else if (t->payload_slot != BRIDGE_V4_NO_PAYLOAD ||
               t->payload_lease != 0u) {
        return BRIDGE_V4_ERR_PAYLOAD;
    }
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_txn_push(BridgeV4Header *h, BridgeV4Queue *q,
                                     BridgeV4Txn *slots, const BridgeV4Txn *t)
{
    uint64_t tail, head;
    int rc, has_payload;
    if (!h || !q || !slots || !t)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 0);
    if (rc != BRIDGE_V4_OK)
        return rc;
    rc = bridge_v4_txn_validate(h, t);
    if (rc != BRIDGE_V4_OK) {
        bridge_v4_op_leave(h);
        return rc;
    }
    has_payload = (t->flags & BRIDGE_V4_TXN_F_BURST) != 0u;
    /* Establish queue in-flight ownership before attempting enqueue. */
    if (has_payload) {
        rc = bridge_v4_payload_acquire_queued(h, t->payload_slot,
                                              t->generation, t->seq,
                                              t->payload_lease, t->len);
        if (rc != BRIDGE_V4_OK) {
            bridge_v4_op_leave(h);
            return rc;
        }
        BRIDGE_V4_TEST_HOOK_CALL(30u, t->payload_slot);
    }
    rc = bridge_v4_queue_credit_take(q);
    if (rc != BRIDGE_V4_OK) {
        if (has_payload) {
            int rb = bridge_v4_payload_rollback_queued(
                h, t->payload_slot, t->generation, t->seq, t->payload_lease);
            if (rb != BRIDGE_V4_OK)
                rc = rb;
        }
        bridge_v4_op_leave(h);
        return rc;
    }
    tail = __atomic_load_n(&q->tail, __ATOMIC_RELAXED);
    head = __atomic_load_n(&q->head, __ATOMIC_ACQUIRE);
    if ((tail - head) >= q->depth) {
        bridge_v4_queue_credit_give(q);
        rc = BRIDGE_V4_ERR_FULL;
        if (has_payload) {
            int rb = bridge_v4_payload_rollback_queued(
                h, t->payload_slot, t->generation, t->seq, t->payload_lease);
            if (rb != BRIDGE_V4_OK)
                rc = rb;
        }
        bridge_v4_op_leave(h);
        return rc;
    }
    memcpy(&slots[tail & BRIDGE_V4_QUEUE_MASK], t, sizeof(*t));
    if (t->mem_order == BRIDGE_V4_ORDER_SEQ_CST)
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
    __atomic_store_n(&q->tail, tail + 1u, __ATOMIC_RELEASE);
    __atomic_fetch_add(&q->pushes, 1u, __ATOMIC_RELAXED);
    bridge_v4_op_leave(h);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_txn_pop(BridgeV4Header *h, BridgeV4Queue *q,
                                    BridgeV4Txn *slots, BridgeV4Txn *out)
{
    uint64_t head, tail;
    BridgeV4Txn tmp;
    uint32_t out_lease;
    int rc, has_payload;
    if (!h || !q || !slots)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 1);
    if (rc != BRIDGE_V4_OK)
        return rc;
    head = __atomic_load_n(&q->head, __ATOMIC_RELAXED);
    tail = __atomic_load_n(&q->tail, __ATOMIC_ACQUIRE);
    if (head == tail) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_EMPTY;
    }
    memcpy(&tmp, &slots[head & BRIDGE_V4_QUEUE_MASK], sizeof(tmp));
    if (tmp.generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        __atomic_store_n(&q->head, head + 1u, __ATOMIC_RELEASE);
        bridge_v4_queue_credit_give(q);
        __atomic_fetch_add(&q->pops, 1u, __ATOMIC_RELAXED);
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_STALE_GEN;
    }
    has_payload = (tmp.flags & BRIDGE_V4_TXN_F_BURST) != 0u;
    if (has_payload) {
        if (tmp.payload_slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
            tmp.payload_lease == 0u) {
            bridge_v4_op_leave(h);
            return BRIDGE_V4_ERR_PAYLOAD;
        }
        /* The popped descriptor must carry the consumer handoff token; out is
         * required so the reference cannot be silently dropped. */
        if (!out) {
            bridge_v4_op_leave(h);
            return BRIDGE_V4_ERR_ARG;
        }
        out_lease = tmp.payload_lease;
        rc = bridge_v4_payload_claim_consumer(h, tmp.payload_slot,
                                              tmp.generation, tmp.seq,
                                              tmp.payload_lease, &out_lease);
        if (rc != BRIDGE_V4_OK) {
            bridge_v4_op_leave(h);
            return rc;
        }
        tmp.payload_lease = out_lease;
    }
    if (out)
        *out = tmp;
    __atomic_store_n(&q->head, head + 1u, __ATOMIC_RELEASE);
    bridge_v4_queue_credit_give(q);
    __atomic_fetch_add(&q->pops, 1u, __ATOMIC_RELAXED);
    if (has_payload)
        BRIDGE_V4_TEST_HOOK_CALL(31u, tmp.payload_slot);
    bridge_v4_op_leave(h);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_rsp_push(BridgeV4Header *h, BridgeV4Queue *q,
                                     BridgeV4Rsp *slots, const BridgeV4Rsp *r)
{
    uint64_t tail, head;
    int rc, has_payload;
    if (!h || !q || !slots || !r || r->seq == 0)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 0);
    if (rc != BRIDGE_V4_OK)
        return rc;
    if (!bridge_v4_session_ready(h)) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_NOT_NEGOTIATED;
    }
    if (r->generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_STALE_GEN;
    }
    if (r->resp > 3u) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_ARG;
    }
    /* BridgeV4Rsp has no len/beats field: response payload push verifies
     * READY/lease/generation/seq but NOT response beat count or original
     * request length.  Higher-level correlation layer (not implemented in
     * ABI v4) must validate response beats against the original request. */
    has_payload = (r->payload_slot != BRIDGE_V4_NO_PAYLOAD);
    if (has_payload) {
        if (r->payload_slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
            r->payload_lease == 0u ||
            (r->payload_lease & BRIDGE_V4_PAYLOAD_TOKEN_BIT)) {
            bridge_v4_op_leave(h);
            return BRIDGE_V4_ERR_PAYLOAD;
        }
        rc = bridge_v4_payload_acquire_queued(h, r->payload_slot,
                                              r->generation, r->seq,
                                              r->payload_lease, 0u);
        if (rc != BRIDGE_V4_OK) {
            bridge_v4_op_leave(h);
            return rc;
        }
        BRIDGE_V4_TEST_HOOK_CALL(34u, r->payload_slot);
    } else if (r->payload_lease != 0u) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_PAYLOAD;
    }
    rc = bridge_v4_queue_credit_take(q);
    if (rc != BRIDGE_V4_OK) {
        if (has_payload) {
            int rb = bridge_v4_payload_rollback_queued(
                h, r->payload_slot, r->generation, r->seq, r->payload_lease);
            if (rb != BRIDGE_V4_OK)
                rc = rb;
        }
        bridge_v4_op_leave(h);
        return rc;
    }
    tail = __atomic_load_n(&q->tail, __ATOMIC_RELAXED);
    head = __atomic_load_n(&q->head, __ATOMIC_ACQUIRE);
    if ((tail - head) >= q->depth) {
        bridge_v4_queue_credit_give(q);
        rc = BRIDGE_V4_ERR_FULL;
        if (has_payload) {
            int rb = bridge_v4_payload_rollback_queued(
                h, r->payload_slot, r->generation, r->seq, r->payload_lease);
            if (rb != BRIDGE_V4_OK)
                rc = rb;
        }
        bridge_v4_op_leave(h);
        return rc;
    }
    memcpy(&slots[tail & BRIDGE_V4_QUEUE_MASK], r, sizeof(*r));
    __atomic_store_n(&q->tail, tail + 1u, __ATOMIC_RELEASE);
    __atomic_fetch_add(&q->pushes, 1u, __ATOMIC_RELAXED);
    bridge_v4_op_leave(h);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_rsp_pop(BridgeV4Header *h, BridgeV4Queue *q,
                                    BridgeV4Rsp *slots, BridgeV4Rsp *out)
{
    uint64_t head, tail;
    BridgeV4Rsp tmp;
    uint32_t out_lease;
    int rc, has_payload;
    if (!h || !q || !slots)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 1);
    if (rc != BRIDGE_V4_OK)
        return rc;
    head = __atomic_load_n(&q->head, __ATOMIC_RELAXED);
    tail = __atomic_load_n(&q->tail, __ATOMIC_ACQUIRE);
    if (head == tail) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_EMPTY;
    }
    memcpy(&tmp, &slots[head & BRIDGE_V4_QUEUE_MASK], sizeof(tmp));
    if (tmp.generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        __atomic_store_n(&q->head, head + 1u, __ATOMIC_RELEASE);
        bridge_v4_queue_credit_give(q);
        __atomic_fetch_add(&q->pops, 1u, __ATOMIC_RELAXED);
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_STALE_GEN;
    }
    has_payload = (tmp.payload_slot != BRIDGE_V4_NO_PAYLOAD);
    if (has_payload) {
        if (tmp.payload_slot >= BRIDGE_V4_PAYLOAD_SLOTS ||
            tmp.payload_lease == 0u) {
            bridge_v4_op_leave(h);
            return BRIDGE_V4_ERR_PAYLOAD;
        }
        if (!out) {
            bridge_v4_op_leave(h);
            return BRIDGE_V4_ERR_ARG;
        }
        out_lease = tmp.payload_lease;
        rc = bridge_v4_payload_claim_consumer(h, tmp.payload_slot,
                                              tmp.generation, tmp.seq,
                                              tmp.payload_lease, &out_lease);
        if (rc != BRIDGE_V4_OK) {
            bridge_v4_op_leave(h);
            return rc;
        }
        tmp.payload_lease = out_lease;
    }
    if (out)
        *out = tmp;
    __atomic_store_n(&q->head, head + 1u, __ATOMIC_RELEASE);
    bridge_v4_queue_credit_give(q);
    __atomic_fetch_add(&q->pops, 1u, __ATOMIC_RELAXED);
    if (has_payload)
        BRIDGE_V4_TEST_HOOK_CALL(31u, tmp.payload_slot);
    bridge_v4_op_leave(h);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_event_push(BridgeV4Header *h, uint64_t generation,
                                       uint32_t type, uint32_t line,
                                       uint32_t level, uint64_t data,
                                       uint32_t order, uint64_t timestamp_ps)
{
    BridgeV4Event ev;
    uint64_t tail, head;
    int rc;
    if (!h)
        return BRIDGE_V4_ERR_ARG;
    if (type < BRIDGE_V4_EV_IRQ_RISE || type > BRIDGE_V4_EV_RESTART)
        return BRIDGE_V4_ERR_ARG;
    if (type == BRIDGE_V4_EV_IRQ_RISE || type == BRIDGE_V4_EV_IRQ_FALL) {
        if (line >= BRIDGE_V4_MAX_IRQ_LINES)
            return BRIDGE_V4_ERR_ARG;
    }
    if (type == BRIDGE_V4_EV_SYNC_BARRIER && !bridge_v4_order_is_valid(order))
        return BRIDGE_V4_ERR_ORDER;
    rc = bridge_v4_op_enter(h, 0);
    if (rc != BRIDGE_V4_OK)
        return rc;
    if (!bridge_v4_session_ready(h)) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_NOT_NEGOTIATED;
    }
    if (generation != __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE)) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_STALE_GEN;
    }
    tail = __atomic_load_n(&h->event_tail, __ATOMIC_RELAXED);
    head = __atomic_load_n(&h->event_head, __ATOMIC_ACQUIRE);
    if ((tail - head) >= h->event_depth) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_EVENT_FULL;
    }
    memset(&ev, 0, sizeof(ev));
    ev.seq = __atomic_fetch_add(&h->event_seq, 1u, __ATOMIC_ACQ_REL) + 1u;
    ev.generation = generation;
    ev.data = data;
    ev.timestamp_ps = timestamp_ps;
    ev.type = type;
    ev.line = line;
    ev.level = level;
    ev.order = order;
    memcpy(&h->events[tail % BRIDGE_V4_EVENT_DEPTH], &ev, sizeof(ev));
    /* Update IRQ summary before publishing event_tail (release), so a consumer
     * that observes the event also observes consistent level/rise counters. */
    if (type == BRIDGE_V4_EV_IRQ_RISE || type == BRIDGE_V4_EV_IRQ_FALL) {
        uint64_t mask = 1ULL << line;
        uint64_t old;
        if (level)
            old = __atomic_fetch_or(&h->irq_levels, mask, __ATOMIC_ACQ_REL);
        else
            old = __atomic_fetch_and(&h->irq_levels, ~mask, __ATOMIC_ACQ_REL);
        if (type == BRIDGE_V4_EV_IRQ_RISE)
            __atomic_fetch_add(&h->irq_rise_count[line], 1u, __ATOMIC_RELEASE);
        if ((!!(old & mask)) != (!!level))
            __atomic_fetch_add(&h->irq_change_seq, 1u, __ATOMIC_RELEASE);
    }
    __atomic_store_n(&h->event_tail, tail + 1u, __ATOMIC_RELEASE);
    bridge_v4_op_leave(h);
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_event_pop(BridgeV4Header *h, BridgeV4Event *out)
{
    uint64_t head, tail;
    BridgeV4Event tmp;
    int rc, stale;
    if (!h || !out)
        return BRIDGE_V4_ERR_ARG;
    rc = bridge_v4_op_enter(h, 1);
    if (rc != BRIDGE_V4_OK)
        return rc;
    head = __atomic_load_n(&h->event_head, __ATOMIC_RELAXED);
    tail = __atomic_load_n(&h->event_tail, __ATOMIC_ACQUIRE);
    if (head == tail) {
        bridge_v4_op_leave(h);
        return BRIDGE_V4_ERR_EMPTY;
    }
    memcpy(&tmp, &h->events[head % BRIDGE_V4_EVENT_DEPTH], sizeof(tmp));
    stale = tmp.generation !=
            __atomic_load_n(&h->generation, __ATOMIC_ACQUIRE);
    __atomic_store_n(&h->event_head, head + 1u, __ATOMIC_RELEASE);
    bridge_v4_op_leave(h);
    if (stale)
        return BRIDGE_V4_ERR_STALE_GEN;
    *out = tmp;
    return BRIDGE_V4_OK;
}

static inline int bridge_v4_barrier(BridgeV4Header *h, uint64_t generation,
                                    uint32_t order, uint64_t data)
{
    int rc;
    if (!h || !bridge_v4_order_is_valid(order))
        return BRIDGE_V4_ERR_ORDER;
    rc = bridge_v4_event_push(h, generation, BRIDGE_V4_EV_SYNC_BARRIER, 0, 0,
                              data, order, 0);
    if (rc != BRIDGE_V4_OK)
        return rc;
    if (order == BRIDGE_V4_ORDER_SEQ_CST)
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
    else if (order == BRIDGE_V4_ORDER_ACQUIRE_RELEASE)
        __atomic_thread_fence(__ATOMIC_ACQ_REL);
    return BRIDGE_V4_OK;
}

#ifdef __cplusplus
}
#endif

#endif /* BRIDGE_ABI_V4_H */
