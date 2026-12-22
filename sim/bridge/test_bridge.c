/*
 * test_bridge.c - stand-in for the SystemVerilog side of the bridge.
 *
 * Two uses:
 *   1) M0 self-test (no QEMU needed):  ./test_bridge --selftest
 *      forks a child that plays the QEMU side (futex request/response), while
 *      the parent plays the SV side (poll/rsp), validating the ABI handshake.
 *   2) M1 QEMU test: ./test_bridge [--shm PATH] [--dev N] [--once]
 *      creates the bridge shm, exposes a 64 KiB little-endian register bank
 *      (offset 0 reads 0xdeadbeef), and services requests from QEMU's
 *      axi-proxy device.
 *
 * Build: gcc -std=gnu11 -O2 -I../../shared -o test_bridge test_bridge.c dpi_bridge.c
 */
#include "dpi_bridge.h"
#include "bridge_abi.h"

#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <linux/futex.h>

#define BANK_SIZE 0x10000u

static uint8_t bank[BANK_SIZE];

static void bank_init(void)
{
    memset(bank, 0, sizeof(bank));
    /* offset 0: 0xdeadbeef (little-endian) */
    bank[0] = 0xef; bank[1] = 0xbe; bank[2] = 0xad; bank[3] = 0xde;
}

static long long bank_read(uint32_t off, uint32_t size)
{
    long long v = 0;
    if (off + size > BANK_SIZE) {
        return 0;
    }
    memcpy(&v, bank + off, size);
    return v;
}

static void bank_write(uint32_t off, uint32_t size, uint64_t val)
{
    if (off + size > BANK_SIZE) {
        return;
    }
    memcpy(bank + off, &val, size);
}

/* ---- QEMU-side emulation for --selftest ------------------------------- */

static BridgeHeader *child_hdr;

static int child_attach(const char *path, int dev)
{
    int fd = open(path, O_RDWR);
    void *p;

    if (fd < 0) {
        return -1;
    }
    p = mmap(NULL, sizeof(BridgeHeader), PROT_READ | PROT_WRITE,
             MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) {
        return -1;
    }
    child_hdr = p;
    (void)dev;
    return 0;
}

static uint32_t child_seq;

static uint64_t child_xfer(int dev, uint32_t off, unsigned size, int is_write,
                           uint64_t wdata, uint32_t *resp)
{
    BridgeDev *d = &child_hdr->dev[dev];
    BridgeTxn t;
    BridgeRsp r;
    uint32_t seq = ++child_seq;

    memset(&t, 0, sizeof(t));
    t.seq = seq;
    t.flags = is_write ? BRIDGE_TXN_F_WRITE : 0;
    t.size = size;
    t.len = 1;
    t.addr = off;
    t.wdata = wdata;
    t.wstrb = 0xffu;
    if (bridge_dev_req_push(d, &t) != 0) {
        fprintf(stderr, "child: req ring full\n");
        return 0;
    }
    for (;;) {
        uint32_t wake;

        if (bridge_dev_rsp_peek(d, &r)) {
            if (r.seq != seq) {
                fprintf(stderr, "child: rsp seq %llu != %u\n", (unsigned long long)r.seq, seq);
                _exit(7);
            }
            bridge_dev_rsp_pop(d, &r);
            break;
        }
        wake = __atomic_load_n(&d->rsp_wake, __ATOMIC_ACQUIRE);
        if (bridge_dev_rsp_peek(d, &r)) {
            continue;
        }
        syscall(SYS_futex, (uint32_t *)&d->rsp_wake, FUTEX_WAIT, wake,
                NULL, NULL, 0);
    }
    *resp = r.resp;
    return r.rdata;
}

