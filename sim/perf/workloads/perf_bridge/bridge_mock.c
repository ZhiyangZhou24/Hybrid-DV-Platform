/*
 * bridge_mock.c - P1 perf mixbench QEMU-side stub.
 *
 * Opens the bridge shm created by tb_perf_bridge, enqueues a fixed number of
 * requests with flow control (ring + futex wake), verifies every response,
 * and exits.  It does not initialise/reset the header (SV side does that).
 */
#include "mock_peer.h"

#include <linux/futex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

static void usage(const char *p)
{
    fprintf(stderr, "usage: %s --shm PATH --txns N [--dev N] [--timeout SEC]\n", p);
}

int main(int argc, char **argv)
{
    const char *shm = NULL;
    int dev = 0;
    long n = -1;
    double timeout = 60.0;
    int i;

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--shm") && i + 1 < argc) {
            shm = argv[++i];
        } else if (!strcmp(argv[i], "--txns") && i + 1 < argc) {
            n = atol(argv[++i]);
        } else if (!strcmp(argv[i], "--dev") && i + 1 < argc) {
            dev = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "--timeout") && i + 1 < argc) {
            timeout = atof(argv[++i]);
        } else {
            usage(argv[0]);
            return 2;
        }
    }
    if (!shm || n <= 0 || dev < 0 || dev >= BRIDGE_MAX_DEV) {
        usage(argv[0]);
        return 2;
    }

    double deadline = mock_now_s() + timeout;
    BridgeHeader *h = mock_attach(shm, dev, deadline);
    if (!h) return 5;

    BridgeDev *d = &h->dev[dev];
    long sent = 0, recvd = 0;
    uint32_t wake = 0;
    int rc = 0;

    while (recvd < n) {
        int progress = 0;

        /* Drain responses. */
        for (;;) {
            BridgeRsp r;
            if (!bridge_dev_rsp_pop(d, &r)) {
                break;
            }
            unsigned long long expected_seq = recvd + 1;
            uint64_t expected_data =
                (expected_seq * 0x123456789ULL) ^ 0xDEADBEEFCAFE0000ULL ^
                (uint64_t)expected_seq;
            if (r.seq != expected_seq || r.resp != AXI_RESP_OKAY ||
                r.rdata != expected_data) {
                fprintf(stderr,
                        "bridge_mock: bad rsp seq=%llu(want %llu) resp=%u data=0x%llx(want 0x%llx)\n",
                        (unsigned long long)r.seq, expected_seq, r.resp,
                        (unsigned long long)r.rdata,
                        (unsigned long long)expected_data);
                rc = 6;
                goto out;
            }
            recvd++;
            progress = 1;
        }

        /* Fill request ring while keeping <= ring depth outstanding. */
        while (sent < n && (sent - recvd) < BRIDGE_TXN_QDEPTH) {
            BridgeTxn t;
            uint64_t seq = sent + 1;
            memset(&t, 0, sizeof(t));
            t.seq = seq;
            t.flags = (seq & 1u) ? BRIDGE_TXN_F_WRITE : 0u;
            t.size = 8;
            t.len = 1;
            t.attr = 0;
            t.master_id = 0x1234;
            t.addr = (seq * 8ULL) & 0xffffULL;
            t.wdata = (uint64_t)seq * 0x123456789ULL;
            t.wstrb = 0xffULL;
            if (bridge_dev_req_push(d, &t) != 0) {
                break;
            }
            sent++;
            progress = 1;
        }

        if (recvd >= n) {
            break;
        }
        if (!progress) {
            struct timespec ts = { .tv_sec = 1, .tv_nsec = 0 };
            wake = __atomic_load_n(&d->rsp_wake, __ATOMIC_ACQUIRE);
            /* Re-check ring before sleeping to avoid missed wake. */
            if (bridge_dev_rsp_peek(d, NULL) || (sent == n && recvd == n)) {
                continue;
            }
            if (mock_now_s() >= deadline) {
                fprintf(stderr, "bridge_mock: timeout sent=%ld recvd=%ld\n",
                        sent, recvd);
                rc = 7;
                goto out;
            }
            syscall(SYS_futex, (uint32_t *)&d->rsp_wake, FUTEX_WAIT,
                    wake, &ts, NULL, 0);
        }
    }

out:
    printf("MOCK_DONE sent=%ld recvd=%ld\n", sent, recvd);
    munmap(h, sizeof(*h));
    return rc;
}
