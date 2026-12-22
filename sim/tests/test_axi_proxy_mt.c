/*
 * test_axi_proxy_mt.c - L0 multi-producer / backpressure unit tests for the
 * QEMU-side bridge client (shared/bridge_client.c) using the real SV-side
 * dpi_bridge.c as a mock simulator consumer.
 *
 * Cases (see docs/axi-proxy-concurrency-tests.md):
 *   AC-01 single-producer baseline / sizes / eresp pass-through
 *   AC-02 concurrent producers: seq/response matching
 *   AC-03 bounded credit + slow/paused SV backpressure
 *   AC-04 out-of-order response dispatch by seq
 *   AC-05 field/wstrb/size passthrough + error response
 *   AC-06 intermittent pause mid-run
 *   AC-07 start/stop/destroy lifecycle
 *
 * Prints "AXI_PROXY_MT: PASS" on success.  Uses a 30s watchdog alarm.
 */
#define _GNU_SOURCE
#include "bridge_client.h"
#include "dpi_bridge.h"
#include "bridge_abi.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define TEST_TIMEOUT_S 30

static int case_failures;

#define CHECK(cond, ...) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: " __VA_ARGS__); \
        fprintf(stderr, "\n"); \
        __atomic_add_fetch(&case_failures, 1, __ATOMIC_RELAXED); \
    } \
} while (0)

static void on_alarm(int sig)
{
    (void)sig;
    const char msg[] = "FAIL: test watchdog timeout\n";
    ssize_t n = write(STDERR_FILENO, msg, sizeof(msg) - 1);
    (void)n;
    _exit(2);
}

/* ---------------- mock SV consumer ---------------- */

typedef struct MockServer {
    pthread_t thread;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    bool stop;
    bool pause;
    int delay_us;
    int batch;                 /* 0: immediate reply; N: batch N, reply reverse */
    volatile uint32_t seen;
    volatile uint32_t proto_errors;
    bool started;
    int batch_count;
} MockServer;

static MockServer g_ms;

static uint32_t mock_resp(const BridgeTxn *t)
{
    return (t->addr & 0x80000000ULL) ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
}

static uint64_t mock_rdata(const BridgeTxn *t)
{
    if (mock_resp(t) != AXI_RESP_OKAY) {
        return 0;
    }
    uint64_t idattr = ((uint64_t)t->master_id << 32) ^ (uint64_t)t->attr;
    if (t->flags & BRIDGE_TXN_F_WRITE) {
        return t->addr ^ t->wstrb ^ ((uint64_t)t->size << 8) ^ t->wdata ^ idattr;
    }
    return (t->addr * 0x9e3779b97f4a7c15ULL) ^ t->wdata ^
           ((uint64_t)t->size << 56) ^ idattr;
}

static void mock_record_txn(const BridgeTxn *t)
{
    if (t->seq == 0 || t->len != 1 ||
        (t->size != 1 && t->size != 2 && t->size != 4 && t->size != 8)) {
        __atomic_add_fetch(&g_ms.proto_errors, 1, __ATOMIC_RELAXED);
    }
    __atomic_add_fetch(&g_ms.seen, 1, __ATOMIC_RELAXED);
}

static bool mock_poll_one(BridgeTxn *t)
{
    unsigned long long seq = 0;
    int size = 0, len = 0, is_write = 0, attr = 0, master_id = 0;
    long long unsigned addr = 0, wdata = 0, wstrb = 0, ts = 0;

    if (!dpi_bridge_poll_txn(0, &seq, &addr, &size, &len, &is_write,
                             &wdata, &wstrb, &attr, &master_id, &ts)) {
        return false;
    }
    memset(t, 0, sizeof(*t));
    t->seq = seq;
    t->flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
    t->size = (uint32_t)size;
    t->len = (uint32_t)len;
    t->attr = (uint32_t)attr;
    t->master_id = (uint32_t)master_id;
    t->addr = addr;
    t->wdata = wdata;
    t->wstrb = wstrb;
    t->timestamp_ps = ts;
    return true;
}

