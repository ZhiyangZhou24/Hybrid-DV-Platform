/*
 * bridge_client.h - QEMU-side multi-producer client for the shared-memory
 *                   QEMU <-> SV bridge (ABI v3).
 *
 * The shared-memory ABI keeps req_q/rsp_q as SPSC rings.  Multiple QEMU
 * threads (SMP vCPUs, external DMA/device threads) are supported by
 * serializing request enqueue locally with a pthread mutex, bounding the
 * number of in-flight transactions with a credit, and dispatching responses
 * by seq from a dedicated thread to per-request waiters.
 *
 * This module is plain C + pthreads so it can be linked into QEMU and into
 * standalone C unit tests.
 */
#ifndef BRIDGE_CLIENT_H
#define BRIDGE_CLIENT_H

#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>

#include "bridge_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Keep in sync with BRIDGE_TXN_QDEPTH / BRIDGE_RSP_QDEPTH (both 16). */
#define BRIDGE_CLIENT_MAX_OUTSTANDING 16u

BRIDGE_STATIC_ASSERT(BRIDGE_CLIENT_MAX_OUTSTANDING <= BRIDGE_TXN_QDEPTH,
                     bridge_client_txn_qdepth);
BRIDGE_STATIC_ASSERT(BRIDGE_CLIENT_MAX_OUTSTANDING <= BRIDGE_RSP_QDEPTH,
                     bridge_client_rsp_qdepth);

typedef struct BridgeClientWaiter {
    uint64_t seq;
    uint64_t rdata;
    uint32_t resp;
    uint64_t timestamp_ps;
    bool done;
} BridgeClientWaiter;

typedef struct BridgeClient {
    BridgeHeader *hdr;
    BridgeDev *dev;
    uint32_t dev_id;
    uint32_t max_outstanding;

    /* stats / diagnostics */
    uint32_t in_flight;
    uint32_t max_in_flight_seen;
    uint32_t active_callers;
    uint64_t txn_count;

    /* Set before start. Zero preserves unbounded legacy waits. */
    uint32_t response_timeout_ms;
    bool failed;
    bool inited;
    bool started;
    bool stopping;

    pthread_mutex_t lock;
    pthread_cond_t rsp_cond;
    pthread_cond_t credit_cond;
    pthread_cond_t idle_cond;
    pthread_t rsp_thread;
    BridgeClientWaiter *waiters[BRIDGE_CLIENT_MAX_OUTSTANDING];
} BridgeClient;

/*
 * Initialize a client bound to hdr->dev[dev_id].
 * max_outstanding == 0 selects BRIDGE_CLIENT_MAX_OUTSTANDING.
 * Returns 0 on success, -1 on invalid arguments.
 */
int bridge_client_init(BridgeClient *c, BridgeHeader *hdr, uint32_t dev_id,
                       uint32_t max_outstanding);

/* Poison a quantum session and wake any blocked producers. */
void bridge_client_quantum_fail(BridgeClient *c);

/* Claim exclusive slot ownership and start the dispatcher. A failed slot
 * requires a fresh simulator attach. Returns 0 on success. */
int bridge_client_start(BridgeClient *c);

/*
 * Stop and join the dispatcher thread.  Any still-waiting callers are woken
 * with AXI_RESP_DECERR. Published cancellations do not undo bus side effects.
 * Safe to call multiple times; destroy must be called
 * only after all producer threads using this client have stopped.
 */
void bridge_client_stop(BridgeClient *c);

/* Stop (if needed), destroy synchronization primitives, clear state. */
void bridge_client_destroy(BridgeClient *c);

/*
 * Submit one request and block until its response arrives.
 * The caller fills flags/size/len/addr/wdata/wstrb; seq and timestamp_ps are
 * filled by the client.  Returns 0 if a response was received (inspect
 * rsp->resp), -1 on local/infrastructure error (stopped, ring error).
 */
int bridge_client_xfer(BridgeClient *c, BridgeTxn *t, BridgeRsp *rsp);

#ifdef __cplusplus
}
#endif

#endif /* BRIDGE_CLIENT_H */
