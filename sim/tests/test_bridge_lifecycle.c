/* Restart a live slot using the real DPI endpoint. No sleeps for ordering. */
#include "bridge_client.h"
#include "dpi_bridge.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <unistd.h>

typedef struct {
    pthread_t thread;
    BridgeTxn txn;
    BridgeRsp rsp;
    int rc;
} Read;

static BridgeHeader *hdr;
static BridgeClient client;

static void *reader(void *arg)
{
    Read *r = arg;
    r->rc = bridge_client_xfer(&client, &r->txn, &r->rsp);
    return NULL;
}

static void issue(Read *r, unsigned addr)
{
    r->txn = (BridgeTxn){ .addr = addr, .size = 4, .len = 1 };
    assert(!pthread_create(&r->thread, NULL, reader, r));
}

static void start(unsigned dev)
{
    assert(!bridge_client_init(&client, hdr, dev, 0));
    assert(!bridge_client_start(&client));
}

static void wait_queued(BridgeDev *d, unsigned count)
{
    /* Only the test thread advances req_head. alarm() bounds the wait. */
    while (__atomic_load_n(&d->req_tail, __ATOMIC_ACQUIRE) - d->req_head != count)
        usleep(50);
}

static unsigned long long take(unsigned dev, unsigned long long *addr)
{
    unsigned long long seq;
    assert(dpi_bridge_poll_txn(dev, &seq, addr, NULL, NULL, NULL, NULL, NULL,
                               NULL, NULL, NULL));
    return seq;
}

static void restart(unsigned dev, bool full)
{
    BridgeDev *d = &hdr->dev[dev];
    BridgeClient other;
    Read old, pending, batch[BRIDGE_CLIENT_MAX_OUTSTANDING];
    unsigned long long addr, old_seq;

    if (full) {
        for (unsigned i = 1; i <= BRIDGE_TXN_QDEPTH; ++i) {
            BridgeTxn t = { .seq = i, .len = 1, .size = 4 };
            assert(!bridge_dev_req_push(d, &t));
        }
        d->last_seq = BRIDGE_TXN_QDEPTH;
    } else {
        d->req_head = d->req_tail = UINT32_MAX;
        d->last_seq = UINT32_MAX;
    }
    start(dev);
    assert(!bridge_client_init(&other, hdr, dev, 1));
    assert(bridge_client_start(&other) < 0);
    bridge_client_destroy(&other);
    if (full) {
        BridgeTxn missed = { .size = 4, .len = 1 };
        assert(bridge_client_xfer(&client, &missed, NULL) < 0);
        assert(d->last_seq == BRIDGE_TXN_QDEPTH + 1);
        while (bridge_dev_req_pop(d, NULL)) {}
    }
    issue(&old, 0x10);
    wait_queued(d, 1);
    old_seq = take(dev, &addr);
    assert(addr == 0x10);
    assert(old_seq == (full ? BRIDGE_TXN_QDEPTH + 2 : UINT32_MAX + 1ull));
    issue(&pending, 0x14);
    wait_queued(d, 1);
    bridge_client_stop(&client);
    pthread_join(old.thread, NULL);
    pthread_join(pending.thread, NULL);
    assert(!old.rc && old.rsp.resp == AXI_RESP_DECERR);
    assert(!pending.rc && pending.rsp.resp == AXI_RESP_DECERR);
    bridge_client_destroy(&client);

    start(dev);
    /* The queued cancellation must never reach AXI. */
    assert(!dpi_bridge_poll_txn(dev, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
                                NULL, NULL, NULL));
    for (unsigned i = 0; i < BRIDGE_CLIENT_MAX_OUTSTANDING; i++)
        issue(&batch[i], 0x18 + 8 * i);
    wait_queued(d, BRIDGE_CLIENT_MAX_OUTSTANDING);

    /* Model a descheduled dispatcher. One old + 16 fresh replies must fit. */
    pthread_mutex_lock(&client.lock);
    dpi_bridge_rsp_txn(dev, old_seq, 0x1111, AXI_RESP_OKAY);
    assert(d->rsp_head == d->rsp_tail);
    for (unsigned i = 0; i < BRIDGE_CLIENT_MAX_OUTSTANDING; i++) {
        unsigned long long seq = take(dev, &addr);
        assert(seq == old_seq + 2 + i);
        dpi_bridge_rsp_txn(dev, seq, addr ^ 0x2222, AXI_RESP_OKAY);
    }
    assert(!d->rsp_fault && d->rsp_tail - d->rsp_head == BRIDGE_CLIENT_MAX_OUTSTANDING);
    pthread_mutex_unlock(&client.lock);
    for (unsigned i = 0; i < BRIDGE_CLIENT_MAX_OUTSTANDING; i++) {
        Read *r = &batch[i];
        pthread_join(r->thread, NULL);
        assert(!r->rc && r->rsp.resp == AXI_RESP_OKAY);
        assert(r->rsp.seq == r->txn.seq && r->rsp.rdata == (r->txn.addr ^ 0x2222));
    }
    assert(!client.in_flight);
    bridge_client_destroy(&client);
    printf("%s: old seq=%llu, all %u fresh reads completed before stop\n",
           full ? "failed push" : "cursor wrap", old_seq, BRIDGE_CLIENT_MAX_OUTSTANDING);
}

