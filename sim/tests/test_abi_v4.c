/*
 * test_abi_v4.c - AXI-12 ABI v4 unit/regression test (no QEMU/VCS needed).
 *
 * Covers version/cap/endianness negotiation, independent forward/reverse
 * request/response queues, credits, quiesce/drain/ack restart lifecycle,
 * payload publication/reclaim ordering and concurrency, stale generation
 * isolation, memory-order/barriers and ordered IRQ/sync events.
 */
#define BRIDGE_V4_TEST_HOOK 1
#include "bridge_abi_v4.h"

#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int checks;
static int errors;

#define CHECK(cond, msg) do { \
    checks++; \
    if (!(cond)) { \
        errors++; \
        fprintf(stderr, "ABI_V4_ERROR: %s (line %d)\n", (msg), __LINE__); \
    } \
} while (0)

/* Deterministic test hook for R3 interleavings (compiled only because
 * BRIDGE_V4_TEST_HOOK is defined before including the header).  Production
 * builds without the macro compile the hook calls away. */
static pthread_mutex_t r3_hook_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t r3_hook_cv = PTHREAD_COND_INITIALIZER;
static uint32_t r3_hook_point;
static int r3_hook_armed;
static int r3_hook_reached;
static int r3_hook_release_flag;

void bridge_v4_test_hook(uint32_t point, uint32_t value)
{
    (void)value;
    pthread_mutex_lock(&r3_hook_mu);
    if (r3_hook_armed && point == r3_hook_point) {
        r3_hook_armed = 0;
        r3_hook_reached = 1;
        pthread_cond_broadcast(&r3_hook_cv);
        while (!r3_hook_release_flag)
            pthread_cond_wait(&r3_hook_cv, &r3_hook_mu);
    }
    pthread_mutex_unlock(&r3_hook_mu);
}

static void r3_hook_arm(uint32_t point)
{
    pthread_mutex_lock(&r3_hook_mu);
    r3_hook_point = point;
    r3_hook_reached = 0;
    r3_hook_release_flag = 0;
    r3_hook_armed = 1;
    pthread_mutex_unlock(&r3_hook_mu);
}

static void r3_hook_wait_reached(void)
{
    pthread_mutex_lock(&r3_hook_mu);
    while (!r3_hook_reached)
        pthread_cond_wait(&r3_hook_cv, &r3_hook_mu);
    pthread_mutex_unlock(&r3_hook_mu);
}

static void r3_hook_release(void)
{
    pthread_mutex_lock(&r3_hook_mu);
    r3_hook_armed = 0;
    r3_hook_release_flag = 1;
    pthread_cond_broadcast(&r3_hook_cv);
    pthread_mutex_unlock(&r3_hook_mu);
}

static BridgeV4Txn make_txn(uint64_t gen, uint64_t seq, uint32_t flags)
{
    BridgeV4Txn t;
    memset(&t, 0, sizeof(t));
    t.seq = seq;
    t.generation = gen;
    t.flags = flags;
    t.endian = BRIDGE_V4_ENDIAN_LITTLE;
    t.mem_order = BRIDGE_V4_ORDER_ACQUIRE_RELEASE;
    t.size = 8;
    t.len = (flags & BRIDGE_V4_TXN_F_BURST) ? 4 : 1;
    t.id = (uint32_t)(seq & 0xf);
    t.requester_id = 0x12340000u | (uint32_t)(seq & 0xff);
    t.port_id = (uint32_t)(seq % 3);
    t.payload_slot = BRIDGE_V4_NO_PAYLOAD;
    t.addr = 0x40000000ULL + (seq << 4);
    t.wdata = 0x1122334455667788ULL ^ seq;
    t.wstrb = 0xff;
    return t;
}

static BridgeV4Rsp make_rsp(uint64_t gen, uint64_t seq)
{
    BridgeV4Rsp r;
    memset(&r, 0, sizeof(r));
    r.seq = seq;
    r.generation = gen;
    r.resp = 0;
    r.port_id = (uint32_t)(seq % 3);
    r.requester_id = 0x12340000u | (uint32_t)(seq & 0xff);
    r.payload_slot = BRIDGE_V4_NO_PAYLOAD;
    r.rdata = 0xdeadbeef00000000ULL | seq;
    return r;
}

static int init_negotiated(BridgeV4Header *h, uint64_t gen)
{
    BridgeV4PeerInfo peer;
    BridgeV4Negotiated neg;
    int rc = bridge_v4_init(h, gen, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_LITTLE);
    if (rc != BRIDGE_V4_OK)
        return rc;
    memset(&peer, 0, sizeof(peer));
    peer.min_version = 4;
    peer.max_version = 4;
    peer.caps = BRIDGE_V4_CAP_ALL;
    peer.endian = BRIDGE_V4_ENDIAN_LITTLE;
    peer.generation = gen;
    return bridge_v4_negotiate(h, &peer, &neg);
}

static void test_negotiation(void)
{
    BridgeV4Header h, h2;
    BridgeV4PeerInfo peer;
    BridgeV4Negotiated neg;
    BridgeV4Txn t;
    int rc;

    rc = bridge_v4_init(&h, 7, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_LITTLE);
    CHECK(rc == BRIDGE_V4_OK, "init ok");
    CHECK(h.magic == BRIDGE_V4_MAGIC && h.version == BRIDGE_V4_VERSION &&
          h.struct_size == sizeof(BridgeV4Header), "header identity");
    CHECK(h.fwd_req_q.credits == BRIDGE_V4_QUEUE_DEPTH &&
          h.rev_req_q.credits == BRIDGE_V4_QUEUE_DEPTH &&
          h.fwd_rsp_q.credits == BRIDGE_V4_QUEUE_DEPTH &&
          h.rev_rsp_q.credits == BRIDGE_V4_QUEUE_DEPTH, "initial credits");
    /* Unnegotiated header rejects data-plane operations (INC-06). */
    t = make_txn(7, 1, 0);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_NOT_NEGOTIATED, "unnegotiated txn push rejected");
    CHECK(bridge_v4_event_push(&h, 7, BRIDGE_V4_EV_FINISH, 0, 0, 0, 0, 0) ==
          BRIDGE_V4_ERR_NOT_NEGOTIATED, "unnegotiated event push rejected");
    peer.min_version = 4; peer.max_version = 4; peer.caps = BRIDGE_V4_CAP_ALL;
    peer.endian = BRIDGE_V4_ENDIAN_LITTLE; peer.generation = 7;
    rc = bridge_v4_negotiate(&h, &peer, &neg);
    CHECK(rc == BRIDGE_V4_OK, "negotiation accepted");
    CHECK(neg.version == 4 && neg.caps == BRIDGE_V4_CAP_ALL &&
          neg.endian == BRIDGE_V4_ENDIAN_LITTLE && neg.generation == 7,
          "negotiated values");
    CHECK(h.negotiation_state == BRIDGE_V4_NEG_ACCEPTED, "negotiation state");
    rc = bridge_v4_negotiate(&h, &peer, &neg);
    CHECK(rc == BRIDGE_V4_ERR_ARG, "second negotiation rejected");

    /* Version mismatch/rejected header also blocks data-plane operations. */
    bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_LITTLE);
    peer.min_version = 3; peer.max_version = 3;
    rc = bridge_v4_negotiate(&h2, &peer, &neg);
    CHECK(rc == BRIDGE_V4_ERR_VERSION, "version mismatch rejected");
    CHECK(h2.negotiation_state == BRIDGE_V4_NEG_REJECTED, "version reject state");
    CHECK(bridge_v4_txn_push(&h2, &h2.fwd_req_q, h2.fwd_req, &t) ==
          BRIDGE_V4_ERR_NOT_NEGOTIATED, "rejected header rejects txn push");

    bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_LITTLE);
    peer.min_version = 4; peer.max_version = 4;
    peer.endian = BRIDGE_V4_ENDIAN_BIG;
    rc = bridge_v4_negotiate(&h2, &peer, &neg);
    CHECK(rc == BRIDGE_V4_ERR_ENDIAN, "endianness mismatch rejected");

    bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_LITTLE);
    peer.endian = BRIDGE_V4_ENDIAN_LITTLE; peer.generation = 8;
    rc = bridge_v4_negotiate(&h2, &peer, &neg);
    CHECK(rc == BRIDGE_V4_ERR_GENERATION, "generation mismatch rejected");

    bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_LITTLE);
    peer.generation = 7; peer.caps = BRIDGE_V4_CAP_ALL & ~BRIDGE_V4_CAP_BURST;
    rc = bridge_v4_negotiate(&h2, &peer, &neg);
    CHECK(rc == BRIDGE_V4_ERR_CAPS, "missing required cap rejected");

    rc = bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL & ~BRIDGE_V4_CAP_BURST,
                        BRIDGE_V4_ENDIAN_LITTLE);
    CHECK(rc == BRIDGE_V4_ERR_CAPS, "init rejects missing required caps");
    rc = bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL, 7);
    CHECK(rc == BRIDGE_V4_ERR_ARG, "init rejects invalid endian");
    CHECK(bridge_v4_init(&h2, 7, BRIDGE_V4_CAP_ALL, BRIDGE_V4_ENDIAN_BIG) ==
          BRIDGE_V4_OK, "init can represent peer big-endian header");
    peer.caps = BRIDGE_V4_CAP_ALL; peer.endian = BRIDGE_V4_ENDIAN_LITTLE;
    rc = bridge_v4_negotiate(&h2, &peer, &neg);
    CHECK(rc == BRIDGE_V4_ERR_ENDIAN, "big-endian header rejects little peer");
}

static void test_queues_and_credits(void)
{
    BridgeV4Header h;
    BridgeV4Txn t, out;
    BridgeV4Rsp r, rout;
    int rc = init_negotiated(&h, 11);
    CHECK(rc == BRIDGE_V4_OK, "queues setup negotiated");
    for (uint64_t i = 1; i <= BRIDGE_V4_QUEUE_DEPTH; i++) {
        t = make_txn(11, i, 0);
        rc = bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t);
        CHECK(rc == BRIDGE_V4_OK, "forward req push within credits");
    }
    CHECK(bridge_v4_queue_credits(&h.fwd_req_q) == 0, "forward credits exhausted");
    t = make_txn(11, 99, 0);
    rc = bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t);
    CHECK(rc == BRIDGE_V4_ERR_NO_CREDIT, "forward req rejected without credit");

    t = make_txn(11, 201, 0);
    rc = bridge_v4_txn_push(&h, &h.rev_req_q, h.rev_req, &t);
    CHECK(rc == BRIDGE_V4_OK, "reverse request independent of forward full");
    r = make_rsp(11, 301);
    rc = bridge_v4_rsp_push(&h, &h.fwd_rsp_q, h.fwd_rsp, &r);
    CHECK(rc == BRIDGE_V4_OK, "forward response queue independent");
    r = make_rsp(11, 302);
    rc = bridge_v4_rsp_push(&h, &h.rev_rsp_q, h.rev_rsp, &r);
    CHECK(rc == BRIDGE_V4_OK, "reverse response queue independent");

    for (uint64_t i = 1; i <= BRIDGE_V4_QUEUE_DEPTH; i++) {
        rc = bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out);
        CHECK(rc == BRIDGE_V4_OK && out.seq == i && out.id == (i & 0xf) &&
              out.requester_id == (0x12340000u | i) &&
              out.port_id == (i % 3), "forward pop FIFO metadata");
    }
    CHECK(bridge_v4_queue_credits(&h.fwd_req_q) == BRIDGE_V4_QUEUE_DEPTH,
          "credits restored after pop");
    rc = bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out);
    CHECK(rc == BRIDGE_V4_ERR_EMPTY, "empty queue pop");

    rc = bridge_v4_txn_pop(&h, &h.rev_req_q, h.rev_req, &out);
    CHECK(rc == BRIDGE_V4_OK && out.seq == 201, "reverse req pop");
    rc = bridge_v4_rsp_pop(&h, &h.fwd_rsp_q, h.fwd_rsp, &rout);
    CHECK(rc == BRIDGE_V4_OK && rout.seq == 301 && rout.rdata ==
          (0xdeadbeef00000000ULL | 301), "forward rsp pop");
    rc = bridge_v4_rsp_pop(&h, &h.rev_rsp_q, h.rev_rsp, &rout);
    CHECK(rc == BRIDGE_V4_OK && rout.seq == 302, "reverse rsp pop");

    t = make_txn(11, 401, 0); t.mem_order = 7;
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_ORDER, "invalid memory order rejected");
    t = make_txn(11, 402, 0); t.endian = BRIDGE_V4_ENDIAN_BIG;
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_ENDIAN, "descriptor endian mismatch rejected");
    t = make_txn(10, 403, 0);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_STALE_GEN, "stale generation push rejected");
    t = make_txn(11, 404, 0); t.size = 3;
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_ARG, "invalid beat size rejected");
    t = make_txn(11, 405, 0); t.len = 2;
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_ARG, "non-burst len!=1 rejected");
    t = make_txn(11, 406, BRIDGE_V4_TXN_F_BURST);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_PAYLOAD, "burst without payload rejected");
    t = make_txn(11, 407, 0); t.seq = 0;
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_ARG, "zero seq rejected");
    r = make_rsp(11, 408); r.resp = 4;
    CHECK(bridge_v4_rsp_push(&h, &h.fwd_rsp_q, h.fwd_rsp, &r) ==
          BRIDGE_V4_ERR_ARG, "invalid response encoding rejected");
}