static void mock_send(const BridgeTxn *t)
{
    dpi_bridge_rsp_txn(0, t->seq, mock_rdata(t), mock_resp(t));
}

static void *mock_server_thread(void *arg)
{
    MockServer *m = (MockServer *)arg;
    struct {
        BridgeTxn t;
    } batch_buf[BRIDGE_CLIENT_MAX_OUTSTANDING];
    int batch_count = 0;

    for (;;) {
        int delay;
        int batch;

        pthread_mutex_lock(&m->lock);
        while (m->pause && !m->stop) {
            pthread_cond_wait(&m->cond, &m->lock);
        }
        if (m->stop) {
            pthread_mutex_unlock(&m->lock);
            break;
        }
        delay = m->delay_us;
        batch = m->batch;
        pthread_mutex_unlock(&m->lock);

        if (batch > 0) {
            BridgeTxn t;
            if (mock_poll_one(&t)) {
                mock_record_txn(&t);
                batch_buf[batch_count++].t = t;
                if (batch_count == batch) {
                    for (int i = batch_count - 1; i >= 0; i--) {
                        mock_send(&batch_buf[i].t);
                    }
                    batch_count = 0;
                }
                continue;
            }
            usleep(100);
            continue;
        }

        BridgeTxn t;
        if (!mock_poll_one(&t)) {
            usleep(100);
            continue;
        }
        mock_record_txn(&t);
        if (delay > 0) {
            usleep((useconds_t)delay);
        }
        mock_send(&t);
    }
    return NULL;
}

static void mock_init(MockServer *m)
{
    memset(m, 0, sizeof(*m));
    pthread_mutex_init(&m->lock, NULL);
    pthread_cond_init(&m->cond, NULL);
}

static void mock_start(MockServer *m)
{
    m->started = true;
    pthread_create(&m->thread, NULL, mock_server_thread, m);
}

static void mock_set_pause(MockServer *m, bool pause)
{
    pthread_mutex_lock(&m->lock);
    m->pause = pause;
    pthread_cond_broadcast(&m->cond);
    pthread_mutex_unlock(&m->lock);
}

static void mock_stop(MockServer *m)
{
    pthread_mutex_lock(&m->lock);
    m->stop = true;
    pthread_cond_broadcast(&m->cond);
    pthread_mutex_unlock(&m->lock);
    if (m->started) {
        pthread_join(m->thread, NULL);
        m->started = false;
    }
}

static uint32_t mock_seen(void)
{
    return __atomic_load_n(&g_ms.seen, __ATOMIC_RELAXED);
}

static uint32_t mock_proto_errors(void)
{
    return __atomic_load_n(&g_ms.proto_errors, __ATOMIC_RELAXED);
}

/* ---------------- client helpers ---------------- */

static uint64_t make_wstrb(unsigned size, uint64_t addr)
{
    return (((1ULL << size) - 1ULL) & 0xffULL) << (addr & 7);
}

static void check_echo(const BridgeTxn *t, const BridgeRsp *rsp, int *fails)
{
    uint32_t exp_resp = mock_resp(t);
    uint64_t exp_rdata = mock_rdata(t);

    if (rsp->resp != exp_resp || rsp->rdata != exp_rdata) {
        __atomic_add_fetch(fails, 1, __ATOMIC_RELAXED);
        if (*fails <= 5) {
            fprintf(stderr,
                    "FAIL: seq=%llu addr=0x%llx size=%u wr=%d got resp=%u rdata=0x%llx "
                    "want resp=%u rdata=0x%llx\n",
                    (unsigned long long)t->seq, (unsigned long long)t->addr, t->size,
                    !!(t->flags & BRIDGE_TXN_F_WRITE), rsp->resp,
                    (unsigned long long)rsp->rdata, exp_resp,
                    (unsigned long long)exp_rdata);
        }
    }
}

/* ---------------- producer threads ---------------- */

typedef struct ProducerArg {
    BridgeClient *c;
    int id;
    int iters;
    int delay_us;
    int failures;
    pthread_barrier_t *barrier;
    volatile int *done_count;
} ProducerArg;

