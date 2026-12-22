/* test_bridge_restart.c - stale response / client restart sequence isolation */
#include "bridge_client.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include <sys/syscall.h>
#include <linux/futex.h>

static BridgeHeader h = {
    .magic = BRIDGE_MAGIC, .version = BRIDGE_VERSION,
    .struct_size = sizeof(BridgeHeader), .n_dev = 1,
};
static BridgeClient c;
static BridgeRsp result;
static int fails;

static void *worker(void *ptr)
{
    BridgeTxn t;
    memset(&t, 0, sizeof(t));
    t.addr = *(unsigned *)ptr;
    t.size = 4;
    t.len = 1;
    assert(!bridge_client_xfer(&c, &t, &result));
    return NULL;
}

static int wait_req(BridgeTxn *t)
{
    for (int i = 0; i < 10000; i++) {
        if (bridge_dev_req_pop(&h.dev[0], t)) return 0;
        usleep(50);
    }
    return -1;
}

int main(void)
{
    BridgeTxn req[2];
    for (unsigned i = 0; i < 2; i++) {
        pthread_t tid;
        unsigned addr = 0x10 + 8 * i;
        assert(!bridge_client_init(&c, &h, 0, 1));
        assert(!bridge_client_start(&c));
        assert(!pthread_create(&tid, NULL, worker, &addr));
        if (wait_req(&req[i]) != 0) { printf("FAIL: no req %u\n", i); return 1; }
        if (!i) {
            bridge_client_stop(&c);
            pthread_join(tid, NULL);
            if (result.resp != AXI_RESP_DECERR) fails++;
            printf("old req addr=%x seq=%llu stopped resp=%u\n",
                   addr, (unsigned long long)req[0].seq, result.resp);
        } else {
            BridgeRsp old = { .seq = req[0].seq, .resp = AXI_RESP_OKAY,
                              .rdata = 0x1111 };
            BridgeRsp fresh = { .seq = req[1].seq, .resp = AXI_RESP_OKAY,
                                .rdata = 0x2222 };
            if (req[1].seq == req[0].seq) {
                printf("FAIL: new client reused seq %llu\n", (unsigned long long)req[1].seq);
                fails++;
            }
            if (bridge_dev_rsp_push(&h.dev[0], &old) != 0) fails++;
            usleep(150000); /* let dispatcher drain stale old response */
            pthread_mutex_lock(&c.lock);
            if (c.in_flight != 1) {
                printf("FAIL: stale response changed in_flight=%u (want 1)\n",
                       c.in_flight);
                fails++;
            }
            pthread_mutex_unlock(&c.lock);
            if (bridge_dev_rsp_push(&h.dev[0], &fresh) != 0) fails++;
            /* wake dispatcher */
            __atomic_add_fetch(&h.dev[0].rsp_wake, 1u, __ATOMIC_RELEASE);
            syscall(SYS_futex, (uint32_t *)&h.dev[0].rsp_wake, FUTEX_WAKE, 0x7fffffff,
                    NULL, NULL, 0);
            pthread_join(tid, NULL);
            printf("new req addr=%x seq=%llu resp=%u data=%llx\n",
                   addr, (unsigned long long)req[1].seq, result.resp,
                   (unsigned long long)result.rdata);
            if (result.resp != AXI_RESP_OKAY || result.rdata != 0x2222)
                fails++;
            pthread_mutex_lock(&c.lock);
            if (c.in_flight != 0) {
                printf("FAIL: fresh response left in_flight=%u\n", c.in_flight);
                fails++;
            }
            pthread_mutex_unlock(&c.lock);
            /* Duplicate stale response after completion must be ignored and
             * must not underflow/consume credit. */
            if (bridge_dev_rsp_push(&h.dev[0], &old) != 0) fails++;
            if (bridge_dev_rsp_push(&h.dev[0], &fresh) != 0) fails++;
            __atomic_add_fetch(&h.dev[0].rsp_wake, 1u, __ATOMIC_RELEASE);
            syscall(SYS_futex, (uint32_t *)&h.dev[0].rsp_wake, FUTEX_WAKE,
                    0x7fffffff, NULL, NULL, 0);
            usleep(150000);
            pthread_mutex_lock(&c.lock);
            if (c.in_flight != 0) {
                printf("FAIL: duplicate response underflowed in_flight=%u\n",
                       c.in_flight);
                fails++;
            }
            pthread_mutex_unlock(&c.lock);
        }
        bridge_client_destroy(&c);
    }
    if (fails == 0) printf("BRIDGE_RESTART_TEST: PASS\n");
    else printf("BRIDGE_RESTART_TEST: FAIL (%d)\n", fails);
    return fails ? 1 : 0;
}
