/* C peer for AXI2 S2-R1-01 Bridge reset tests. Acts as QEMU forward client. */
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
static BridgeHeader *h;
static BridgeDev *d;
static uint64_t next_seq = 1;
static int active_scenario = 0;

static int wait_rsp(const char *name, uint64_t seq, int exp_resp,
                    uint64_t exp_rdata, int check_data, int64_t *elapsed) {
    BridgeRsp r;
    int64_t t0 = now_ms(), deadline = t0 + 1000;
    while (now_ms() < deadline) {
        if (bridge_dev_rsp_pop(d, &r)) {
            int64_t dt = now_ms() - t0;
            if (elapsed) *elapsed = dt;
            if (r.seq != seq) {
                fprintf(stderr, "reset peer: %s seq mismatch got=%llu exp=%llu\n",
                        name, (unsigned long long)r.seq, (unsigned long long)seq);
                return 1;
            }
            if (r.resp != (unsigned)exp_resp) {
                fprintf(stderr, "reset peer: %s resp mismatch got=%u exp=%d\n",
                        name, r.resp, exp_resp);
                return 1;
            }
            if (check_data && r.rdata != exp_rdata) {
                fprintf(stderr, "reset peer: %s rdata mismatch got=0x%llx exp=0x%llx\n",
                        name, (unsigned long long)r.rdata, (unsigned long long)exp_rdata);
                return 1;
            }
            printf("AXI_MASTER_RESET_PEER %s PASS seq=%llu resp=%u elapsed_ms=%lld\n",
                   name, (unsigned long long)r.seq, r.resp, (long long)dt);
            return 0;
        }
        usleep(50);
    }
    fprintf(stderr, "reset peer: timeout waiting %s response (seq=%llu)\n",
            name, (unsigned long long)seq);
    return 1;
}

static int send_txn(const char *name, int write, uint64_t addr, unsigned size,
                    uint64_t wdata, uint64_t wstrb, int exp_resp,
                    uint64_t exp_rdata, int check_data, int64_t *elapsed) {
    BridgeTxn t;
    memset(&t, 0, sizeof(t));
    t.seq = next_seq++;
    t.addr = addr; t.size = size; t.len = 1;
    t.flags = write ? BRIDGE_TXN_F_WRITE : 0;
    if (active_scenario == 13 || active_scenario == 14)
        t.master_id = (t.seq == 2) ? 0x4u : 0x5u; /* cross-master_id */
    else if (active_scenario == 16 || active_scenario == 17)
        t.master_id = 0u; /* IDW=1 exhaustion/wrap scenarios */
    else
        t.master_id = 0x5u; /* same Bridge/AXI requester ID across reset */
    t.wdata = wdata; t.wstrb = wstrb;
    if (bridge_dev_req_push(d, &t) != 0) {
        fprintf(stderr, "reset peer: push failed %s\n", name); return 1;
    }
    return wait_rsp(name, t.seq, exp_resp, exp_rdata, check_data, elapsed);
}

static int check_no_extra(const char *name, int wait_ms) {
    int64_t deadline = now_ms() + wait_ms;
    while (now_ms() < deadline) {
        if (bridge_dev_rsp_peek(d, NULL)) {
            BridgeRsp r;
            bridge_dev_rsp_peek(d, &r);
            fprintf(stderr, "reset peer: duplicate/extra response in %s seq=%llu resp=%u\n",
                    name, (unsigned long long)r.seq, r.resp);
            return 1;
        }
        usleep(100);
    }
    return 0;
}

