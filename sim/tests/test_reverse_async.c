/* HDVP AXI-06 non-blocking reverse API tests (mock + paused QEMU). */
#include "bridge_abi.h"
#include "dpi_bridge.h"
#include "qemu_bin.h"
#include <assert.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

static void setup_active(BridgeHeader **h_out, BridgeDev **d_out)
{
    BridgeHeader *h;
    char path[] = "/tmp/vcore-rev-async-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    assert(dpi_bridge_attach(path, 0) == 0);
    h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(h != MAP_FAILED);
    close(fd);
    *h_out = h;
    BridgeDev *d = &h->dev[BRIDGE_REVERSE_DEV];
    *d_out = d;
    assert(!(h->caps & BRIDGE_CAP_REVERSE));
    assert(dpi_bridge_reverse_status() == 0);
    assert(dpi_bridge_reverse_enable() == 0);
    assert(dpi_bridge_reverse_enable() < 0);
    assert(dpi_bridge_ready(0) == 0);
    unlink(path);
}

static void test_mock_async(void)
{
    BridgeHeader *h; BridgeDev *d;
    unsigned long long seq = 0, seq2 = 0, data = 0;
    int resp = 0;
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;

    /* Invalid args: DECERR, no seq/ring mutation. */
    assert(dpi_bridge_reverse_try_submit(0, 3, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(1, 2, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(UINT64_MAX, 8, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0x0e000000, 4, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0x0dfffffc, 8, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0x09000000, 4, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0x4ffffffc, 8, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0x50000000, 8, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0x4ffffff8, 16, 0, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0, 4, 2, 0, &seq) == AXI_RESP_DECERR && seq == 0);
    assert(dpi_bridge_reverse_try_submit(0, 4, 0, 0, NULL) == DPI_REVERSE_ERR_ARG);
    assert(d->req_tail == 0 && d->last_seq == 0);
    assert(!(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_PENDING));
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_ENABLED);
    assert(dpi_bridge_reverse_try_submit(0x40000000, 8, 0, 0, &seq) == 0);
    assert(seq == 1 && d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
    assert(d->req_q[0].addr == 0x40000000ULL && d->req_q[0].size == 8 &&
           d->req_q[0].len == 1 && d->req_q[0].seq == 1 && d->req_q[0].flags == 0);
    int st = dpi_bridge_reverse_status();
    assert((st & (DPI_REVERSE_STATUS_ENABLED | DPI_REVERSE_STATUS_PENDING |
                  DPI_REVERSE_STATUS_ASYNC)) ==
           (DPI_REVERSE_STATUS_ENABLED | DPI_REVERSE_STATUS_PENDING |
            DPI_REVERSE_STATUS_ASYNC));

    /* Busy: no seq increase, no resend. */
    seq2 = 0xdead;
    assert(dpi_bridge_reverse_try_submit(0x40000008, 4, 0, 0, &seq2) == DPI_REVERSE_BUSY);
    assert(seq2 == 0 && d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);

    /* Poll pending: no sleep/state mutation, wrong seq query rejected. */
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == 0);
    assert(data == 0 && resp == 0);
    assert(dpi_bridge_reverse_poll_response(seq + 1, &data, &resp) == DPI_REVERSE_ERR_ARG);
    assert(!(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_FAULT));
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == 0);

    /* Delayed matching response. */
    BridgeRsp r = { .seq = seq, .resp = AXI_RESP_OKAY, .rdata = 0xfeedfacecafebeefULL };
    assert(!bridge_dev_rsp_push(d, &r));
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == 1);
    assert(resp == AXI_RESP_OKAY && data == 0xfeedfacecafebeefULL);
    assert(!(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_PENDING));
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == DPI_REVERSE_ERR_ARG); /* stale healthy poll arg */

    /* Abort/cancel: session fails; late response cannot match a new request. */
    assert(dpi_bridge_reverse_try_submit(0x40000008, 4, 1, 0x12345678, &seq2) == 0 && seq2 == 2);
    assert(dpi_bridge_reverse_try_submit(0x40000008, 4, 1, 0x12345678, &seq) == DPI_REVERSE_BUSY && seq == 0);
    assert(dpi_bridge_reverse_abort(seq2) == 0);
    assert(d->rsp_fault && h->dev[0].rsp_fault && (h->sync_flags & BRIDGE_SYNC_FAILED));
    BridgeRsp late = { .seq = seq2, .resp = AXI_RESP_OKAY, .rdata = 0x1 };
    assert(!bridge_dev_rsp_push(d, &late));
    assert(dpi_bridge_reverse_poll_response(seq2, &data, &resp) == DPI_REVERSE_ERR_FAULT);
    unsigned long long seq3 = 0;
    assert(dpi_bridge_reverse_try_submit(0x40000008, 4, 0, 0, &seq3) == DPI_REVERSE_ERR_FAULT);
    assert(seq3 == 0 && d->last_seq == 2 && d->req_tail == 2);
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_FAULT);
    munmap(h, sizeof(*h));
}

