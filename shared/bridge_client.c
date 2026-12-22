/*
 * bridge_client.c - multi-producer QEMU-side client for the ABI v3 bridge.
 *
 * See bridge_client.h for the threading model.  The dispatcher thread is the
 * only consumer of rsp_q; request producers are serialized by c->lock around
 * seq allocation + bridge_dev_req_push(), keeping req_q SPSC-safe.
 */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "bridge_client.h"

#include <inttypes.h>
#include <linux/futex.h>
#include <stdio.h>
#include <string.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

/* Dispatcher waits on the cross-process response futex with a short timeout
 * so it can notice stop requests even if a FUTEX_WAKE races with the wait. */
#define BRIDGE_CLIENT_POLL_TIMEOUT_MS 100

static void futex_wait_timeout(volatile uint32_t *addr, uint32_t expected,
                               int timeout_ms)
{
    struct timespec ts;
    ts.tv_sec = timeout_ms / 1000;
    ts.tv_nsec = (long)(timeout_ms % 1000) * 1000000L;
    syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAIT, expected, &ts, NULL, 0);
}

static void futex_wake_all(volatile uint32_t *addr)
{
    syscall(SYS_futex, (uint32_t *)addr, FUTEX_WAKE, 0x7fffffff, NULL, NULL, 0);
}

/* Called under the producer lock. Publish the cancellation before giving up
 * ownership. The SV endpoint can retire both queued and late work. */
static void cancel_waiters(BridgeClient *c)
{
    uint32_t i;
    __atomic_store_n(&c->dev->cancel_through,
                     __atomic_load_n(&c->dev->last_seq, __ATOMIC_RELAXED),
                     __ATOMIC_RELEASE);
    /* Wake any callers still waiting for a response or credit. */
    for (i = 0; i < c->max_outstanding; i++) {
        BridgeClientWaiter *w = c->waiters[i];
        if (w) {
            w->rdata = 0;
            w->resp = AXI_RESP_DECERR;
            w->timestamp_ps = 0;
            w->done = true;
            c->waiters[i] = NULL;
        }
    }
    c->in_flight = 0;
    pthread_cond_broadcast(&c->rsp_cond);
    pthread_cond_broadcast(&c->credit_cond);
}

static void *bridge_client_rsp_thread(void *arg)
{
    BridgeClient *c = (BridgeClient *)arg;
    BridgeDev *d = c->dev;

    for (;;) {
        BridgeRsp r;
        bool did_work = false;

        pthread_mutex_lock(&c->lock);
        if (c->stopping) {
            pthread_mutex_unlock(&c->lock);
            break;
        }

        if (__atomic_load_n(&d->rsp_fault, __ATOMIC_ACQUIRE)) {
            c->failed = true;
            cancel_waiters(c);
            pthread_mutex_unlock(&c->lock);
            break;
        }

        /*
         * Load the wake word before draining the response queue.  A response
         * pushed before this load is seen by the drain; a response pushed
         * after the load either is seen by the drain or bumps rsp_wake so the
         * futex wait returns EAGAIN/gets woken.
         */
        uint32_t wake = __atomic_load_n(&d->rsp_wake, __ATOMIC_ACQUIRE);

        while (bridge_dev_rsp_pop(d, &r)) {
            BridgeClientWaiter *w = NULL;
            uint32_t i;

            for (i = 0; i < c->max_outstanding; i++) {
                if (c->waiters[i] && c->waiters[i]->seq == r.seq) {
                    w = c->waiters[i];
                    c->waiters[i] = NULL;
                    break;
                }
            }

            if (w) {
                w->rdata = r.rdata;
                w->resp = r.resp;
                w->timestamp_ps = r.timestamp_ps;
                w->done = true;
                if (c->in_flight > 0) {
                    c->in_flight--;
                }
                pthread_cond_broadcast(&c->rsp_cond);
                pthread_cond_broadcast(&c->credit_cond);
            } else {
                fprintf(stderr, "[bridge_client] unexpected response seq=%" PRIu64
                        " resp=%u\n", r.seq, r.resp);
            }
            did_work = true;
        }
        pthread_mutex_unlock(&c->lock);

        if (did_work) {
            continue;
        }
        futex_wait_timeout(&d->rsp_wake, wake, BRIDGE_CLIENT_POLL_TIMEOUT_MS);
    }
    return NULL;
}