static int selftest_rings(int dev)
{
    BridgeTxn t;
    BridgeRsp r;
    BridgeDev *d;
    int i;
    BridgeDev local;

    (void)dev;
    memset(&local, 0, sizeof(local));
    d = &local;
    for (i = 0; i < (int)BRIDGE_TXN_QDEPTH; i++) {
        memset(&t, 0, sizeof(t));
        t.seq = (uint32_t)(i + 1);
        if (bridge_dev_req_push(d, &t) != 0) {
            fprintf(stderr, "selftest_rings: push %d unexpectedly failed\n", i);
            return 1;
        }
    }
    memset(&t, 0, sizeof(t));
    if (bridge_dev_req_push(d, &t) == 0) {
        fprintf(stderr, "selftest_rings: overflow push succeeded\n");
        return 1;
    }
    for (i = 0; i < (int)BRIDGE_TXN_QDEPTH; i++) {
        if (!bridge_dev_req_pop(d, &t) || t.seq != (uint32_t)(i + 1)) {
            fprintf(stderr, "selftest_rings: pop %d mismatch\n", i);
            return 1;
        }
    }
    if (bridge_dev_req_pop(d, &t)) {
        fprintf(stderr, "selftest_rings: pop on empty succeeded\n");
        return 1;
    }
    for (i = 0; i < (int)BRIDGE_RSP_QDEPTH; i++) {
        memset(&r, 0, sizeof(r));
        r.seq = (uint32_t)(i + 1);
        r.rdata = (uint64_t)(0x1000 + i);
        if (bridge_dev_rsp_push(d, &r) != 0) {
            fprintf(stderr, "selftest_rings: rsp push %d failed\n", i);
            return 1;
        }
    }
    if (bridge_dev_rsp_push(d, &r) == 0) {
        fprintf(stderr, "selftest_rings: rsp overflow push succeeded\n");
        return 1;
    }
    for (i = 0; i < (int)BRIDGE_RSP_QDEPTH; i++) {
        if (!bridge_dev_rsp_pop(d, &r) || r.seq != (uint32_t)(i + 1) ||
            r.rdata != (uint64_t)(0x1000 + i)) {
            fprintf(stderr, "selftest_rings: rsp pop %d mismatch\n", i);
            return 1;
        }
    }
    /* wrap-around test */
    for (i = 0; i < 5; i++) {
        memset(&t, 0, sizeof(t));
        t.seq = (uint32_t)(100 + i);
        if (bridge_dev_req_push(d, &t) != 0) return 1;
    }
    for (i = 0; i < 5; i++) {
        if (!bridge_dev_req_pop(d, &t) || t.seq != (uint32_t)(100 + i)) return 1;
    }
    return 0;
}