static void test_payload_pool(void)
{
    BridgeV4Header h;
    BridgeV4Txn t, out;
    BridgeV4Rsp r, rout;
    BridgeV4PayloadHandle slot_h, slots_h[BRIDGE_V4_PAYLOAD_SLOTS], tmp_h, bad_h;
    uint32_t slot;
    int rc = init_negotiated(&h, 21);
    CHECK(rc == BRIDGE_V4_OK, "payload setup negotiated");
    CHECK(bridge_v4_payload_alloc(&h, 21, 1, 0u, &tmp_h) ==
          BRIDGE_V4_ERR_ARG, "payload alloc requires nonzero owner");
    CHECK(bridge_v4_payload_alloc(&h, 21, 1, 1u, NULL) ==
          BRIDGE_V4_ERR_ARG, "payload alloc requires handle output");
    rc = bridge_v4_payload_alloc(&h, 21, 4, 1u, &slot_h);
    CHECK(rc == BRIDGE_V4_OK && slot_h.slot < BRIDGE_V4_PAYLOAD_SLOTS &&
          slot_h.owner == 1u && slot_h.lease != 0u,
          "payload alloc returns bound handle");
    slot = slot_h.slot;
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_ALLOC, "payload ALLOC state");
    CHECK(h.payload[slot].owner == 1u && h.payload[slot].lease == slot_h.lease &&
          h.payload[slot].generation == 21u, "payload lease metadata published");
    for (uint32_t i = 0; i < 4; i++) {
        h.payload[slot].data[i] = 0xa000000000000000ULL | i;
        h.payload[slot].strb[i] = (uint8_t)(0xff >> i);
    }
    rc = bridge_v4_payload_commit(&h, &slot_h, 501);
    CHECK(rc == BRIDGE_V4_OK &&
          __atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY, "payload commit READY");
    CHECK(h.payload[slot].seq == 501, "payload seq complete before READY");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 500) ==
          BRIDGE_V4_ERR_STALE_GEN, "release wrong seq rejected");
    bad_h = slot_h; bad_h.generation = 20u;
    CHECK(bridge_v4_payload_release(&h, &bad_h, 501) ==
          BRIDGE_V4_ERR_STALE_GEN, "release wrong generation rejected");
    bad_h = slot_h; bad_h.lease ^= 0x55u;
    CHECK(bridge_v4_payload_release(&h, &bad_h, 501) ==
          BRIDGE_V4_ERR_STALE_LEASE, "release wrong lease rejected");
    bad_h = slot_h; bad_h.owner = slot_h.owner + 1u;
    CHECK(bridge_v4_payload_release(&h, &bad_h, 501) ==
          BRIDGE_V4_ERR_STALE_LEASE, "release wrong owner rejected");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY, "failed release keeps slot READY");

    t = make_txn(21, 501, BRIDGE_V4_TXN_F_BURST | BRIDGE_V4_TXN_F_WRITE);
    t.len = 4; t.payload_slot = slot; t.payload_lease = slot_h.lease;
    rc = bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t);
    CHECK(rc == BRIDGE_V4_OK, "burst request references committed payload");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT),
          "payload queued ownership");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 501) ==
          BRIDGE_V4_ERR_PAYLOAD_IN_USE, "early producer release while queued rejected");
    CHECK(bridge_v4_payload_return_txn(&h, &t) ==
          BRIDGE_V4_ERR_PAYLOAD_IN_USE, "producer descriptor cannot return queued payload");
    rc = bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out);
    CHECK(rc == BRIDGE_V4_OK && out.seq == 501 && out.len == 4 &&
          out.payload_slot == slot &&
          out.payload_lease ==
              (BRIDGE_V4_PAYLOAD_TOKEN_BIT | slot_h.lease),
          "burst request pop hands consumer token");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_CONSUMER_BIT),
          "payload consumer ownership");
    CHECK(h.payload[slot].data[2] == 0xa000000000000002ULL &&
          h.payload[slot].strb[2] == 0x3f, "payload content preserved");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 501) ==
          BRIDGE_V4_ERR_PAYLOAD_IN_USE, "producer release blocked after pop/read");
    CHECK(bridge_v4_payload_return_txn(&h, &t) ==
          BRIDGE_V4_ERR_STALE_LEASE, "producer descriptor copy cannot return popped payload");
    rc = bridge_v4_payload_return_txn(&h, &out);
    CHECK(rc == BRIDGE_V4_OK &&
          __atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_FREE, "consumer return reclaims FREE");
    CHECK(h.payload[slot].seq == 0 && h.payload[slot].owner == 0 &&
          h.payload[slot].lease == 0, "return clears metadata before FREE");
    CHECK(h.payload_release_count == 1, "reclaim counter");

    rc = bridge_v4_payload_alloc(&h, 21, 2, 2u, &slot_h);
    CHECK(rc == BRIDGE_V4_OK, "read payload alloc");
    slot = slot_h.slot;
    h.payload[slot].data[0] = 0x1111; h.payload[slot].strb[0] = 0xff;
    CHECK(bridge_v4_payload_commit(&h, &slot_h, 502) == BRIDGE_V4_OK,
          "read payload commit");
    r = make_rsp(21, 502); r.payload_slot = slot;
    r.payload_lease = slot_h.lease;
    CHECK(bridge_v4_rsp_push(&h, &h.fwd_rsp_q, h.fwd_rsp, &r) == BRIDGE_V4_OK,
          "read burst response push");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 502) ==
          BRIDGE_V4_ERR_PAYLOAD_IN_USE,
          "read payload early release while response queued rejected");
    CHECK(bridge_v4_rsp_pop(&h, &h.fwd_rsp_q, h.fwd_rsp, &rout) == BRIDGE_V4_OK &&
          rout.payload_slot == slot &&
          rout.payload_lease ==
              (BRIDGE_V4_PAYLOAD_TOKEN_BIT | slot_h.lease),
          "read burst response pop hands consumer token");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 502) ==
          BRIDGE_V4_ERR_PAYLOAD_IN_USE,
          "read payload release blocked after pop");
    CHECK(bridge_v4_payload_return_rsp(&h, &r) == BRIDGE_V4_ERR_STALE_LEASE,
          "producer response descriptor cannot return popped payload");
    CHECK(bridge_v4_payload_return_rsp(&h, &rout) == BRIDGE_V4_OK,
          "read payload consumer return");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_FREE, "read payload reclaimed FREE");

    /* Both directions with the SAME seq use independent payload slots. */
    {
        BridgeV4PayloadHandle sf, sr;
        BridgeV4Txn tf = make_txn(21, 77, BRIDGE_V4_TXN_F_BURST | BRIDGE_V4_TXN_F_WRITE);
        BridgeV4Txn tr = make_txn(21, 77, BRIDGE_V4_TXN_F_BURST);
        BridgeV4Txn of, orx;
        tf.len = 2; tr.len = 2;
        CHECK(bridge_v4_payload_alloc(&h, 21, 2, 1u, &sf) == BRIDGE_V4_OK,
              "dual-dir fwd payload alloc");
        CHECK(bridge_v4_payload_alloc(&h, 21, 2, 2u, &sr) == BRIDGE_V4_OK,
              "dual-dir rev payload alloc");
        CHECK(sf.slot != sr.slot && sf.lease != sr.lease,
              "dual-dir separate slots/leases");
        h.payload[sf.slot].data[0] = 0xf0; h.payload[sf.slot].strb[0] = 0xff;
        h.payload[sr.slot].data[0] = 0x0f; h.payload[sr.slot].strb[0] = 0xff;
        CHECK(bridge_v4_payload_commit(&h, &sf, 77) == BRIDGE_V4_OK,
              "dual-dir fwd commit");
        CHECK(bridge_v4_payload_commit(&h, &sr, 77) == BRIDGE_V4_OK,
              "dual-dir rev commit");
        tf.payload_slot = sf.slot; tr.payload_slot = sr.slot;
        tf.payload_lease = sf.lease; tr.payload_lease = sr.lease;
        CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &tf) == BRIDGE_V4_OK &&
              bridge_v4_txn_push(&h, &h.rev_req_q, h.rev_req, &tr) == BRIDGE_V4_OK,
              "dual-dir same-seq push");
        CHECK(bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &of) == BRIDGE_V4_OK &&
              bridge_v4_txn_pop(&h, &h.rev_req_q, h.rev_req, &orx) == BRIDGE_V4_OK &&
              of.payload_slot == sf.slot && orx.payload_slot == sr.slot &&
              of.payload_lease == (BRIDGE_V4_PAYLOAD_TOKEN_BIT | sf.lease) &&
              orx.payload_lease == (BRIDGE_V4_PAYLOAD_TOKEN_BIT | sr.lease),
              "dual-dir same-seq pop slots/tokens");
        CHECK(bridge_v4_payload_return_txn(&h, &of) == BRIDGE_V4_OK &&
              bridge_v4_payload_return_txn(&h, &orx) == BRIDGE_V4_OK,
              "dual-dir same-seq consumer return");
    }

    for (uint32_t i = 0; i < BRIDGE_V4_PAYLOAD_SLOTS; i++) {
        rc = bridge_v4_payload_alloc(&h, 21, 1, i + 1u, &slots_h[i]);
        CHECK(rc == BRIDGE_V4_OK, "pool fill alloc");
    }
    rc = bridge_v4_payload_alloc(&h, 21, 1, 9u, &tmp_h);
    CHECK(rc == BRIDGE_V4_ERR_PAYLOAD, "pool exhaustion rejected");
    CHECK(bridge_v4_payload_commit(&h, &slots_h[0], 503) == BRIDGE_V4_OK,
          "commit slot0");
    CHECK(bridge_v4_payload_release(&h, &slots_h[0], 503) == BRIDGE_V4_OK,
          "release slot0");
    rc = bridge_v4_payload_alloc(&h, 21, 1, 10u, &slot_h);
    CHECK(rc == BRIDGE_V4_OK && slot_h.slot == slots_h[0].slot &&
          slot_h.lease != slots_h[0].lease, "alloc after reclaim new lease");
    CHECK(bridge_v4_payload_commit(&h, &slot_h, 504) == BRIDGE_V4_OK &&
          bridge_v4_payload_release(&h, &slot_h, 504) == BRIDGE_V4_OK,
          "reclaimed slot reusable");
    CHECK(bridge_v4_payload_release(&h, &slots_h[0], 503) ==
          BRIDGE_V4_ERR_STALE_LEASE, "stale handle cannot release recycled slot");
    for (uint32_t i = 1; i < BRIDGE_V4_PAYLOAD_SLOTS; i++) {
        bridge_v4_payload_commit(&h, &slots_h[i], 600 + i);
        bridge_v4_payload_release(&h, &slots_h[i], 600 + i);
    }
    CHECK(bridge_v4_payload_alloc(&h, 21, BRIDGE_V4_MAX_BURST_BEATS + 1, 1u, &slot_h) ==
          BRIDGE_V4_ERR_ARG, "oversize payload request rejected");
    CHECK(bridge_v4_payload_alloc(&h, 20, 1, 1u, &slot_h) ==
          BRIDGE_V4_ERR_STALE_GEN, "stale generation payload alloc rejected");
    CHECK(bridge_v4_payloads_free(&h), "payload pool fully reclaimed");
}

/* R2-03: uncommitted ALLOC lease cancellation during QUIESCING, stale handle
 * rejection across same-generation slot reuse and post-restart generation. */
static void test_payload_lease_cancel_and_stale_handle(void)
{
    BridgeV4Header h;
    BridgeV4PayloadHandle h1, h2, h3, bad;
    uint64_t new_gen = 0;
    uint32_t slot;
    int rc = init_negotiated(&h, 71);
    CHECK(rc == BRIDGE_V4_OK, "cancel test setup negotiated");

    rc = bridge_v4_payload_alloc(&h, 71, 2, 0x11u, &h1);
    CHECK(rc == BRIDGE_V4_OK, "cancel test initial alloc");
    slot = h1.slot;
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_ALLOC, "cancel test starts ALLOC");
    rc = bridge_v4_quiesce_begin(&h, 71);
    CHECK(rc == BRIDGE_V4_OK, "cancel test quiesce begin");
    /* R2-03 sequence: commit is rejected while QUIESCING; release requires
     * READY, but cancel returns the uncommitted lease safely. */
    CHECK(bridge_v4_payload_commit(&h, &h1, 1) == BRIDGE_V4_ERR_BUSY,
          "R2-03 commit rejected during QUIESCING");
    CHECK(bridge_v4_payload_release(&h, &h1, 1) == BRIDGE_V4_ERR_PAYLOAD,
          "R2-03 release rejects uncommitted ALLOC");
    CHECK(bridge_v4_quiesce_ack(&h, 71, BRIDGE_V4_SIDE_QEMU) ==
          BRIDGE_V4_ERR_NOT_DRAINED, "R2-03 uncommitted lease blocks ack");
    CHECK(bridge_v4_payload_cancel(&h, &h1) == BRIDGE_V4_OK,
          "R2-03 cancel uncommitted lease during QUIESCING");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_FREE, "R2-03 cancel publishes FREE");
    CHECK(h.payload[slot].owner == 0 && h.payload[slot].lease == 0 &&
          h.payload[slot].seq == 0, "R2-03 cancel clears lease metadata");
    CHECK(h.payload_alloc_count == 1 && h.payload_release_count == 1,
          "R2-03 cancel counted as reclaim return");
    CHECK(bridge_v4_payloads_free(&h), "R2-03 pool free after cancel");
    CHECK(bridge_v4_payload_cancel(&h, &h1) == BRIDGE_V4_ERR_STALE_LEASE,
          "R2-03 double cancel rejected stale lease");
    CHECK(bridge_v4_payload_release(&h, &h1, 1) == BRIDGE_V4_ERR_STALE_LEASE,
          "R2-03 stale release after cancel rejected");
    CHECK(bridge_v4_payload_commit(&h, &h1, 1) == BRIDGE_V4_ERR_BUSY,
          "R2-03 commit still gate-rejected during QUIESCING after cancel");
    CHECK(bridge_v4_quiesce_ack(&h, 71, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK,
          "R2-03 qemu ack after cancel");
    CHECK(bridge_v4_quiesce_ack(&h, 71, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "R2-03 sv ack after cancel");
    rc = bridge_v4_restart(&h, 71, &new_gen);
    CHECK(rc == BRIDGE_V4_OK && new_gen == 72 && h.generation == 72 &&
          h.restart_count == 1, "R2-03 restart succeeds after cancel");
    CHECK(bridge_v4_payload_cancel(&h, &h1) == BRIDGE_V4_ERR_STALE_GEN,
          "R2-03 old-generation handle returns stale generation");
    CHECK(bridge_v4_payload_commit(&h, &h1, 1) == BRIDGE_V4_ERR_STALE_GEN &&
          bridge_v4_payload_release(&h, &h1, 1) == BRIDGE_V4_ERR_STALE_GEN,
          "R2-03 old-generation commit/release rejected");

    /* Same-generation slot recycling: stale handle must never touch new lease. */
    CHECK(bridge_v4_payload_alloc(&h, 72, 1, 0x21u, &h1) == BRIDGE_V4_OK,
          "reuse test alloc h1");
    slot = h1.slot;
    CHECK(bridge_v4_payload_cancel(&h, &h1) == BRIDGE_V4_OK,
          "reuse test cancel h1 in ACTIVE");
    CHECK(bridge_v4_payload_alloc(&h, 72, 1, 0x21u, &h2) == BRIDGE_V4_OK,
          "reuse test alloc h2");
    CHECK(h2.slot == slot && h2.lease != h1.lease,
          "reuse test same slot gets new lease");
    CHECK(bridge_v4_payload_cancel(&h, &h1) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_commit(&h, &h1, 77) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_release(&h, &h1, 77) == BRIDGE_V4_ERR_STALE_LEASE,
          "reuse test stale h1 rejected for cancel/commit/release");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_ALLOC && h.payload[slot].lease == h2.lease,
          "reuse test stale h1 leaves h2 untouched");
    CHECK(bridge_v4_payload_commit(&h, &h2, 77) == BRIDGE_V4_OK,
          "reuse test commit h2");
    bad = h2; bad.owner ^= 1u;
    CHECK(bridge_v4_payload_cancel(&h, &bad) == BRIDGE_V4_ERR_STALE_LEASE,
          "reuse test wrong owner rejected");
    CHECK(bridge_v4_payload_cancel(&h, &h2) == BRIDGE_V4_ERR_PAYLOAD,
          "reuse test cannot cancel committed READY payload");
    CHECK(bridge_v4_payload_release(&h, &h1, 77) == BRIDGE_V4_ERR_STALE_LEASE,
          "reuse test stale h1 cannot release reused READY slot same seq");
    CHECK(__atomic_load_n(&h.payload[slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY, "reuse test READY preserved after stale calls");
    CHECK(bridge_v4_payload_release(&h, &h2, 77) == BRIDGE_V4_OK,
          "reuse test release h2");
    CHECK(bridge_v4_payload_alloc(&h, 72, 1, 0x22u, &h3) == BRIDGE_V4_OK,
          "reuse test alloc h3");
    CHECK(bridge_v4_payload_release(&h, &h2, 77) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_cancel(&h, &h2) == BRIDGE_V4_ERR_STALE_LEASE,
          "reuse test stale h2 rejected after recycle");
    CHECK(bridge_v4_payload_commit(&h, &h3, 78) == BRIDGE_V4_OK &&
          bridge_v4_payload_release(&h, &h3, 78) == BRIDGE_V4_OK,
          "reuse test h3 normal lifecycle");
    bad = h2; bad.generation = 71u;
    CHECK(bridge_v4_payload_cancel(&h, &bad) == BRIDGE_V4_ERR_STALE_GEN,
          "wrong generation handle returns stale generation");
    bad = h2; bad.slot = BRIDGE_V4_PAYLOAD_SLOTS;
    CHECK(bridge_v4_payload_cancel(&h, &bad) == BRIDGE_V4_ERR_ARG,
          "out-of-range handle slot rejected");
    bad = h2; bad.owner = 0u;
    CHECK(bridge_v4_payload_cancel(&h, &bad) == BRIDGE_V4_ERR_ARG,
          "zero owner handle rejected");
    bad = h2; bad.lease = 0u;
    CHECK(bridge_v4_payload_cancel(&h, &bad) == BRIDGE_V4_ERR_ARG,
          "zero lease handle rejected");
    CHECK(bridge_v4_payloads_free(&h), "cancel/stale test final pool free");
}

static void test_events_and_barriers(void)
{
    BridgeV4Header h;
    BridgeV4Event ev;
    int rc = init_negotiated(&h, 31);
    CHECK(rc == BRIDGE_V4_OK, "events setup negotiated");
    rc = bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_RISE, 3, 1, 0, 0, 100);
    CHECK(rc == BRIDGE_V4_OK, "irq rise event push");
    rc = bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_RISE, 3, 1, 0, 0, 101);
    CHECK(rc == BRIDGE_V4_OK, "repeat irq rise event push");
    rc = bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_FALL, 3, 0, 0, 0, 102);
    CHECK(rc == BRIDGE_V4_OK, "irq fall event push");
    rc = bridge_v4_barrier(&h, 31, BRIDGE_V4_ORDER_ACQUIRE_RELEASE, 0x1234);
    CHECK(rc == BRIDGE_V4_OK, "acquire-release barrier event");
    rc = bridge_v4_barrier(&h, 31, BRIDGE_V4_ORDER_SEQ_CST, 0x5678);
    CHECK(rc == BRIDGE_V4_OK, "seq-cst barrier event");
    CHECK(bridge_v4_barrier(&h, 31, 9, 0) == BRIDGE_V4_ERR_ORDER,
          "invalid barrier order rejected");
    CHECK(bridge_v4_event_push(&h, 30, BRIDGE_V4_EV_IRQ_RISE, 3, 1, 0, 0, 0) ==
          BRIDGE_V4_ERR_STALE_GEN, "old-generation event push rejected");
    rc = bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_FINISH, 0, 0, 0x4242, 0, 103);
    CHECK(rc == BRIDGE_V4_OK, "finish event push");
    CHECK(h.irq_rise_count[3] == 2, "irq rise counter");
    CHECK(h.irq_levels == 0, "irq final level");
    CHECK(h.irq_change_seq == 2, "irq change count");

    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_OK && ev.type == BRIDGE_V4_EV_IRQ_RISE &&
          ev.line == 3 && ev.level == 1 && ev.seq == 1 && ev.generation == 31 &&
          ev.timestamp_ps == 100, "event pop 1");
    CHECK(h.irq_levels == 0 && h.irq_rise_count[3] == 2,
          "event pop sees consistent IRQ summary");
    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_OK && ev.type == BRIDGE_V4_EV_IRQ_RISE && ev.seq == 2,
          "event pop 2");
    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_OK && ev.type == BRIDGE_V4_EV_IRQ_FALL &&
          ev.level == 0 && ev.seq == 3, "event pop 3");
    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_OK && ev.type == BRIDGE_V4_EV_SYNC_BARRIER &&
          ev.order == BRIDGE_V4_ORDER_ACQUIRE_RELEASE && ev.data == 0x1234,
          "barrier event pop 1");
    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_OK && ev.type == BRIDGE_V4_EV_SYNC_BARRIER &&
          ev.order == BRIDGE_V4_ORDER_SEQ_CST && ev.data == 0x5678,
          "barrier event pop 2");
    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_OK && ev.type == BRIDGE_V4_EV_FINISH &&
          ev.data == 0x4242 && ev.seq == 6, "finish event pop");
    CHECK(bridge_v4_event_pop(&h, &ev) == BRIDGE_V4_ERR_EMPTY, "event empty");

    for (uint32_t i = 0; i < BRIDGE_V4_EVENT_DEPTH; i++) {
        rc = bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_RISE, 5, 1, i, 0, i);
        CHECK(rc == BRIDGE_V4_OK, "event ring fill");
    }
    CHECK(bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_RISE, 5, 1, 99, 0, 99) ==
          BRIDGE_V4_ERR_EVENT_FULL, "event ring full");
    CHECK(bridge_v4_event_pop(&h, &ev) == BRIDGE_V4_OK && ev.data == 0,
          "event ring pop oldest");
    CHECK(bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_FALL, 5, 0, 100, 0, 100) ==
          BRIDGE_V4_OK, "event ring reuse after pop");
    CHECK(bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_IRQ_RISE, 64, 1, 0, 0, 0) ==
          BRIDGE_V4_ERR_ARG, "irq line out of range rejected");
    CHECK(bridge_v4_event_push(&h, 31, BRIDGE_V4_EV_SYNC_BARRIER, 0, 0, 0, 7, 0) ==
          BRIDGE_V4_ERR_ORDER, "event invalid barrier order rejected");
}

