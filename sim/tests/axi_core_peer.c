/* CORE-02/CORE-03 peer for qemu_soc core integration tests: acts as QEMU dev0
 * forward client and reverse-slot responder via ABI v3 shared memory. */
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

static int64_t now_ms(void) {
    struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
    return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}
static void sleep_ms(int ms) { usleep((useconds_t)ms * 1000); }
static void sync_write(const char *dir, const char *name) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    FILE *f = fopen(path, "w");
    if (!f) { perror(path); exit(1); }
    fputs("1\n", f); fclose(f);
}
static int file_exists(const char *dir, const char *name) {
    char path[512];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    struct stat st;
    return stat(path, &st) == 0;
}
static int wait_file(const char *dir, const char *name, int timeout_ms) {
    int64_t end = now_ms() + timeout_ms;
    while (now_ms() < end) {
        if (file_exists(dir, name)) return 0;
        usleep(1000);
    }
    fprintf(stderr, "peer: timeout waiting %s/%s\n", dir, name);
    return -1;
}
static int push_fwd(BridgeHeader *h, uint64_t seq, int write, uint64_t addr,
                    unsigned size, uint64_t wdata, uint64_t wstrb,
                    unsigned master_id) {
    BridgeTxn t; memset(&t, 0, sizeof(t));
    t.seq = seq; t.addr = addr; t.size = size; t.len = 1;
    t.flags = write ? BRIDGE_TXN_F_WRITE : 0;
    t.wdata = wdata; t.wstrb = wstrb; t.master_id = master_id;
    return bridge_dev_req_push(&h->dev[0], &t);
}
static int wait_fwd(BridgeHeader *h, uint64_t seq, unsigned exp_resp,
                    int check_rdata, uint64_t exp_rdata, uint64_t *got_rdata) {
    BridgeRsp r;
    int64_t end = now_ms() + 8000;
    while (now_ms() < end) {
        if (bridge_dev_rsp_pop(&h->dev[0], &r)) {
            if (r.seq != seq) {
                fprintf(stderr, "peer: fwd rsp seq got=%llu exp=%llu\n",
                        (unsigned long long)r.seq, (unsigned long long)seq);
                return 1;
            }
            if (r.resp != exp_resp) {
                fprintf(stderr, "peer: fwd rsp seq=%llu resp=%u exp=%u\n",
                        (unsigned long long)seq, r.resp, exp_resp);
                return 1;
            }
            if (check_rdata && r.rdata != exp_rdata) {
                fprintf(stderr, "peer: fwd rsp seq=%llu rdata=0x%llx exp=0x%llx\n",
                        (unsigned long long)seq, (unsigned long long)r.rdata,
                        (unsigned long long)exp_rdata);
                return 1;
            }
            if (got_rdata) *got_rdata = r.rdata;
            return 0;
        }
        usleep(50);
    }
    fprintf(stderr, "peer: timeout waiting forward rsp seq=%llu\n", (unsigned long long)seq);
    return 1;
}
static int pop_rev(BridgeHeader *h, BridgeTxn *rt, int timeout_ms) {
    int64_t end = now_ms() + timeout_ms;
    while (now_ms() < end) {
        if (bridge_dev_req_pop(&h->dev[BRIDGE_REVERSE_DEV], rt)) return 0;
        usleep(50);
    }
    return -1;
}
static int push_rev_rsp(BridgeHeader *h, uint64_t seq, unsigned resp, uint64_t rdata) {
    BridgeRsp rr; memset(&rr, 0, sizeof(rr));
    rr.seq = seq; rr.resp = resp; rr.rdata = rdata;
    return bridge_dev_rsp_push(&h->dev[BRIDGE_REVERSE_DEV], &rr);
}