static void stalled_dispatcher(void)
{
    Read r;
    BridgeDev *d = &hdr->dev[2];
    start(2);
    issue(&r, 0x20);
    wait_queued(d, 1);
    pthread_mutex_lock(&client.lock);
    unsigned long long seq = take(2, NULL);
    for (unsigned i = 0; i < BRIDGE_RSP_QDEPTH; ++i) {
        BridgeRsp filler = { .seq = seq + i + 1 };
        assert(!bridge_dev_rsp_push(d, &filler));
    }
    dpi_bridge_rsp_txn(2, seq, 0x2222, AXI_RESP_OKAY);
    assert(d->rsp_fault);
    pthread_mutex_unlock(&client.lock);
    pthread_join(r.thread, NULL);
    assert(r.rc < 0);
    bridge_client_stop(&client);
    assert(bridge_client_start(&client) < 0);
    bridge_client_destroy(&client);
}

/* One active read, one queued read, one producer waiting for credit. */
static void quantum_timeout(void)
{
    BridgeDev *d = &hdr->dev[0];
    Read reads[3];
    hdr->sync_flags = BRIDGE_SYNC_QUANTUM;
    assert(!bridge_client_init(&client, hdr, 0, 2));
    client.response_timeout_ms = 500;
    assert(!bridge_client_start(&client));
    issue(&reads[0], 0x40);
    wait_queued(d, 1);
    unsigned long long seq = take(0, NULL);
    issue(&reads[1], 0x44);
    wait_queued(d, 1);
    issue(&reads[2], 0x48);
    for (unsigned i = 0; i < 3; ++i) {
        pthread_join(reads[i].thread, NULL);
        assert(reads[i].rc < 0);
    }
    assert((hdr->sync_flags & BRIDGE_SYNC_FAILED) && d->rsp_fault);
    assert(!client.in_flight && d->cancel_through == seq + 1);
    dpi_bridge_rsp_txn(0, seq, 0x1234, AXI_RESP_OKAY);
    assert(d->rsp_head == d->rsp_tail);
    bridge_client_stop(&client);
    assert(bridge_client_start(&client) < 0);
    bridge_client_destroy(&client);
}

int main(void)
{
    char path[] = "/tmp/vcore-life-XXXXXX";
    alarm(15);
    int fd = mkstemp(path);
    assert(fd >= 0 && !dpi_bridge_attach(path, 0));
    unlink(path);
    hdr = mmap(NULL, sizeof(*hdr), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(hdr != MAP_FAILED);
    close(fd);
    hdr->version = 2;
    assert(bridge_client_init(&client, hdr, 0, 0) < 0);
    hdr->version = BRIDGE_VERSION;
    assert(!dpi_bridge_ready(0));
    restart(0, false);
    restart(1, true);
    stalled_dispatcher();
    hdr->dev[3].last_seq = UINT64_MAX;
    start(3);
    BridgeTxn txn = { .len = 1, .size = 4 };
    assert(bridge_client_xfer(&client, &txn, NULL) < 0);
    assert(!hdr->dev[3].req_tail);
    bridge_client_destroy(&client);
    quantum_timeout();
    munmap(hdr, sizeof(*hdr));
    puts("BRIDGE_LIFECYCLE: PASS");
    return 0;
}