static void test_wrong_response_seq(void)
{
    BridgeHeader *h; BridgeDev *d;
    unsigned long long seq = 0, data = 0;
    int resp = 0;
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq) == 0 && seq == 1);
    BridgeRsp bad = { .seq = 2, .resp = AXI_RESP_OKAY, .rdata = 0xaa };
    assert(!bridge_dev_rsp_push(d, &bad));
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == DPI_REVERSE_ERR_FAULT);
    assert(d->rsp_fault && h->dev[0].rsp_fault);
    unsigned long long seq2 = 0;
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq2) == DPI_REVERSE_ERR_FAULT && seq2 == 0);
    assert(d->last_seq == 1 && d->req_tail == 1);
    munmap(h, sizeof(*h));
}

static void test_owner_mix(void)
{
    BridgeHeader *h; BridgeDev *d;
    unsigned long long seq = 0, data = 0, out = 0;
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;

    /* Async owner established, then blocking API must be rejected without push. */
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq) == 0 && seq == 1);
    BridgeRsp r = { .seq = seq, .resp = AXI_RESP_OKAY, .rdata = 0x55 };
    assert(!bridge_dev_rsp_push(d, &r));
    int resp = 0;
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == 1);
    assert(dpi_bridge_reverse(0x40000000, 4, 0, 0, &out, 10) == DPI_REVERSE_ERR_ARG);
    assert(d->last_seq == 1 && d->req_tail == 1);
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_ASYNC);
    munmap(h, sizeof(*h));

    /* Blocking owner established, then async API must be rejected. */
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;
    BridgeRsp pre = { .seq = 1, .resp = AXI_RESP_OKAY, .rdata = 0x77 };
    assert(!bridge_dev_rsp_push(d, &pre));
    assert(dpi_bridge_reverse(0x40000000, 4, 0, 0, &out, 1000) == AXI_RESP_OKAY && out == 0x77);
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_BLOCKING);
    assert(dpi_bridge_reverse_try_submit(0x40000008, 4, 0, 0, &seq) == DPI_REVERSE_ERR_ARG && seq == 0);
    assert(d->last_seq == 1 && d->req_tail == 1);
    munmap(h, sizeof(*h));
}

static void test_argument_errors_preserve_session(void)
{
    BridgeHeader *h; BridgeDev *d;
    unsigned long long seq = 0, data = 0, seq2 = 0;
    int resp = 0;
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;
    assert(dpi_bridge_reverse_poll_response(1, &data, &resp) == DPI_REVERSE_ERR_ARG);
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq) == 0 && seq == 1);
    assert(dpi_bridge_reverse_poll_response(seq, NULL, &resp) == DPI_REVERSE_ERR_ARG);
    assert(dpi_bridge_reverse_poll_response(seq, &data, NULL) == DPI_REVERSE_ERR_ARG);
    /* Wrong caller seq is an argument error: pending/ring/session intact. */
    assert(dpi_bridge_reverse_poll_response(seq + 7, &data, &resp) == DPI_REVERSE_ERR_ARG);
    assert(dpi_bridge_reverse_status() == (DPI_REVERSE_STATUS_ENABLED |
        DPI_REVERSE_STATUS_PENDING | DPI_REVERSE_STATUS_ASYNC));
    BridgeRsp r = { .seq = seq, .resp = AXI_RESP_OKAY, .rdata = 0x4242 };
    assert(!bridge_dev_rsp_push(d, &r));
    assert(dpi_bridge_reverse_poll_response(seq + 1, &data, &resp) == DPI_REVERSE_ERR_ARG);
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_PENDING);
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == 1);
    assert(data == 0x4242 && resp == AXI_RESP_OKAY);
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == DPI_REVERSE_ERR_ARG);
    assert(dpi_bridge_reverse_status() == (DPI_REVERSE_STATUS_ENABLED | DPI_REVERSE_STATUS_ASYNC));
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq2) == 0 && seq2 == 2);
    assert(dpi_bridge_reverse_abort(seq2 + 1) == DPI_REVERSE_ERR_ARG);
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_PENDING);
    BridgeRsp r2 = { .seq = seq2, .resp = AXI_RESP_SLVERR, .rdata = 0 };
    assert(!bridge_dev_rsp_push(d, &r2));
    assert(dpi_bridge_reverse_poll_response(seq2, &data, &resp) == 1);
    assert(resp == AXI_RESP_SLVERR);
    munmap(h, sizeof(*h));
}

