/* Peer for qemu_axi_master bridge integration test: acts as QEMU dev0 forward
 * client through the ABI v3 shared-memory rings (no reverse slot needed). */
#include "bridge_abi.h"
#include <stdint.h>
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
static uint64_t next_seq = 1;

static int send_txn(const char *name, int write, uint64_t addr, unsigned size,
                    uint64_t wdata, uint64_t wstrb, unsigned exp_resp,
                    uint64_t exp_rdata, int check_rdata) {
    BridgeDev *d = &h->dev[0];
    BridgeTxn t; BridgeRsp r;
    memset(&t, 0, sizeof(t));
    t.seq = next_seq++;
    t.addr = addr; t.size = size; t.len = 1;
    t.flags = write ? BRIDGE_TXN_F_WRITE : 0;
    t.wdata = wdata; t.wstrb = wstrb;
    if (bridge_dev_req_push(d, &t) != 0) {
        fprintf(stderr, "peer: push failed for %s\n", name); return 1;
    }
    int64_t deadline = now_ms() + 5000;
    while (now_ms() < deadline) {
        if (bridge_dev_rsp_pop(d, &r)) {
            if (r.seq != t.seq) {
                fprintf(stderr, "peer: %s rsp seq mismatch got=%llu exp=%llu\n", name,
                        (unsigned long long)r.seq, (unsigned long long)t.seq);
                return 1;
            }
            if (r.resp != exp_resp) {
                fprintf(stderr, "peer: %s resp mismatch got=%u exp=%u\n", name, r.resp, exp_resp);
                return 1;
            }
            if (!write && check_rdata && r.rdata != exp_rdata) {
                fprintf(stderr, "peer: %s rdata mismatch got=0x%llx exp=0x%llx\n", name,
                        (unsigned long long)r.rdata, (unsigned long long)exp_rdata);
                return 1;
            }
            printf("AXI_MASTER_PEER %s PASS resp=%u%s\n", name, r.resp,
                   write ? "" : "");
            return 0;
        }
        usleep(50);
    }
    fprintf(stderr, "peer: timeout waiting %s response\n", name);
    return 1;
}

int main(int argc, char **argv) {
    const char *shm = argc > 1 ? argv[1] : "/dev/shm/uvm_bridge";
    int fd = open(shm, O_RDWR);
    if (fd < 0) { perror("open shm"); return 1; }
    h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (h == MAP_FAILED) { perror("mmap"); return 1; }
    int64_t deadline = now_ms() + 5000;
    while (now_ms() < deadline) {
        if (__atomic_load_n(&h->ready, __ATOMIC_ACQUIRE) && h->magic == BRIDGE_MAGIC &&
            h->version == BRIDGE_VERSION) break;
        usleep(100);
    }
    if (now_ms() >= deadline) { fprintf(stderr, "peer: timeout waiting ready\n"); return 1; }

    /* 4-byte lane0 write/read, lane4 narrow write/read, SLVERR read,
     * 32-bit high-address DECERR (no AXI transaction), debug finish. */
    if (send_txn("write_0x20", 1, 0x20, 4, 0x11223344ULL, 0x0f, 0, 0, 0)) return 1;
    if (send_txn("read_0x20", 0, 0x20, 4, 0, 0, 0, 0x11223344ULL, 1)) return 1;
    if (send_txn("write_0x24", 1, 0x24, 4, 0xaabbccddULL, 0xf0, 0, 0, 0)) return 1;
    if (send_txn("read_0x24", 0, 0x24, 4, 0, 0, 0, 0xaabbccddULL, 1)) return 1;
    if (send_txn("read_slverr", 0, 0xe0, 4, 0, 0, 2, 0, 0)) return 1;
    if (send_txn("high_addr_decerr", 0, 0x100000000ULL, 4, 0, 0, 3, 0, 0)) return 1;
    if (send_txn("debug_finish", 1, 0xf004, 4, 0, 0, 0, 0, 0)) return 1;
    printf("AXI_MASTER_PEER: PASS\n");
    return 0;
}
