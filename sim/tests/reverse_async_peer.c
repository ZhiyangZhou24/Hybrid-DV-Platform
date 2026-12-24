/* Peer for reverse_async_tb.sv: models QEMU main-loop/vCPU forward request
 * and delayed reverse responder.  Delays the reverse response until the SV
 * harness has advanced clocks and raised the IRQ line (signal 56). */
#include "bridge_abi.h"
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>

static int64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

int main(int argc, char **argv)
{
    const char *shm = NULL;
    int bad_rdata = 0, bad_resp = 0, wrong_seq = 0, bad_wstrb = 0;
    for (int ai = 1; ai < argc; ai++) {
        if (!strcmp(argv[ai], "--bad-rdata")) bad_rdata = 1;
        else if (!strcmp(argv[ai], "--bad-resp")) bad_resp = 1;
        else if (!strcmp(argv[ai], "--wrong-seq")) wrong_seq = 1;
        else if (!strcmp(argv[ai], "--bad-wstrb")) bad_wstrb = 1;
        else if (!shm) shm = argv[ai];
    }
    if (!shm) shm = "/dev/shm/uvm_bridge";
    int fd = open(shm, O_RDWR);
    if (fd < 0) { perror("open shm"); return 1; }
    BridgeHeader *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (h == MAP_FAILED) { perror("mmap"); return 1; }

    int64_t deadline = now_ms() + 1500;
    while (now_ms() < deadline) {
        if (__atomic_load_n(&h->ready, __ATOMIC_ACQUIRE) && h->magic == BRIDGE_MAGIC &&
            h->version == BRIDGE_VERSION &&
            __atomic_load_n(&h->dev[BRIDGE_REVERSE_DEV].client_active, __ATOMIC_ACQUIRE) == BRIDGE_REVERSE_OFFER)
            break;
        usleep(100);
    }
    if (now_ms() >= deadline) { fprintf(stderr, "peer: timeout waiting ready/offer\n"); return 1; }
    BridgeDev *rev = &h->dev[BRIDGE_REVERSE_DEV];
    BridgeDev *fwd = &h->dev[0];
    uint32_t offer = BRIDGE_REVERSE_OFFER;
    if (!__atomic_compare_exchange_n(&rev->client_active, &offer, BRIDGE_REVERSE_ACTIVE,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        fprintf(stderr, "peer: reverse active CAS failed\n"); return 1;
    }

    BridgeTxn ft;
    memset(&ft, 0, sizeof(ft));
    ft.seq = 1;
    ft.flags = BRIDGE_TXN_F_WRITE;
    ft.size = 4;
    ft.len = 1;
    ft.addr = 0x90;
    ft.wdata = 0x1;
    ft.wstrb = bad_wstrb ? 0x7 : 0xf;
    if (bridge_dev_req_push(fwd, &ft) != 0) { fprintf(stderr, "peer: forward push failed\n"); return 1; }

    BridgeTxn rt;
    int got_rev = 0;
    int fwd_rsp_before_reverse = 0;
    while (now_ms() < deadline) {
        if (bridge_dev_rsp_peek(fwd, NULL)) fwd_rsp_before_reverse = 1;
        if (bridge_dev_req_pop(rev, &rt)) {
            got_rev = 1;
            break;
        }
        usleep(50);
    }
    if (!got_rev) { fprintf(stderr, "peer: timeout waiting reverse request\n"); return 1; }
    if (rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8 || rt.len != 1 ||
        (rt.flags & BRIDGE_TXN_F_WRITE)) {
        fprintf(stderr, "peer: bad reverse request seq=%llu addr=0x%llx size=%u len=%u flags=%u\n",
                (unsigned long long)rt.seq, (unsigned long long)rt.addr, rt.size, rt.len, rt.flags);
        return 1;
    }

    int irq_seen = 0;
    while (now_ms() < deadline) {
        uint64_t level = __atomic_load_n(&h->signals.sv_to_qemu_level, __ATOMIC_ACQUIRE);
        if (level & (1ULL << (BRIDGE_IRQ_BASE + 0))) { irq_seen = 1; break; }
        usleep(50);
    }
    if (!irq_seen) { fprintf(stderr, "peer: timeout waiting SV IRQ during reverse wait\n"); return 1; }
    if (fwd_rsp_before_reverse) { fprintf(stderr, "peer: forward B arrived before reverse response\n"); return 1; }
    if (bridge_dev_rsp_peek(fwd, NULL)) { fprintf(stderr, "peer: forward B arrived before reverse completion\n"); return 1; }

    BridgeRsp rr;
    memset(&rr, 0, sizeof(rr));
    rr.seq = wrong_seq ? rt.seq + 1 : rt.seq;
    rr.resp = bad_resp ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
    rr.rdata = bad_rdata ? 0x1122334455667789ULL : 0x1122334455667788ULL;
    if (bridge_dev_rsp_push(rev, &rr) != 0) { fprintf(stderr, "peer: reverse rsp push failed\n"); return 1; }

    BridgeRsp fr;
    int got_fr = 0;
    while (now_ms() < deadline) {
        if (bridge_dev_rsp_pop(fwd, &fr)) { got_fr = 1; break; }
        usleep(50);
    }
    if (!got_fr || fr.seq != 1 || fr.resp != AXI_RESP_OKAY || fr.rdata != rr.rdata) {
        fprintf(stderr, "peer: bad/missing forward B rsp seq=%llu resp=%u data=0x%llx\n",
                (unsigned long long)fr.seq, fr.resp, (unsigned long long)fr.rdata);
        return 1;
    }
    printf("REVERSE_ASYNC_PEER PASS irq_seen=%d forward_b_after_reverse=%d data=0x%0llx\n",
           irq_seen, !fwd_rsp_before_reverse, (unsigned long long)fr.rdata);
    munmap(h, sizeof(*h));
    return 0;
}
