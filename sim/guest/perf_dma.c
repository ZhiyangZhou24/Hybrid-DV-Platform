/*
 * perf_dma.c - P4 fixed-workload DMA throughput guest (OpenTitan DMA DUT).
 *
 * Performs PERF_DMA_ITERS memory-to-memory copies of PERF_DMA_SIZE bytes
 * (default 4 x 4096B = 16 KiB) using 4B transfer width + dma_done IRQ (WFI),
 * verifies the destination, then writes the debug finish register so the SV
 * UVM test exits cleanly.  Fixed DMA work and fixed CSR transaction count.
 */
typedef unsigned char u8;
typedef unsigned int  u32;
typedef unsigned long u64;

#ifndef PERF_DMA_ITERS
#define PERF_DMA_ITERS 4u
#endif
#ifndef PERF_DMA_SIZE
#define PERF_DMA_SIZE 4096u
#endif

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

#define DMA_INTR_STATE     0x00u
#define DMA_INTR_ENABLE    0x04u
#define DMA_SRC_ADDR_LO    0x10u
#define DMA_SRC_ADDR_HI    0x14u
#define DMA_DST_ADDR_LO    0x18u
#define DMA_DST_ADDR_HI    0x1cu
#define DMA_ADDR_SPACE_ID  0x20u
#define DMA_RANGE_BASE     0x24u
#define DMA_RANGE_LIMIT    0x28u
#define DMA_RANGE_VALID    0x2cu
#define DMA_TOTAL_SIZE     0x38u
#define DMA_CHUNK_SIZE     0x3cu
#define DMA_TRANSFER_WIDTH 0x40u
#define DMA_CONTROL        0x44u
#define DMA_SRC_CONFIG     0x48u
#define DMA_DST_CONFIG     0x4cu
#define DMA_STATUS         0x50u
#define DMA_ERROR_CODE     0x54u
#define DBG_FINISH         0xF004u

typedef unsigned int u32_t;
extern char vectors[];

volatile u32 g_irq_count;
volatile u32 g_last_intid;
volatile u32 g_dma_intr_state;
volatile u32 g_dma_status;
volatile u32 g_dma_error_code;
static int g_fail;

static inline u32 dma_rd(u32 off)
{
    return *(volatile u32 *)(DMA_BASE + off);
}

static inline void dma_wr(u32 off, u32 val)
{
    *(volatile u32 *)(DMA_BASE + off) = val;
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
    gicd[(0x080u + 4u * 2u) / 4] = (1u << 16);
    gicd[0x450u / 4] = 0;
    gicd[(0x100u + 4u * 2u) / 4] = (1u << 16);
    gicd[GICD_CTLR / 4] = (1u << 1);

    asm volatile("mrs x0, S3_0_C12_C12_5\n"
                 "orr x0, x0, #1\n"
                 "msr S3_0_C12_C12_5, x0\n"
                 "isb\n" ::: "x0");
    asm volatile("msr S3_0_C4_C6_0, %0" :: "r"((u64)0xffu));
    asm volatile("msr S3_0_C12_C12_3, %0" :: "r"((u64)0u));
    asm volatile("msr S3_0_C12_C12_7, %0" :: "r"((u64)1u));
    asm volatile("isb" ::: "memory");
}

void bad_exc_handler(void)
{
    g_fail = 1;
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

static void clear_status(void)
{
    dma_wr(DMA_STATUS, 0x2eu);
}

static void cfg_dma(u32 src, u32 dst, u32 total, u32 chunk, u32 width,
                    u32 scfg, u32 dcfg, u32 intr_en)
{
    dma_wr(DMA_RANGE_BASE, 0x40000000u);
    dma_wr(DMA_RANGE_LIMIT, 0x4fffffffu);
    dma_wr(DMA_RANGE_VALID, 1u);
    dma_wr(DMA_ADDR_SPACE_ID, 0x77u);
    dma_wr(DMA_INTR_ENABLE, intr_en);
    clear_status();
    dma_wr(DMA_SRC_ADDR_LO, src);
    dma_wr(DMA_SRC_ADDR_HI, 0u);
    dma_wr(DMA_DST_ADDR_LO, dst);
    dma_wr(DMA_DST_ADDR_HI, 0u);
    dma_wr(DMA_TOTAL_SIZE, total);
    dma_wr(DMA_CHUNK_SIZE, chunk);
    dma_wr(DMA_TRANSFER_WIDTH, width);
    dma_wr(DMA_SRC_CONFIG, scfg);
    dma_wr(DMA_DST_CONFIG, dcfg);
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

int main(void)
{
    volatile u32 *src = (volatile u32 *)SRC_BASE;
    volatile u32 *dst = (volatile u32 *)DST_BASE;
    u32 i, iter, fail = 0;

    g_irq_count = 0;
    g_last_intid = 0xffffffffu;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    g_fail = 0;

    for (i = 0; i < PERF_DMA_SIZE / 4u; i++)
        src[i] = 0xA5000000u + i;
    for (i = 0; i < PERF_DMA_SIZE / 4u; i++)
        dst[i] = 0;

    asm volatile("msr vbar_el1, %0" :: "r"((u64)vectors));
    asm volatile("isb" ::: "memory");
    gic_init();
    asm volatile("msr daifclr, #2" ::: "memory");
    asm volatile("isb" ::: "memory");

    for (iter = 0; iter < PERF_DMA_ITERS && !fail; iter++) {
        cfg_dma(SRC_BASE, DST_BASE, PERF_DMA_SIZE, PERF_DMA_SIZE,
                2u, 1u, 1u, 0x1u);
        g_irq_count = 0;
        g_dma_intr_state = 0;
        g_dma_status = 0;
        g_dma_error_code = 0;
        irq_start_wfi(0x80000100u);

        if (!wait_irq(1) || g_last_intid != INTID_DUT ||
            (g_dma_intr_state & 0x1u) == 0u || g_dma_error_code != 0u) {
            fail = 1;
            break;
        }
        asm volatile("dsb sy" ::: "memory");
        for (i = 0; i < PERF_DMA_SIZE / 4u; i++) {
            if (dst[i] != (0xA5000000u + i)) {
                fail = 1;
                break;
            }
        }
    }
    if (g_fail)
        fail = 1;

    *(volatile u32 *)(DMA_BASE + DBG_FINISH) = fail;
    for (;;)
        ;
    return 0;
}
