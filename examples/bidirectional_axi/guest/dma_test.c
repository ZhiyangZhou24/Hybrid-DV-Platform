/* AXI-11 bare-metal guest: descriptor-based native AXI DMA example.
 *
 * S3-R1-02 race-safe IRQ flow:
 *   - mask IRQ BEFORE writing CTRL.START (never unmasked during the START
 *     window);
 *   - immediate-completion round: DMA runs while IRQ is masked, guest polls
 *     STATUS until done (controlled window recreates the original race),
 *     then WFI observes completion and unmask delivers the pending IRQ;
 *   - delayed-completion round: after START the guest enters WFI immediately
 *     while IRQ is masked; completion wakes WFI and unmask delivers the IRQ.
 * Both rounds verify DDR destination, M_AXI local SRAM contents and status.
 */
#include "irq_support.h"

#define PROXY_BASE 0x0e000000UL
#define RAM_DESC   0x40000000UL
#define RAM_SRC    0x40001000UL
#define RAM_DST    0x40002000UL

#define REG(off)   (*(volatile u32 *)(PROXY_BASE + (off)))
#define DESC_ADDR  (*(volatile u64 *)RAM_DESC)
#define DMA_LEN    32u
#define NUM_WORDS  4

static const u64 pat[NUM_WORDS] = {
    0x0123456789abcdefUL,
    0xfedcba9876543210UL,
    0x1122334455667788UL,
    0x8877665544332211UL,
};

static void finish(u32 code) { REG(0x0f004) = code; }

static int wait_done_status(u32 want_len)
{
    volatile u32 i;
    for (i = 0; i < 200000u; i++) {
        u32 st = REG(0x00000004);
        if (st & 0x6u) { /* busy=0 done=1 or error=1 */
            return (st & 0x6u) == 0x2u && REG(0x00000020) == want_len;
        }
    }
    return 0;
}

/* Wait for BOTH IRQ delivery and DMA completion; bounded poll avoids any
 * infinite wait if an interrupt is lost or already consumed. */
static int wait_done_and_irq(u32 want_irq, u32 want_len)
{
    volatile u32 i;
    for (i = 0; i < 200000u; i++) {
        u32 st = REG(0x00000004);
        if (g_irq_count >= want_irq && g_last_intid == INTID_DUT &&
            (st & 0x6u) == 0x2u && REG(0x00000020) == want_len)
            return 1;
    }
    return 0;
}

static void prep_transfer(u32 len)
{
    u32 words = len / 8u;
    u32 i;
    DESC_ADDR = RAM_SRC;
    *(volatile u64 *)(RAM_DESC + 8) = RAM_DST;
    *(volatile u64 *)(RAM_DESC + 16) = (u64)len;
    *(volatile u64 *)(RAM_DESC + 24) = 0x55aa55aa12345678UL;
    for (i = 0; i < words; i++) {
        ((volatile u64 *)RAM_SRC)[i] = pat[i];
        ((volatile u64 *)RAM_DST)[i] = 0;
    }
    for (i = words; i < NUM_WORDS; i++)
        ((volatile u64 *)RAM_DST)[i] = 0;
    asm volatile("dsb sy" ::: "memory");
}

static void program_and_start(void)
{
    REG(0x00000040) = 0; /* clear stale IRQ via M_AXI */
    REG(0x00000010) = (u32)(RAM_DESC & 0xffffffffUL);
    REG(0x00000014) = (u32)(RAM_DESC >> 32);
    REG(0x00000000) = 1u; /* CTRL.START */
    asm volatile("dsb sy" ::: "memory");
}

static int verify_round(u32 len)
{
    u32 words = len / 8u;
    u32 i;
    int ok = 1;
    u32 st = REG(0x00000004);
    if ((st & 0x7u) != 0x2u) {
        uart_puts("GUEST_AXI_DMA_STATUS_FAIL st=");
        uart_puthex(st);
        uart_puts("\n");
        ok = 0;
    }
    if (REG(0x00000020) != len) {
        uart_puts("GUEST_AXI_DMA_LEN_FAIL\n");
        ok = 0;
    }
    for (i = 0; i < words; i++) {
        u64 v = *(volatile u64 *)(RAM_DST + i * 8u);
        if (v != pat[i]) {
            uart_puts("GUEST_AXI_DMA_DDR_FAIL i=");
            uart_puthex(i);
            uart_puts(" got=");
            uart_puthex(v);
            uart_puts("\n");
            ok = 0;
        }
        u32 lo = REG(0x1000u + i * 8u);
        u32 hi = REG(0x1004u + i * 8u);
        v = ((u64)hi << 32) | lo;
        if (v != pat[i]) {
            uart_puts("GUEST_AXI_DMA_SRAM_FAIL i=");
            uart_puthex(i);
            uart_puts(" got=");
            uart_puthex(v);
            uart_puts("\n");
            ok = 0;
        }
    }
    return ok;
}

int main(void)
{
    int ok = 1;
    u32 i;

    asm volatile("msr vbar_el1, %0; isb" :: "r"((u64)(u64)vectors) : "memory");
    g_irq_count = 0;
    g_last_intid = 0xffffffffu;
    gic_init();
    /* S3-R1-02: mask IRQ before any START; never leave START unmasked. */
    asm volatile("msr daifset, #2; isb" ::: "memory");

    /* ---- Round 1: immediate completion while IRQ masked before WFI ---- */
    prep_transfer(8u);
    program_and_start();
    /* Controlled delay/poll while IRQ masked: completion becomes pending
     * before WFI (recreates the original START..WFI race window). */
    if (!wait_done_status(8u)) {
        uart_puts("GUEST_AXI_DMA_IMM_TIMEOUT\n");
        ok = 0;
    }
    asm volatile("wfi" ::: "memory"); /* pending IRQ wakes even when masked */
    asm volatile("msr daifclr, #2; isb" ::: "memory");
    if (!wait_done_and_irq(1u, 8u) || g_irq_count != 1u) {
        uart_puts("GUEST_AXI_DMA_IMM_IRQ_FAIL count=");
        uart_puthex(g_irq_count);
        uart_puts("\n");
        ok = 0;
    }
    if (!verify_round(8u)) ok = 0;
    if (ok) uart_puts("GUEST_AXI_DMA_IMMEDIATE_PASS\n");

    /* ---- Round 2: delayed completion wakes WFI (normal pause path) ---- */
    asm volatile("msr daifset, #2; isb" ::: "memory");
    prep_transfer(DMA_LEN);
    program_and_start();
    /* Enter WFI immediately after START (IRQ already masked). */
    asm volatile("wfi" ::: "memory");
    asm volatile("msr daifclr, #2; isb" ::: "memory");
    if (!wait_done_and_irq(2u, DMA_LEN) || g_irq_count != 2u) {
        uart_puts("GUEST_AXI_DMA_DELAYED_IRQ_FAIL count=");
        uart_puthex(g_irq_count);
        uart_puts("\n");
        ok = 0;
    }
    if (!verify_round(DMA_LEN)) ok = 0;
    if (ok) uart_puts("GUEST_AXI_DMA_DELAYED_PASS\n");

    /* Keep IRQ masked during final checks. */
    if (ok) {
        uart_puts("GUEST_AXI_DMA_PASS\n");
        finish(0);
    } else {
        uart_puts("GUEST_AXI_DMA_FAIL\n");
        finish(1);
    }
    for (;;) asm volatile("wfi");
    return 0;
}