static void *producer_mixed(void *arg)
{
    ProducerArg *a = (ProducerArg *)arg;

    for (int i = 0; i < a->iters; i++) {
        unsigned size = 1u << (i & 3);
        uint64_t addr = ((uint64_t)(a->id + 1) * 0x10000ull +
                         (uint64_t)i * 8ull) & 0x7fffffffull;
        bool is_write = ((i + a->id) & 1) != 0;
        uint64_t wdata = 0x0102030405060708ULL * (uint64_t)(a->id + 1) +
                         (uint64_t)i * 0x9e3779b97f4a7c15ULL;
        BridgeTxn t;
        BridgeRsp rsp;

        memset(&t, 0, sizeof(t));
        t.flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
        t.size = size;
        t.len = 1;
        t.addr = addr;
        t.wdata = wdata;
        t.wstrb = is_write ? make_wstrb(size, addr) : 0;

        if (bridge_client_xfer(a->c, &t, &rsp) != 0) {
            __atomic_add_fetch(&a->failures, 1, __ATOMIC_RELAXED);
            continue;
        }
        check_echo(&t, &rsp, &a->failures);
        if (a->delay_us) {
            usleep((useconds_t)a->delay_us);
        }
    }
    if (a->done_count) {
        __atomic_add_fetch(a->done_count, 1, __ATOMIC_RELAXED);
    }
    return NULL;
}

static void *producer_one_shot(void *arg)
{
    ProducerArg *a = (ProducerArg *)arg;
    unsigned size = 4;
    uint64_t addr = 0x1000ull + (uint64_t)a->id * 8ull;
    uint64_t wdata = 0x11110000ULL + (uint64_t)a->id;
    BridgeTxn t;
    BridgeRsp rsp;

    memset(&t, 0, sizeof(t));
    t.flags = BRIDGE_TXN_F_WRITE;
    t.size = size;
    t.len = 1;
    t.addr = addr;
    t.wdata = wdata;
    t.wstrb = make_wstrb(size, addr);

    if (bridge_client_xfer(a->c, &t, &rsp) != 0) {
        __atomic_add_fetch(&a->failures, 1, __ATOMIC_RELAXED);
    } else {
        check_echo(&t, &rsp, &a->failures);
    }
    if (a->done_count) {
        __atomic_add_fetch(a->done_count, 1, __ATOMIC_RELAXED);
    }
    return NULL;
}

static void *producer_barrier_rounds(void *arg)
{
    ProducerArg *a = (ProducerArg *)arg;

    for (int round = 0; round < a->iters; round++) {
        pthread_barrier_wait(a->barrier);
        unsigned size = 4;
        uint64_t addr = 0x2000ull + (uint64_t)a->id * 0x10ull +
                        (uint64_t)round * 0x100ull;
        uint64_t wdata = 0x55550000ULL + (uint64_t)round * 0x100ull +
                         (uint64_t)a->id;
        BridgeTxn t;
        BridgeRsp rsp;

        memset(&t, 0, sizeof(t));
        t.flags = 0; /* read: exercises response token */
        t.size = size;
        t.len = 1;
        t.addr = addr;
        t.wdata = wdata;
        t.wstrb = 0;

        if (bridge_client_xfer(a->c, &t, &rsp) != 0) {
            __atomic_add_fetch(&a->failures, 1, __ATOMIC_RELAXED);
        } else {
            check_echo(&t, &rsp, &a->failures);
        }
    }
    if (a->done_count) {
        __atomic_add_fetch(a->done_count, 1, __ATOMIC_RELAXED);
    }
    return NULL;
}

/* ---------------- test cases ---------------- */