static void test_restart_generation_and_quiesce(void)
{
    BridgeV4Header h;
    BridgeV4Txn t, out;
    BridgeV4Event ev;
    BridgeV4PayloadHandle slot_h;
    uint64_t new_gen = 0;
    int rc = init_negotiated(&h, 41);
    CHECK(rc == BRIDGE_V4_OK, "restart setup negotiated");
    t = make_txn(41, 1, 0);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) == BRIDGE_V4_OK,
          "push before restart");
    CHECK(bridge_v4_payload_alloc(&h, 41, 2, 1u, &slot_h) == BRIDGE_V4_OK,
          "payload before restart");
    CHECK(bridge_v4_payload_commit(&h, &slot_h, 1) == BRIDGE_V4_OK,
          "commit before restart");
    CHECK(bridge_v4_event_push(&h, 41, BRIDGE_V4_EV_IRQ_RISE, 1, 1, 0, 0, 1) ==
          BRIDGE_V4_OK, "event before restart");

    /* Restart cannot bypass explicit stop/drain/ack lifecycle (INC-06). */
    CHECK(bridge_v4_restart(&h, 41, &new_gen) == BRIDGE_V4_ERR_NOT_DRAINED,
          "restart without quiesce rejected");
    rc = bridge_v4_quiesce_begin(&h, 41);
    CHECK(rc == BRIDGE_V4_OK, "quiesce begin");
    t = make_txn(41, 2, 0);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_BUSY, "producer rejected while quiescing");
    CHECK(bridge_v4_event_push(&h, 41, BRIDGE_V4_EV_FINISH, 0, 0, 0, 0, 0) ==
          BRIDGE_V4_ERR_BUSY, "event push rejected while quiescing");
    CHECK(bridge_v4_payload_alloc(&h, 41, 1, 1u, &slot_h) == BRIDGE_V4_ERR_BUSY,
          "payload alloc rejected while quiescing");
    CHECK(bridge_v4_quiesce_ack(&h, 41, BRIDGE_V4_SIDE_QEMU) ==
          BRIDGE_V4_ERR_NOT_DRAINED, "ack rejects non-drained queues");
    /* Drain queued request, payload and event through consumer APIs. */
    CHECK(bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out) == BRIDGE_V4_OK &&
          out.seq == 1, "consumer pop during quiescing");
    CHECK(bridge_v4_event_pop(&h, &ev) == BRIDGE_V4_OK && ev.seq == 1,
          "event pop during quiescing");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 1) == BRIDGE_V4_OK,
          "payload release during quiescing");
    CHECK(bridge_v4_quiesce_begin(&h, 41) == BRIDGE_V4_ERR_BUSY,
          "double quiesce begin rejected");
    /* Hold an active op: quiesce_ack must wait for count==0. */
    CHECK(bridge_v4_op_enter(&h, 1) == BRIDGE_V4_OK, "test active consumer op");
    CHECK(bridge_v4_quiesce_ack(&h, 41, BRIDGE_V4_SIDE_QEMU) ==
          BRIDGE_V4_ERR_NOT_DRAINED, "ack waits active op count zero");
    bridge_v4_op_leave(&h);
    CHECK(bridge_v4_quiesce_ack(&h, 41, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK,
          "qemu side ack");
    CHECK(bridge_v4_restart(&h, 41, &new_gen) == BRIDGE_V4_ERR_NOT_DRAINED,
          "restart needs both side acks");
    CHECK(bridge_v4_quiesce_ack(&h, 41, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "sv side ack");
    CHECK(bridge_v4_quiesce_ack(&h, 41, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "duplicate side ack idempotent");
    rc = bridge_v4_restart(&h, 41, &new_gen);
    CHECK(rc == BRIDGE_V4_OK && new_gen == 42 && h.generation == 42 &&
          h.restart_count == 1, "restart increments generation");
    CHECK(h.fwd_req_q.head == 0 && h.fwd_req_q.tail == 0 &&
          bridge_v4_queue_credits(&h.fwd_req_q) == BRIDGE_V4_QUEUE_DEPTH,
          "restart resets queues/credits");
    CHECK(h.event_head == 0 && h.event_tail == 0, "restart clears events");
    CHECK(h.agreed_caps == BRIDGE_V4_CAP_ALL &&
          h.negotiation_state == BRIDGE_V4_NEG_ACCEPTED,
          "restart preserves negotiated caps");
    for (uint32_t i = 0; i < BRIDGE_V4_PAYLOAD_SLOTS; i++) {
        CHECK(h.payload[i].state == BRIDGE_V4_PAYLOAD_FREE &&
              h.payload[i].generation == 42 &&
              h.payload[i].owner == 0 && h.payload[i].lease == 0,
              "restart reclaims payload pool");
    }
    t = make_txn(41, 2, 0);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
          BRIDGE_V4_ERR_STALE_GEN, "old generation push rejected");
    CHECK(bridge_v4_payload_alloc(&h, 41, 2, 1u, &slot_h) ==
          BRIDGE_V4_ERR_STALE_GEN, "old generation payload alloc rejected");
    CHECK(bridge_v4_event_push(&h, 41, BRIDGE_V4_EV_IRQ_RISE, 1, 1, 0, 0, 1) ==
          BRIDGE_V4_ERR_STALE_GEN, "old delayed event push rejected");
    CHECK(bridge_v4_event_push(&h, 42, BRIDGE_V4_EV_IRQ_RISE, 1, 1, 0, 0, 1) ==
          BRIDGE_V4_OK, "new generation event accepted");

    /* Stale queued descriptor/event generation reported distinctly. */
    t = make_txn(42, 3, 0);
    CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) == BRIDGE_V4_OK,
          "new generation push");
    h.fwd_req[0].generation = 41;
    rc = bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out);
    CHECK(rc == BRIDGE_V4_ERR_STALE_GEN, "stale queued txn discarded");
    CHECK(bridge_v4_queue_credits(&h.fwd_req_q) == BRIDGE_V4_QUEUE_DEPTH,
          "stale discard returns credit");
    CHECK(bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out) ==
          BRIDGE_V4_ERR_EMPTY, "queue empty after stale discard");
    h.events[0].generation = 41;
    rc = bridge_v4_event_pop(&h, &ev);
    CHECK(rc == BRIDGE_V4_ERR_STALE_GEN, "stale event reported");
    CHECK(bridge_v4_event_pop(&h, &ev) == BRIDGE_V4_ERR_EMPTY,
          "event queue empty after stale discard");

    CHECK(bridge_v4_payload_alloc(&h, 42, 2, 1u, &slot_h) == BRIDGE_V4_OK,
          "new gen payload alloc");
    CHECK(bridge_v4_payload_commit(&h, &slot_h, 4) == BRIDGE_V4_OK,
          "new gen payload commit");
    t = make_txn(42, 4, BRIDGE_V4_TXN_F_BURST);
    t.len = 2; t.payload_slot = slot_h.slot; t.payload_lease = slot_h.lease;
    CHECK(bridge_v4_txn_push(&h, &h.rev_req_q, h.rev_req, &t) == BRIDGE_V4_OK,
          "new gen burst push");
    CHECK(bridge_v4_txn_pop(&h, &h.rev_req_q, h.rev_req, &out) == BRIDGE_V4_OK &&
          out.seq == 4 &&
          out.payload_lease == (BRIDGE_V4_PAYLOAD_TOKEN_BIT | slot_h.lease),
          "new gen burst pop");
    CHECK(bridge_v4_payload_release(&h, &slot_h, 4) ==
          BRIDGE_V4_ERR_PAYLOAD_IN_USE, "new gen producer release blocked in-flight");
    CHECK(bridge_v4_payload_return_txn(&h, &out) == BRIDGE_V4_OK,
          "new gen consumer return");
    CHECK(bridge_v4_payloads_free(&h), "final payload free");
}

/* Two-thread stress: producer alloc/commit pipeline vs consumer
 * verify/release pipeline.  Forces publication/reclaim interleavings that
 * previously allowed READY-without-seq or release clearing a new allocator's
 * metadata (INC-01). */
#define RACE_ITERS 20000
typedef struct {
    BridgeV4Header *h;
    BridgeV4PayloadHandle handle;
    volatile int produced;
    volatile int releasing;
    volatile int consumed;
    volatile int stop;
    volatile int errors;
} payload_race_t;

static void *payload_consumer_thread(void *arg)
{
    payload_race_t *r = (payload_race_t *)arg;
    for (int iter = 1; iter <= RACE_ITERS && !r->stop; iter++) {
        BridgeV4Payload *p = &r->h->payload[0];
        for (;;) {
            if (__atomic_load_n(&p->state, __ATOMIC_ACQUIRE) ==
                BRIDGE_V4_PAYLOAD_READY) {
                /* Verify metadata visible with READY. */
                if (p->seq != (uint64_t)iter || p->beats != 4 ||
                    p->data[0] != (0xcafef00d00000000ULL | (uint64_t)iter)) {
                    r->errors++;
                    r->stop = 1;
                    return NULL;
                }
                break;
            }
            if (r->stop)
                return NULL;
        }
        __atomic_store_n(&r->releasing, iter, __ATOMIC_RELEASE);
        BridgeV4PayloadHandle hd = r->handle;
        if (bridge_v4_payload_release(r->h, &hd, (uint64_t)iter) != BRIDGE_V4_OK) {
            r->errors++;
            r->stop = 1;
            return NULL;
        }
        __atomic_store_n(&r->consumed, iter, __ATOMIC_RELEASE);
    }
    return NULL;
}

static void test_payload_publication_and_reclaim_race(void)
{
    BridgeV4Header h;
    payload_race_t r;
    pthread_t th;
    int rc = init_negotiated(&h, 91);
    CHECK(rc == BRIDGE_V4_OK, "race setup negotiated");
    memset(&r, 0, sizeof(r));
    r.h = &h;
    pthread_create(&th, NULL, payload_consumer_thread, &r);
    for (int iter = 1; iter <= RACE_ITERS && !r.stop; iter++) {
        BridgeV4PayloadHandle hd;
        /* Start contending as soon as consumer begins release; fixed code
         * keeps alloc blocked until RECLAIM clears metadata and publishes FREE. */
        if (iter > 1) {
            while (__atomic_load_n(&r.releasing, __ATOMIC_ACQUIRE) != iter - 1 &&
                   !r.stop)
                sched_yield();
        }
        for (;;) {
            rc = bridge_v4_payload_alloc(&h, 91, 4, 1u, &hd);
            if (rc == BRIDGE_V4_OK)
                break;
            if (rc != BRIDGE_V4_ERR_PAYLOAD) {
                r.errors++;
                r.stop = 1;
                break;
            }
            sched_yield();
        }
        if (r.stop)
            break;
        if (hd.slot != 0) {
            r.errors++;
            r.stop = 1;
            break;
        }
        r.handle = hd;
        h.payload[hd.slot].data[0] = 0xcafef00d00000000ULL | (uint64_t)iter;
        if (bridge_v4_payload_commit(&h, &hd, (uint64_t)iter) != BRIDGE_V4_OK) {
            r.errors++;
            r.stop = 1;
            break;
        }
        __atomic_store_n(&r.produced, iter, __ATOMIC_RELEASE);
        /* Wait until consumer verified/released previous iteration. */
        for (;;) {
            if (__atomic_load_n(&r.consumed, __ATOMIC_ACQUIRE) >= iter ||
                r.stop)
                break;
            sched_yield();
        }
        if (r.stop)
            break;
    }
    r.stop = 1;
    pthread_join(th, NULL);
    CHECK(r.errors == 0, "payload publication/reclaim race stress errors=0");
    CHECK(h.payload_alloc_count == (uint32_t)RACE_ITERS &&
          h.payload_release_count == (uint32_t)RACE_ITERS,
          "payload race alloc/release counters balanced");
    CHECK(bridge_v4_payloads_free(&h), "payload race final pool free");
}

/* Concurrent producer during quiesce/restart must never publish old data into
 * the new generation (INC-06 cross-thread boundary). */
typedef struct {
    BridgeV4Header *h;
    volatile int stop;
    volatile int ok_before;
    volatile int busy_after;
    volatile int unexpected;
} quiesce_race_t;

static void *quiesce_producer_thread(void *arg)
{
    quiesce_race_t *r = (quiesce_race_t *)arg;
    BridgeV4Txn t = make_txn(101, 1, 0);
    uint64_t seq = 1;
    while (!r->stop) {
        t = make_txn(101, seq, 0);
        int rc = bridge_v4_txn_push(r->h, &r->h->rev_req_q, r->h->rev_req, &t);
        if (rc == BRIDGE_V4_OK) {
            r->ok_before++;
            seq++;
        } else if (rc == BRIDGE_V4_ERR_BUSY || rc == BRIDGE_V4_ERR_NOT_NEGOTIATED) {
            r->busy_after++;
            break;
        } else if (rc != BRIDGE_V4_ERR_FULL && rc != BRIDGE_V4_ERR_NO_CREDIT) {
            r->unexpected++;
            break;
        }
    }
    return NULL;
}

