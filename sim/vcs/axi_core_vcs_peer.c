/* CORE-04 VCS/UVM test peer: forward START -> reverse read -> result -> debug
 * finish (exit), mirroring the qemu_soc UART/guest flow without a guest ELF. */
#include "bridge_abi.h"
#include <stdint.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/mman.h>
#include <time.h>

static int64_t now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static int push_fwd(BridgeHeader *h, uint64_t seq, int write, uint64_t addr,
                    unsigned size, uint64_t wdata, uint64_t wstrb) {
    BridgeTxn t; memset(&t, 0, sizeof(t));
    t.seq = seq; t.addr = addr; t.size = size; t.len = 1;
    t.flags = write ? BRIDGE_TXN_F_WRITE : 0;
    t.wdata = wdata; t.wstrb = wstrb; t.master_id = 0x44;
    return bridge_dev_req_push(&h->dev[0], &t);
}
static int wait_fwd(BridgeHeader *h, uint64_t seq, unsigned exp_resp,
                    int check_data, uint64_t exp_data) {
    BridgeRsp r;
    int64_t end = now_ms() + 8000;
    while (now_ms() < end) {
        if (bridge_dev_rsp_pop(&h->dev[0], &r)) {
            if (r.seq != seq || r.resp != exp_resp ||
                (check_data && r.rdata != exp_data)) {
                fprintf(stderr, "peer: fwd mismatch seq=%llu/%llu resp=%u/%u data=0x%llx/0x%llx\n",
                        (unsigned long long)r.seq, (unsigned long long)seq,
                        r.resp, exp_resp, (unsigned long long)r.rdata,
                        (unsigned long long)exp_data);
                return 1;
            }
            return 0;
        }
        usleep(50);
    }
    fprintf(stderr, "peer: timeout fwd seq=%llu\n", (unsigned long long)seq);
    return 1;
}
int main(int argc, char **argv) {
    const char *shm = argc > 1 ? argv[1] : "/dev/shm/uvm_bridge";
    int fd = open(shm, O_RDWR);
    if (fd < 0) { perror("open shm"); return 1; }
    BridgeHeader *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (h == MAP_FAILED) { perror("mmap"); return 1; }
    int64_t deadline = now_ms() + 5000;
    while (now_ms() < deadline) {
        if (__atomic_load_n(&h->ready, __ATOMIC_ACQUIRE) && h->magic == BRIDGE_MAGIC &&
            __atomic_load_n(&h->dev[BRIDGE_REVERSE_DEV].client_active, __ATOMIC_ACQUIRE) == BRIDGE_REVERSE_OFFER)
            break;
        usleep(100);
    }
    if (now_ms() >= deadline) { fprintf(stderr, "peer: ready/offer timeout\n"); return 1; }
    BridgeDev *rev = &h->dev[BRIDGE_REVERSE_DEV];
    uint32_t offer = BRIDGE_REVERSE_OFFER;
    if (!__atomic_compare_exchange_n(&rev->client_active, &offer, BRIDGE_REVERSE_ACTIVE,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) return 1;
    BridgeTxn rt;
    if (push_fwd(h, 1, 1, 0x10, 4, 1, 0x0f) != 0) return 1;
    int got = 0;
    deadline = now_ms() + 5000;
    while (now_ms() < deadline) {
        if (bridge_dev_req_pop(rev, &rt)) { got = 1; break; }
        usleep(50);
    }
    if (!got || rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8 ||
        (rt.flags & BRIDGE_TXN_F_WRITE)) {
        fprintf(stderr, "peer: bad reverse req\n"); return 1;
    }
    if (bridge_dev_rsp_peek(&h->dev[0], NULL)) {
        fprintf(stderr, "peer: forward B before reverse R\n"); return 1;
    }
    BridgeRsp rr; memset(&rr, 0, sizeof(rr));
    rr.seq = rt.seq; rr.resp = AXI_RESP_OKAY; rr.rdata = 0x123456789abcdef0ULL;
    if (bridge_dev_rsp_push(rev, &rr) != 0) return 1;
    if (wait_fwd(h, 1, AXI_RESP_OKAY, 0, 0) != 0) return 1;
    if (push_fwd(h, 2, 0, 0x14, 4, 0, 0) != 0) return 1;
    if (wait_fwd(h, 2, AXI_RESP_OKAY, 1, 0x88888888ULL) != 0) return 1;
    if (push_fwd(h, 3, 1, 0xf004, 4, 0, 0x0f) != 0) return 1;
    if (wait_fwd(h, 3, AXI_RESP_OKAY, 0, 0) != 0) return 1;
    printf("AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0\n");
    return 0;
}
