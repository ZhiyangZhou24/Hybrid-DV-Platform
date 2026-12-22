/*
 * dma_test.c - bare-metal AArch64 guest for the OpenTitan DMA DUT (M5).
 *
 * Runs on QEMU virt with shared RAM (/dev/shm/uvm_ram) and the UVM/VCS DMA
 * wrapper.  Tests:
 *   T1: 256B 4B-width copy + dma_done IRQ (WFI) + STATUS W1C clear
 *   T2: 1B-width 16B copy
 *   T3: 2B-width 16B copy with +2 unaligned src/dst
 *   T4: FIXED source address copy (increment=0)
 *   T5: multi-chunk WRAP source, chunk_done IRQ + restart (go without initial)
 *       + dma_done IRQ
 *   T6: inline SHA-256 (4B width) + digest check + copy data check
 *   T7a..T7g: error paths (range_valid, invalid ASID, zero size, invalid opcode,
 *             base>limit, unaligned src for 4B, bus error out of mapped RAM)
 *   T8: dma_error IRQ via WFI
 *
 * Prints [guest] DMA PASS if all cases pass.
 */
typedef unsigned char u8;
typedef unsigned int  u32;
typedef unsigned long u64;

#define UART0_BASE   0x09000000UL
#define UART_DR      0x00
#define UART_FR      0x18
#define GICD_BASE    0x08000000UL
#define GICR_BASE    0x080A0000UL
#define DMA_BASE     0x0e000000UL
#define INTID_DUT    80u
#define GICD_CTLR    0x000u
#define GICR_WAKER   0x014u

#define SRC_BASE     0x40100000UL
#define DST_BASE     0x40200000UL
#define XFER_BYTES   256u
#define XFER_WORDS   (XFER_BYTES / 4u)

#define T2_SRC       0x40100100UL
#define T2_DST       0x40100900UL
#define T3_SRC       0x40100202UL
#define T3_DST       0x40100902UL
#define T4_SRC       0x40100300UL
#define T4_DST       0x40100a00UL
#define T5_SRC       0x40100400UL
#define T5_DST       0x40100b00UL
#define T6_SRC       0x40100500UL
#define T6_DST       0x40100c00UL

#include "dma_csr.h"

extern char vectors[];

volatile u32 g_irq_count;
volatile u32 g_last_intid;
volatile u32 g_dma_intr_state;
volatile u32 g_dma_status;
volatile u32 g_dma_error_code;
static int  g_fail;

/* ---------------- tiny UART ---------------- */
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

static void report(const char *name, int ok)
{
    uart_puts("[guest] ");
    uart_puts(name);
    if (ok)
        uart_puts(" PASS\n");
    else {
        uart_puts(" FAIL\n");
        g_fail++;
    }
}

/* ---------------- memory helpers ---------------- */
static inline void wr32(u32 addr, u32 v)
{
    *(volatile u32 *)(u64)addr = v;
}

static inline u32 rd32(u32 addr)
{
    return *(volatile u32 *)(u64)addr;
}

static void fill_bytes(u32 addr, u32 n, u8 base)
{
    u32 i;
    for (i = 0; i < n; i++)
        *(volatile u8 *)(u64)(addr + i) = (u8)(base + i);
}

static void zero_bytes(u32 addr, u32 n)
{
    u32 i;
    for (i = 0; i < n; i++)
        *(volatile u8 *)(u64)(addr + i) = 0;
}

static int cmp_bytes(u32 a, u32 b, u32 n)
{
    u32 i;
    for (i = 0; i < n; i++)
        if (*(volatile u8 *)(u64)(a + i) != *(volatile u8 *)(u64)(b + i))
            return 0;
    return 1;
}

/* ---------------- system / GIC ---------------- */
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

    v = gicr[GICR_WAKER / 4];
    v &= ~(1u << 1);
    gicr[GICR_WAKER / 4] = v;
    while (gicr[GICR_WAKER / 4] & (1u << 2))
        ;

    gicd[GICD_CTLR / 4] = 0;
    gicd[(0x080u + 4u * 2u) / 4] = (1u << 16);   /* GICD_IGROUPR2 bit16: INTID 80 group 1 */
    gicd[0x450u / 4] = 0;                        /* priority 0 */
    gicd[(0x100u + 4u * 2u) / 4] = (1u << 16);   /* GICD_ISENABLER2 bit16 */
    gicd[GICD_CTLR / 4] = (1u << 1);             /* EnableGrp1NS (DS=1) */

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
    u32 st;

    g_last_intid = iar;
    if (iar >= 1020u)
        return;
    if (iar == INTID_DUT) {
        st = dma_rd(DMA_INTR_STATE);
        if ((st & 0x7u) != 0u) {
            g_dma_intr_state |= st;
            g_dma_status     = dma_rd(DMA_STATUS);
            g_dma_error_code = dma_rd(DMA_ERROR_CODE);
            /* STATUS W1C bits: done=1, aborted=2, error=3, chunk_done=5 -> 0x2e */
            dma_wr(DMA_STATUS, 0x2eu);
            g_irq_count++;
        }
    }
    gic_eoir1(iar);
}