static void run_ac01(BridgeClient *c)
{
    const int N = 200;
    uint32_t before = mock_seen();
    int fails = 0;

    for (int i = 0; i < N; i++) {
        unsigned size = 1u << (i & 3);
        uint64_t addr = 0x1000ull + (uint64_t)i * 8ull;
        bool is_write = (i & 1) != 0;
        uint64_t wdata = 0x10000000ULL + (uint64_t)i * 0x10203ULL;
        BridgeTxn t;
        BridgeRsp rsp;

        memset(&t, 0, sizeof(t));
        t.flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
        t.size = size;
        t.len = 1;
        t.addr = addr;
        t.wdata = wdata;
        t.wstrb = is_write ? make_wstrb(size, addr) : 0;

        if (bridge_client_xfer(c, &t, &rsp) != 0) {
            fails++;
            continue;
        }
        check_echo(&t, &rsp, &fails);
    }
    CHECK(fails == 0, "[AC-01] sequential transact failures=%d", fails);
    CHECK(mock_seen() - before == (uint32_t)N,
          "[AC-01] mock seen delta=%u want %d", mock_seen() - before, N);
    CHECK(mock_proto_errors() == 0, "[AC-01] proto errors=%u",
          mock_proto_errors());
    printf("[AC-01] single-producer baseline: %s\n", fails ? "FAIL" : "PASS");
}

static void run_ac02(BridgeClient *c)
{
    enum { NTHREADS = 8, NITERS = 200 };
    pthread_t th[NTHREADS];
    ProducerArg args[NTHREADS];
    volatile int done = 0;
    uint32_t before = mock_seen();
    int failures = 0;

    pthread_mutex_lock(&c->lock);
    c->max_in_flight_seen = 0;
    pthread_mutex_unlock(&c->lock);

    pthread_mutex_lock(&g_ms.lock);
    g_ms.delay_us = 20; /* encourage multiple in-flight requests */
    pthread_mutex_unlock(&g_ms.lock);

    for (int i = 0; i < NTHREADS; i++) {
        memset(&args[i], 0, sizeof(args[i]));
        args[i].c = c;
        args[i].id = i;
        args[i].iters = NITERS;
        args[i].done_count = &done;
        pthread_create(&th[i], NULL, producer_mixed, &args[i]);
    }
    for (int i = 0; i < NTHREADS; i++) {
        pthread_join(th[i], NULL);
        failures += args[i].failures;
    }

    pthread_mutex_lock(&g_ms.lock);
    g_ms.delay_us = 0;
    pthread_mutex_unlock(&g_ms.lock);

    pthread_mutex_lock(&c->lock);
    uint32_t max_in_flight = c->max_in_flight_seen;
    pthread_mutex_unlock(&c->lock);

    CHECK(failures == 0, "[AC-02] producer failures=%d", failures);
    CHECK(done == NTHREADS, "[AC-02] done threads=%d want %d", done, NTHREADS);
    CHECK(mock_seen() - before == (uint32_t)(NTHREADS * NITERS),
          "[AC-02] mock seen delta=%u want %d", mock_seen() - before,
          NTHREADS * NITERS);
    CHECK(max_in_flight > 1, "[AC-02] max_in_flight=%u (expected >1)",
          max_in_flight);
    CHECK(mock_proto_errors() == 0, "[AC-02] proto errors=%u",
          mock_proto_errors());
    printf("[AC-02] concurrent producers (%d x %d, max_in_flight=%u): %s\n",
           NTHREADS, NITERS, max_in_flight,
           (failures || max_in_flight <= 1 || done != NTHREADS) ? "FAIL" : "PASS");
}

