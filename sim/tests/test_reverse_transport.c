/* Each scenario gets an independent simulator mapping. Linux, ABI v3. */
#include "bridge_abi.h"
#include "dpi_bridge.h"
#include <assert.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

enum scenario { TIMEOUT, WRONG_SEQ, FULL, WRAP, PAUSED };

static void check(enum scenario test)
{
    char path[] = "/tmp/vcore-reverse-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0 && dpi_bridge_attach(path, 0) == 0);
    BridgeHeader *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    assert(h != MAP_FAILED);
    close(fd);
    BridgeDev *d = &h->dev[BRIDGE_REVERSE_DEV];
    unsigned long long data = 0;
    assert(!(h->caps & BRIDGE_CAP_REVERSE));
    assert(dpi_bridge_reverse_enable() == 0);
    assert(dpi_bridge_reverse_enable() < 0);
    assert(dpi_bridge_ready(0) == 0);
    assert(dpi_bridge_reverse(0, 4, 0, 0, &data, 10) < 0 && !d->req_tail);

    if (test == PAUSED) {
        /* No CPU instructions or forward MMIO can help service this request. */
        pid_t pid = fork();
        assert(pid >= 0);
        if (!pid) {
            prctl(PR_SET_PDEATHSIG, SIGKILL);
            char prop[128];
            snprintf(prop, sizeof(prop), "axi-proxy.shm-path=%s", path);
            const char *bin = getenv("QEMU_BIN");
            if (!bin) bin = "../../qemu/build/qemu-system-aarch64";
            execlp(bin, bin, "-M", "virt,uvm-proxy=on", "-cpu", "cortex-a57",
                   "-S", "-display", "none", "-monitor", "none", "-nodefaults",
                   "-global", prop, "-global", "axi-proxy.reverse=on", (char *)NULL);
            _exit(127);
        }
        while (__atomic_load_n(&d->client_active, __ATOMIC_ACQUIRE) != BRIDGE_REVERSE_ACTIVE)
            usleep(100);
        unlink(path);
        assert(!dpi_bridge_reverse(0x41000000, 8, 1, 0x123456789abcdef0ULL, &data, 2000));
        assert(!dpi_bridge_reverse(0x41000000, 8, 0, 0, &data, 2000));
        assert(data == 0x123456789abcdef0ULL);
        /* An out-of-order request must fail closed without executing. */
        BridgeTxn bad = { .seq = 4, .addr = 0x41000000, .len = 1, .size = 8 };
        assert(!bridge_dev_req_push(d, &bad));
        int status;
        assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 1);
    } else {
        unlink(path);
        d->client_active = BRIDGE_REVERSE_ACTIVE;
        if (test == WRONG_SEQ) {
            BridgeRsp r = { .seq = 2, .rdata = 123 };
            assert(!bridge_dev_rsp_push(d, &r));
        }
        if (test == FULL) d->req_tail = BRIDGE_TXN_QDEPTH;
        if (test == WRAP) d->last_seq = UINT64_MAX;
        assert(dpi_bridge_reverse(0, 4, 0, 0, &data, 30) < 0 && !data);
        if (test == TIMEOUT) {
            assert(d->req_tail == 1 && d->req_head == 0);
            assert(!dpi_bridge_poll_txn(BRIDGE_REVERSE_DEV, NULL, NULL, NULL, NULL,
                                        NULL, NULL, NULL, NULL, NULL, NULL));
            assert(d->req_head == 0);
            BridgeRsp late = { .seq = 1 };
            assert(!bridge_dev_rsp_push(d, &late));
        }
    }
    assert(d->rsp_fault && h->dev[0].rsp_fault && (h->sync_flags & BRIDGE_SYNC_FAILED));
    assert(dpi_bridge_reverse(0, 4, 0, 0, &data, 10) < 0);
    munmap(h, sizeof(*h));
}

int main(void)
{
    for (int i = TIMEOUT; i <= PAUSED; ++i) {
        pid_t pid = fork();
        assert(pid >= 0);
        if (!pid) {
            alarm(8);
            check(i);
            _exit(0);
        }
        int status;
        assert(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && !WEXITSTATUS(status));
    }
    puts("REVERSE TRANSPORT: PASS (timeout, wrong response, full, wrap, paused QEMU + bad request)");
    return 0;
}