static int wait_irq(u32 want)
{
    volatile int i;

    for (i = 0; i < 10000000; i++) {
        if (g_irq_count >= want)
            return 1;
    }
    return 0;
}

static void irq_start_wfi(u32 control)
{
    asm volatile("msr daifset, #2" ::: "memory");
    asm volatile("isb" ::: "memory");
    dma_wr(DMA_CONTROL, control);
    asm volatile("dsb sy" ::: "memory");
    asm volatile("wfi" ::: "memory");
    asm volatile("msr daifclr, #2" ::: "memory");
    asm volatile("isb" ::: "memory");
}

static u32 g_sha_exp[8];

#ifdef DMA_SRAM
#define SRAM (DMA_BASE + 0x1000u)
static int sram_copy(u32 src, u32 dst, u32 n, u32 width, int expect_error)
{
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, n, n, width, 1, 1, 0);
    dma_wr(DMA_CONTROL, 0x80000100u);
    u32 status = dma_poll(0xau);
    u32 error = dma_rd(DMA_ERROR_CODE);
    asm volatile("dsb sy" ::: "memory");
    return expect_error ? ((status & 10) == 8 && error == 0x10)
                        : ((status & 10) == 2 && !error);
}

static void test_sram(void)
{
    for (u32 i = 0; i < 256; i += 4)
        wr32(SRAM + i, 0x12345678u ^ i);
    zero_bytes(T6_DST, 256);
    report("S1 CPU SRAM -> DMA DDR", sram_copy(SRAM, T6_DST, 256, 2, 0) &&
           cmp_bytes(SRAM, T6_DST, 256));
    fill_bytes(T6_SRC, 256, 0x5a);
    report("S2 DMA DDR -> SRAM end", sram_copy(T6_SRC, SRAM+3840, 256, 2, 0) &&
           cmp_bytes(T6_SRC, SRAM+3840, 256));
    wr32(SRAM+4092, 0xaabbccddu);
    wr32(T6_SRC, 0x12345678u);
    report("S3 DMA byte mask", sram_copy(T6_SRC+1, SRAM+4093, 1, 0, 0) &&
           rd32(SRAM+4092) == 0xaabb56ddu);
    wr32(T6_DST, 0xdeadbeefu);
    report("S4 SRAM overflow", sram_copy(SRAM+4096, T6_DST, 4, 2, 1) &&
           rd32(T6_DST) == 0xdeadbeefu);
    report("S5 SRAM internal copy after error",
           sram_copy(SRAM+4092, SRAM, 4, 2, 0) && rd32(SRAM) == 0xaabb56ddu);
}
#endif