int main(int argc, char **argv) {
    const char *scenario = NULL, *shm = NULL, *sync_dir = "/tmp", *gate = NULL;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--scenario") && i + 1 < argc) scenario = argv[++i];
        else if (!strcmp(argv[i], "--sync-dir") && i + 1 < argc) sync_dir = argv[++i];
        else if (!strcmp(argv[i], "--gate") && i + 1 < argc) gate = argv[++i];
        else if (argv[i][0] != '-' && !shm) shm = argv[i];
    }
    if (!scenario || !shm) { fprintf(stderr, "usage: %s --scenario X [--sync-dir D] [--gate F] shm\n", argv[0]); return 2; }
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
    if (now_ms() >= deadline) { fprintf(stderr, "peer: timeout ready/offer\n"); return 1; }
    BridgeDev *rev = &h->dev[BRIDGE_REVERSE_DEV];
    uint32_t offer = BRIDGE_REVERSE_OFFER;
    if (!__atomic_compare_exchange_n(&rev->client_active, &offer, BRIDGE_REVERSE_ACTIVE,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        fprintf(stderr, "peer: CAS failed\n"); return 1;
    }

    if (!strcmp(scenario, "nested")) {
        BridgeTxn rt;
        if (push_fwd(h, 1, 1, 0x10, 4, 1, 0x0f, 0x22) != 0) return 1;
        if (pop_rev(h, &rt, 3000) != 0) return 1;
        if (rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8 ||
            (rt.flags & BRIDGE_TXN_F_WRITE) || rt.len != 1) {
            fprintf(stderr, "peer: nested bad rev req seq=%llu addr=0x%llx size=%u\n",
                    (unsigned long long)rt.seq, (unsigned long long)rt.addr, rt.size);
            return 1;
        }
        if (bridge_dev_rsp_peek(&h->dev[0], NULL)) {
            fprintf(stderr, "peer: nested forward B arrived before reverse response\n");
            return 1;
        }
        if (push_rev_rsp(h, rt.seq, AXI_RESP_OKAY, 0x123456789abcdef0ULL) != 0) return 1;
        if (wait_fwd(h, 1, AXI_RESP_OKAY, 0, 0, NULL) != 0) return 1;
        if (push_fwd(h, 2, 0, 0x14, 4, 0, 0, 0x22) != 0) return 1;
        if (wait_fwd(h, 2, AXI_RESP_OKAY, 1, 0x88888888ULL, NULL) != 0) return 1;
        printf("AXI_CORE_PEER:nested PASS seq=2 dir_fwd=2 dir_rev=1 id_fwd=0x22 id_rev=0x5\n");
        return 0;
    } else if (!strcmp(scenario, "backpressure")) {
        BridgeTxn rt;
        if (pop_rev(h, &rt, 5000) != 0) return 1;
        if (rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8 ||
            (rt.flags & BRIDGE_TXN_F_WRITE)) return 1;
        if (push_rev_rsp(h, rt.seq, AXI_RESP_OKAY, 0x1122334455667788ULL) != 0) return 1;
        if (push_fwd(h, 2, 0, 0x20, 8, 0, 0, 0x33) != 0) return 1;
        if (wait_fwd(h, 2, AXI_RESP_OKAY, 1, 0x55aa55aa55aa55aaULL, NULL) != 0) return 1;
        if (pop_rev(h, &rt, 5000) != 0) return 1;
        if (rt.seq != 2 || rt.addr != 0x40000020ULL || rt.size != 8 ||
            !(rt.flags & BRIDGE_TXN_F_WRITE) || rt.wdata != 0xdeadbeefcafebabeULL ||
            rt.wstrb != 0xff) {
            fprintf(stderr, "peer: bp bad rev write seq=%llu addr=0x%llx data=0x%llx strb=0x%x\n",
                    (unsigned long long)rt.seq, (unsigned long long)rt.addr,
                    (unsigned long long)rt.wdata, (unsigned)rt.wstrb);
            return 1;
        }
        if (push_rev_rsp(h, rt.seq, AXI_RESP_OKAY, 0) != 0) return 1;
        if (push_fwd(h, 3, 0, 0x28, 8, 0, 0, 0x33) != 0) return 1;
        if (wait_fwd(h, 3, AXI_RESP_OKAY, 1, 0x55aa55aa55aa55aaULL, NULL) != 0) return 1;
        printf("AXI_CORE_PEER:backpressure PASS seq=3 dir_fwd=2 dir_rev=2 id_fwd=0x33 id_rev=0x6/0x7\n");
        return 0;
    } else if (!strcmp(scenario, "queue_full")) {
        BridgeTxn rt;
        if (pop_rev(h, &rt, 3000) != 0) return 1;
        if (rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8) return 1;
        sleep_ms(400); /* keep queue busy while qemu_soc attempts a second request */
        if (push_rev_rsp(h, rt.seq, AXI_RESP_OKAY, 0xfeedfacecafebeefULL) != 0) return 1;
        if (pop_rev(h, &rt, 5000) != 0) return 1;
        if (rt.seq != 2 || rt.addr != 0x40000010ULL || rt.size != 8) {
            fprintf(stderr, "peer: queue_full bad second req seq=%llu addr=0x%llx\n",
                    (unsigned long long)rt.seq, (unsigned long long)rt.addr);
            return 1;
        }
        if (push_rev_rsp(h, rt.seq, AXI_RESP_OKAY, 0x123456789abcdef0ULL) != 0) return 1;
        printf("AXI_CORE_PEER:queue_full PASS req=2 seq=1,2 busy_rejected=1\n");
        return 0;
    } else if (!strcmp(scenario, "forward_reset")) {
        /* First read is answered with reset abort; second same-master_id read
         * is rejected locally at wrapper (no AXI request); wait until TB drops
         * old R, then third read succeeds. */
        if (push_fwd(h, 1, 0, 0x30, 4, 0, 0, 0) != 0) return 1;
        if (wait_fwd(h, 1, AXI_RESP_SLVERR, 0, 0, NULL) != 0) return 1;
        if (push_fwd(h, 2, 0, 0x30, 4, 0, 0, 0) != 0) return 1;
        if (wait_fwd(h, 2, AXI_RESP_SLVERR, 0, 0, NULL) != 0) return 1;
        if (push_fwd(h, 3, 0, 0x30, 4, 0, 0, 0) != 0) return 1;
        if (wait_fwd(h, 3, AXI_RESP_SLVERR, 0, 0, NULL) != 0) return 1;
        sync_write(sync_dir, "exhausted_done");
        if (wait_file(sync_dir, "old_r_dropped", 5000) != 0) return 1;
        if (push_fwd(h, 4, 0, 0x34, 4, 0, 0, 0) != 0) return 1;
        if (wait_fwd(h, 4, AXI_RESP_OKAY, 1, 0xcafebabeULL, NULL) != 0) return 1;
        sync_write(sync_dir, "seq4_done");
        printf("AXI_CORE_PEER:forward_reset PASS seq=4 aborted=2 exhausted=1 stale_dropped=2\n");
        return 0;
    } else if (!strcmp(scenario, "reverse_reset")) {
        BridgeTxn rt;
        if (pop_rev(h, &rt, 5000) != 0) return 1;
        if (rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8) return 1;
        sync_write(sync_dir, "rev_req");
        if (wait_file(sync_dir, "reset_done", 5000) != 0) return 1;
        uint32_t rsp_fault = __atomic_load_n(&h->dev[0].rsp_fault, __ATOMIC_ACQUIRE);
        uint32_t sync_flags = __atomic_load_n(&h->sync_flags, __ATOMIC_ACQUIRE);
        if (!rsp_fault || !(sync_flags & BRIDGE_SYNC_FAILED)) {
            fprintf(stderr, "peer: reverse_reset missing fault flags rsp_fault=%u sync=0x%x\n",
                    rsp_fault, sync_flags);
            return 1;
        }
        /* Downstream late old response must not complete the post-reset
         * request; DPI fault isolation rejects/ignores it. */
        if (push_rev_rsp(h, rt.seq, AXI_RESP_OKAY, 0xbad) != 0) return 1;
        sync_write(sync_dir, "late_sent");
        printf("AXI_CORE_PEER:reverse_reset PASS seq=1 aborted=1 late_pushed=1 fault_flags=0x%x\n",
               sync_flags);
        return 0;
    } else if (!strcmp(scenario, "peer_exit")) {
        BridgeTxn rt;
        if (pop_rev(h, &rt, 5000) != 0) return 1;
        if (rt.seq != 1 || rt.addr != 0x40000000ULL || rt.size != 8) return 1;
        printf("AXI_CORE_PEER exit seq=1\n");
        fflush(stdout);
        if (gate) sync_write(sync_dir, "peer_exit_done");
        return 0;
    }
    fprintf(stderr, "peer: unknown scenario %s\n", scenario);
    return 2;
}
