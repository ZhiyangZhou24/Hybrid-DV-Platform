/* Shared EL1 interrupt support for single-translation-unit test guests.
 * IRQ line/INTID/trigger come from generated hdvsoc_platform_config.h so a
 * platform profile with shifted SPI/INTID or edge/level trigger is honored
 * instead of hard-coding INTID 80 (PLAT-05). */
#pragma once
#include "hdvsoc_platform_config.h"
#include "hdvsoc_address_map.h"
typedef unsigned int  u32;
typedef unsigned long u64;

#define UART0_BASE 0x09000000UL
#define UART_DR    0x00
#define UART_FR    0x18
#define DUT_BASE   HDVSOC_PROXY_BASE
#define GICD_BASE  0x08000000UL
#define GICR_BASE  0x080A0000UL

#define INTID_DUT  (hdvsoc_irq_lines[0].intid)
#define DUT_IRQ_LINE 0
#define GICD_CTLR  0x000u
#define GICR_WAKER 0x014u

extern char vectors[];

volatile u32 g_irq_count __attribute__((aligned(16)));
volatile u32 g_last_intid __attribute__((aligned(16)));

static inline void uart_putc(char c)
{
    while (*(volatile u32 *)(UART0_BASE + UART_FR) & (1u << 5))
        ;
    *(volatile u32 *)(UART0_BASE + UART_DR) = (u32)c;
}

static void uart_puts(const char *s)
{
    while (*s)
        uart_putc(*s++);
}

static void uart_puthex(u64 v)
{
    const char *h = "0123456789abcdef";
    int i;

    uart_puts("0x");
    for (i = 60; i >= 0; i -= 4)
        uart_putc(h[(v >> i) & 0xf]);
}

static inline u32 read_current_el(void)
{
    u64 v;
    asm volatile("mrs %0, CurrentEL" : "=r"(v));
    return (u32)((v >> 2) & 3);
}

static inline u32 gic_iar1(void)
{
    u64 v;
    asm volatile("mrs %0, S3_0_C12_C12_0" : "=r"(v));
    return (u32)v;
}

static inline void gic_eoir1(u32 id)
{
    asm volatile("msr S3_0_C12_C12_1, %0" :: "r"((u64)id));
    asm volatile("isb" ::: "memory");
}

static void gic_init(void)
{
    volatile u32 *gicd = (volatile u32 *)GICD_BASE;
    volatile u32 *gicr = (volatile u32 *)GICR_BASE;
    u32 v;

    /* 1. wake the redistributor of this CPU */
    v = gicr[GICR_WAKER / 4];
    v &= ~(1u << 1);                       /* clear ProcessorSleep */
    gicr[GICR_WAKER / 4] = v;
    while (gicr[GICR_WAKER / 4] & (1u << 2))
        ;                                  /* wait ChildrenAsleep == 0 */

    /* 2. distributor: configured line0 INTID as Group 1, prio 0.
     * Compute word/bit dynamically; SPI96+ => INTID128+ uses word >= 4. */
    {
        u32 intid = hdvsoc_irq_lines[DUT_IRQ_LINE].intid;
        u32 word = intid / 32u;
        u32 bit = intid % 32u;
        u32 cfg_word = intid / 16u;
        u32 cfg_pos = intid % 16u;
        int edge = hdvsoc_irq_lines[DUT_IRQ_LINE].trigger_edge;
#ifdef VCORE_IRQ_EDGE
        edge = 1;
#endif
        gicd[GICD_CTLR / 4] = 0;
        gicd[(0x080u + 4u * word) / 4] = (1u << bit);
        *(volatile unsigned char *)(GICD_BASE + 0x400u + intid) = 0;
        if (edge)
            gicd[(0xc00u + 4u * cfg_word) / 4] |= (1u << (2u * cfg_pos + 1u));
        gicd[(0x100u + 4u * word) / 4] = (1u << bit);
    }
    /* DS=1: ARE is RAO/WI, only EnableGrp1NS (bit1) is writable */
    gicd[GICD_CTLR / 4] = (1u << 1);

    /* 3. CPU interface: enable system register access, unmask all prios,
          enable Group 1 interrupts */
    asm volatile("mrs x0, S3_0_C12_C12_5\n"
                 "orr x0, x0, #1\n"
                 "msr S3_0_C12_C12_5, x0\n"
                 "isb\n" ::: "x0");
    asm volatile("msr S3_0_C4_C6_0, %0" :: "r"((u64)0xffu));  /* ICC_PMR_EL1 */
    asm volatile("msr S3_0_C12_C12_3, %0" :: "r"((u64)0u));   /* ICC_BPR1_EL1 */
    asm volatile("msr S3_0_C12_C12_7, %0" :: "r"((u64)1u));   /* ICC_IGRPEN1_EL1 */
    asm volatile("isb" ::: "memory");
}

static void gic_mask_dut_line(int enable)
{
    volatile u32 *gicd = (volatile u32 *)GICD_BASE;
    u32 intid = hdvsoc_irq_lines[DUT_IRQ_LINE].intid;
    u32 w = intid / 32u, bit = 1u << (intid % 32u);
    gicd[((enable ? 0x100u : 0x180u) + 4u * w) / 4] = bit;
}

void bad_exc_handler(void)
{
    uart_puts("[guest] UNEXPECTED EXCEPTION\n");
    for (;;)
        ;
}

void irq_handler(void)
{
    u32 iar = gic_iar1();
    int edge;

    g_last_intid = iar;
    if (iar >= 1020u)
        return;                            /* spurious */
    if (iar == INTID_DUT) {
        edge = hdvsoc_irq_lines[DUT_IRQ_LINE].trigger_edge;
#ifdef VCORE_IRQ_EDGE
        edge = 1;
#endif
        if (!edge) {
            /* Level ISR: mask while clearing source and let async QEMU BH
             * lower the GIC line before unmask; avoids legitimate re-pending
             * before EOI (directed race test still catches stale re-assert). */
            gic_mask_dut_line(0);
            *(volatile u32 *)(DUT_BASE + 0x40) = 0;
            gic_eoir1(iar);
            for (volatile int i = 0; i < 20000; i++) ;
            g_irq_count++;
            gic_mask_dut_line(1);
        } else {
            *(volatile u32 *)(DUT_BASE + 0x40) = 0;
            g_irq_count++;
            gic_eoir1(iar);
        }
    } else {
        gic_eoir1(iar);
    }
}

static int wait_count(u32 want)
{
    volatile int i;

    for (i = 0; i < 5000000; i++) {
        if (g_irq_count >= want)
            return 1;
    }
    return 0;
}