static void quantum_fail_locked(BridgeClient *c)
{
    c->failed = true;
    __atomic_fetch_or(&c->hdr->sync_flags, BRIDGE_SYNC_FAILED, __ATOMIC_RELEASE);
    __atomic_store_n(&c->dev->rsp_fault, 1u, __ATOMIC_RELEASE);
    cancel_waiters(c);
    __atomic_add_fetch(&c->dev->rsp_wake, 1u, __ATOMIC_RELEASE);
    futex_wake_all(&c->dev->rsp_wake);
}

void bridge_client_quantum_fail(BridgeClient *c)
{
    pthread_mutex_lock(&c->lock);
    quantum_fail_locked(c);
    pthread_mutex_unlock(&c->lock);
}

static int init_response_cond(pthread_cond_t *cond)
{
    pthread_condattr_t attr;
    int rc = pthread_condattr_init(&attr);
    if (rc) return rc;
    rc = pthread_condattr_setclock(&attr, CLOCK_MONOTONIC);
    if (!rc) rc = pthread_cond_init(cond, &attr);
    pthread_condattr_destroy(&attr);
    return rc;
}

int bridge_client_init(BridgeClient *c, BridgeHeader *hdr, uint32_t dev_id,
                       uint32_t max_outstanding)
{
    if (!c || !hdr) {
        return -1;
    }
    if (hdr->magic != BRIDGE_MAGIC || hdr->version != BRIDGE_VERSION ||
        hdr->struct_size != sizeof(BridgeHeader)) {
        return -1;
    }
    if (dev_id >= BRIDGE_MAX_DEV || dev_id >= hdr->n_dev) {
        return -1;
    }
    if (max_outstanding == 0) {
        max_outstanding = BRIDGE_CLIENT_MAX_OUTSTANDING;
    }
    if (max_outstanding > BRIDGE_CLIENT_MAX_OUTSTANDING) {
        return -1;
    }

    memset(c, 0, sizeof(*c));
    c->hdr = hdr;
    c->dev = &hdr->dev[dev_id];
    c->dev_id = dev_id;
    c->max_outstanding = max_outstanding;

    if (pthread_mutex_init(&c->lock, NULL) != 0) {
        return -1;
    }
    if (init_response_cond(&c->rsp_cond) != 0) {
        pthread_mutex_destroy(&c->lock);
        return -1;
    }
    if (pthread_cond_init(&c->credit_cond, NULL) != 0) {
        pthread_cond_destroy(&c->rsp_cond);
        pthread_mutex_destroy(&c->lock);
        return -1;
    }
    if (pthread_cond_init(&c->idle_cond, NULL) != 0) {
        pthread_cond_destroy(&c->credit_cond);
        pthread_cond_destroy(&c->rsp_cond);
        pthread_mutex_destroy(&c->lock);
        return -1;
    }
    c->inited = true;
    return 0;
}