static void test_quiesce_restart_concurrent_producer(void)
{
    BridgeV4Header h;
    quiesce_race_t r;
    pthread_t th;
    BridgeV4Txn out;
    uint64_t new_gen = 0;
    int rc = init_negotiated(&h, 101);
    CHECK(rc == BRIDGE_V4_OK, "quiesce concurrent setup negotiated");
    memset(&r, 0, sizeof(r));
    r.h = &h;
    pthread_create(&th, NULL, quiesce_producer_thread, &r);
    for (int i = 0; i < 1000; i++) sched_yield();
    rc = bridge_v4_quiesce_begin(&h, 101);
    CHECK(rc == BRIDGE_V4_OK, "concurrent quiesce begin");
    pthread_join(th, NULL);
    CHECK(r.unexpected == 0, "concurrent producer only OK/BUSY outcomes");
    CHECK(r.busy_after >= 1, "producer observed quiescing rejection");
    /* Drain any requests accepted before quiesce. */
    while (bridge_v4_txn_pop(&h, &h.rev_req_q, h.rev_req, &out) == BRIDGE_V4_OK) {
        CHECK(out.generation == 101, "pre-quiesce request old generation");
    }
    CHECK(bridge_v4_queues_empty(&h) && bridge_v4_events_empty(&h) &&
          bridge_v4_payloads_free(&h), "queues drained before ack");
    CHECK(bridge_v4_quiesce_ack(&h, 101, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK,
          "concurrent qemu ack");
    CHECK(bridge_v4_quiesce_ack(&h, 101, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "concurrent sv ack");
    rc = bridge_v4_restart(&h, 101, &new_gen);
    CHECK(rc == BRIDGE_V4_OK && new_gen == 102, "concurrent restart generation");
    CHECK(bridge_v4_queues_empty(&h) && bridge_v4_events_empty(&h) &&
          bridge_v4_payloads_free(&h), "no stale data after concurrent restart");
    BridgeV4Txn old_t = make_txn(101, 1, 0);
    CHECK(bridge_v4_txn_push(&h, &h.rev_req_q, h.rev_req, &old_t) ==
          BRIDGE_V4_ERR_STALE_GEN, "old producer request after restart rejected");
    BridgeV4Txn new_t = make_txn(102, 1, 0);
    CHECK(bridge_v4_txn_push(&h, &h.rev_req_q, h.rev_req, &new_t) == BRIDGE_V4_OK,
          "new generation request after concurrent restart accepted");
    CHECK(bridge_v4_txn_pop(&h, &h.rev_req_q, h.rev_req, &out) == BRIDGE_V4_OK &&
          out.generation == 102, "new generation request pop");
}

/* R2-04: final ack retry must transition FINALIZING->QUIESCED, block new drain
 * ops once both acks are published, recheck resources, and allow exactly one
 * concurrent restart. */
static pthread_barrier_t r204_barrier;

typedef struct {
    BridgeV4Header *h;
    uint64_t gen;
    uint32_t side;
    int rc;
    int unexpected;
} ack_retry_arg_t;

static void *ack_retry_thread(void *arg)
{
    ack_retry_arg_t *a = (ack_retry_arg_t *)arg;
    pthread_barrier_wait(&r204_barrier);
    for (int i = 0; i < 10000; i++) {
        int rc = bridge_v4_quiesce_ack(a->h, a->gen, a->side);
        if (rc == BRIDGE_V4_OK) {
            a->rc = rc;
            return NULL;
        }
        if (rc != BRIDGE_V4_ERR_NOT_DRAINED && rc != BRIDGE_V4_ERR_BUSY) {
            a->unexpected++;
            a->rc = rc;
            return NULL;
        }
        sched_yield();
    }
    a->rc = BRIDGE_V4_ERR_BUSY;
    a->unexpected++;
    return NULL;
}

typedef struct {
    BridgeV4Header *h;
    uint64_t gen;
    int rc;
    uint64_t new_gen;
} restart_race_arg_t;

static void *restart_race_thread(void *arg)
{
    restart_race_arg_t *a = (restart_race_arg_t *)arg;
    pthread_barrier_wait(&r204_barrier);
    a->rc = bridge_v4_restart(a->h, a->gen, &a->new_gen);
    return NULL;
}

static void test_quiesce_finalize_retry_and_restart_race(void)
{
    BridgeV4Header h;
    BridgeV4Txn out;
    BridgeV4Event ev;
    BridgeV4PayloadHandle hd;
    uint64_t ng = 0;
    int rc = init_negotiated(&h, 81);
    CHECK(rc == BRIDGE_V4_OK, "R2-04 setup negotiated");
    CHECK(bridge_v4_quiesce_begin(&h, 81) == BRIDGE_V4_OK, "R2-04 begin");
    CHECK(bridge_v4_quiesce_ack(&h, 81, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK,
          "R2-04 first side ack");

    /* Deterministic state machine interleaving: first side acked; an active
     * consumer op is present; second side has already published its bit after
     * passing the drain check (simulated exact post-check race state). */
    CHECK(bridge_v4_op_enter(&h, 1) == BRIDGE_V4_OK, "R2-04 hold active op");
    __atomic_fetch_or(&h.quiesce_acks, BRIDGE_V4_SIDE_SV, __ATOMIC_ACQ_REL);
    rc = bridge_v4_quiesce_ack(&h, 81, BRIDGE_V4_SIDE_QEMU);
    CHECK(rc == BRIDGE_V4_ERR_NOT_DRAINED,
          "R2-04 retry with active op returns NOT_DRAINED, not false OK");
    CHECK(bridge_v4_gate_phase(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) ==
          BRIDGE_V4_GATE_PHASE_FINALIZING,
          "R2-04 both-acked moves to FINALIZING before resource recheck");
    CHECK(bridge_v4_op_enter(&h, 1) == BRIDGE_V4_ERR_BUSY,
          "R2-04 FINALIZING blocks new drain op");
    CHECK(bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out) ==
          BRIDGE_V4_ERR_BUSY, "R2-04 FINALIZING blocks txn_pop");
    CHECK(bridge_v4_event_pop(&h, &ev) == BRIDGE_V4_ERR_BUSY,
          "R2-04 FINALIZING blocks event_pop");
    memset(&hd, 0, sizeof(hd));
    hd.generation = 81; hd.slot = 0; hd.owner = 1; hd.lease = 1;
    CHECK(bridge_v4_payload_cancel(&h, &hd) == BRIDGE_V4_ERR_BUSY,
          "R2-04 FINALIZING blocks cancel/drain");
    CHECK(bridge_v4_quiesce_ack(&h, 81, BRIDGE_V4_SIDE_SV) ==
          BRIDGE_V4_ERR_NOT_DRAINED,
          "R2-04 FINALIZING retry still waits active count zero");
    bridge_v4_op_leave(&h);

    /* Concurrent final retries from both sides: both must see OK and exactly
     * one transition to QUIESCED. */
    pthread_barrier_init(&r204_barrier, NULL, 2);
    ack_retry_arg_t aq = { &h, 81, BRIDGE_V4_SIDE_QEMU, -999, 0 };
    ack_retry_arg_t as = { &h, 81, BRIDGE_V4_SIDE_SV, -999, 0 };
    pthread_t tq, ts;
    pthread_create(&tq, NULL, ack_retry_thread, &aq);
    pthread_create(&ts, NULL, ack_retry_thread, &as);
    pthread_join(tq, NULL);
    pthread_join(ts, NULL);
    pthread_barrier_destroy(&r204_barrier);
    CHECK(aq.unexpected == 0 && as.unexpected == 0 &&
          aq.rc == BRIDGE_V4_OK && as.rc == BRIDGE_V4_OK,
          "R2-04 concurrent retries reach QUIESCED with OK");
    CHECK(bridge_v4_gate_phase(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) ==
          BRIDGE_V4_GATE_PHASE_QUIESCED &&
          __atomic_load_n(&h.quiesce_acks, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_SIDE_ALL,
          "R2-04 QUIESCED and both acks published");
    CHECK(bridge_v4_payload_alloc(&h, 81, 1, 1u, &hd) == BRIDGE_V4_ERR_BUSY &&
          bridge_v4_op_enter(&h, 1) == BRIDGE_V4_ERR_BUSY,
          "R2-04 QUIESCED blocks producer/drain ops");

    /* Restart must recheck resources before transitioning. */
    __atomic_store_n(&h.payload[0].state, BRIDGE_V4_PAYLOAD_ALLOC, __ATOMIC_RELEASE);
    CHECK(bridge_v4_restart(&h, 81, &ng) == BRIDGE_V4_ERR_NOT_DRAINED &&
          h.generation == 81,
          "R2-04 restart rechecks payload/resources");
    __atomic_store_n(&h.payload[0].state, BRIDGE_V4_PAYLOAD_FREE, __ATOMIC_RELEASE);
    CHECK(bridge_v4_restart(&h, 81, &ng) == BRIDGE_V4_OK && ng == 82 &&
          h.restart_count == 1 && h.generation == 82,
          "R2-04 drain ack release allows one restart");

    /* Concurrent restarts after a fresh quiesce: exactly one succeeds. */
    rc = init_negotiated(&h, 181);
    CHECK(rc == BRIDGE_V4_OK, "R2-04 restart race setup");
    CHECK(bridge_v4_quiesce_begin(&h, 181) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 181, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 181, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "R2-04 prepare QUIESCED for restart race");
    pthread_barrier_init(&r204_barrier, NULL, 2);
    restart_race_arg_t r1 = { &h, 181, -999, 0 }, r2 = { &h, 181, -999, 0 };
    pthread_t tr1, tr2;
    pthread_create(&tr1, NULL, restart_race_thread, &r1);
    pthread_create(&tr2, NULL, restart_race_thread, &r2);
    pthread_join(tr1, NULL);
    pthread_join(tr2, NULL);
    pthread_barrier_destroy(&r204_barrier);
    CHECK((r1.rc == BRIDGE_V4_OK) != (r2.rc == BRIDGE_V4_OK),
          "R2-04 exactly one concurrent restart succeeds");
    CHECK((r1.rc == BRIDGE_V4_OK ? r1.new_gen : r2.new_gen) == 182 &&
          (r1.rc != BRIDGE_V4_OK || r2.rc != BRIDGE_V4_OK),
          "R2-04 losing restart returns non-OK");
    CHECK(h.generation == 182 && h.restart_count == 1,
          "R2-04 concurrent restart increments generation exactly once");
}

typedef struct {
    BridgeV4Header *h;
    uint64_t gen;
    int rc;
} begin_arg_t;

static void *begin_thread(void *arg)
{
    begin_arg_t *a = (begin_arg_t *)arg;
    pthread_barrier_wait(&r204_barrier);
    a->rc = bridge_v4_quiesce_begin(a->h, a->gen);
    return NULL;
}

static void *begin_observer_thread(void *arg)
{
    BridgeV4Header *h = (BridgeV4Header *)arg;
    pthread_barrier_wait(&r204_barrier);
    uint32_t phase = BRIDGE_V4_GATE_PHASE_ACTIVE;
    for (int i = 0; i < 10000000; i++) {
        uint32_t gate = __atomic_load_n(&h->op_gate, __ATOMIC_ACQUIRE);
        phase = bridge_v4_gate_phase(gate);
        if (phase != BRIDGE_V4_GATE_PHASE_ACTIVE &&
            phase != BRIDGE_V4_GATE_PHASE_PREPARING)
            break;
        sched_yield();
    }
    if (phase == BRIDGE_V4_GATE_PHASE_QUIESCING ||
        phase == BRIDGE_V4_GATE_PHASE_FINALIZING ||
        phase == BRIDGE_V4_GATE_PHASE_QUIESCED) {
        /* Acquire load of QUIESCING must observe initialized metadata. */
        if (__atomic_load_n(&h->quiesce_generation, __ATOMIC_ACQUIRE) !=
                h->generation ||
            __atomic_load_n(&h->quiesce_acks, __ATOMIC_ACQUIRE) != 0u) {
            /* signal mismatch via non-NULL sentinel return */
            return (void *)1;
        }
    }
    return NULL;
}

/* Repeated concurrent begin/observer stress: observer only stops after it sees
 * a post-ACTIVE phase and must observe published quiesce metadata. */
static void test_quiesce_begin_publication_stress(void)
{
    BridgeV4Header h;
    uint64_t gen = 1000;
    int rc = init_negotiated(&h, gen);
    CHECK(rc == BRIDGE_V4_OK, "R2-04 publication stress setup");
    for (int iter = 0; iter < 200; iter++) {
        pthread_barrier_init(&r204_barrier, NULL, 2);
        begin_arg_t ba = { &h, gen, -999 };
        pthread_t tb, to;
        void *obs_ret = NULL;
        pthread_create(&tb, NULL, begin_thread, &ba);
        pthread_create(&to, NULL, begin_observer_thread, &h);
        pthread_join(tb, NULL);
        pthread_join(to, &obs_ret);
        pthread_barrier_destroy(&r204_barrier);
        CHECK(ba.rc == BRIDGE_V4_OK, "R2-04 concurrent begin OK");
        CHECK(obs_ret == NULL,
              "R2-04 observer sees initialized quiesce metadata with QUIESCING");
        CHECK(bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_QEMU) ==
              BRIDGE_V4_OK &&
              bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_SV) ==
              BRIDGE_V4_OK, "R2-04 stress acks");
        uint64_t new_gen = 0;
        CHECK(bridge_v4_restart(&h, gen, &new_gen) == BRIDGE_V4_OK &&
              new_gen == gen + 1, "R2-04 stress restart increments once");
        gen = new_gen;
    }
    CHECK(h.generation == 1200 && h.restart_count == 200,
          "R2-04 publication stress generation/restart count");
}

/* ------------------------------------------------------------------------- */
/* R3-01: payload ABA regression with deterministic slot-lock hooks. */
typedef struct {
    BridgeV4Header *h;
    BridgeV4PayloadHandle hd;
    uint64_t seq;
    int op; /* 1=cancel, 2=commit, 3=release */
    volatile int started;
    volatile int done;
    int rc;
} r3_payload_op_t;

static void *r3_payload_op_thread(void *arg)
{
    r3_payload_op_t *a = (r3_payload_op_t *)arg;
    __atomic_store_n(&a->started, 1, __ATOMIC_RELEASE);
    if (a->op == 1)
        a->rc = bridge_v4_payload_cancel(a->h, &a->hd);
    else if (a->op == 2)
        a->rc = bridge_v4_payload_commit(a->h, &a->hd, a->seq);
    else
        a->rc = bridge_v4_payload_release(a->h, &a->hd, a->seq);
    __atomic_store_n(&a->done, 1, __ATOMIC_RELEASE);
    return NULL;
}

static void r3_yield_bounded(void)
{
    for (int i = 0; i < 20000; i++)
        sched_yield();
}

static void test_r3_01_payload_aba_serialization(void)
{
    BridgeV4Header h;
    BridgeV4PayloadHandle ha, hb, hc, hd_h, he, hf, hg, hh;
    r3_payload_op_t t1, t2;
    pthread_t th1, th2;

    /* 1. Delayed duplicate cancel: first cancel holds slot lock after validate;
     * second blocks; new allocation skips locked slot; stale handle cannot
     * free a later lease in the same slot. */
    CHECK(init_negotiated(&h, 501) == BRIDGE_V4_OK, "R3-01 setup 1");
    CHECK(bridge_v4_payload_alloc(&h, 501, 2, 9u, &ha) == BRIDGE_V4_OK,
          "R3-01 alloc A");
    r3_hook_arm(12u);
    memset(&t1, 0, sizeof(t1));
    t1.h = &h; t1.hd = ha; t1.op = 1;
    pthread_create(&th1, NULL, r3_payload_op_thread, &t1);
    r3_hook_wait_reached();
    memset(&t2, 0, sizeof(t2));
    t2.h = &h; t2.hd = ha; t2.op = 1;
    pthread_create(&th2, NULL, r3_payload_op_thread, &t2);
    while (!__atomic_load_n(&t2.started, __ATOMIC_ACQUIRE))
        sched_yield();
    r3_yield_bounded();
    CHECK(__atomic_load_n(&t2.done, __ATOMIC_ACQUIRE) == 0,
          "R3-01 duplicate cancel blocks on slot lock");
    CHECK(bridge_v4_payload_alloc(&h, 501, 2, 10u, &hb) == BRIDGE_V4_OK &&
          hb.slot != ha.slot,
          "R3-01 allocator skips locked slot for new lease B");
    h.payload[hb.slot].data[0] = 0xbbbb000000000001ULL;
    CHECK(bridge_v4_payload_commit(&h, &hb, 100) == BRIDGE_V4_OK &&
          __atomic_load_n(&h.payload[hb.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY,
          "R3-01 new lease B commits while old slot locked");
    r3_hook_release();
    pthread_join(th1, NULL);
    pthread_join(th2, NULL);
    CHECK(t1.rc == BRIDGE_V4_OK && t2.rc == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-01 duplicate cancel serialized: one OK, one STALE_LEASE");
    CHECK(__atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_FREE,
          "R3-01 first cancel releases slot A");
    CHECK(bridge_v4_payload_alloc(&h, 501, 2, 11u, &hc) == BRIDGE_V4_OK &&
          hc.slot == ha.slot && hc.lease != ha.lease,
          "R3-01 reused slot gets new lease C");
    h.payload[hc.slot].data[0] = 0xcccc000000000002ULL;
    CHECK(bridge_v4_payload_commit(&h, &hc, 101) == BRIDGE_V4_OK,
          "R3-01 C commit READY");
    CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_commit(&h, &ha, 101) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_release(&h, &ha, 101) == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-01 stale A cannot touch recycled C after delayed cancel");
    CHECK(h.payload[hc.slot].data[0] == 0xcccc000000000002ULL &&
          __atomic_load_n(&h.payload[hc.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY &&
          h.payload[hc.slot].seq == 101,
          "R3-01 C content/README preserved");
    CHECK(bridge_v4_payload_release(&h, &hb, 100) == BRIDGE_V4_OK &&
          bridge_v4_payload_release(&h, &hc, 101) == BRIDGE_V4_OK &&
          bridge_v4_payloads_free(&h),
          "R3-01 B/C released and pool free");

    /* 2. Commit holds slot lock after validation: cancel blocks and cannot
     * interleave; commit completes READY, cancel sees PAYLOAD. */
    CHECK(init_negotiated(&h, 502) == BRIDGE_V4_OK, "R3-01 setup 2");
    CHECK(bridge_v4_payload_alloc(&h, 502, 1, 12u, &hd_h) == BRIDGE_V4_OK,
          "R3-01 alloc D");
    r3_hook_arm(10u);
    memset(&t1, 0, sizeof(t1));
    t1.h = &h; t1.hd = hd_h; t1.seq = 55; t1.op = 2;
    pthread_create(&th1, NULL, r3_payload_op_thread, &t1);
    r3_hook_wait_reached();
    memset(&t2, 0, sizeof(t2));
    t2.h = &h; t2.hd = hd_h; t2.op = 1;
    pthread_create(&th2, NULL, r3_payload_op_thread, &t2);
    while (!__atomic_load_n(&t2.started, __ATOMIC_ACQUIRE))
        sched_yield();
    r3_yield_bounded();
    CHECK(__atomic_load_n(&t2.done, __ATOMIC_ACQUIRE) == 0,
          "R3-01 cancel blocks while commit holds slot lock");
    r3_hook_release();
    pthread_join(th1, NULL);
    pthread_join(th2, NULL);
    CHECK(t1.rc == BRIDGE_V4_OK && t2.rc == BRIDGE_V4_ERR_PAYLOAD,
          "R3-01 commit wins; delayed cancel sees READY->PAYLOAD");
    CHECK(__atomic_load_n(&h.payload[hd_h.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY && h.payload[hd_h.slot].seq == 55,
          "R3-01 commit seq/README intact");
    CHECK(bridge_v4_payload_release(&h, &hd_h, 55) == BRIDGE_V4_OK,
          "R3-01 D release after commit race");

    /* 3. Cancel holds slot lock after validation: commit blocks; cancel wins
     * and delayed commit sees FREE->STALE_LEASE, no seq published. */
    CHECK(bridge_v4_payload_alloc(&h, 502, 1, 13u, &he) == BRIDGE_V4_OK,
          "R3-01 alloc E");
    r3_hook_arm(12u);
    memset(&t1, 0, sizeof(t1));
    t1.h = &h; t1.hd = he; t1.op = 1;
    pthread_create(&th1, NULL, r3_payload_op_thread, &t1);
    r3_hook_wait_reached();
    memset(&t2, 0, sizeof(t2));
    t2.h = &h; t2.hd = he; t2.seq = 66; t2.op = 2;
    pthread_create(&th2, NULL, r3_payload_op_thread, &t2);
    while (!__atomic_load_n(&t2.started, __ATOMIC_ACQUIRE))
        sched_yield();
    r3_yield_bounded();
    CHECK(__atomic_load_n(&t2.done, __ATOMIC_ACQUIRE) == 0,
          "R3-01 commit blocks while cancel holds slot lock");
    r3_hook_release();
    pthread_join(th1, NULL);
    pthread_join(th2, NULL);
    CHECK(t1.rc == BRIDGE_V4_OK && t2.rc == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-01 cancel wins; delayed commit sees STALE_LEASE");
    CHECK(__atomic_load_n(&h.payload[he.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_FREE && h.payload[he.slot].seq == 0,
          "R3-01 delayed commit did not publish seq/state");
    CHECK(bridge_v4_payloads_free(&h), "R3-01 pool free after cancel/commit race");

    /* 4. Delayed release holds slot lock after validation/seq check; duplicate
     * release blocks, allocation skips locked slot, later slot reuse safe. */
    CHECK(init_negotiated(&h, 503) == BRIDGE_V4_OK, "R3-01 setup 3");
    CHECK(bridge_v4_payload_alloc(&h, 503, 2, 14u, &hf) == BRIDGE_V4_OK &&
          bridge_v4_payload_commit(&h, &hf, 77) == BRIDGE_V4_OK,
          "R3-01 alloc/commit F");
    r3_hook_arm(11u);
    memset(&t1, 0, sizeof(t1));
    t1.h = &h; t1.hd = hf; t1.seq = 77; t1.op = 3;
    pthread_create(&th1, NULL, r3_payload_op_thread, &t1);
    r3_hook_wait_reached();
    memset(&t2, 0, sizeof(t2));
    t2.h = &h; t2.hd = hf; t2.seq = 77; t2.op = 3;
    pthread_create(&th2, NULL, r3_payload_op_thread, &t2);
    while (!__atomic_load_n(&t2.started, __ATOMIC_ACQUIRE))
        sched_yield();
    r3_yield_bounded();
    CHECK(__atomic_load_n(&t2.done, __ATOMIC_ACQUIRE) == 0,
          "R3-01 duplicate release blocks on slot lock");
    CHECK(bridge_v4_payload_alloc(&h, 503, 2, 15u, &hg) == BRIDGE_V4_OK &&
          hg.slot != hf.slot,
          "R3-01 allocator skips slot locked by delayed release");
    h.payload[hg.slot].data[0] = 0x9999000000000001ULL;
    CHECK(bridge_v4_payload_commit(&h, &hg, 88) == BRIDGE_V4_OK,
          "R3-01 G commits while F release paused");
    r3_hook_release();
    pthread_join(th1, NULL);
    pthread_join(th2, NULL);
    CHECK(t1.rc == BRIDGE_V4_OK && t2.rc == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-01 duplicate release serialized: one OK, one STALE_LEASE");
    CHECK(__atomic_load_n(&h.payload[hf.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_FREE,
          "R3-01 first release clears F");
    CHECK(bridge_v4_payload_alloc(&h, 503, 2, 16u, &hh) == BRIDGE_V4_OK &&
          hh.slot == hf.slot && hh.lease != hf.lease,
          "R3-01 F slot reused with new lease H");
    h.payload[hh.slot].data[0] = 0xaaaa000000000002ULL;
    CHECK(bridge_v4_payload_commit(&h, &hh, 99) == BRIDGE_V4_OK,
          "R3-01 H commit");
    CHECK(bridge_v4_payload_release(&h, &hf, 77) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_cancel(&h, &hf) == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-01 stale F handle cannot touch reused H slot");
    CHECK(h.payload[hh.slot].data[0] == 0xaaaa000000000002ULL &&
          __atomic_load_n(&h.payload[hh.slot].state, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_PAYLOAD_READY,
          "R3-01 H content/readiness preserved");
    CHECK(bridge_v4_payload_release(&h, &hg, 88) == BRIDGE_V4_OK &&
          bridge_v4_payload_release(&h, &hh, 99) == BRIDGE_V4_OK &&
          bridge_v4_payloads_free(&h),
          "R3-01 G/H released and pool free");
}

/* ------------------------------------------------------------------------- */
/* R3-02: delayed begin/ack/restart across full generation cycles. */
typedef struct {
    BridgeV4Header *h;
    uint64_t gen;
    uint32_t side;
    int op; /* 0 begin, 1 ack, 2 restart */
    volatile int started;
    int rc;
    uint64_t new_gen;
} r3_ctrl_arg_t;

static void *r3_ctrl_thread(void *arg)
{
    r3_ctrl_arg_t *a = (r3_ctrl_arg_t *)arg;
    __atomic_store_n(&a->started, 1, __ATOMIC_RELEASE);
    if (a->op == 0)
        a->rc = bridge_v4_quiesce_begin(a->h, a->gen);
    else if (a->op == 1)
        a->rc = bridge_v4_quiesce_ack(a->h, a->gen, a->side);
    else
        a->rc = bridge_v4_restart(a->h, a->gen, &a->new_gen);
    return NULL;
}

static void test_r3_02_delayed_control_generation_barriers(void)
{
    BridgeV4Header h;
    r3_ctrl_arg_t old;
    pthread_t th;
    uint64_t ng = 0;
    int rc;

    /* 1. Old begin paused after initial gen check; new gen completes full
     * restart; old begin revalidates under PREPARING, restores ACTIVE and
     * preserves the live op count. */
    CHECK(init_negotiated(&h, 71) == BRIDGE_V4_OK, "R3-02 begin setup");
    r3_hook_arm(20u);
    memset(&old, 0, sizeof(old));
    old.h = &h; old.gen = 71; old.op = 0;
    pthread_create(&th, NULL, r3_ctrl_thread, &old);
    r3_hook_wait_reached();
    CHECK(bridge_v4_quiesce_begin(&h, 71) == BRIDGE_V4_OK,
          "R3-02 active begin gen71");
    CHECK(bridge_v4_quiesce_ack(&h, 71, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 71, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "R3-02 acks gen71");
    rc = bridge_v4_restart(&h, 71, &ng);
    CHECK(rc == BRIDGE_V4_OK && ng == 72 && h.generation == 72,
          "R3-02 restart gen71->72");
    CHECK(bridge_v4_op_enter(&h, 1) == BRIDGE_V4_OK,
          "R3-02 hold live op in gen72");
    r3_hook_release();
    pthread_join(th, NULL);
    CHECK(old.rc == BRIDGE_V4_ERR_STALE_GEN,
          "R3-02 delayed old begin returns STALE_GEN");
    CHECK(h.generation == 72 &&
          bridge_v4_gate_phase(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) ==
              BRIDGE_V4_GATE_PHASE_ACTIVE &&
          bridge_v4_gate_count(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) == 1,
          "R3-02 stale begin restores ACTIVE preserving live count");
    CHECK(__atomic_load_n(&h.quiesce_acks, __ATOMIC_ACQUIRE) == 0 &&
          __atomic_load_n(&h.quiesce_generation, __ATOMIC_ACQUIRE) == 0,
          "R3-02 stale begin did not poison new gen metadata");
    bridge_v4_op_leave(&h);
    CHECK(bridge_v4_quiesce_begin(&h, 72) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 72, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 72, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK &&
          bridge_v4_restart(&h, 72, &ng) == BRIDGE_V4_OK && ng == 73,
          "R3-02 gen72 lifecycle succeeds after stale begin");

    /* 2. Delayed duplicate ack gen81 pauses before control lock; gen81
     * completes/restarts, gen82 begins QUIESCING; old ack must not set gen82
     * bits and returns STALE_GEN. */
    CHECK(init_negotiated(&h, 81) == BRIDGE_V4_OK, "R3-02 ack setup");
    CHECK(bridge_v4_quiesce_begin(&h, 81) == BRIDGE_V4_OK,
          "R3-02 ack begin gen81");
    r3_hook_arm(21u);
    memset(&old, 0, sizeof(old));
    old.h = &h; old.gen = 81; old.side = BRIDGE_V4_SIDE_QEMU; old.op = 1;
    pthread_create(&th, NULL, r3_ctrl_thread, &old);
    r3_hook_wait_reached();
    CHECK(bridge_v4_quiesce_ack(&h, 81, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 81, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "R3-02 active acks gen81");
    rc = bridge_v4_restart(&h, 81, &ng);
    CHECK(rc == BRIDGE_V4_OK && ng == 82, "R3-02 restart gen81->82");
    CHECK(bridge_v4_quiesce_begin(&h, 82) == BRIDGE_V4_OK,
          "R3-02 begin gen82 QUIESCING");
    r3_hook_release();
    pthread_join(th, NULL);
    CHECK(old.rc == BRIDGE_V4_ERR_STALE_GEN,
          "R3-02 delayed old ack returns STALE_GEN");
    CHECK(h.generation == 82 &&
          bridge_v4_gate_phase(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) ==
              BRIDGE_V4_GATE_PHASE_QUIESCING &&
          __atomic_load_n(&h.quiesce_generation, __ATOMIC_ACQUIRE) == 82 &&
          __atomic_load_n(&h.quiesce_acks, __ATOMIC_ACQUIRE) == 0,
          "R3-02 delayed ack did not mutate gen82 metadata/acks");
    CHECK(bridge_v4_quiesce_ack(&h, 82, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 82, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK &&
          bridge_v4_restart(&h, 82, &ng) == BRIDGE_V4_OK && ng == 83,
          "R3-02 gen82 lifecycle succeeds after delayed ack");

    /* 3. Delayed restart gen91 pauses before control lock; gen91 restarts to
     * gen92 and gen92 reaches QUIESCED; old restart must not restart gen92. */
    CHECK(init_negotiated(&h, 91) == BRIDGE_V4_OK, "R3-02 restart setup");
    CHECK(bridge_v4_quiesce_begin(&h, 91) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 91, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 91, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "R3-02 gen91 QUIESCED");
    r3_hook_arm(22u);
    memset(&old, 0, sizeof(old));
    old.h = &h; old.gen = 91; old.op = 2;
    pthread_create(&th, NULL, r3_ctrl_thread, &old);
    r3_hook_wait_reached();
    rc = bridge_v4_restart(&h, 91, &ng);
    CHECK(rc == BRIDGE_V4_OK && ng == 92, "R3-02 restart gen91->92");
    CHECK(bridge_v4_quiesce_begin(&h, 92) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 92, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 92, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK,
          "R3-02 gen92 QUIESCED");
    r3_hook_release();
    pthread_join(th, NULL);
    CHECK(old.rc == BRIDGE_V4_ERR_STALE_GEN,
          "R3-02 delayed old restart returns STALE_GEN");
    CHECK(h.generation == 92 && h.restart_count == 1 &&
          bridge_v4_gate_phase(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) ==
              BRIDGE_V4_GATE_PHASE_QUIESCED &&
          __atomic_load_n(&h.quiesce_generation, __ATOMIC_ACQUIRE) == 92,
          "R3-02 delayed restart left gen92 QUIESCED intact");
    rc = bridge_v4_restart(&h, 92, &ng);
    CHECK(rc == BRIDGE_V4_OK && ng == 93 && h.restart_count == 2,
          "R3-02 gen92 restart succeeds exactly once");
}

/* ------------------------------------------------------------------------- */
/* R3-03: bounded 32-bit lease exhaustion (sequential + concurrent boundary). */
#define R3_LEASE_QUOTA 32
static BridgeV4Header *r3_lease_h;
static pthread_barrier_t r3_lease_barrier;
static BridgeV4PayloadHandle r3_lease_handles[R3_LEASE_QUOTA];
static int r3_lease_handle_count;
typedef struct { int id; int successes; int unexpected; } r3_lease_worker_t;

static void *r3_lease_worker(void *arg)
{
    r3_lease_worker_t *w = (r3_lease_worker_t *)arg;
    pthread_barrier_wait(&r3_lease_barrier);
    for (;;) {
        BridgeV4PayloadHandle hd;
        int rc = bridge_v4_payload_alloc(r3_lease_h, 401, 1,
                                         0x100u + (uint32_t)w->id, &hd);
        if (rc == BRIDGE_V4_ERR_LEASE_EXHAUSTED)
            break;
        if (rc == BRIDGE_V4_ERR_PAYLOAD) {
            sched_yield();
            continue;
        }
        if (rc != BRIDGE_V4_OK) {
            w->unexpected++;
            break;
        }
        int idx = __atomic_fetch_add(&r3_lease_handle_count, 1,
                                     __ATOMIC_ACQ_REL);
        if (idx < R3_LEASE_QUOTA)
            r3_lease_handles[idx] = hd;
        else
            w->unexpected++;
        if (bridge_v4_payload_cancel(r3_lease_h, &hd) != BRIDGE_V4_OK) {
            w->unexpected++;
            break;
        }
        w->successes++;
    }
    return NULL;
}

static void test_r3_03_payload_lease_exhaustion_boundary(void)
{
    BridgeV4Header h;
    BridgeV4PayloadHandle ha, hb, hc;
    uint64_t ng = 0;
    int rc;

    /* Sequential wrap boundary: exhausted counter refuses allocation, old
     * handle stays stale; restart resets lease space under new generation. */
    CHECK(init_negotiated(&h, 301) == BRIDGE_V4_OK, "R3-03 seq setup");
    CHECK(bridge_v4_payload_alloc(&h, 301, 1, 9u, &ha) == BRIDGE_V4_OK &&
          bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_OK,
          "R3-03 A alloc/cancel");
    __atomic_store_n(&h.payload_alloc_count, BRIDGE_V4_MAX_PAYLOAD_LEASE, __ATOMIC_RELEASE);
    rc = bridge_v4_payload_alloc(&h, 301, 1, 9u, &hb);
    CHECK(rc == BRIDGE_V4_ERR_LEASE_EXHAUSTED,
          "R3-03 exhausted lease counter rejects allocation");
    CHECK(__atomic_load_n(&h.payload_alloc_count, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_MAX_PAYLOAD_LEASE && bridge_v4_payloads_free(&h),
          "R3-03 exhaustion does not wrap/corrupt pool");
    CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_release(&h, &ha, 1) == BRIDGE_V4_ERR_STALE_LEASE &&
          bridge_v4_payload_commit(&h, &ha, 1) == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-03 old handle rejected at exhaustion");
    CHECK(bridge_v4_quiesce_begin(&h, 301) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 301, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 301, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK &&
          bridge_v4_restart(&h, 301, &ng) == BRIDGE_V4_OK && ng == 302,
          "R3-03 restart after exhaustion");
    CHECK(__atomic_load_n(&h.payload_alloc_count, __ATOMIC_ACQUIRE) == 0 &&
          bridge_v4_payload_alloc(&h, 302, 1, 9u, &hc) == BRIDGE_V4_OK &&
          hc.lease == 1u,
          "R3-03 new generation resets lease space to 1");
    CHECK(bridge_v4_payload_cancel(&h, &hc) == BRIDGE_V4_OK &&
          bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_GEN,
          "R3-03 old generation handle still stale after reset");

    /* Boundary MAX_PAYLOAD_LEASE-1 -> MAX succeeds once, next refuses. */
    CHECK(init_negotiated(&h, 303) == BRIDGE_V4_OK, "R3-03 max setup");
    __atomic_store_n(&h.payload_alloc_count, BRIDGE_V4_MAX_PAYLOAD_LEASE - 1u, __ATOMIC_RELEASE);
    CHECK(bridge_v4_payload_alloc(&h, 303, 1, 10u, &ha) == BRIDGE_V4_OK &&
          ha.lease == BRIDGE_V4_MAX_PAYLOAD_LEASE,
          "R3-03 last lease BRIDGE_V4_MAX_PAYLOAD_LEASE allocatable once");
    CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_OK,
          "R3-03 last lease cancel");
    CHECK(bridge_v4_payload_alloc(&h, 303, 1, 10u, &hb) ==
          BRIDGE_V4_ERR_LEASE_EXHAUSTED,
          "R3-03 allocation after MAX_PAYLOAD_LEASE refused (no wrap)");
    CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_LEASE,
          "R3-03 last lease handle remains stale");

    /* Concurrent boundary: exactly QUOTA successful unique leases across 8
     * threads, no wrap/duplicates, all stale handles rejected. */
    CHECK(init_negotiated(&h, 401) == BRIDGE_V4_OK, "R3-03 race setup");
    r3_lease_h = &h;
    __atomic_store_n(&h.payload_alloc_count,
                     BRIDGE_V4_MAX_PAYLOAD_LEASE - (uint32_t)R3_LEASE_QUOTA, __ATOMIC_RELEASE);
    r3_lease_handle_count = 0;
    memset(r3_lease_handles, 0, sizeof(r3_lease_handles));
    pthread_barrier_init(&r3_lease_barrier, NULL, 8);
    pthread_t th[8];
    r3_lease_worker_t wk[8];
    for (int i = 0; i < 8; i++) {
        memset(&wk[i], 0, sizeof(wk[i]));
        wk[i].id = i;
        pthread_create(&th[i], NULL, r3_lease_worker, &wk[i]);
    }
    int total_success = 0, total_unexpected = 0;
    for (int i = 0; i < 8; i++) {
        pthread_join(th[i], NULL);
        total_success += wk[i].successes;
        total_unexpected += wk[i].unexpected;
    }
    pthread_barrier_destroy(&r3_lease_barrier);
    CHECK(total_unexpected == 0, "R3-03 concurrent boundary no unexpected errors");
    CHECK(total_success == R3_LEASE_QUOTA,
          "R3-03 concurrent boundary exact quota successes");
    CHECK(r3_lease_handle_count == R3_LEASE_QUOTA,
          "R3-03 concurrent boundary stored exactly quota handles");
    int duplicate_lease = 0;
    for (int i = 0; i < r3_lease_handle_count; i++) {
        uint32_t lv = r3_lease_handles[i].lease;
        if (lv <= BRIDGE_V4_MAX_PAYLOAD_LEASE - (uint32_t)R3_LEASE_QUOTA || lv == 0u)
            duplicate_lease = 1;
        for (int j = 0; j < i; j++) {
            if (r3_lease_handles[j].lease == lv)
                duplicate_lease = 1;
        }
    }
    CHECK(duplicate_lease == 0,
          "R3-03 concurrent leases unique and non-wrapping");
    CHECK(__atomic_load_n(&h.payload_alloc_count, __ATOMIC_ACQUIRE) ==
          BRIDGE_V4_MAX_PAYLOAD_LEASE && bridge_v4_payloads_free(&h),
          "R3-03 concurrent boundary reaches MAX_PAYLOAD_LEASE, pool free");
    CHECK(bridge_v4_payload_alloc(&h, 401, 1, 0x99u, &ha) ==
          BRIDGE_V4_ERR_LEASE_EXHAUSTED,
          "R3-03 concurrent exhausted counter refuses further alloc");
    int stale_ok = 0;
    for (int i = 0; i < r3_lease_handle_count; i++) {
        if (bridge_v4_payload_cancel(&h, &r3_lease_handles[i]) !=
            BRIDGE_V4_ERR_STALE_LEASE)
            stale_ok++;
    }
    CHECK(stale_ok == 0, "R3-03 all concurrent stale handles rejected");
    CHECK(bridge_v4_quiesce_begin(&h, 401) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 401, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK &&
          bridge_v4_quiesce_ack(&h, 401, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK &&
          bridge_v4_restart(&h, 401, &ng) == BRIDGE_V4_OK && ng == 402 &&
          bridge_v4_payload_alloc(&h, 402, 1, 0x99u, &ha) == BRIDGE_V4_OK &&
          ha.lease == 1u,
          "R3-03 concurrent boundary recovers via restart/new generation");
    CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_OK,
          "R3-03 concurrency recovery lease cleanup");
}

/* ------------------------------------------------------------------------- */
/* R3-05: strict single-side ack API. */
static void test_r3_05_strict_ack_interface(void)
{
    BridgeV4Header h;
    uint64_t ng = 0;
    CHECK(init_negotiated(&h, 111) == BRIDGE_V4_OK, "R3-05 setup");
    CHECK(bridge_v4_quiesce_begin(&h, 111) == BRIDGE_V4_OK,
          "R3-05 begin gen111");
    CHECK(bridge_v4_quiesce_ack(&h, 111, BRIDGE_V4_SIDE_ALL) ==
          BRIDGE_V4_ERR_ARG,
          "R3-05 SIDE_ALL rejected (no single-call dual confirm)");
    CHECK(bridge_v4_quiesce_ack(&h, 111,
          BRIDGE_V4_SIDE_QEMU | BRIDGE_V4_SIDE_SV) == BRIDGE_V4_ERR_ARG,
          "R3-05 composite side mask rejected");
    CHECK(bridge_v4_quiesce_ack(&h, 111, 0u) == BRIDGE_V4_ERR_ARG &&
          bridge_v4_quiesce_ack(&h, 111, 4u) == BRIDGE_V4_ERR_ARG &&
          bridge_v4_quiesce_ack(&h, 0u, BRIDGE_V4_SIDE_QEMU) ==
              BRIDGE_V4_ERR_ARG,
          "R3-05 zero/unknown side and zero generation rejected");
    CHECK(__atomic_load_n(&h.quiesce_acks, __ATOMIC_ACQUIRE) == 0 &&
          bridge_v4_gate_phase(__atomic_load_n(&h.op_gate, __ATOMIC_ACQUIRE)) ==
              BRIDGE_V4_GATE_PHASE_QUIESCING,
          "R3-05 rejected ACK leaves state untouched");
    CHECK(bridge_v4_restart(&h, 111, &ng) == BRIDGE_V4_ERR_NOT_DRAINED,
          "R3-05 SIDE_ALL cannot enable restart");
    CHECK(bridge_v4_quiesce_ack(&h, 111, BRIDGE_V4_SIDE_QEMU) == BRIDGE_V4_OK,
          "R3-05 QEMU separate ack");
    CHECK(bridge_v4_restart(&h, 111, &ng) == BRIDGE_V4_ERR_NOT_DRAINED,
          "R3-05 one side insufficient for restart");
    CHECK(bridge_v4_quiesce_ack(&h, 111, BRIDGE_V4_SIDE_SV) == BRIDGE_V4_OK &&
          bridge_v4_restart(&h, 111, &ng) == BRIDGE_V4_OK && ng == 112,
          "R3-05 two separate acks enable one restart");
}

/* ------------------------------------------------------------------------- */
/* R4-01/R4-02: payload ownership lifecycle producer -> queue -> consumer
 * -> return, descriptor lease binding, failure rollback and quiesce/restart. */
static int r4_kind_is_rsp(int kind)
{
    return kind >= 2;
}

static BridgeV4Queue *r4_txn_queue(BridgeV4Header *h, int kind)
{
    return kind == 0 ? &h->fwd_req_q : &h->rev_req_q;
}

static BridgeV4Txn *r4_txn_slots(BridgeV4Header *h, int kind)
{
    return kind == 0 ? h->fwd_req : h->rev_req;
}

static BridgeV4Queue *r4_rsp_queue(BridgeV4Header *h, int kind)
{
    return kind == 2 ? &h->fwd_rsp_q : &h->rev_rsp_q;
}

static BridgeV4Rsp *r4_rsp_slots(BridgeV4Header *h, int kind)
{
    return kind == 2 ? h->fwd_rsp : h->rev_rsp;
}

static BridgeV4Txn r4_make_burst_txn(uint64_t gen, uint64_t seq,
                                     uint32_t slot, uint32_t lease,
                                     uint32_t len)
{
    BridgeV4Txn t = make_txn(gen, seq,
        BRIDGE_V4_TXN_F_BURST | BRIDGE_V4_TXN_F_WRITE);
    t.len = len;
    t.payload_slot = slot;
    t.payload_lease = lease;
    return t;
}

static BridgeV4Rsp r4_make_payload_rsp(uint64_t gen, uint64_t seq,
                                       uint32_t slot, uint32_t lease)
{
    BridgeV4Rsp r = make_rsp(gen, seq);
    r.payload_slot = slot;
    r.payload_lease = lease;
    return r;
}

typedef struct {
    BridgeV4Header *h;
    int kind; /* 0 fwd_req, 1 rev_req, 2 fwd_rsp, 3 rev_rsp */
    int op;   /* 1 push, 2 pop */
    BridgeV4Txn txn;
    BridgeV4Rsp rsp;
    BridgeV4Txn out_txn;
    BridgeV4Rsp out_rsp;
    volatile int started;
    volatile int done;
    int rc;
} r4_queue_op_t;

static void *r4_queue_op_thread(void *arg)
{
    r4_queue_op_t *a = (r4_queue_op_t *)arg;
    __atomic_store_n(&a->started, 1, __ATOMIC_RELEASE);
    if (!r4_kind_is_rsp(a->kind)) {
        BridgeV4Queue *q = r4_txn_queue(a->h, a->kind);
        BridgeV4Txn *slots = r4_txn_slots(a->h, a->kind);
        if (a->op == 1)
            a->rc = bridge_v4_txn_push(a->h, q, slots, &a->txn);
        else
            a->rc = bridge_v4_txn_pop(a->h, q, slots, &a->out_txn);
    } else {
        BridgeV4Queue *q = r4_rsp_queue(a->h, a->kind);
        BridgeV4Rsp *slots = r4_rsp_slots(a->h, a->kind);
        if (a->op == 1)
            a->rc = bridge_v4_rsp_push(a->h, q, slots, &a->rsp);
        else
            a->rc = bridge_v4_rsp_pop(a->h, q, slots, &a->out_rsp);
    }
    __atomic_store_n(&a->done, 1, __ATOMIC_RELEASE);
    return NULL;
}

static void test_r4_ownership_lifecycle_all_queues(void)
{
    for (int kind = 0; kind < 4; kind++) {
        BridgeV4Header h;
        BridgeV4PayloadHandle ha, hb, hc, hd_h;
        BridgeV4Txn t, out, td, outd;
        BridgeV4Rsp r, rout, rd, outd_r;
        uint64_t gen = (uint64_t)(700 + kind);
        uint64_t seq = (uint64_t)(41 + kind);
        uint32_t token;
        int rc = init_negotiated(&h, gen);
        CHECK(rc == BRIDGE_V4_OK, "R4 lifecycle negotiated");
        CHECK(bridge_v4_payload_alloc(&h, gen, 4, 9u, &ha) == BRIDGE_V4_OK,
              "R4 lifecycle alloc A");
        h.payload[ha.slot].data[0] = 0x111u + (uint32_t)kind;
        CHECK(bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 lifecycle commit A");
        token = BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease;
        if (!r4_kind_is_rsp(kind)) {
            t = r4_make_burst_txn(gen, seq, ha.slot, ha.lease, 4u);
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &t) == BRIDGE_V4_OK,
                  "R4 lifecycle request push");
            CHECK(__atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
                  (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT),
                  "R4 lifecycle request queued ownership");
            CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle early producer release before pop rejected");
            CHECK(bridge_v4_payload_return_txn(&h, &t) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle producer descriptor cannot return queued");
            CHECK(bridge_v4_payload_alloc(&h, gen, 2, 10u, &hb) == BRIDGE_V4_OK &&
                  hb.slot != ha.slot,
                  "R4 lifecycle allocator skips queued slot A");
            h.payload[hb.slot].data[0] = 0x222u + (uint32_t)kind;
            CHECK(bridge_v4_payload_commit(&h, &hb, seq + 1u) == BRIDGE_V4_OK,
                  "R4 lifecycle commit B");
            CHECK(h.payload[ha.slot].data[0] == 0x111u + (uint32_t)kind,
                  "R4 lifecycle A data untouched by B");
            CHECK(bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &out) == BRIDGE_V4_OK &&
                  out.seq == seq && out.payload_slot == ha.slot &&
                  out.payload_lease == token,
                  "R4 lifecycle request pop binds consumer token");
            CHECK(__atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
                  (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_CONSUMER_BIT),
                  "R4 lifecycle request consumer ownership");
            CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle producer release blocked after pop");
            CHECK(bridge_v4_payload_return_txn(&h, &t) ==
                  BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle producer descriptor copy rejected on consumer");
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &t) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle duplicate push blocked while consumer owns");
            CHECK(bridge_v4_payload_alloc(&h, gen, 2, 11u, &hc) == BRIDGE_V4_OK &&
                  hc.slot != ha.slot && hc.slot != hb.slot,
                  "R4 lifecycle allocator skips consumer-owned slot A");
            CHECK(bridge_v4_payload_cancel(&h, &hc) == BRIDGE_V4_OK,
                  "R4 lifecycle cancel C");
            CHECK(h.payload[ha.slot].data[0] == 0x111u + (uint32_t)kind &&
                  h.payload[ha.slot].seq == seq,
                  "R4 lifecycle A data readable/protected before return");
            CHECK(bridge_v4_payload_return_txn(&h, &out) == BRIDGE_V4_OK &&
                  __atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
                  BRIDGE_V4_PAYLOAD_FREE,
                  "R4 lifecycle consumer return frees A");
            CHECK(bridge_v4_payload_return_txn(&h, &out) ==
                  BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle duplicate return rejected");
            CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_LEASE &&
                  bridge_v4_payload_commit(&h, &ha, seq) ==
                      BRIDGE_V4_ERR_STALE_LEASE &&
                  bridge_v4_payload_release(&h, &ha, seq) ==
                      BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle old producer handle stale after return");
            /* Same generation/slot/seq, new lease: old descriptors/ABA fail. */
            CHECK(bridge_v4_payload_alloc(&h, gen, 4, 12u, &hd_h) == BRIDGE_V4_OK &&
                  hd_h.slot == ha.slot && hd_h.lease != ha.lease,
                  "R4 lifecycle reused slot gets new lease D same seq");
            h.payload[hd_h.slot].data[0] = 0x333u + (uint32_t)kind;
            CHECK(bridge_v4_payload_commit(&h, &hd_h, seq) == BRIDGE_V4_OK,
                  "R4 lifecycle commit D same seq");
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &out) ==
                  BRIDGE_V4_ERR_PAYLOAD,
                  "R4 lifecycle old token descriptor rejected as producer push");
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &t) ==
                  BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle old producer lease rejected same seq new lease");
            CHECK(bridge_v4_payload_return_txn(&h, &out) ==
                  BRIDGE_V4_ERR_PAYLOAD,
                  "R4 lifecycle old token cannot return producer-owned D");
            CHECK(h.payload[hd_h.slot].data[0] == 0x333u + (uint32_t)kind &&
                  __atomic_load_n(&h.payload[hd_h.slot].state, __ATOMIC_ACQUIRE) ==
                  BRIDGE_V4_PAYLOAD_READY,
                  "R4 lifecycle D data/READY preserved after stale attempts");
            td = r4_make_burst_txn(gen, seq, hd_h.slot, hd_h.lease, 4u);
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &td) == BRIDGE_V4_OK &&
                  bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &outd) == BRIDGE_V4_OK &&
                  outd.payload_lease ==
                      (BRIDGE_V4_PAYLOAD_TOKEN_BIT | hd_h.lease) &&
                  bridge_v4_payload_return_txn(&h, &outd) == BRIDGE_V4_OK,
                  "R4 lifecycle D new descriptor push/pop/return");
            CHECK(bridge_v4_payload_release(&h, &hb, seq + 1u) == BRIDGE_V4_OK,
                  "R4 lifecycle release B");
        } else {
            r = r4_make_payload_rsp(gen, seq, ha.slot, ha.lease);
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &r) == BRIDGE_V4_OK,
                  "R4 lifecycle response push");
            CHECK(__atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
                  (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT),
                  "R4 lifecycle response queued ownership");
            CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle response early producer release rejected");
            CHECK(bridge_v4_payload_return_rsp(&h, &r) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle producer response descriptor cannot return queued");
            CHECK(bridge_v4_payload_alloc(&h, gen, 2, 10u, &hb) == BRIDGE_V4_OK &&
                  hb.slot != ha.slot,
                  "R4 lifecycle response allocator skips queued slot A");
            h.payload[hb.slot].data[0] = 0x222u + (uint32_t)kind;
            CHECK(bridge_v4_payload_commit(&h, &hb, seq + 1u) == BRIDGE_V4_OK,
                  "R4 lifecycle response commit B");
            CHECK(h.payload[ha.slot].data[0] == 0x111u + (uint32_t)kind,
                  "R4 lifecycle response A data untouched by B");
            CHECK(bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &rout) == BRIDGE_V4_OK &&
                  rout.seq == seq && rout.payload_slot == ha.slot &&
                  rout.payload_lease == token,
                  "R4 lifecycle response pop binds consumer token");
            CHECK(__atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
                  (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_CONSUMER_BIT),
                  "R4 lifecycle response consumer ownership");
            CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle response producer release blocked after pop");
            CHECK(bridge_v4_payload_return_rsp(&h, &r) ==
                  BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle producer response descriptor copy rejected on consumer");
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &r) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 lifecycle duplicate response push blocked while consumer owns");
            CHECK(bridge_v4_payload_alloc(&h, gen, 2, 11u, &hc) == BRIDGE_V4_OK &&
                  hc.slot != ha.slot && hc.slot != hb.slot,
                  "R4 lifecycle response allocator skips consumer-owned slot A");
            CHECK(bridge_v4_payload_cancel(&h, &hc) == BRIDGE_V4_OK,
                  "R4 lifecycle response cancel C");
            CHECK(h.payload[ha.slot].data[0] == 0x111u + (uint32_t)kind &&
                  h.payload[ha.slot].seq == seq,
                  "R4 lifecycle response A data readable/protected");
            CHECK(bridge_v4_payload_return_rsp(&h, &rout) == BRIDGE_V4_OK &&
                  __atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
                  BRIDGE_V4_PAYLOAD_FREE,
                  "R4 lifecycle response return frees A");
            CHECK(bridge_v4_payload_return_rsp(&h, &rout) ==
                  BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle response duplicate return rejected");
            CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_LEASE &&
                  bridge_v4_payload_commit(&h, &ha, seq) ==
                      BRIDGE_V4_ERR_STALE_LEASE &&
                  bridge_v4_payload_release(&h, &ha, seq) ==
                      BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle response old handle stale after return");
            CHECK(bridge_v4_payload_alloc(&h, gen, 2, 12u, &hd_h) == BRIDGE_V4_OK &&
                  hd_h.slot == ha.slot && hd_h.lease != ha.lease,
                  "R4 lifecycle response reused slot new lease D same seq");
            h.payload[hd_h.slot].data[0] = 0x333u + (uint32_t)kind;
            CHECK(bridge_v4_payload_commit(&h, &hd_h, seq) == BRIDGE_V4_OK,
                  "R4 lifecycle response commit D same seq");
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &rout) ==
                  BRIDGE_V4_ERR_PAYLOAD,
                  "R4 lifecycle old token response rejected as producer push");
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &r) ==
                  BRIDGE_V4_ERR_STALE_LEASE,
                  "R4 lifecycle old producer response lease rejected same seq new lease");
            CHECK(bridge_v4_payload_return_rsp(&h, &rout) ==
                  BRIDGE_V4_ERR_PAYLOAD,
                  "R4 lifecycle old token cannot return producer-owned D");
            CHECK(h.payload[hd_h.slot].data[0] == 0x333u + (uint32_t)kind &&
                  __atomic_load_n(&h.payload[hd_h.slot].state, __ATOMIC_ACQUIRE) ==
                  BRIDGE_V4_PAYLOAD_READY,
                  "R4 lifecycle response D data/READY preserved");
            rd = r4_make_payload_rsp(gen, seq, hd_h.slot, hd_h.lease);
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &rd) == BRIDGE_V4_OK &&
                  bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &outd_r) == BRIDGE_V4_OK &&
                  outd_r.payload_lease ==
                      (BRIDGE_V4_PAYLOAD_TOKEN_BIT | hd_h.lease) &&
                  bridge_v4_payload_return_rsp(&h, &outd_r) == BRIDGE_V4_OK,
                  "R4 lifecycle response D new descriptor push/pop/return");
            CHECK(bridge_v4_payload_release(&h, &hb, seq + 1u) == BRIDGE_V4_OK,
                  "R4 lifecycle response release B");
        }
        CHECK(bridge_v4_payloads_free(&h), "R4 lifecycle pool free");
    }
}

static void test_r4_enqueue_failure_rollback(void)
{
    for (int kind = 0; kind < 4; kind++) {
        BridgeV4Header h;
        BridgeV4PayloadHandle ha;
        BridgeV4Txn t, out_t;
        BridgeV4Rsp r, out_r;
        uint64_t gen = (uint64_t)(810 + kind);
        uint64_t seq = (uint64_t)(61 + kind);
        BridgeV4Queue *q = r4_kind_is_rsp(kind) ?
            r4_rsp_queue(&h, kind) : r4_txn_queue(&h, kind);
        int rc = init_negotiated(&h, gen);
        CHECK(rc == BRIDGE_V4_OK, "R4 rollback negotiated");
        q = r4_kind_is_rsp(kind) ? r4_rsp_queue(&h, kind) :
                                    r4_txn_queue(&h, kind);
        CHECK(bridge_v4_payload_alloc(&h, gen, 2, 9u, &ha) == BRIDGE_V4_OK,
              "R4 rollback alloc payload");
        h.payload[ha.slot].data[0] = 0x555u + (uint32_t)kind;
        CHECK(bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 rollback commit payload");
        if (!r4_kind_is_rsp(kind)) {
            t = r4_make_burst_txn(gen, seq, ha.slot, ha.lease, 2u);
        } else {
            r = r4_make_payload_rsp(gen, seq, ha.slot, ha.lease);
        }
        for (uint64_t i = 0; i < BRIDGE_V4_QUEUE_DEPTH; i++) {
            if (!r4_kind_is_rsp(kind)) {
                BridgeV4Txn fill = make_txn(gen, 1000u + i, 0);
                CHECK(bridge_v4_txn_push(&h, q, r4_txn_slots(&h, kind), &fill) ==
                      BRIDGE_V4_OK, "R4 rollback fill request queue");
            } else {
                BridgeV4Rsp fill = make_rsp(gen, 1000u + i);
                CHECK(bridge_v4_rsp_push(&h, q, r4_rsp_slots(&h, kind), &fill) ==
                      BRIDGE_V4_OK, "R4 rollback fill response queue");
            }
        }
        rc = 0;
        if (!r4_kind_is_rsp(kind))
            rc = bridge_v4_txn_push(&h, q, r4_txn_slots(&h, kind), &t);
        else
            rc = bridge_v4_rsp_push(&h, q, r4_rsp_slots(&h, kind), &r);
        CHECK(rc == BRIDGE_V4_ERR_NO_CREDIT,
              "R4 rollback enqueue fails without credit");
        CHECK(__atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
              BRIDGE_V4_PAYLOAD_READY &&
              h.payload[ha.slot].data[0] == 0x555u + (uint32_t)kind,
              "R4 rollback clears queued ownership preserves READY/data");
        CHECK(__atomic_load_n(&q->credits, __ATOMIC_ACQUIRE) == 0 &&
              q->tail == BRIDGE_V4_QUEUE_DEPTH,
              "R4 rollback queue counts unchanged");
        /* Pop one filler to restore credit, then retry same payload push. */
        if (!r4_kind_is_rsp(kind)) {
            CHECK(bridge_v4_txn_pop(&h, q, r4_txn_slots(&h, kind), &out_t) ==
                  BRIDGE_V4_OK && out_t.seq == 1000u,
                  "R4 rollback pop filler request");
            CHECK(bridge_v4_txn_push(&h, q, r4_txn_slots(&h, kind), &t) ==
                  BRIDGE_V4_OK,
                  "R4 rollback retry request succeeds");
            for (uint64_t i = 1; i < BRIDGE_V4_QUEUE_DEPTH; i++)
                CHECK(bridge_v4_txn_pop(&h, q, r4_txn_slots(&h, kind), &out_t) ==
                      BRIDGE_V4_OK, "R4 rollback drain filler request");
            CHECK(bridge_v4_txn_pop(&h, q, r4_txn_slots(&h, kind), &out_t) ==
                  BRIDGE_V4_OK && out_t.payload_lease ==
                      (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease),
                  "R4 rollback retry request pop");
            CHECK(bridge_v4_payload_return_txn(&h, &out_t) == BRIDGE_V4_OK,
                  "R4 rollback retry request return");
        } else {
            CHECK(bridge_v4_rsp_pop(&h, q, r4_rsp_slots(&h, kind), &out_r) ==
                  BRIDGE_V4_OK && out_r.seq == 1000u,
                  "R4 rollback pop filler response");
            CHECK(bridge_v4_rsp_push(&h, q, r4_rsp_slots(&h, kind), &r) ==
                  BRIDGE_V4_OK,
                  "R4 rollback retry response succeeds");
            for (uint64_t i = 1; i < BRIDGE_V4_QUEUE_DEPTH; i++)
                CHECK(bridge_v4_rsp_pop(&h, q, r4_rsp_slots(&h, kind), &out_r) ==
                      BRIDGE_V4_OK, "R4 rollback drain filler response");
            CHECK(bridge_v4_rsp_pop(&h, q, r4_rsp_slots(&h, kind), &out_r) ==
                  BRIDGE_V4_OK && out_r.payload_lease ==
                      (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease),
                  "R4 rollback retry response pop");
            CHECK(bridge_v4_payload_return_rsp(&h, &out_r) == BRIDGE_V4_OK,
                  "R4 rollback retry response return");
        }
        CHECK(bridge_v4_payloads_free(&h), "R4 rollback pool free");
    }

    /* Explicit ERR_FULL branch rollback (credit present but queue full) for
     * request and response paths. */
    for (int kind = 0; kind < 4; kind += 2) {
        BridgeV4Header h;
        BridgeV4PayloadHandle ha;
        BridgeV4Txn t;
        BridgeV4Rsp r;
        uint64_t gen = (uint64_t)(830 + kind);
        uint64_t seq = 77u;
        BridgeV4Queue *q;
        int rc = init_negotiated(&h, gen);
        CHECK(rc == BRIDGE_V4_OK, "R4 rollback full negotiated");
        q = r4_kind_is_rsp(kind) ? r4_rsp_queue(&h, kind) :
                                    r4_txn_queue(&h, kind);
        CHECK(bridge_v4_payload_alloc(&h, gen, 2, 9u, &ha) == BRIDGE_V4_OK &&
              bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 rollback full payload commit");
        if (!r4_kind_is_rsp(kind))
            t = r4_make_burst_txn(gen, seq, ha.slot, ha.lease, 2u);
        else
            r = r4_make_payload_rsp(gen, seq, ha.slot, ha.lease);
        for (uint64_t i = 0; i < BRIDGE_V4_QUEUE_DEPTH; i++) {
            if (!r4_kind_is_rsp(kind)) {
                BridgeV4Txn fill = make_txn(gen, 2000u + i, 0);
                bridge_v4_txn_push(&h, q, r4_txn_slots(&h, kind), &fill);
            } else {
                BridgeV4Rsp fill = make_rsp(gen, 2000u + i);
                bridge_v4_rsp_push(&h, q, r4_rsp_slots(&h, kind), &fill);
            }
        }
        __atomic_store_n(&q->credits, 1u, __ATOMIC_RELEASE);
        if (!r4_kind_is_rsp(kind))
            rc = bridge_v4_txn_push(&h, q, r4_txn_slots(&h, kind), &t);
        else
            rc = bridge_v4_rsp_push(&h, q, r4_rsp_slots(&h, kind), &r);
        CHECK(rc == BRIDGE_V4_ERR_FULL,
              "R4 rollback full branch returns FULL");
        CHECK(__atomic_load_n(&q->credits, __ATOMIC_ACQUIRE) == 1u &&
              __atomic_load_n(&h.payload[ha.slot].state, __ATOMIC_ACQUIRE) ==
              BRIDGE_V4_PAYLOAD_READY,
              "R4 rollback full restores credit and producer READY");
        CHECK(bridge_v4_payload_release(&h, &ha, seq) == BRIDGE_V4_OK &&
              bridge_v4_payloads_free(&h),
              "R4 rollback full producer release succeeds after rollback");
    }
}

typedef struct {
    BridgeV4Header *h;
    BridgeV4PayloadHandle hd;
    uint64_t seq;
    volatile int started;
    volatile int stop;
    int ok;
    int inuse;
    int stale;
    int other;
} r4_attacker_t;

static void *r4_attacker_thread(void *arg)
{
    r4_attacker_t *a = (r4_attacker_t *)arg;
    __atomic_store_n(&a->started, 1, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&a->stop, __ATOMIC_ACQUIRE)) {
        int rc = bridge_v4_payload_release(a->h, &a->hd, a->seq);
        if (rc == BRIDGE_V4_OK)
            a->ok++;
        else if (rc == BRIDGE_V4_ERR_PAYLOAD_IN_USE)
            a->inuse++;
        else if (rc == BRIDGE_V4_ERR_STALE_LEASE ||
                 rc == BRIDGE_V4_ERR_STALE_GEN)
            a->stale++;
        else
            a->other++;
    }
    return NULL;
}

static void test_r4_ownership_hooks_and_concurrent_early_release(void)
{
    /* Deterministic push hook: producer ownership queued before publish. */
    for (int kind = 0; kind < 4; kind++) {
        BridgeV4Header h;
        BridgeV4PayloadHandle ha, hb;
        r4_queue_op_t op;
        pthread_t th;
        uint64_t gen = (uint64_t)(900 + kind);
        uint64_t seq = (uint64_t)(81 + kind);
        int rc = init_negotiated(&h, gen);
        CHECK(rc == BRIDGE_V4_OK, "R4 hook push negotiated");
        CHECK(bridge_v4_payload_alloc(&h, gen, 2, 9u, &ha) == BRIDGE_V4_OK &&
              bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 hook push payload commit");
        h.payload[ha.slot].data[0] = 0x777u + (uint32_t)kind;
        memset(&op, 0, sizeof(op));
        op.h = &h; op.kind = kind; op.op = 1;
        if (!r4_kind_is_rsp(kind))
            op.txn = r4_make_burst_txn(gen, seq, ha.slot, ha.lease, 2u);
        else
            op.rsp = r4_make_payload_rsp(gen, seq, ha.slot, ha.lease);
        r3_hook_arm(r4_kind_is_rsp(kind) ? 34u : 30u);
        pthread_create(&th, NULL, r4_queue_op_thread, &op);
        r3_hook_wait_reached();
        CHECK(ha.slot < BRIDGE_V4_PAYLOAD_SLOTS &&
              h.payload[ha.slot].state ==
              (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_QUEUED_BIT),
              "R4 hook push payload queued before tail publish");
        CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
              BRIDGE_V4_ERR_PAYLOAD_IN_USE,
              "R4 hook push early release rejected");
        if (!r4_kind_is_rsp(kind)) {
            BridgeV4Txn out;
            CHECK(bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &out) == BRIDGE_V4_ERR_EMPTY,
                  "R4 hook push queue tail not published yet");
            CHECK(bridge_v4_payload_return_txn(&h, &op.txn) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 hook push producer cannot return queued");
        } else {
            BridgeV4Rsp out;
            CHECK(bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &out) == BRIDGE_V4_ERR_EMPTY,
                  "R4 hook response push tail not published yet");
            CHECK(bridge_v4_payload_return_rsp(&h, &op.rsp) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 hook response producer cannot return queued");
        }
        CHECK(bridge_v4_payload_alloc(&h, gen, 1, 10u, &hb) == BRIDGE_V4_OK &&
              hb.slot != ha.slot,
              "R4 hook allocator skips queued slot");
        r3_hook_release();
        pthread_join(th, NULL);
        CHECK(op.rc == BRIDGE_V4_OK, "R4 hook push succeeds after release");
        if (!r4_kind_is_rsp(kind)) {
            BridgeV4Txn out;
            CHECK(bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &out) == BRIDGE_V4_OK &&
                  bridge_v4_payload_return_txn(&h, &out) == BRIDGE_V4_OK,
                  "R4 hook push pop/return");
        } else {
            BridgeV4Rsp out;
            CHECK(bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &out) == BRIDGE_V4_OK &&
                  bridge_v4_payload_return_rsp(&h, &out) == BRIDGE_V4_OK,
                  "R4 hook response push pop/return");
        }
        CHECK(bridge_v4_payload_release(&h, &hb, 0u) == BRIDGE_V4_ERR_ARG,
              "R4 hook cleanup rejects zero seq");
        CHECK(bridge_v4_payload_cancel(&h, &hb) == BRIDGE_V4_OK &&
              bridge_v4_payloads_free(&h), "R4 hook cleanup pool free");
    }

    /* Deterministic pop hook: payload consumer-owned after pop head advance
     * and before consumer read/return. */
    for (int kind = 0; kind < 4; kind++) {
        BridgeV4Header h;
        BridgeV4PayloadHandle ha, hb;
        r4_queue_op_t op;
        pthread_t th;
        uint64_t gen = (uint64_t)(920 + kind);
        uint64_t seq = (uint64_t)(91 + kind);
        int rc = init_negotiated(&h, gen);
        CHECK(rc == BRIDGE_V4_OK, "R4 hook pop negotiated");
        CHECK(bridge_v4_payload_alloc(&h, gen, 2, 9u, &ha) == BRIDGE_V4_OK &&
              bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 hook pop payload commit");
        h.payload[ha.slot].data[0] = 0x888u + (uint32_t)kind;
        memset(&op, 0, sizeof(op));
        op.h = &h; op.kind = kind; op.op = 2;
        if (!r4_kind_is_rsp(kind)) {
            op.txn = r4_make_burst_txn(gen, seq, ha.slot, ha.lease, 2u);
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &op.txn) == BRIDGE_V4_OK,
                  "R4 hook pop request push");
        } else {
            op.rsp = r4_make_payload_rsp(gen, seq, ha.slot, ha.lease);
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &op.rsp) == BRIDGE_V4_OK,
                  "R4 hook pop response push");
        }
        r3_hook_arm(31u);
        pthread_create(&th, NULL, r4_queue_op_thread, &op);
        r3_hook_wait_reached();
        CHECK(h.payload[ha.slot].state ==
              (BRIDGE_V4_PAYLOAD_READY | BRIDGE_V4_PAYLOAD_CONSUMER_BIT),
              "R4 hook pop payload consumer-owned");
        CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
              BRIDGE_V4_ERR_PAYLOAD_IN_USE,
              "R4 hook pop producer release blocked before read");
        CHECK(bridge_v4_payload_alloc(&h, gen, 1, 10u, &hb) == BRIDGE_V4_OK &&
              hb.slot != ha.slot,
              "R4 hook pop allocator skips consumer slot");
        if (!r4_kind_is_rsp(kind)) {
            BridgeV4Txn out;
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &op.txn) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 hook pop duplicate request push rejected");
            CHECK(bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &out) == BRIDGE_V4_ERR_EMPTY,
                  "R4 hook pop request head already advanced");
        } else {
            BridgeV4Rsp out;
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &op.rsp) ==
                  BRIDGE_V4_ERR_PAYLOAD_IN_USE,
                  "R4 hook pop duplicate response push rejected");
            CHECK(bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &out) == BRIDGE_V4_ERR_EMPTY,
                  "R4 hook pop response head already advanced");
        }
        CHECK(h.payload[ha.slot].data[0] == 0x888u + (uint32_t)kind,
              "R4 hook pop payload data protected while paused");
        r3_hook_release();
        pthread_join(th, NULL);
        CHECK(op.rc == BRIDGE_V4_OK, "R4 hook pop succeeds after release");
        if (!r4_kind_is_rsp(kind)) {
            CHECK(op.out_txn.payload_lease ==
                  (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease) &&
                  bridge_v4_payload_return_txn(&h, &op.out_txn) == BRIDGE_V4_OK,
                  "R4 hook pop request consumer return");
        } else {
            CHECK(op.out_rsp.payload_lease ==
                  (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease) &&
                  bridge_v4_payload_return_rsp(&h, &op.out_rsp) == BRIDGE_V4_OK,
                  "R4 hook pop response consumer return");
        }
        CHECK(bridge_v4_payload_cancel(&h, &hb) == BRIDGE_V4_OK &&
              bridge_v4_payloads_free(&h), "R4 hook pop pool free");
    }

    /* Concurrent early-release attacker never succeeds while queued/consumer. */
    BridgeV4Header h;
    CHECK(init_negotiated(&h, 1001) == BRIDGE_V4_OK, "R4 concurrent setup");
    for (int round = 0; round < 256; round++) {
        BridgeV4PayloadHandle ha;
        BridgeV4Txn t, out;
        r4_attacker_t att;
        pthread_t th;
        uint64_t seq = 5000u + (uint64_t)round;
        CHECK(bridge_v4_payload_alloc(&h, 1001, 2, 9u, &ha) == BRIDGE_V4_OK,
              "R4 concurrent alloc");
        h.payload[ha.slot].data[0] = 0xabc0000000000000ULL | (uint64_t)round;
        CHECK(bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 concurrent commit");
        t = r4_make_burst_txn(1001, seq, ha.slot, ha.lease, 2u);
        CHECK(bridge_v4_txn_push(&h, &h.fwd_req_q, h.fwd_req, &t) ==
              BRIDGE_V4_OK, "R4 concurrent push");
        memset(&att, 0, sizeof(att));
        att.h = &h; att.hd = ha; att.seq = seq;
        pthread_create(&th, NULL, r4_attacker_thread, &att);
        while (!__atomic_load_n(&att.started, __ATOMIC_ACQUIRE))
            sched_yield();
        for (int i = 0; i < 32; i++)
            sched_yield();
        CHECK(bridge_v4_txn_pop(&h, &h.fwd_req_q, h.fwd_req, &out) ==
              BRIDGE_V4_OK && out.seq == seq &&
              out.payload_lease == (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease),
              "R4 concurrent pop token");
        CHECK(h.payload[ha.slot].data[0] ==
              (0xabc0000000000000ULL | (uint64_t)round) &&
              h.payload[out.payload_slot].seq == seq,
              "R4 concurrent consumer data intact");
        for (int i = 0; i < 32; i++)
            sched_yield();
        CHECK(bridge_v4_payload_return_txn(&h, &out) == BRIDGE_V4_OK,
              "R4 concurrent consumer return");
        __atomic_store_n(&att.stop, 1, __ATOMIC_RELEASE);
        pthread_join(th, NULL);
        CHECK(att.ok == 0 && att.other == 0,
              "R4 concurrent early release never succeeds");
        CHECK(bridge_v4_payloads_free(&h), "R4 concurrent pool free");
    }
}

