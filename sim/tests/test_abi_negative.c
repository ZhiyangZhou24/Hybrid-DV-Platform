/* test_abi_negative.c - L0 negative/boundary/backdoor checks for ABI v3/C API */
#include "dpi_bridge.h"
#include "bridge_abi.h"
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

static int fails;
#define CHECK(c, msg) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", msg); fails++; } } while (0)

int main(void)
{
    const char *shm = "/dev/shm/vcore_abi_neg_shm";
    const char *ram = "/dev/shm/vcore_abi_neg_ram";
    const char *dump = "/tmp/vcore_abi_neg_dump.bin";
    int fd;
    struct stat st;

    unlink(shm);
    fd = open(ram, O_RDWR | O_CREAT | O_TRUNC, 0666);
    CHECK(fd >= 0, "create ram");
    if (fd < 0) return 1;
    CHECK(ftruncate(fd, 4096) == 0, "truncate ram");
    close(fd);

    CHECK(dpi_bridge_attach(shm, -1) == -1, "attach dev -1");
    CHECK(dpi_bridge_attach(shm, BRIDGE_MAX_DEV) == -1, "attach dev max");
    CHECK(dpi_bridge_attach(shm, 0) == 0, "attach dev0");
    CHECK(dpi_bridge_ready(0) == 0, "ready");
    CHECK(stat(shm, &st) == 0 && st.st_size == (off_t)sizeof(BridgeHeader),
          "shm size == sizeof(BridgeHeader)");

    /* invalid dev / signal indices are safely rejected/ignored */
    {
        unsigned long long seq;
        int sz, len, wr, attr, mid;
        long long unsigned addr, wd, ws, ts;
        CHECK(dpi_bridge_poll_txn(99, &seq, &addr, &sz, &len, &wr, &wd, &ws,
                                  &attr, &mid, &ts) == 0, "poll invalid dev");
        dpi_bridge_rsp_txn(99, 1, 0, 0);
        dpi_bridge_set_signal(-1, 1);
        dpi_bridge_set_signal(BRIDGE_MAX_SIGNALS, 1);
        CHECK(dpi_bridge_get_signal(-1) == 0, "get invalid signal");
        CHECK(dpi_bridge_get_signal_events(BRIDGE_MAX_SIGNALS) == 0,
              "events invalid signal");
        dpi_bridge_set_signal_mask(0xffffffffffffffffULL);
        CHECK(dpi_bridge_get_signal_mask() == 0, "qemu->sv mask initially 0");
    }

    /* RAM invalid accessors */
    CHECK(dpi_bridge_ram_valid(0, 8) == 0, "ram invalid before map");
    CHECK(dpi_bridge_ram_read64(0) == 0, "ram read before map");
    dpi_bridge_ram_write64(0, 0xdead, 0xff);
    CHECK(dpi_bridge_ram_map("/nonexistent_ram_file") < 0, "ram_map missing");

    dpi_bridge_set_ram(0x40000000ULL, 4096);
    CHECK(dpi_bridge_ram_map(ram) == 0, "ram_map valid");
    CHECK(dpi_bridge_ram_valid(0, 4096) == 1, "ram valid full");
    CHECK(dpi_bridge_ram_valid(4095, 2) == 0, "ram invalid tail");
    dpi_bridge_ram_write64(0x100, 0x1122334455667788ULL, 0xff);
    CHECK(dpi_bridge_ram_read64(0x100) == 0x1122334455667788ULL, "ram rw64");
    CHECK(dpi_bridge_ram_dump_file(dump, 0x100, 8) == 0, "ram dump");
    dpi_bridge_ram_write64(0x100, 0, 0xff);
    CHECK(dpi_bridge_ram_load_file(dump, 0x100) == 0, "ram load");
    CHECK(dpi_bridge_ram_read64(0x100) == 0x1122334455667788ULL, "ram load verify");
    CHECK(dpi_bridge_ram_dump_file(dump, 4000, 200) < 0, "ram dump oor");
    unlink(dump);
    /* INC-05: actual mapped length + declared base/size/session binding. */
    dpi_bridge_set_ram(0x40000000ULL, 8192);
    CHECK(dpi_bridge_ram_valid(0, 4096) == 0, "declared grow invalidates mapping");
    CHECK(dpi_bridge_ram_valid(4096, 1) == 0, "grow beyond actual map rejected");
    CHECK(dpi_bridge_ram_map(ram) < 0, "remap with oversized declaration fails");
    CHECK(dpi_bridge_ram_valid(0, 4096) == 0, "failed remap leaves no mapping");
    dpi_bridge_set_ram(0x40000000ULL, 4096);
    CHECK(dpi_bridge_ram_map(ram) == 0, "restore 4KiB mapping");
    CHECK(dpi_bridge_ram_valid(0, 4096) == 1, "restored mapping valid");
    dpi_bridge_set_ram(0x40001000ULL, 4096);
    CHECK(dpi_bridge_ram_valid(0, 1) == 0, "base change invalidates old map");
    dpi_bridge_set_ram(0x40000000ULL, 4096);
    CHECK(dpi_bridge_ram_map(ram) == 0, "remap original base after change");
    CHECK(dpi_bridge_ram_valid(0, 4096) == 1, "original base mapping valid");
    CHECK(dpi_bridge_ram_read_byte(0x100) >= 0, "byte access after restore");

    /* ring-full via separate mapping of the same shm */
    fd = open(shm, O_RDWR);
    CHECK(fd >= 0, "open shm");
    if (fd >= 0) {
        BridgeHeader *h = mmap(NULL, sizeof(*h), PROT_READ | PROT_WRITE,
                               MAP_SHARED, fd, 0);
        close(fd);
        CHECK(h != MAP_FAILED, "mmap shm");
        if (h != MAP_FAILED) {
            BridgeDev *d = &h->dev[0];
            BridgeTxn t;
            int i;
            memset(&t, 0, sizeof(t));
            for (i = 0; i < (int)BRIDGE_TXN_QDEPTH; i++) {
                t.seq = (uint32_t)(i + 1);
                CHECK(bridge_dev_req_push(d, &t) == 0, "ring push");
            }
            CHECK(bridge_dev_req_push(d, &t) != 0, "ring full rejects");
            /* corrupt magic/version and re-attach -> reinitialise */
            __atomic_store_n(&h->magic, 0x12345678u, __ATOMIC_RELEASE);
            __atomic_store_n(&h->version, 99u, __ATOMIC_RELEASE);
            CHECK(dpi_bridge_attach(shm, 0) == 0, "attach after corrupt");
            CHECK(h->magic == BRIDGE_MAGIC && h->version == BRIDGE_VERSION,
                  "reinit header");
            CHECK(h->dev[0].req_head == 0 && h->dev[0].req_tail == 0,
                  "rings reset on attach");
            /* Exercise both escape paths at a blocked SV window, then make
             * sure an overrun fails instead of becoming silent drift. */
            CHECK(!(h->caps & BRIDGE_CAP_QUANTUM), "no clock by default");
            dpi_bridge_quantum_control(0);
            CHECK(h->caps & BRIDGE_CAP_QUANTUM, "clocked harness capability");
            h->sync_quantum_ns = 1000;
            h->sync_flags = BRIDGE_SYNC_QUANTUM;
            CHECK(dpi_bridge_observe_tick(10000000) == 0 && h->sv_time_ps == 0,
                  "SV epoch removes startup time");
            CHECK(bridge_dev_req_push(d, &t) == 0, "queue at boundary");
            CHECK(dpi_bridge_observe_tick(10500000) == 0, "queued MMIO advances");
            unsigned long long seq;
            CHECK(dpi_bridge_poll_txn(0, &seq, NULL, NULL, NULL, NULL, NULL,
                                      NULL, NULL, NULL, NULL), "begin service");
            CHECK(dpi_bridge_observe_tick(10504000) == 0 &&
                  h->sv_lead_ns == 504, "in-flight MMIO advances");
            dpi_bridge_rsp_txn(0, seq, 0, 0);
            h->qemu_time_ns = 500;
            CHECK(dpi_bridge_observe_tick(10508000) == 0, "next grant");
            CHECK(dpi_bridge_observe_tick(11504000) < 0 &&
                  (h->sync_flags & BRIDGE_SYNC_FAILED) && d->rsp_fault,
                  "overflow fails slot");
            munmap(h, sizeof(*h));
        }
    }
    unlink(ram);
    unlink(shm);
    if (fails == 0) printf("ABI_NEGATIVE_TEST: PASS\n");
    else printf("ABI_NEGATIVE_TEST: FAIL (%d)\n", fails);
    return fails ? 1 : 0;
}