int bridge_client_start(BridgeClient *c)
{
    int rc;
    uint32_t free_slot = 0;

    if (!c || !c->inited) {
        return -1;
    }

    pthread_mutex_lock(&c->lock);
    if (c->started) {
        rc = (c->stopping || c->failed) ? -1 : 0;
        pthread_mutex_unlock(&c->lock);
        return rc;
    }
    if (__atomic_load_n(&c->dev->rsp_fault, __ATOMIC_ACQUIRE) ||
        !__atomic_compare_exchange_n(&c->dev->client_active, &free_slot, 1u,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        pthread_mutex_unlock(&c->lock);
        return -1;
    }
    c->stopping = false;
    rc = pthread_create(&c->rsp_thread, NULL, bridge_client_rsp_thread, c);
    if (rc != 0) {
        __atomic_store_n(&c->dev->client_active, 0u, __ATOMIC_RELEASE);
        pthread_mutex_unlock(&c->lock);
        return -1;
    }
    c->started = true;
    pthread_mutex_unlock(&c->lock);
    return 0;
}

void bridge_client_stop(BridgeClient *c)
{
    if (!c || !c->inited) {
        return;
    }

    pthread_mutex_lock(&c->lock);
    while (c->started && c->stopping) {
        pthread_cond_wait(&c->idle_cond, &c->lock);
    }
    if (!c->started) {
        pthread_mutex_unlock(&c->lock);
        return;
    }
    c->stopping = true;

    cancel_waiters(c);
    while (c->active_callers > 0) {
        pthread_cond_wait(&c->idle_cond, &c->lock);
    }
    pthread_mutex_unlock(&c->lock);

    __atomic_add_fetch(&c->dev->rsp_wake, 1u, __ATOMIC_RELEASE);
    futex_wake_all(&c->dev->rsp_wake);
    pthread_join(c->rsp_thread, NULL);

    pthread_mutex_lock(&c->lock);
    __atomic_store_n(&c->dev->client_active, 0u, __ATOMIC_RELEASE);
    c->started = false;
    pthread_cond_broadcast(&c->idle_cond);
    pthread_mutex_unlock(&c->lock);
}

void bridge_client_destroy(BridgeClient *c)
{
    if (!c || !c->inited) {
        return;
    }
    bridge_client_stop(c);
    pthread_cond_destroy(&c->idle_cond);
    pthread_cond_destroy(&c->credit_cond);
    pthread_cond_destroy(&c->rsp_cond);
    pthread_mutex_destroy(&c->lock);
    memset(c, 0, sizeof(*c));
}

int bridge_client_xfer(BridgeClient *c, BridgeTxn *t, BridgeRsp *rsp)
{
    BridgeClientWaiter w;
    BridgeClientWaiter **slot = NULL;
    uint64_t seq;
    uint32_t i;
    int ret = -1;

    if (!c || !c->inited || !t) {
        return -1;
    }
    memset(&w, 0, sizeof(w));

    pthread_mutex_lock(&c->lock);
    c->active_callers++;
    if (!c->started || c->stopping || c->failed) {
        goto out;
    }

    while (c->in_flight >= c->max_outstanding) {
        if (c->stopping || c->failed) {
            goto out;
        }
        pthread_cond_wait(&c->credit_cond, &c->lock);
    }
    if (c->stopping || c->failed) {
        goto out;
    }

    for (i = 0; i < c->max_outstanding; i++) {
        if (!c->waiters[i]) {
            slot = &c->waiters[i];
            break;
        }
    }
    if (!slot) {
        goto out;
    }

    /* Exclusive slot ownership plus c->lock serializes allocation. Gaps on
     * failed pushes are harmless. Never recycle an id on this mapping. */
    seq = __atomic_load_n(&c->dev->last_seq, __ATOMIC_RELAXED);
    if (seq == UINT64_MAX) {
        goto out;
    }
    seq++;
    __atomic_store_n(&c->dev->last_seq, seq, __ATOMIC_RELEASE);
    w.seq = seq;
    *slot = &w;

    t->seq = seq;
    t->timestamp_ps = __atomic_load_n(&c->hdr->sv_time_ps, __ATOMIC_RELAXED);

    if (bridge_dev_req_push(c->dev, t) != 0) {
        *slot = NULL;
        fprintf(stderr,
                "[bridge_client] dev %u request ring full (in_flight=%u)\n",
                c->dev_id, c->in_flight);
        goto out;
    }

    c->in_flight++;
    c->txn_count++;
    if (c->in_flight > c->max_in_flight_seen) {
        c->max_in_flight_seen = c->in_flight;
    }

    /* A blocked vCPU cannot advance icount. Keep one absolute host
     * deadline across unrelated responses and spurious wakeups. */
    struct timespec deadline;
    uint32_t ms = c->response_timeout_ms;
    if (ms) {
        clock_gettime(CLOCK_MONOTONIC, &deadline);
        deadline.tv_nsec += (ms % 1000) * 1000000L;
        deadline.tv_sec += ms / 1000 + deadline.tv_nsec / 1000000000L;
        deadline.tv_nsec %= 1000000000L;
    }
    while (!w.done) {
        int rc = ms ? pthread_cond_timedwait(&c->rsp_cond, &c->lock, &deadline)
                    : pthread_cond_wait(&c->rsp_cond, &c->lock);
        if (rc && !w.done) {
            fprintf(stderr, "[bridge_client] response wait failed dev=%u seq=%"
                    PRIu64 " timeout_ms=%u rc=%d\n", c->dev_id, w.seq, ms, rc);
            quantum_fail_locked(c);
        }
    }

    if (rsp) {
        rsp->reserved = 0;
        rsp->seq = w.seq;
        rsp->resp = w.resp;
        rsp->rdata = w.rdata;
        rsp->timestamp_ps = w.timestamp_ps;
    }
    ret = c->failed ? -1 : 0;

out:
    c->active_callers--;
    if (c->active_callers == 0) {
        pthread_cond_broadcast(&c->idle_cond);
    }
    pthread_mutex_unlock(&c->lock);
    return ret;
}