static void test_r4_ownership_quiesce_restart(void)
{
    for (int kind = 0; kind < 4; kind++) {
        BridgeV4Header h;
        BridgeV4PayloadHandle ha, hb;
        BridgeV4Txn t, out_t;
        BridgeV4Rsp r, out_r;
        uint64_t gen = (uint64_t)(1100 + kind);
        uint64_t seq = (uint64_t)(301 + kind);
        uint64_t ng = 0;
        int rc = init_negotiated(&h, gen);
        CHECK(rc == BRIDGE_V4_OK, "R4 quiesce negotiated");
        CHECK(bridge_v4_payload_alloc(&h, gen, 2, 9u, &ha) == BRIDGE_V4_OK &&
              bridge_v4_payload_commit(&h, &ha, seq) == BRIDGE_V4_OK,
              "R4 quiesce payload commit");
        h.payload[ha.slot].data[0] = 0xaaa0u + (uint32_t)kind;
        if (!r4_kind_is_rsp(kind)) {
            t = r4_make_burst_txn(gen, seq, ha.slot, ha.lease, 2u);
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &t) == BRIDGE_V4_OK,
                  "R4 quiesce request push");
        } else {
            r = r4_make_payload_rsp(gen, seq, ha.slot, ha.lease);
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &r) == BRIDGE_V4_OK,
                  "R4 quiesce response push");
        }
        CHECK(bridge_v4_quiesce_begin(&h, gen) == BRIDGE_V4_OK,
              "R4 quiesce begin with queued payload");
        CHECK(!bridge_v4_payloads_free(&h) &&
              bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_QEMU) ==
                  BRIDGE_V4_ERR_NOT_DRAINED,
              "R4 quiesce ack blocked by queued payload");
        CHECK(bridge_v4_payload_release(&h, &ha, seq) ==
              BRIDGE_V4_ERR_PAYLOAD_IN_USE,
              "R4 quiesce early release blocked");
        CHECK(bridge_v4_restart(&h, gen, &ng) == BRIDGE_V4_ERR_NOT_DRAINED,
              "R4 quiesce restart blocked before drain");
        if (!r4_kind_is_rsp(kind)) {
            CHECK(bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &out_t) == BRIDGE_V4_OK &&
                  out_t.payload_lease ==
                      (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease),
                  "R4 quiesce pop request during QUIESCING");
            CHECK(bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_QEMU) ==
                  BRIDGE_V4_ERR_NOT_DRAINED,
                  "R4 quiesce ack blocked by consumer-owned payload");
            CHECK(bridge_v4_payload_return_txn(&h, &out_t) == BRIDGE_V4_OK,
                  "R4 quiesce consumer return during QUIESCING");
        } else {
            CHECK(bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &out_r) == BRIDGE_V4_OK &&
                  out_r.payload_lease ==
                      (BRIDGE_V4_PAYLOAD_TOKEN_BIT | ha.lease),
                  "R4 quiesce pop response during QUIESCING");
            CHECK(bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_QEMU) ==
                  BRIDGE_V4_ERR_NOT_DRAINED,
                  "R4 quiesce ack blocked by consumer-owned response payload");
            CHECK(bridge_v4_payload_return_rsp(&h, &out_r) == BRIDGE_V4_OK,
                  "R4 quiesce consumer return response during QUIESCING");
        }
        CHECK(bridge_v4_queues_empty(&h) && bridge_v4_payloads_free(&h) &&
              bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_QEMU) ==
                  BRIDGE_V4_OK &&
              bridge_v4_quiesce_ack(&h, gen, BRIDGE_V4_SIDE_SV) ==
                  BRIDGE_V4_OK &&
              bridge_v4_restart(&h, gen, &ng) == BRIDGE_V4_OK && ng == gen + 1u,
              "R4 quiesce full drain/return allows restart");
        CHECK(bridge_v4_payload_cancel(&h, &ha) == BRIDGE_V4_ERR_STALE_GEN &&
              bridge_v4_payload_release(&h, &ha, seq) ==
                  BRIDGE_V4_ERR_STALE_GEN,
              "R4 quiesce old handle stale after restart");
        if (!r4_kind_is_rsp(kind)) {
            CHECK(bridge_v4_payload_return_txn(&h, &t) ==
                  BRIDGE_V4_ERR_STALE_GEN &&
                  bridge_v4_payload_return_txn(&h, &out_t) ==
                  BRIDGE_V4_ERR_STALE_GEN,
                  "R4 quiesce old request descriptors stale after restart");
        } else {
            CHECK(bridge_v4_payload_return_rsp(&h, &r) ==
                  BRIDGE_V4_ERR_STALE_GEN &&
                  bridge_v4_payload_return_rsp(&h, &out_r) ==
                  BRIDGE_V4_ERR_STALE_GEN,
                  "R4 quiesce old response descriptors stale after restart");
        }
        /* New generation ownership lifecycle works. */
        CHECK(bridge_v4_payload_alloc(&h, ng, 2, 15u, &hb) == BRIDGE_V4_OK &&
              bridge_v4_payload_commit(&h, &hb, 777u) == BRIDGE_V4_OK,
              "R4 quiesce new generation payload commit");
        if (!r4_kind_is_rsp(kind)) {
            BridgeV4Txn nt = r4_make_burst_txn(ng, 777u, hb.slot, hb.lease, 2u);
            BridgeV4Txn no;
            CHECK(bridge_v4_txn_push(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &nt) == BRIDGE_V4_OK &&
                  bridge_v4_txn_pop(&h, r4_txn_queue(&h, kind),
                  r4_txn_slots(&h, kind), &no) == BRIDGE_V4_OK &&
                  bridge_v4_payload_return_txn(&h, &no) == BRIDGE_V4_OK,
                  "R4 quiesce new generation request ownership");
        } else {
            BridgeV4Rsp nr = r4_make_payload_rsp(ng, 777u, hb.slot, hb.lease);
            BridgeV4Rsp no;
            CHECK(bridge_v4_rsp_push(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &nr) == BRIDGE_V4_OK &&
                  bridge_v4_rsp_pop(&h, r4_rsp_queue(&h, kind),
                  r4_rsp_slots(&h, kind), &no) == BRIDGE_V4_OK &&
                  bridge_v4_payload_return_rsp(&h, &no) == BRIDGE_V4_OK,
                  "R4 quiesce new generation response ownership");
        }
        CHECK(bridge_v4_payloads_free(&h), "R4 quiesce new generation pool free");
    }
}

int main(void)
{
    test_negotiation();
    test_queues_and_credits();
    test_payload_pool();
    test_payload_lease_cancel_and_stale_handle();
    test_events_and_barriers();
    test_restart_generation_and_quiesce();
    test_payload_publication_and_reclaim_race();
    test_quiesce_restart_concurrent_producer();
    test_quiesce_finalize_retry_and_restart_race();
    test_quiesce_begin_publication_stress();
    test_r3_01_payload_aba_serialization();
    test_r3_02_delayed_control_generation_barriers();
    test_r3_03_payload_lease_exhaustion_boundary();
    test_r3_05_strict_ack_interface();
    test_r4_ownership_lifecycle_all_queues();
    test_r4_enqueue_failure_rollback();
    test_r4_ownership_hooks_and_concurrent_early_release();
    test_r4_ownership_quiesce_restart();
    if (errors) {
        fprintf(stderr, "ABI_V4_TEST: FAIL errors=%d checks=%d\n", errors, checks);
        return 1;
    }
    printf("ABI_V4_TEST: PASS checks=%d version=4 queues=4 payload_slots=%u events=%u\n",
           checks, BRIDGE_V4_PAYLOAD_SLOTS, BRIDGE_V4_EVENT_DEPTH);
    return 0;
}