static void run_ac03(BridgeClient *c)
{
    enum { NTHREADS = 24 };
    pthread_t th[NTHREADS];
    ProducerArg args[NTHREADS];
    volatile int done = 0;
    uint32_t before = mock_seen();
    int failures = 0;

    pthread_mutex_lock(&c->lock);
    c->max_in_flight_seen = 0;
    pthread_mutex_unlock(&c->lock);

    mock_set_pause(&g_ms, true);
    usleep(5000);

    for (int i = 0; i < NTHREADS; i++) {
        memset(&args[i], 0, sizeof(args[i]));
        args[i].c = c;
        args[i].id = i;
        args[i].done_count = &done;
        pthread_create(&th[i], NULL, producer_one_shot, &args[i]);
    }

    /* Wait until the credit bound is reached, then verify nothing completed. */
    uint32_t in_flight = 0;
    for (int i = 0; i < 1000; i++) {
        pthread_mutex_lock(&c->lock);
        in_flight = c->in_flight;
        pthread_mutex_unlock(&c->lock);
        if (in_flight == BRIDGE_CLIENT_MAX_OUTSTANDING) {
            break;
        }
        usleep(1000);
    }
    CHECK(in_flight == BRIDGE_CLIENT_MAX_OUTSTANDING,
          "[AC-03] in_flight=%u want %u", in_flight,
          BRIDGE_CLIENT_MAX_OUTSTANDING);
    CHECK(done == 0, "[AC-03] %d producers completed while SV paused", done);

    mock_set_pause(&g_ms, false);
    for (int i = 0; i < NTHREADS; i++) {
        pthread_join(th[i], NULL);
        failures += args[i].failures;
    }

    CHECK(failures == 0, "[AC-03] producer failures=%d", failures);
    CHECK(done == NTHREADS, "[AC-03] done=%d want %d", done, NTHREADS);
    CHECK(mock_seen() - before == NTHREADS,
          "[AC-03] mock seen delta=%u want %d", mock_seen() - before, NTHREADS);
    CHECK(mock_proto_errors() == 0, "[AC-03] proto errors=%u",
          mock_proto_errors());
    printf("[AC-03] credit/backpressure (paused SV, 24 producers): %s\n",
           (failures || in_flight != BRIDGE_CLIENT_MAX_OUTSTANDING ||
            done != NTHREADS) ? "FAIL" : "PASS");
}

static void run_ac04(BridgeClient *c)
{
    enum { NTHREADS = 8, ROUNDS = 4 };
    pthread_t th[NTHREADS];
    ProducerArg args[NTHREADS];
    pthread_barrier_t bar;
    volatile int done = 0;
    uint32_t before = mock_seen();
    int failures = 0;

    pthread_mutex_lock(&g_ms.lock);
    g_ms.batch = NTHREADS;
    pthread_mutex_unlock(&g_ms.lock);
    pthread_barrier_init(&bar, NULL, NTHREADS);

    for (int i = 0; i < NTHREADS; i++) {
        memset(&args[i], 0, sizeof(args[i]));
        args[i].c = c;
        args[i].id = i;
        args[i].iters = ROUNDS;
        args[i].barrier = &bar;
        args[i].done_count = &done;
        pthread_create(&th[i], NULL, producer_barrier_rounds, &args[i]);
    }
    for (int i = 0; i < NTHREADS; i++) {
        pthread_join(th[i], NULL);
        failures += args[i].failures;
    }
    pthread_barrier_destroy(&bar);

    pthread_mutex_lock(&g_ms.lock);
    g_ms.batch = 0;
    pthread_mutex_unlock(&g_ms.lock);

    CHECK(failures == 0, "[AC-04] failures=%d", failures);
    CHECK(mock_seen() - before == (uint32_t)(NTHREADS * ROUNDS),
          "[AC-04] mock seen delta=%u want %d", mock_seen() - before,
          NTHREADS * ROUNDS);
    CHECK(mock_proto_errors() == 0, "[AC-04] proto errors=%u",
          mock_proto_errors());
    printf("[AC-04] out-of-order response dispatch: %s\n",
           failures ? "FAIL" : "PASS");
}