int main(int argc, char **argv) {
    int scenario = 0;
    const char *shm = NULL;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--scenario") && i + 1 < argc) scenario = atoi(argv[++i]);
        else if (!shm) shm = argv[i];
    }
    if (!shm) shm = "/dev/shm/uvm_bridge";
    active_scenario = scenario;
    int fd = open(shm, O_RDWR);
    if (fd < 0) { perror("open shm"); return 1; }
    h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (h == MAP_FAILED) { perror("mmap"); return 1; }
    d = &h->dev[0];
    int64_t deadline = now_ms() + 5000;
    while (now_ms() < deadline) {
        if (__atomic_load_n(&h->ready, __ATOMIC_ACQUIRE) && h->magic == BRIDGE_MAGIC &&
            h->version == BRIDGE_VERSION) break;
        usleep(100);
    }
    if (now_ms() >= deadline) { fprintf(stderr, "reset peer: timeout ready\n"); return 1; }
    int64_t elapsed = 0;
    int rc = 0;
    switch (scenario) {
    case 1: /* cancel before AXI emit: DECERR */
        rc = send_txn("scenario1_cancel", 1, 0x40, 4, 0x11223344ULL, 0x0f, 3, 0, 0, &elapsed);
        break;
    case 2: case 3: case 4: /* write in flight/abort: SLVERR */
        rc = send_txn("scenario_inflight_write", 1, 0x40, 4, 0xdeadbeefULL, 0x0f, 2, 0, 0, &elapsed);
        break;
    case 5: case 7: /* read in flight/abort or late: SLVERR */
        rc = send_txn("scenario_inflight_read", 0, 0x40, 4, 0, 0, 2, 0, 0, &elapsed);
        break;
    case 6: /* completed R before Bridge reply: actual OKAY + data */
        rc = send_txn("scenario6_complete", 0, 0x24, 4, 0, 0, 0, 0x55667788ULL, 1, &elapsed);
        break;
    case 8: /* abort then new-session recovery read */
        rc = send_txn("scenario8_abort", 1, 0x40, 4, 0xcafef00dULL, 0x0f, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(5000);
            rc = send_txn("scenario8_new_session", 0, 0x24, 4, 0, 0, 0, 0x55667788ULL, 1, &elapsed);
        }
        break;
    case 9: /* S2-R2-01: R handshake complete, reset on first falling edge */
        rc = send_txn("scenario9_r_edge_complete", 0, 0x24, 4, 0, 0, 0, 0x55667788ULL, 1, &elapsed);
        break;
    case 10: /* S2-R2-01: B handshake complete, reset on first falling edge */
        rc = send_txn("scenario10_b_edge_complete", 1, 0x24, 4, 0xaabbccddULL, 0xf0, 0, 0, 0, &elapsed);
        break;
    case 11: /* S2-R2-02: same-ID two reads; old R overlaps new read */
        rc = send_txn("scenario11_abort_read", 0, 0x20, 4, 0, 0, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(5000);
            rc = send_txn("scenario11_new_read", 0, 0x24, 4, 0, 0, 0, 0x55667788ULL, 1, &elapsed);
        }
        break;
    case 12: /* S2-R2-02: same-ID two writes; old B overlaps new write */
        rc = send_txn("scenario12_abort_write", 1, 0x20, 4, 0xdeadbeefULL, 0x0f, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(5000);
            rc = send_txn("scenario12_new_write", 1, 0x24, 4, 0xaabbccddULL, 0xf0, 0, 0, 0, &elapsed);
        }
        break;
    case 13: /* S2-R3-01: cross-master_id two reads; old R overlaps new read */
        rc = send_txn("scenario13_abort_read", 0, 0x20, 4, 0, 0, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(5000);
            rc = send_txn("scenario13_new_read", 0, 0x24, 4, 0, 0, 0, 0x55667788ULL, 1, &elapsed);
        }
        break;
    case 14: /* S2-R3-01: cross-master_id two writes; old B overlaps new write */
        rc = send_txn("scenario14_abort_write", 1, 0x20, 4, 0xdeadbeefULL, 0x0f, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(5000);
            rc = send_txn("scenario14_new_write", 1, 0x24, 4, 0xaabbccddULL, 0xf0, 0, 0, 0, &elapsed);
        }
        break;
    case 15: /* consecutive read aborts; two stale Rs drained before new R */
        rc = send_txn("scenario15_abort1", 0, 0x20, 4, 0, 0, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(3000);
            rc = send_txn("scenario15_abort2", 0, 0x24, 4, 0, 0, 2, 0, 0, &elapsed);
        }
        if (!rc) {
            usleep(3000);
            rc = send_txn("scenario15_new_read", 0, 0x28, 4, 0, 0, 0, 0x12345678ULL, 1, &elapsed);
        }
        break;
    case 16: /* IDW=1 read exhaustion/wrap/recovery */
        rc = send_txn("scenario16_abort1", 0, 0x20, 4, 0, 0, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(3000);
            rc = send_txn("scenario16_abort2", 0, 0x24, 4, 0, 0, 2, 0, 0, &elapsed);
        }
        if (!rc) {
            usleep(3000);
            rc = send_txn("scenario16_exhausted", 0, 0x28, 4, 0, 0, 2, 0, 0, &elapsed);
        }
        if (!rc) {
            usleep(10000);
            rc = send_txn("scenario16_recovered", 0, 0x24, 4, 0, 0, 0, 0x55667788ULL, 1, &elapsed);
        }
        break;
    case 17: /* IDW=1 write exhaustion/wrap/recovery */
        rc = send_txn("scenario17_abort1", 1, 0x20, 4, 0xdeadbeefULL, 0x0f, 2, 0, 0, &elapsed);
        if (!rc) {
            usleep(3000);
            rc = send_txn("scenario17_abort2", 1, 0x24, 4, 0xaabbccddULL, 0xf0, 2, 0, 0, &elapsed);
        }
        if (!rc) {
            usleep(3000);
            rc = send_txn("scenario17_exhausted", 1, 0x28, 4, 0x11223344ULL, 0x0f, 2, 0, 0, &elapsed);
        }
        if (!rc) {
            usleep(10000);
            rc = send_txn("scenario17_recovered", 1, 0x24, 4, 0xaabbccddULL, 0xf0, 0, 0, 0, &elapsed);
        }
        break;
    default:
        fprintf(stderr, "reset peer: unknown scenario %d\n", scenario); return 1;
    }
    if (rc) return 1;
    if ((scenario == 1 || scenario == 2 || scenario == 3 || scenario == 4 ||
         scenario == 5 || scenario == 7 || scenario == 9 || scenario == 10) && elapsed > 200) {
        fprintf(stderr, "reset peer: response too slow %lldms (timeout-like)\n",
                (long long)elapsed);
        return 1;
    }
    if (check_no_extra(scenario == 7 ? "scenario7_late" : "scenario", 30)) return 1;
    printf("AXI_MASTER_RESET_PEER: PASS scenario=%d\n", scenario);
    return 0;
}