int main(void)
{
    volatile u32 *src = (volatile u32 *)SRC_BASE;
    volatile u32 *dst = (volatile u32 *)DST_BASE;
    u32 i, st, ec;
    int ok;
    u32 base_irq;

    uart_puts("\n[guest] DMA test start\n");
    g_irq_count = 0;
    g_last_intid = 0xffffffffu;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    g_fail = 0;

    uart_puts("[guest] CurrentEL = ");
    uart_puthex(read_current_el());
    uart_puts("\n");

    asm volatile("msr vbar_el1, %0" :: "r"((u64)vectors));
    asm volatile("isb" ::: "memory");
    gic_init();
    asm volatile("msr daifclr, #2" ::: "memory");
    asm volatile("isb" ::: "memory");

    /* ================= T1: 256B 4B copy + dma_done IRQ ================= */
    for (i = 0; i < XFER_WORDS; i++) {
        src[i] = 0xD0000000u + i;
        dst[i] = 0x00000000u;
    }
    asm volatile("dsb sy" ::: "memory");

    cfg_dma(SRC_BASE, DST_BASE, XFER_BYTES, XFER_BYTES, 2u, 1u, 1u, 0x7u);
    uart_puts("[guest] starting DMA copy, waiting for dma_done IRQ ...\n");

    g_irq_count = 0;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    irq_start_wfi(0x80000100u);

    ok = 1;
    if (!wait_irq(1)) {
        uart_puts("[guest] T1 ERROR: timeout waiting for IRQ\n");
        ok = 0;
    } else {
        uart_puts("[guest] IRQ count=");
        uart_puthex(g_irq_count);
        uart_puts(" intid=");
        uart_puthex(g_last_intid);
        uart_puts(" intr_state=");
        uart_puthex(g_dma_intr_state);
        uart_puts(" status=");
        uart_puthex(g_dma_status);
        uart_puts(" error_code=");
        uart_puthex(g_dma_error_code);
        uart_puts("\n");
        if (g_last_intid != INTID_DUT || (g_dma_intr_state & 0x1u) == 0u ||
            g_dma_error_code != 0u)
            ok = 0;
    }
    asm volatile("dsb sy" ::: "memory");
    for (i = 0; i < XFER_WORDS; i++) {
        if (dst[i] != (0xD0000000u + i)) {
            ok = 0;
            break;
        }
    }
    report("T1 basic 256B copy + dma_done IRQ", ok);

    /* ================= T2: 1B width copy (16 bytes) ================= */
    fill_bytes(T2_SRC, 16, 0x10);
    zero_bytes(T2_DST, 16);
    cfg_dma(T2_SRC, T2_DST, 16u, 16u, 0u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ok = ((st & 0x2u) != 0u) && ((st & 0x8u) == 0u) &&
         cmp_bytes(T2_SRC, T2_DST, 16);
    report("T2 1B width copy", ok);
    clear_status();

    /* ================= T3: 2B width copy, +2 unaligned ================= */
    fill_bytes(T3_SRC, 16, 0x40);
    zero_bytes(T3_DST, 16);
    cfg_dma(T3_SRC, T3_DST, 16u, 16u, 1u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ok = ((st & 0x2u) != 0u) && ((st & 0x8u) == 0u) &&
         cmp_bytes(T3_SRC, T3_DST, 16);
    report("T3 2B width copy (unaligned +2)", ok);
    clear_status();

    /* ================= T4: FIXED source address ================= */
    wr32(T4_SRC, 0xDEADBEEFu);
    for (i = 0; i < 4; i++)
        wr32(T4_DST + i * 4u, 0u);
    cfg_dma(T4_SRC, T4_DST, 16u, 16u, 2u, 0u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ok = ((st & 0x2u) != 0u) && ((st & 0x8u) == 0u);
    if (ok) {
        for (i = 0; i < 4; i++)
            if (rd32(T4_DST + i * 4u) != 0xDEADBEEFu)
                ok = 0;
    }
    report("T4 FIXED source address copy", ok);
    clear_status();

    /* ================= T5: multi-chunk WRAP source ================= */
    wr32(T5_SRC + 0x0u, 0x11111111u);
    wr32(T5_SRC + 0x4u, 0x22222222u);
    wr32(T5_SRC + 0x8u, 0x33333333u);
    wr32(T5_SRC + 0xcu, 0x44444444u);
    for (i = 0; i < 8; i++)
        wr32(T5_DST + i * 4u, 0u);
    /* src increment+wrap (3), dst increment (1), total=32, chunk=16
       INTR_ENABLE = done(bit0) | chunk_done(bit1) */
    cfg_dma(T5_SRC, T5_DST, 32u, 16u, 2u, 3u, 1u, 0x3u);

    g_irq_count = 0;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    irq_start_wfi(0x80000100u);          /* go | initial_transfer | COPY */
    ok = wait_irq(1) && ((g_dma_intr_state & 0x2u) != 0u) &&
         ((g_dma_status & 0x8u) == 0u);
    report("T5a WRAP chunk0 chunk_done IRQ", ok);

    base_irq = g_irq_count;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    irq_start_wfi(0x80000000u);          /* go only (no initial_transfer) */
    ok = wait_irq(base_irq + 1) && ((g_dma_intr_state & 0x1u) != 0u) &&
         ((g_dma_status & 0x8u) == 0u);
    if (ok) {
        for (i = 0; i < 4; i++) {
            if (rd32(T5_DST + i * 4u) != (0x11111111u * (i + 1u)))
                ok = 0;
            if (rd32(T5_DST + 16u + i * 4u) != (0x11111111u * (i + 1u)))
                ok = 0;
        }
    }
    report("T5b WRAP chunk1 done IRQ + wrapped data", ok);
    clear_status();

    /* ================= T6: inline SHA-256 ================= */
    for (i = 0; i < 16; i++) {
        u32 w = ((u32)(4u * i + 3u) << 24) |
                ((u32)(4u * i + 2u) << 16) |
                ((u32)(4u * i + 1u) << 8)  |
                ((u32)(4u * i + 0u));
        wr32(T6_SRC + i * 4u, w);
        wr32(T6_DST + i * 4u, 0u);
    }
    g_sha_exp[0] = 0xfdeab9acu;
    g_sha_exp[1] = 0xf3710362u;
    g_sha_exp[2] = 0xbd2658cdu;
    g_sha_exp[3] = 0xc9a29e8fu;
    g_sha_exp[4] = 0x9c757fcfu;
    g_sha_exp[5] = 0x9811603au;
    g_sha_exp[6] = 0x8c447cd1u;
    g_sha_exp[7] = 0xd9151108u;
    cfg_dma(T6_SRC, T6_DST, 64u, 64u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000101u);    /* go | initial | opcode=SHA256 */
    st = dma_poll(0x0Au);
    ok = ((st & 0x2u) != 0u) && ((st & 0x8u) == 0u) && ((st & 0x10u) != 0u);
    if (ok) {
        for (i = 0; i < 8; i++) {
            if (dma_rd(DMA_SHA2_DIGEST_0 + i * 4u) != g_sha_exp[i]) {
                ok = 0;
                break;
            }
        }
    }
    if (ok)
        ok = cmp_bytes(T6_SRC, T6_DST, 64);
    report("T6 inline SHA-256 digest + copy data", ok);
    clear_status();

    /* ================= T7: error paths ================= */
    /* T7a: RANGE_VALID=0 -> range_valid_error (bit6) */
    cfg_dma(T6_SRC, T6_DST, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_RANGE_VALID, 0u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7a error range_valid (bit6)", ((st & 0x8u) != 0u) && ((ec & 0x40u) != 0u));
    clear_status();

    /* T7b: invalid ASID (src=0) -> asid_error (bit7) */
    cfg_dma(T6_SRC, T6_DST, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_ADDR_SPACE_ID, 0x70u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7b error invalid ASID (bit7)", ((st & 0x8u) != 0u) && ((ec & 0x80u) != 0u));
    clear_status();

    /* T7c: total size 0 -> size_error (bit3) */
    cfg_dma(T6_SRC, T6_DST, 0u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7c error zero size (bit3)", ((st & 0x8u) != 0u) && ((ec & 0x08u) != 0u));
    clear_status();

    /* T7d: invalid opcode=4 -> opcode_error (bit2) */
    cfg_dma(T6_SRC, T6_DST, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000104u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7d error invalid opcode (bit2)", ((st & 0x8u) != 0u) && ((ec & 0x04u) != 0u));
    clear_status();

    /* T7e: base > limit -> base_limit_error (bit5) */
    cfg_dma(T6_SRC, T6_DST, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_RANGE_BASE, 0x4fffffffu);
    dma_wr(DMA_RANGE_LIMIT, 0x40000000u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7e error base>limit (bit5)", ((st & 0x8u) != 0u) && ((ec & 0x20u) != 0u));
    clear_status();

    /* T7f: unaligned src for 4B width -> src_addr_error (bit0) */
    cfg_dma(0x40100502u, T6_DST, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7f error unaligned src (bit0)", ((st & 0x8u) != 0u) && ((ec & 0x01u) != 0u));
    clear_status();

    /* T7g: address inside range config but outside mapped RAM -> bus error (bit4) */
    cfg_dma(0x50000000u, T6_DST, 4u, 4u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_RANGE_LIMIT, 0x5fffffffu);
    dma_wr(DMA_CONTROL, 0x80000100u);
    st = dma_poll(0x0Au);
    ec = dma_rd(DMA_ERROR_CODE);
    report("T7g error bus (out of mapped RAM, bit4)", ((st & 0x8u) != 0u) && ((ec & 0x10u) != 0u));
    clear_status();

    /* ================= T8: dma_error IRQ via WFI ================= */
    cfg_dma(T6_SRC, T6_DST, 16u, 16u, 2u, 1u, 1u, 0x4u);  /* only dma_error */
    dma_wr(DMA_RANGE_VALID, 0u);                            /* make it fail */
    g_irq_count = 0;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    irq_start_wfi(0x80000100u);
    ok = wait_irq(1) && ((g_dma_intr_state & 0x4u) != 0u) &&
         ((g_dma_status & 0x8u) != 0u);
    report("T8 dma_error IRQ via WFI", ok);
    clear_status();
    asm volatile("dsb sy" ::: "memory");

#ifdef DMA_SRAM
    test_sram();
#endif
    /* Write finish first so the UVM bridge sees it before UART PASS/FAIL. */
    *(volatile u32 *)(DMA_BASE + 0xF004u) = (g_fail == 0) ? 0u : 1u;
    if (g_fail == 0)
        uart_puts("[guest] DMA PASS\n");
    else {
        uart_puts("[guest] DMA FAIL\n");
    }
    for (;;)
        ;
    return 0;
}