static void run_ac05(BridgeClient *c)
{
    uint32_t before = mock_seen();
    int fails = 0;
    BridgeRsp rsp;
    uint32_t packed = bridge_attr_pack(1, 2, 1, 0, 1, 0x5a, 1, 1);

    CHECK(packed == (BRIDGE_ATTR_SECURE | BRIDGE_ATTR_USER |
                     BRIDGE_ATTR_DEBUG | BRIDGE_ATTR_ADDR_TYPE |
                     BRIDGE_ATTR_UNSPECIFIED |
                     (2u << BRIDGE_ATTR_SPACE_SHIFT) |
                     (0x5au << BRIDGE_ATTR_PID_SHIFT)),
          "[AC-05] bridge_attr_pack=0x%x", packed);

    struct {
        unsigned size;
        uint64_t addr;
        bool is_write;
        uint64_t wdata;
    } cases[] = {
        { 1, 0x1001, false, 0x1111111111111111ULL },
        { 2, 0x1002, false, 0x2222222222222222ULL },
        { 4, 0x1004, false, 0x3333333333333333ULL },
        { 8, 0x1008, false, 0x4444444444444444ULL },
        { 1, 0x1010, true,  0xaaaaaaaaaaaaaaaaULL },
        { 2, 0x1012, true,  0xbbbbbbbbbbbbbbbbULL },
        { 4, 0x1014, true,  0xccccccccccccccccULL },
        { 8, 0x1018, true,  0xddddddddddddddddULL },
        { 4, 0x80000010ULL, false, 0xeeeeeeeeeeeeeeeeULL },
        { 4, 0x80000020ULL, true,  0xffffffffffffffffULL },
    };

    for (unsigned i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        BridgeTxn t;
        memset(&t, 0, sizeof(t));
        t.flags = cases[i].is_write ? BRIDGE_TXN_F_WRITE : 0;
        t.size = cases[i].size;
        t.len = 1;
        t.addr = cases[i].addr;
        t.wdata = cases[i].wdata;
        t.wstrb = cases[i].is_write ? make_wstrb(cases[i].size, cases[i].addr) : 0;
        t.master_id = 0x1200u + i; /* requester_id in low 16 bits */
        t.attr = bridge_attr_pack(i & 1, i & 3, (i >> 1) & 1, (i >> 2) & 1,
                                  0, 0x40u + i, (i >> 3) & 1, 0);

        if (bridge_client_xfer(c, &t, &rsp) != 0) {
            fails++;
            continue;
        }
        check_echo(&t, &rsp, &fails);
        if (cases[i].addr & 0x80000000ULL) {
            CHECK(rsp.resp == AXI_RESP_SLVERR, "[AC-05] case %u expected SLVERR got %u",
                  i, rsp.resp);
        } else {
            CHECK(rsp.resp == AXI_RESP_OKAY, "[AC-05] case %u expected OKAY got %u",
                  i, rsp.resp);
        }
    }
    CHECK(fails == 0, "[AC-05] failures=%d", fails);
    CHECK(mock_seen() - before == (uint32_t)(sizeof(cases) / sizeof(cases[0])),
          "[AC-05] mock seen delta=%u", mock_seen() - before);
    printf("[AC-05] fields/wstrb/sizes/error response: %s\n",
           fails ? "FAIL" : "PASS");
}

static void run_ac06(BridgeClient *c)
{
    enum { NTHREADS = 4, NITERS = 80 };
    pthread_t th[NTHREADS];
    ProducerArg args[NTHREADS];
    volatile int done = 0;
    uint32_t before = mock_seen();
    int failures = 0;

    pthread_mutex_lock(&g_ms.lock);
    g_ms.delay_us = 100;
    pthread_mutex_unlock(&g_ms.lock);

    for (int i = 0; i < NTHREADS; i++) {
        memset(&args[i], 0, sizeof(args[i]));
        args[i].c = c;
        args[i].id = i;
        args[i].iters = NITERS;
        args[i].done_count = &done;
        pthread_create(&th[i], NULL, producer_mixed, &args[i]);
    }
    usleep(30000);
    mock_set_pause(&g_ms, true);
    usleep(100000);
    mock_set_pause(&g_ms, false);

    for (int i = 0; i < NTHREADS; i++) {
        pthread_join(th[i], NULL);
        failures += args[i].failures;
    }

    pthread_mutex_lock(&g_ms.lock);
    g_ms.delay_us = 0;
    pthread_mutex_unlock(&g_ms.lock);

    CHECK(failures == 0, "[AC-06] failures=%d", failures);
    CHECK(done == NTHREADS, "[AC-06] done=%d want %d", done, NTHREADS);
    CHECK(mock_seen() - before == (uint32_t)(NTHREADS * NITERS),
          "[AC-06] mock seen delta=%u want %d", mock_seen() - before,
          NTHREADS * NITERS);
    CHECK(mock_proto_errors() == 0, "[AC-06] proto errors=%u",
          mock_proto_errors());
    printf("[AC-06] intermittent slow SV pause/resume: %s\n",
           failures ? "FAIL" : "PASS");
}

