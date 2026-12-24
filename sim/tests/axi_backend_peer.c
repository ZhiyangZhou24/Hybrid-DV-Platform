/* Mock reverse responder for AXI2 backend negative tests. */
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

int main(int argc, char **argv) {
    const char *shm = NULL;
    int wrong_seq = 0, no_response = 0, exit_immediately = 0;
    int hold_request = 0, exit_fail = 0, exit_silent = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--wrong-seq")) wrong_seq = 1;
        else if (!strcmp(argv[i], "--no-response")) no_response = 1;
        else if (!strcmp(argv[i], "--exit-immediately")) exit_immediately = 1;
        else if (!strcmp(argv[i], "--hold-request")) hold_request = 1;
        else if (!strcmp(argv[i], "--exit-fail")) exit_fail = 1;
        else if (!strcmp(argv[i], "--exit-silent")) exit_silent = 1;
        else if (!shm) shm = argv[i];
    }
    if (!shm) shm = "/dev/shm/uvm_bridge";
    int fd = open(shm, O_RDWR);
    if (fd < 0) { perror("open shm"); return 1; }
    BridgeHeader *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (h == MAP_FAILED) { perror("mmap"); return 1; }
    int64_t deadline = now_ms() + 3000;
    while (now_ms() < deadline) {
        if (__atomic_load_n(&h->ready, __ATOMIC_ACQUIRE) && h->magic == BRIDGE_MAGIC &&
            __atomic_load_n(&h->dev[BRIDGE_REVERSE_DEV].client_active, __ATOMIC_ACQUIRE) ==
                BRIDGE_REVERSE_OFFER) break;
        usleep(100);
    }
    if (now_ms() >= deadline) { fprintf(stderr, "backend peer: timeout offer\n"); return 1; }
    BridgeDev *rev = &h->dev[BRIDGE_REVERSE_DEV];
    uint32_t offer = BRIDGE_REVERSE_OFFER;
    if (!__atomic_compare_exchange_n(&rev->client_active, &offer, BRIDGE_REVERSE_ACTIVE,
                                     false, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
        fprintf(stderr, "backend peer: CAS failed\n"); return 1;
    }
    BridgeTxn rt;
    deadline = now_ms() + 2000;
    int got = 0;
    while (now_ms() < deadline) {
        if (bridge_dev_req_pop(rev, &rt)) { got = 1; break; }
        usleep(50);
    }
    if (!got) { fprintf(stderr, "backend peer: timeout request\n"); return 1; }
    if (exit_immediately) {
        printf("AXI_BACKEND_PEER exit_immediately seq=%llu\n",
               (unsigned long long)rt.seq);
        fflush(stdout);
        return 0;
    }
    if (exit_fail) {
        printf("AXI_BACKEND_PEER exit_fail seq=%llu\n",
               (unsigned long long)rt.seq);
        fflush(stdout);
        return 1;
    }
    if (exit_silent) {
        fflush(stdout);
        return 0;
    }
    if (hold_request) {
        printf("AXI_BACKEND_PEER hold_request seq=%llu\n",
               (unsigned long long)rt.seq);
        fflush(stdout);
        sleep(10);
        return 0;
    }
    if (no_response) {
        printf("AXI_BACKEND_PEER no_response seq=%llu\n",
               (unsigned long long)rt.seq);
        fflush(stdout);
        usleep(500000);
        return 0;
    }
    BridgeRsp rr;
    memset(&rr, 0, sizeof(rr));
    rr.seq = wrong_seq ? rt.seq + 1 : rt.seq;
    rr.resp = AXI_RESP_OKAY;
    rr.rdata = 0x11223344ULL;
    if (bridge_dev_rsp_push(rev, &rr) != 0) {
        fprintf(stderr, "backend peer: rsp push failed\n"); return 1;
    }
    printf("AXI_BACKEND_PEER %s PASS\n", wrong_seq ? "wrong_seq" : "normal");
    return 0;
}