static void test_sync_fault_pre_submit(void)
{
    BridgeHeader *h; BridgeDev *d;
    unsigned long long seq = 99;
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;
    BridgeTxn zero = d->req_q[0];
    h->sync_flags = BRIDGE_SYNC_FAILED;
    assert(dpi_bridge_reverse_status() == DPI_REVERSE_STATUS_FAULT);
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 1, 42, &seq) == DPI_REVERSE_ERR_FAULT);
    assert(seq == 0 && d->last_seq == 0 && d->req_head == 0 && d->req_tail == 0);
    assert(memcmp(&zero, &d->req_q[0], sizeof(zero)) == 0);
    assert(!(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_ENABLED));
    assert(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_FAULT);
    munmap(h, sizeof(*h));
}

static void test_sync_fault_inflight_late(void)
{
    BridgeHeader *h; BridgeDev *d;
    unsigned long long seq = 0, seq2 = 99, data = 0;
    int resp = 0;
    setup_active(&h, &d);
    d->client_active = BRIDGE_REVERSE_ACTIVE;
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 1, 42, &seq) == 0 && seq == 1);
    BridgeTxn before = d->req_q[0];
    assert(d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
    h->sync_flags = BRIDGE_SYNC_FAILED;
    assert(dpi_bridge_reverse_status() == (DPI_REVERSE_STATUS_FAULT | DPI_REVERSE_STATUS_ASYNC));
    assert(!(dpi_bridge_reverse_status() & (DPI_REVERSE_STATUS_ENABLED | DPI_REVERSE_STATUS_PENDING)));
    /* Known fault wins over busy; seq/ring/request data unchanged. */
    assert(dpi_bridge_reverse_try_submit(0x40000008, 8, 0, 0, &seq2) == DPI_REVERSE_ERR_FAULT);
    assert(seq2 == 0 && d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
    assert(memcmp(&before, &d->req_q[0], sizeof(before)) == 0);
    /* Abort on an already-faulted matching pending request clears pending
     * and reports FAULT; seq/ring/request data stay untouched. */
    assert(dpi_bridge_reverse_abort(seq) == DPI_REVERSE_ERR_FAULT);
    assert(!(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_PENDING));
    assert(d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
    assert(memcmp(&before, &d->req_q[0], sizeof(before)) == 0);
    assert(dpi_bridge_reverse_abort(seq) == DPI_REVERSE_ERR_ARG); /* no pending now */
    /* Late response is isolated by sticky fault; no new session mixing. */
    BridgeRsp late = { .seq = seq, .resp = AXI_RESP_OKAY, .rdata = 0xbad };
    assert(!bridge_dev_rsp_push(d, &late));
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == DPI_REVERSE_ERR_FAULT);
    assert(data == 0 && resp == 0);
    assert(dpi_bridge_reverse_poll_response(seq, &data, &resp) == DPI_REVERSE_ERR_FAULT);
    assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq2) == DPI_REVERSE_ERR_FAULT);
    assert(seq2 == 0 && d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
    assert(memcmp(&before, &d->req_q[0], sizeof(before)) == 0);
    munmap(h, sizeof(*h));
}

