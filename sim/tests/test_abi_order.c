/*
 * test_abi_order.c - ABI v3 ordering / field-passthrough / multi-device /
 *                    signal-matrix test (L0, no VCS/QEMU).
 *
 * Parent = SV side (dpi_bridge C library), child = QEMU side (direct shm).
 * Validates:
 *   - 8 outstanding dev0 requests are popped in FIFO order with all fields
 *     (seq/flags/size/len/attr/master_id/addr/wdata/wstrb/timestamp) intact;
 *   - responses come back in order with matching seq/rdata/timestamp;
 *   - dev1 independent ring works concurrently (multi-device isolation);
 *   - bit-signal matrix levels + rising-edge event counters both directions;
 *   - header time/caps/version fields.
 */
#include "dpi_bridge.h"
#include "bridge_abi.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static BridgeHeader *child_hdr;

static int child_open(const char *path)
{
    int fd = open(path, O_RDWR);
    void *p;
    if (fd < 0) return -1;
    p = mmap(NULL, sizeof(BridgeHeader), PROT_READ | PROT_WRITE,
             MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return -1;
    child_hdr = p;
    return 0;
}

static void child_expect_fields(uint32_t seq, const BridgeTxn *t)
{
    uint32_t exp_flags = (seq & 1) ? BRIDGE_TXN_F_WRITE : 0;
    uint32_t exp_size = (uint32_t)(1u << (seq % 4));
    uint32_t exp_len = seq % 3 + 1;
    uint32_t exp_attr = 0x100u + seq;
    uint32_t exp_mid = 0x40u + seq;
    uint64_t exp_addr = 0x100000000ULL + (uint64_t)seq * 8ULL;
    uint64_t exp_wdata = 0x1111222233330000ULL + seq;
    uint64_t exp_wstrb = 0xffULL >> (seq % 8);
    uint64_t exp_ts = 0x5000ULL + seq;
    if (t->seq != seq || t->flags != exp_flags || t->size != exp_size ||
        t->len != exp_len || t->attr != exp_attr || t->master_id != exp_mid ||
        t->addr != exp_addr || t->wdata != exp_wdata ||
        t->wstrb != exp_wstrb || t->timestamp_ps != exp_ts) {
        fprintf(stderr, "field mismatch seq=%u got{seq=%llu flags=0x%x size=%u "
                        "len=%u attr=0x%x mid=0x%x addr=0x%llx wdata=0x%llx "
                        "wstrb=0x%llx ts=%llu}\n",
                seq, (unsigned long long)t->seq, t->flags, t->size, t->len, t->attr, t->master_id,
                (unsigned long long)t->addr, (unsigned long long)t->wdata,
                (unsigned long long)t->wstrb,
                (unsigned long long)t->timestamp_ps);
        _exit(20);
    }
}

static BridgeTxn make_txn(uint32_t seq, int dev)
{
    BridgeTxn t;
    memset(&t, 0, sizeof(t));
    t.seq = seq;
    t.flags = (seq & 1) ? BRIDGE_TXN_F_WRITE : 0;
    t.size = (uint32_t)(1u << (seq % 4));
    t.len = seq % 3 + 1;
    t.attr = 0x100u + seq;
    t.master_id = 0x40u + seq;
    t.addr = 0x100000000ULL + (uint64_t)seq * 8ULL + (dev ? 0x1000ULL : 0);
    t.wdata = 0x1111222233330000ULL + seq;
    t.wstrb = 0xffULL >> (seq % 8);
    t.timestamp_ps = 0x5000ULL + seq;
    return t;
}

static int child_main(const char *path)
{
    int i;
    if (child_open(path) != 0) return 10;
    for (i = 0; i < 5000 && __atomic_load_n(&child_hdr->ready, __ATOMIC_ACQUIRE) != 1; i++)
        usleep(1000);
    if (child_hdr->magic != BRIDGE_MAGIC || child_hdr->version != BRIDGE_VERSION ||
        child_hdr->struct_size != sizeof(BridgeHeader) ||
        child_hdr->sv_time_ps != 777ULL ||
        !(child_hdr->caps & BRIDGE_CAP_TXN_RING) ||
        !(child_hdr->caps & BRIDGE_CAP_SIGNALS) ||
        !(child_hdr->caps & BRIDGE_CAP_MASTER_ATTRS)) {
        fprintf(stderr, "child: header check failed\n");
        return 11;
    }
    /* SV->QEMU signals set by parent before fork */
    if ((child_hdr->signals.sv_to_qemu_level & 1ULL) == 0 ||
        (child_hdr->signals.sv_to_qemu_level & (1ULL << 55)) == 0 ||
        (child_hdr->signals.sv_to_qemu_level & (1ULL << 3)) != 0 ||
        child_hdr->signals.sv_to_qemu_events[3] != 1 ||
        child_hdr->signals.sv_to_qemu_events[55] != 1) {
        fprintf(stderr, "child: sv->qemu signal check failed\n");
        return 12;
    }

    BridgeDev *d0 = &child_hdr->dev[0];
    /* 1) queue 8 outstanding requests on dev0 */
    for (i = 1; i <= 8; i++) {
        BridgeTxn t = make_txn((uint32_t)i, 0);
        if (bridge_dev_req_push(d0, &t) != 0) {
            fprintf(stderr, "child: push %d failed\n", i);
            return 13;
        }
    }
    /* 2) drain 8 responses in FIFO order */
    for (i = 1; i <= 8; i++) {
        BridgeRsp r;
        int spins = 0;
        while (!bridge_dev_rsp_pop(d0, &r)) {
            if (++spins > 500000) {
                fprintf(stderr, "child: timeout rsp %d\n", i);
                return 14;
            }
            usleep(50);
        }
        BridgeTxn t = make_txn((uint32_t)i, 0);
        uint64_t exp_data = t.wdata ^ 0xDEADBEEFCAFE0000ULL ^ (uint64_t)i;
        if (r.seq != (uint32_t)i || r.resp != AXI_RESP_OKAY ||
            r.rdata != exp_data || r.timestamp_ps != 777ULL) {
            fprintf(stderr, "child: rsp %d mismatch seq=%llu data=0x%llx ts=%llu\n",
                    i, (unsigned long long)r.seq, (unsigned long long)r.rdata,
                    (unsigned long long)r.timestamp_ps);
            return 15;
        }
    }

    /* 3) child drives QEMU->SV signals (lines 0 and 6) */
    __atomic_fetch_or(&child_hdr->signals.qemu_to_sv_level, 1ULL << 0,
                      __ATOMIC_ACQ_REL);
    __atomic_fetch_add(&child_hdr->signals.qemu_to_sv_events[0], 1u, __ATOMIC_RELEASE);
    __atomic_fetch_or(&child_hdr->signals.qemu_to_sv_level, 1ULL << 6,
                      __ATOMIC_ACQ_REL);
    __atomic_fetch_add(&child_hdr->signals.qemu_to_sv_events[6], 3u, __ATOMIC_RELEASE);

    /* 4) dev1 independent request/response */
    {
        BridgeTxn t = make_txn(1, 1);
        BridgeDev *d1 = &child_hdr->dev[1];
        BridgeRsp r;
        int spins = 0;
        if (bridge_dev_req_push(d1, &t) != 0) return 16;
        while (!bridge_dev_rsp_pop(d1, &r)) {
            if (++spins > 500000) {
                fprintf(stderr, "child: timeout dev1 rsp\n");
                return 17;
            }
            usleep(50);
        }
        if (r.seq != 1 || r.resp != AXI_RESP_OKAY ||
            r.rdata != (t.wdata ^ 0x123456789ULL)) {
            fprintf(stderr, "child: dev1 rsp mismatch\n");
            return 18;
        }
    }
    printf("abi_order child: OK\n");
    return 0;
}

int main(int argc, char **argv)
{
    const char *path = "/dev/shm/uvm_abi_order_test";
    pid_t pid;
    int status = 0;
    int i;

    if (argc > 1) path = argv[1];
    unlink(path);
    if (dpi_bridge_attach(path, 0) != 0) {
        fprintf(stderr, "parent: attach failed\n");
        return 1;
    }
    dpi_bridge_ready(0);
    dpi_bridge_set_sim_time(777);
    dpi_bridge_set_signal(0, 1);
    dpi_bridge_set_signal(3, 1);
    dpi_bridge_set_signal(3, 0);
    dpi_bridge_set_signal(55, 1);

    pid = fork();
    if (pid < 0) {
        perror("fork");
        return 1;
    }
    if (pid == 0) {
        _exit(child_main(path));
    }

    /* parent processes dev0 seq 1..8 in order, checking all fields */
    for (i = 1; i <= 8; i++) {
        unsigned long long seq;
        int size, len, is_write, attr, master_id, spins = 0;
        long long unsigned addr, wdata, wstrb, ts;
        while (!dpi_bridge_poll_txn(0, &seq, &addr, &size, &len, &is_write,
                                    &wdata, &wstrb, &attr, &master_id, &ts)) {
            if (++spins > 100000) {
                fprintf(stderr, "parent: timeout req %d\n", i);
                goto fail;
            }
            usleep(50);
        }
        BridgeTxn got;
        memset(&got, 0, sizeof(got));
        got.seq = seq;
        got.flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
        got.size = (uint32_t)size;
        got.len = (uint32_t)len;
        got.attr = (uint32_t)attr;
        got.master_id = (uint32_t)master_id;
        got.addr = addr;
        got.wdata = wdata;
        got.wstrb = wstrb;
        got.timestamp_ps = ts;
        BridgeTxn exp = make_txn((uint32_t)i, 0);
        child_expect_fields((uint32_t)i, &got);
        if (got.addr != exp.addr) goto fail;
        uint64_t rdata = got.wdata ^ 0xDEADBEEFCAFE0000ULL ^ (uint64_t)i;
        dpi_bridge_rsp_txn(0, seq, rdata, AXI_RESP_OKAY);
    }

    /* wait for dev1 request */
    {
        unsigned long long seq;
        int size, len, is_write, attr, master_id, spins = 0;
        long long unsigned addr, wdata, wstrb, ts;
        while (!dpi_bridge_poll_txn(1, &seq, &addr, &size, &len, &is_write,
                                    &wdata, &wstrb, &attr, &master_id, &ts)) {
            if (++spins > 100000) {
                fprintf(stderr, "parent: timeout dev1 req\n");
                goto fail;
            }
            usleep(50);
        }
        BridgeTxn exp = make_txn(1, 1);
        BridgeTxn got;
        memset(&got, 0, sizeof(got));
        got.seq = seq;
        got.flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
        got.size = (uint32_t)size;
        got.len = (uint32_t)len;
        got.attr = (uint32_t)attr;
        got.master_id = (uint32_t)master_id;
        got.addr = addr;
        got.wdata = wdata;
        got.wstrb = wstrb;
        got.timestamp_ps = ts;
        if (got.seq != exp.seq || got.addr != exp.addr ||
            got.wdata != exp.wdata || got.wstrb != exp.wstrb ||
            got.attr != exp.attr || got.master_id != exp.master_id ||
            got.timestamp_ps != exp.timestamp_ps) {
            fprintf(stderr, "parent: dev1 field mismatch\n");
            goto fail;
        }
        /* QEMU->SV signals set by child before dev1 request */
        if (dpi_bridge_get_signal(0) != 1 || dpi_bridge_get_signal(6) != 1 ||
            dpi_bridge_get_signal_events(0) != 1 ||
            dpi_bridge_get_signal_events(6) != 3) {
            fprintf(stderr, "parent: qemu->sv signal check failed (%d %d %u %u)\n",
                    dpi_bridge_get_signal(0), dpi_bridge_get_signal(6),
                    dpi_bridge_get_signal_events(0),
                    dpi_bridge_get_signal_events(6));
            goto fail;
        }
        uint64_t rdata = got.wdata ^ 0x123456789ULL;
        dpi_bridge_rsp_txn(1, seq, rdata, AXI_RESP_OKAY);
    }

    if (waitpid(pid, &status, 0) != pid) {
        perror("waitpid");
        return 1;
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "abi_order: child failed status=%d\n", status);
        unlink(path);
        return 1;
    }
    printf("abi_order: PASS\n");
    unlink(path);
    return 0;

fail:
    kill(pid, 9);
    waitpid(pid, &status, 0);
    unlink(path);
    return 1;
}
