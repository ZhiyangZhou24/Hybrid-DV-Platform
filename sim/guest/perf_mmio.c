/*
 * perf_mmio.c - P3 fixed-workload guest MMIO benchmark.
 *
 * Performs PERF_MMIO_ITERS iterations of write+readback to a DUT register
 * (offset 0x10 in the uvm-proxy window), then writes the debug finish
 * register (offset 0xF004) so the SV testbench exits cleanly.
 * Transaction count is fixed: 2*PERF_MMIO_ITERS + 1 (finish).
 */
typedef unsigned int  u32;
typedef unsigned long u64;

#ifndef PERF_MMIO_ITERS
#define PERF_MMIO_ITERS 10000u
#endif

#define DUT_BASE   0x0e000000UL
#define DUT_REG    0x10u
#define DBG_FINISH 0xF004u

int main(void)
{
    u32 i;
    u32 fail = 0;
    volatile u32 *reg = (volatile u32 *)(DUT_BASE + DUT_REG);

    for (i = 0; i < (u32)PERF_MMIO_ITERS; i++) {
        *reg = i;
        if (*reg != i) {
            fail = 1;
            break;
        }
    }

    *(volatile u32 *)(DUT_BASE + DBG_FINISH) = fail;
    for (;;)
        ;
    return 0;
}
