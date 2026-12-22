/* Fixed MMIO workload and virtual-time driver tests on the test regbank. */
#include "irq_support.h"
#define REG(offset) (*(volatile u32 *)(DUT_BASE + (offset)))

#ifndef INTERVAL_ONLY
static u64 ticks(void)
{
    u64 v;
    asm volatile("isb; mrs %0, cntvct_el0" : "=r"(v) :: "memory");
    return v;
}

static u64 us(u32 n)
{
    u64 hz;
    asm volatile("mrs %0, cntfrq_el0" : "=r"(hz));
    return hz * n / 1000000;
}

static int poll_ready(u32 cycles, u64 budget)
{
    REG(0x58) = cycles;
    u64 start = ticks();
    for (;;) {
        u32 ready = REG(0x58);
        if (ticks() - start >= budget) return 0;
        if (ready) return 1;
    }
}

static int driver_test(void)
{
    asm volatile("msr vbar_el1, %0; isb" :: "r"((u64)vectors) : "memory");
    g_irq_count = 0;
    gic_init();
    asm volatile("msr daifclr, #2; isb" ::: "memory");

    /* 4 us and 32 us completion delays, identical 12 us deadline. */
    if (!poll_ready(1000, us(12)) || poll_ready(8000, us(12))) return 1;
    uart_puts("TIMING_POLL ready=1 timeout=1\n");

    /* Feed once after 20 us. At 40 us only the original deadline has passed. */
    for (int i = 0; i < 2; i++) {
        REG(0x60) = 8000;
        u64 start = ticks();
        while (ticks() - start < us(20)) {}
        if (g_irq_count) return 2;
    }
    asm volatile("msr daifset, #2; isb" ::: "memory");
    if (!g_irq_count) asm volatile("wfi" ::: "memory");
    asm volatile("msr daifclr, #2; isb" ::: "memory");
    if (!wait_count(1) || g_irq_count != 1 || g_last_intid != INTID_DUT) return 3;
    uart_puts("TIMING_WATCHDOG count=1\n");

    REG(0x68) = 1;
    if (!wait_count(2) || g_last_intid != INTID_DUT) return 4;
    u64 start = ticks();
    while (ticks() - start < us(12)) {}
    if (g_irq_count != 2) return 5;
    uart_puts("TIMING_BURST count=2\n");
    return 0;
}
#endif

int main(void)
{
#ifdef INTERVAL_ONLY
    /* At icount shift=3, 125 instruction intervals equal 1000 ns. */
    for (u32 i = 0; i < 256; i += 2) {
        asm volatile("str %w0, [%2]\n.rept 124\nnop\n.endr\nstr %w1, [%2]"
                     :: "r"(i), "r"(i+1), "r"(DUT_BASE + 0x50) : "memory");
    }
    int rc = REG(0x50) != 255;
#else
    int rc = driver_test();
#endif
    REG(0xf004) = rc;
    uart_puts(rc ? "TIMING FAIL\n" : "TIMING PASS\n");
    for (;;) asm volatile("wfi");
}