static void test_rsp_fault_busy(void)
{
    for (int side = 0; side < 2; side++) {
        BridgeHeader *h; BridgeDev *d;
        unsigned long long seq = 0, seq2 = 99;
        setup_active(&h, &d);
        d->client_active = BRIDGE_REVERSE_ACTIVE;
        assert(dpi_bridge_reverse_try_submit(0x40000000, 4, 0, 0, &seq) == 0 && seq == 1);
        BridgeTxn before = d->req_q[0];
        if (side == 0) d->rsp_fault = 1;
        else h->dev[0].rsp_fault = 1;
        assert(dpi_bridge_reverse_status() == (DPI_REVERSE_STATUS_FAULT | DPI_REVERSE_STATUS_ASYNC));
        /* Busy + fault must report fault (not BUSY), with no state mutation. */
        assert(dpi_bridge_reverse_try_submit(0x40000008, 4, 0, 0, &seq2) == DPI_REVERSE_ERR_FAULT);
        assert(seq2 == 0 && d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
        assert(memcmp(&before, &d->req_q[0], sizeof(before)) == 0);
        assert(dpi_bridge_reverse_abort(seq) == DPI_REVERSE_ERR_FAULT);
        assert(!(dpi_bridge_reverse_status() & DPI_REVERSE_STATUS_PENDING));
        assert(d->last_seq == 1 && d->req_tail == 1 && d->req_head == 0);
        assert(memcmp(&before, &d->req_q[0], sizeof(before)) == 0);
        munmap(h, sizeof(*h));
    }
}

static void test_paused_qemu(void)
{
    char path[] = "/tmp/vcore-rev-async-qemu-XXXXXX";
    char qemu_bin[PATH_MAX];
    int fd = mkstemp(path);
    assert(fd >= 0);
    assert(dpi_bridge_attach(path, 0) == 0);
    BridgeHeader *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(h != MAP_FAILED);
    close(fd);
    BridgeDev *d = &h->dev[BRIDGE_REVERSE_DEV];
    assert(dpi_bridge_reverse_enable() == 0);
    assert(dpi_bridge_ready(0) == 0);
    assert(resolve_qemu_bin(qemu_bin, sizeof(qemu_bin)) == 0);

    pid_t pid = fork();
    assert(pid >= 0);
    if (!pid) {
        prctl(PR_SET_PDEATHSIG, SIGKILL);
        char prop[160];
        snprintf(prop, sizeof(prop), "axi-proxy.shm-path=%s", path);
        execl(qemu_bin, qemu_bin, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
              "-S", "-display", "none", "-monitor", "none", "-nodefaults",
              "-global", prop, "-global", "axi-proxy.reverse=on", (char *)NULL);
        fprintf(stderr, "ERROR: failed to launch QEMU: %s\n", qemu_bin);
        _exit(127);
    }
    for (;;) {
        if (__atomic_load_n(&d->client_active, __ATOMIC_ACQUIRE) == BRIDGE_REVERSE_ACTIVE) break;
        int ws;
        if (waitpid(pid, &ws, WNOHANG) == pid) {
            fprintf(stderr, "ASYNC REVERSE: FAIL (QEMU exited before active, status=0x%x)\n", ws);
            _exit(1);
        }
        usleep(100);
    }
    unlink(path);

    unsigned long long seq = 0, data = 0;
    int resp = 0;
    assert(dpi_bridge_reverse_try_submit(0x41000000, 8, 1, 0x123456789abcdef0ULL, &seq) == 0 && seq == 1);
    /* Busy immediately after submit (before polling/response). */
    unsigned long long seq_busy = 0;
    assert(dpi_bridge_reverse_try_submit(0x41000000, 8, 1, 0, &seq_busy) == DPI_REVERSE_BUSY && seq_busy == 0);
    int waited = 0, polls = 0;
    for (;;) {
        int rc = dpi_bridge_reverse_poll_response(seq, &data, &resp);
        assert(rc >= 0);
        polls++;
        if (rc == 1) break;
        usleep(100);
        assert(++waited < 20000);
    }
    assert(resp == AXI_RESP_OKAY && polls > 1);

    assert(dpi_bridge_reverse_try_submit(0x41000000, 8, 0, 0, &seq) == 0 && seq == 2);
    for (int i = 0; ; i++) {
        int rc = dpi_bridge_reverse_poll_response(seq, &data, &resp);
        assert(rc >= 0);
        if (rc == 1) break;
        usleep(100);
        assert(i < 20000);
    }
    assert(resp == AXI_RESP_OKAY && data == 0x123456789abcdef0ULL);

    /* An out-of-order request must fault/exit QEMU (self-terminating) and
     * must not be retried or matched to a new session. */
    BridgeTxn bad = { .seq = seq + 2, .addr = 0x41000000, .len = 1, .size = 8 };
    assert(!bridge_dev_req_push(d, &bad));
    int status;
    assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 1);
    munmap(h, sizeof(*h));
}

int main(void)
{
    for (int i = 0; i < 8; i++) {
        pid_t pid = fork();
        assert(pid >= 0);
        if (!pid) {
            alarm(10);
            if (i == 0) test_mock_async();
            else if (i == 1) test_wrong_response_seq();
            else if (i == 2) test_owner_mix();
            else if (i == 3) test_argument_errors_preserve_session();
            else if (i == 4) test_sync_fault_pre_submit();
            else if (i == 5) test_sync_fault_inflight_late();
            else if (i == 6) test_rsp_fault_busy();
            else test_paused_qemu();
            _exit(0);
        }
        int st;
        pid_t w = waitpid(pid, &st, 0);
        if (w != pid || !WIFEXITED(st) || WEXITSTATUS(st) != 0) {
            fprintf(stderr, "REVERSE ASYNC: FAIL (scenario %d exited/signaled: status=0x%x)\n", i, st);
            return 1;
        }
    }
    puts("REVERSE ASYNC: PASS (invalid/busy/delayed/pending/abort-late/wrong-seq/arg-vs-fault/sync-fault/busy-fault/owner-mix/paused QEMU)");
    return 0;
}
