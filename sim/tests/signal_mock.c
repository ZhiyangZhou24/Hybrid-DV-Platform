/* signal_mock.c - QEMU-side peer for tests/signal_tb.sv */
#include "mock_peer.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv)
{
    const char *shm = NULL;
    int i;
    for (i = 1; i < argc; i++)
        if (!strcmp(argv[i], "--shm") && i + 1 < argc) shm = argv[++i];
    if (!shm) { fprintf(stderr, "usage: %s --shm PATH\n", argv[0]); return 2; }

    double deadline = mock_now_s() + 30.0;
    BridgeHeader *h = mock_attach(shm, 0, deadline);
    if (!h) return 5;

    /* Wait for SV->QEMU lines 0/55 set and line7 short pulse event/level. */
    while (mock_now_s() < deadline) {
        uint64_t lvl = __atomic_load_n(&h->signals.sv_to_qemu_level, __ATOMIC_ACQUIRE);
        uint32_t e0 = __atomic_load_n(&h->signals.sv_to_qemu_events[0], __ATOMIC_ACQUIRE);
        uint32_t e55 = __atomic_load_n(&h->signals.sv_to_qemu_events[55], __ATOMIC_ACQUIRE);
        uint32_t e7 = __atomic_load_n(&h->signals.sv_to_qemu_events[7], __ATOMIC_ACQUIRE);
        if ((lvl & ((1ULL << 0) | (1ULL << 55))) ==
                         ((1ULL << 0) | (1ULL << 55)) &&
            (lvl & (1ULL << 7)) == 0 && e0 == 1 && e55 == 1 && e7 == 1)
            break;
        usleep(200);
    }
    {
        uint64_t lvl = __atomic_load_n(&h->signals.sv_to_qemu_level, __ATOMIC_ACQUIRE);
        uint32_t e0 = __atomic_load_n(&h->signals.sv_to_qemu_events[0], __ATOMIC_ACQUIRE);
        uint32_t e55 = __atomic_load_n(&h->signals.sv_to_qemu_events[55], __ATOMIC_ACQUIRE);
        uint32_t e7 = __atomic_load_n(&h->signals.sv_to_qemu_events[7], __ATOMIC_ACQUIRE);
        if ((lvl & ((1ULL << 0) | (1ULL << 55))) !=
                        ((1ULL << 0) | (1ULL << 55)) ||
            (lvl & (1ULL << 7)) != 0 || e0 != 1 || e55 != 1 || e7 != 1) {
            fprintf(stderr, "signal_mock: sv->qemu mismatch lvl=0x%llx e0=%u e55=%u e7=%u\n",
                    (unsigned long long)lvl, e0, e55, e7);
            return 6;
        }
    }

    /* Drive QEMU->SV levels and events (lines 5,6,7). */
    uint64_t levels = (1ULL << 5) | (1ULL << 6) | (1ULL << 7);
    __atomic_store_n(&h->signals.qemu_to_sv_level, levels, __ATOMIC_RELEASE);
    __atomic_store_n(&h->signals.qemu_to_sv_events[5], 3u, __ATOMIC_RELEASE);
    __atomic_store_n(&h->signals.qemu_to_sv_events[6], 1u, __ATOMIC_RELEASE);
    __atomic_store_n(&h->signals.qemu_to_sv_events[7], 2u, __ATOMIC_RELEASE);
    __atomic_fetch_add(&h->signals.qemu_to_sv_seq, 1u, __ATOMIC_RELEASE);
    printf("SIGNAL_MOCK_OK\n");
    munmap(h, sizeof(*h));
    return 0;
}