static int run_selftest(const char *path, int dev)
{
    pid_t pid;
    int status = 0;

    unlink(path);
    if (dpi_bridge_attach(path, dev) != 0) {
        fprintf(stderr, "selftest: SV attach failed\n");
        return 1;
    }
    if (selftest_rings(dev) != 0) {
        return 1;
    }
    dpi_bridge_ready(dev);
    dpi_bridge_set_sim_time((long long unsigned)12345);

    /* Verify IRQ reserved line is not clobbered by generic vector writes.
     * Abstract sequence with IRQ bit active and generic bit 1 toggled:
     * 1 (IRQ only) -> 3 (IRQ+generic) -> 1 (IRQ only). */
    {
        int hfd = open(path, O_RDWR);
        BridgeHeader *ph = NULL;
        if (hfd >= 0) {
            ph = (BridgeHeader *)mmap(NULL, sizeof(BridgeHeader),
                                      PROT_READ | PROT_WRITE, MAP_SHARED,
                                      hfd, 0);
        }
        if (ph == NULL || ph == MAP_FAILED) {
            fprintf(stderr, "selftest: failed to map bridge header for signal check\n");
            if (hfd >= 0) close(hfd);
            return 1;
        }
        dpi_bridge_observe_tick(777);
        if (ph->sv_time_ps != 12345) return 1;
        ph->sync_flags = BRIDGE_SYNC_OBSERVE;
        dpi_bridge_observe_tick(5555000);
        if (ph->sv_time_ps != 5555000 || ph->sync_quantum_ns != 0) return 1;
        ph->sync_flags = 0;
        dpi_bridge_observe_tick(6666000);
        if (ph->sv_time_ps != 5555000) return 1;
        dpi_bridge_set_sim_time(12345);
        dpi_bridge_set_signal_mask(0);
        dpi_bridge_set_irq(0, 0);
        dpi_bridge_set_irq(0, 1);
        uint32_t ev_irq0 = __atomic_load_n(
            &ph->signals.sv_to_qemu_events[BRIDGE_IRQ_BASE],
            __ATOMIC_ACQUIRE);
        uint64_t lvl1 = __atomic_load_n(&ph->signals.sv_to_qemu_level,
                                        __ATOMIC_ACQUIRE);
        dpi_bridge_set_signal_mask(1ULL << 1);
        uint64_t lvl3 = __atomic_load_n(&ph->signals.sv_to_qemu_level,
                                        __ATOMIC_ACQUIRE);
        dpi_bridge_set_signal_mask(0);
        uint64_t lvl1b = __atomic_load_n(&ph->signals.sv_to_qemu_level,
                                         __ATOMIC_ACQUIRE);
        uint64_t irqbit = 1ULL << BRIDGE_IRQ_BASE;
        int seq_ok = ((lvl1 & irqbit) != 0) &&
                     ((lvl1b & irqbit) != 0) &&
                     ((lvl3 & irqbit) != 0) &&
                     ((lvl3 & (1ULL << 1)) != 0) &&
                     ((lvl1b & (1ULL << 1)) == 0) &&
                     (__atomic_load_n(&ph->signals.sv_to_qemu_events[BRIDGE_IRQ_BASE],
                                      __ATOMIC_ACQUIRE) == ev_irq0);
        /* Abstract levels: bit0 = IRQ, bit1 = generic bit1 -> 1,3,1 */
        if (!seq_ok) {
            fprintf(stderr,
                    "selftest: IRQ merge sequence failed lvl1=0x%llx lvl3=0x%llx lvl1b=0x%llx\n",
                    (unsigned long long)lvl1,
                    (unsigned long long)lvl3,
                    (unsigned long long)lvl1b);
            munmap(ph, sizeof(BridgeHeader));
            close(hfd);
            return 1;
        }
        munmap(ph, sizeof(BridgeHeader));
        close(hfd);
    }

    dpi_bridge_set_signal(3, 1);
    dpi_bridge_set_signal(3, 0);
    /* batched mask API: set bits 0, 55, 10 then clear bit 10; IRQ uses bit56 */
    dpi_bridge_set_signal_mask((1ULL << 0) | (1ULL << 55) | (1ULL << 10));
    dpi_bridge_set_signal(10, 0);
    dpi_bridge_set_irq(0, 1);
    dpi_bridge_set_signal_mask((1ULL << 0) | (1ULL << 55));

    pid = fork();
    if (pid < 0) {
        perror("fork");
        return 1;
    }
    if (pid == 0) {
        /* child: plays QEMU's axi-proxy */
        uint32_t resp = 0;
        uint64_t r;

        if (child_attach(path, dev) != 0) {
            _exit(2);
        }
        if (child_hdr->version != BRIDGE_VERSION ||
            child_hdr->magic != BRIDGE_MAGIC ||
            child_hdr->sv_time_ps != 12345ull ||
            !(child_hdr->signals.sv_to_qemu_events[3] == 1u) ||
            (child_hdr->signals.sv_to_qemu_level & (1ULL << 3)) != 0 ||
            (child_hdr->signals.sv_to_qemu_level & (1ULL << 0)) == 0 ||
            (child_hdr->signals.sv_to_qemu_level & (1ULL << 55)) == 0 ||
            (child_hdr->signals.sv_to_qemu_level & (1ULL << 10)) != 0 ||
            child_hdr->signals.sv_to_qemu_events[0] != 1u ||
            child_hdr->signals.sv_to_qemu_events[55] != 1u ||
            child_hdr->signals.sv_to_qemu_events[10] != 1u ||
            (child_hdr->signals.sv_to_qemu_level & (1ULL << 56)) == 0 ||
            child_hdr->signals.sv_to_qemu_events[56] != 1u) {
            fprintf(stderr, "child: header/signal/time check failed\n");
            _exit(8);
        }
        __atomic_fetch_or(&child_hdr->signals.qemu_to_sv_level, 1ULL << 5,
                          __ATOMIC_ACQ_REL);
        __atomic_fetch_add(&child_hdr->signals.qemu_to_sv_events[5], 2u,
                           __ATOMIC_RELEASE);
        r = child_xfer(dev, 0, 4, 0, 0, &resp);
        if (resp != AXI_RESP_OKAY || (uint32_t)r != 0xdeadbeef) {
            fprintf(stderr, "child: read0 got 0x%llx resp %u\n",
                    (unsigned long long)r, resp);
            _exit(3);
        }
        r = child_xfer(dev, 0x10, 4, 1, 0x12345678, &resp);
        if (resp != AXI_RESP_OKAY) {
            _exit(4);
        }
        r = child_xfer(dev, 0x10, 4, 0, 0, &resp);
        if (resp != AXI_RESP_OKAY || (uint32_t)r != 0x12345678) {
            fprintf(stderr, "child: readback got 0x%llx\n",
                    (unsigned long long)r);
            _exit(5);
        }
        /* error response path */
        r = child_xfer(dev, 0x1000, 8, 0, 0, &resp);
        if (resp != AXI_RESP_SLVERR) {
            fprintf(stderr, "child: expected SLVERR, got %u\n", resp);
            _exit(6);
        }
        printf("selftest child: OK\n");
        _exit(0);
    }

    /* parent: plays the SV side */
    int sig_checked = 0;
    for (;;) {
        int seq, addr, size, is_write;
        long long wdata;
        int resp = AXI_RESP_OKAY;

        if (!sig_checked && dpi_bridge_get_signal(5) == 1 &&
            dpi_bridge_get_signal_events(5) >= 2 &&
            (dpi_bridge_get_signal_mask() & (1ULL << 5)) != 0) {
            sig_checked = 1;
        }
        if (dpi_bridge_poll(dev, &seq, &addr, &size, &is_write, &wdata)) {
            long long rdata = 0;
            if (addr == 0x1000) {
                resp = AXI_RESP_SLVERR;     /* force an error response */
            } else if (is_write) {
                bank_write((uint32_t)addr, (uint32_t)size, (uint64_t)wdata);
            } else {
                rdata = bank_read((uint32_t)addr, (uint32_t)size);
            }
            dpi_bridge_rsp(dev, seq, rdata, resp);
            continue;
        }
        if (waitpid(pid, &status, WNOHANG) == pid) {
            break;
        }
        usleep(100);
    }
    if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
        fprintf(stderr, "selftest: FAILED (child status %d)\n", status);
        return 1;
    }
    if (!sig_checked) {
        fprintf(stderr, "selftest: FAILED (qemu->sv signal/event check)\n");
        return 1;
    }
    printf("selftest: PASS\n");
    return 0;
}