static void run_ac07(BridgeClient *old, BridgeHeader *hdr)
{
    BridgeClient c2;
    uint32_t before = mock_seen();
    int fails = 0;

    /* Old client stop/destroy. */
    bridge_client_stop(old);
    bridge_client_destroy(old);

    /* Start third client with no transactions, then stop immediately. */
    BridgeClient c3;
    CHECK(bridge_client_init(&c3, hdr, 0, 0) == 0, "[AC-07] c3 init");
    CHECK(bridge_client_start(&c3) == 0, "[AC-07] c3 start");
    bridge_client_stop(&c3);
    bridge_client_destroy(&c3);

    /* New client on the same header still works. */
    CHECK(bridge_client_init(&c2, hdr, 0, 0) == 0, "[AC-07] c2 init");
    CHECK(bridge_client_start(&c2) == 0, "[AC-07] c2 start");
    for (int i = 0; i < 16; i++) {
        unsigned size = 4;
        uint64_t addr = 0x3000ull + (uint64_t)i * 8ull;
        uint64_t wdata = 0x77770000ULL + (uint64_t)i;
        BridgeTxn t;
        BridgeRsp r;

        memset(&t, 0, sizeof(t));
        t.flags = (i & 1) ? BRIDGE_TXN_F_WRITE : 0;
        t.size = size;
        t.len = 1;
        t.addr = addr;
        t.wdata = wdata;
        t.wstrb = (i & 1) ? make_wstrb(size, addr) : 0;
        if (bridge_client_xfer(&c2, &t, &r) != 0) {
            fails++;
            continue;
        }
        check_echo(&t, &r, &fails);
    }
    CHECK(fails == 0, "[AC-07] c2 failures=%d", fails);
    CHECK(mock_seen() - before == 16, "[AC-07] mock seen delta=%u want 16",
          mock_seen() - before);
    bridge_client_stop(&c2);
    bridge_client_destroy(&c2);
    printf("[AC-07] lifecycle/start-stop/destroy: %s\n",
           fails ? "FAIL" : "PASS");
}

/* ---------------- main ---------------- */

int main(void)
{
    char shm_path[128];
    BridgeHeader *hdr = NULL;
    BridgeClient client;
    int fd = -1;
    int rc = 0;

    signal(SIGALRM, on_alarm);
    alarm(TEST_TIMEOUT_S);

    snprintf(shm_path, sizeof(shm_path), "/dev/shm/vcore_axi_proxy_mt_%d",
             (int)getpid());
    unlink(shm_path);
    if (dpi_bridge_attach(shm_path, 0) != 0) {
        fprintf(stderr, "FAIL: dpi_bridge_attach failed\n");
        return 1;
    }

    fd = open(shm_path, O_RDWR);
    if (fd < 0) {
        fprintf(stderr, "FAIL: open shm failed\n");
        return 1;
    }
    hdr = (BridgeHeader *)mmap(NULL, sizeof(BridgeHeader),
                               PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (hdr == MAP_FAILED) {
        fprintf(stderr, "FAIL: mmap shm failed\n");
        return 1;
    }

    mock_init(&g_ms);
    mock_start(&g_ms);

    if (bridge_client_init(&client, hdr, 0, 0) != 0) {
        fprintf(stderr, "FAIL: bridge_client_init failed\n");
        return 1;
    }
    if (bridge_client_start(&client) != 0) {
        fprintf(stderr, "FAIL: bridge_client_start failed\n");
        return 1;
    }

    run_ac01(&client);
    run_ac02(&client);
    run_ac03(&client);
    run_ac04(&client);
    run_ac05(&client);
    run_ac06(&client);
    run_ac07(&client, hdr);

    mock_stop(&g_ms);
    munmap(hdr, sizeof(BridgeHeader));
    unlink(shm_path);
    alarm(0);

    if (case_failures == 0) {
        printf("AXI_PROXY_MT: PASS\n");
    } else {
        printf("AXI_PROXY_MT: FAIL (%d checks)\n", case_failures);
        rc = 1;
    }
    return rc;
}
