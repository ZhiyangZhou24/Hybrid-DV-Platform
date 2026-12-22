/* Shared EL1 interrupt support for single-translation-unit test guests. */
#pragma once
typedef unsigned int  u32;
typedef unsigned long u64;

#define UART0_BASE 0x09000000UL
#define UART_DR    0x00
#define UART_FR    0x18
#define DUT_BASE   0x0e000000UL
#define GICD_BASE  0x08000000UL
#define GICR_BASE  0x080A0000UL

#define INTID_DUT  80u          /* SPI 48 -> INTID 32 + 48 */
#define GICD_CTLR  0x000u
#define GICR_WAKER 0x014u

extern char vectors[];

volatile u32 g_irq_count;
volatile u32 g_last_intid;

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

    /* 2. distributor: INTID 80 (SPI 48) configured as Group 1, prio 0 */
    gicd[GICD_CTLR / 4] = 0;
    gicd[(0x080u + 4u * 2u) / 4] = (1u << 16);   /* GICD_IGROUPR2 bit16 */
    gicd[0x450u / 4] = 0;                        /* GICD_IPRIORITYR[80..83] = 0 */
#ifdef VCORE_IRQ_EDGE
    gicd[0xc14u / 4] |= 2u; /* GICD_ICFGR5, INTID 80 rising edge */
#endif
    gicd[(0x100u + 4u * 2u) / 4] = (1u << 16);   /* GICD_ISENABLER2 bit16 */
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

void bad_exc_handler(void)
{
    uart_puts("[guest] UNEXPECTED EXCEPTION\n");
    for (;;)
        ;
}

void irq_handler(void)
{
    u32 iar = gic_iar1();

    g_last_intid = iar;
    if (iar >= 1020u)
        return;                            /* spurious */
    if (iar == INTID_DUT) {
        *(volatile u32 *)(DUT_BASE + 0x40) = 0;   /* clear DUT irq */
        g_irq_count++;
    }
    gic_eoir1(iar);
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