int main(int argc, char **argv)
{
    const char *shm = "/dev/shm/uvm_bridge";
    int dev = 0, once = 0, selftest = 0;
    int i;

    for (i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--shm") && i + 1 < argc) {
            shm = argv[++i];
        } else if (!strcmp(argv[i], "--dev") && i + 1 < argc) {
            dev = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "--once")) {
            once = 1;
        } else if (!strcmp(argv[i], "--selftest")) {
            selftest = 1;
        } else {
            fprintf(stderr, "usage: %s [--shm PATH] [--dev N] [--once] [--selftest]\n",
                    argv[0]);
            return 2;
        }
    }

    bank_init();

    if (selftest) {
        return run_selftest(shm, dev);
    }

    if (dpi_bridge_attach(shm, dev) != 0) {
        fprintf(stderr, "test_bridge: attach failed\n");
        return 1;
    }
    dpi_bridge_ready(dev);
    printf("[SV] bridge ready: shm=%s dev=%d\n", shm, dev);
    fflush(stdout);

    for (;;) {
        int seq, addr, size, is_write;
        long long wdata, rdata = 0;
        int resp = AXI_RESP_OKAY;

        if (!dpi_bridge_poll(dev, &seq, &addr, &size, &is_write, &wdata)) {
            usleep(50);
            continue;
        }
        if (addr == 0x1000) {
            resp = AXI_RESP_SLVERR;
        } else if (is_write) {
            bank_write((uint32_t)addr, (uint32_t)size, (uint64_t)wdata);
        } else {
            rdata = bank_read((uint32_t)addr, (uint32_t)size);
        }
        printf("[SV] #%d %s addr=0x%04x size=%d wdata=0x%llx -> rdata=0x%llx resp=%d\n",
               seq, is_write ? "WR" : "RD", addr, size, wdata, rdata, resp);
        fflush(stdout);
        dpi_bridge_rsp(dev, seq, rdata, resp);
        if (once) {
            break;
        }
    }
    return 0;
}
