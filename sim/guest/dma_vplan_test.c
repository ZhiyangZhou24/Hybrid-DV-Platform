/*
 * dma_vplan_test.c - CPU-side (bare-metal AArch64 guest) DMA cases aligned
 * with the OpenTitan DMA testplan (hw/ip/dma/data/dma_testplan.hjson).
 *
 * Phase 1 memory-to-memory coverage:
 *   V1 dma_memory_smoke     : width 1/2/4, single/multi-chunk copies
 *   V2 dma_generic_smoke    : memory-mode configs / widths / chunking
 *   V3 dma_short_transfer   : minimal 1/2/4-byte and small transfers
 *   V4 dma_longer_transfer  : 16 KiB copy + IRQ completion
 *   V5 dma_inline_sha2      : SHA-256 / SHA-384 / SHA-512 digest + data
 *   V6 dma_config_lock      : CFG_REGWEN busy lock + config writes ignored
 *   V7 dma_abort            : CONTROL.abort -> STATUS.aborted
 *   V8 dma_illegal_range    : RANGE_VALID / base>limit error checks
 *   V9 dma_memory_region_lock: RANGE_REGWEN lock / range regs ignored (last)
 *   V10 dma_memory_tl_error  : TL error injection region on source/dst read/write
 *   V11 dma_abort_inflight_read : delayed read + abort + immediate restart
 *   V12 dma_memory_stress    : deterministic random memory-mode copies
 *
 * Notes:
 *   - This is a CPU-side vplan-intent port, not a port of the UVM vseq code.
 *   - Hardware-handshake / ctn / sys / TL error-injection / abort-inflight
 *     vplan points require wrapper changes and are deferred to Phase 2.
 *   - Addresses seen by the DMA are guest physical addresses in shared RAM
 *     (/dev/shm/uvm_ram); ASID 0x77 is OpenTitan internal.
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

/* DMA CSR offsets (OpenTitan dma_reg_pkg) */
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
#define DMA_RANGE_REGWEN   0x30u
#define DMA_CFG_REGWEN     0x34u
#define DMA_TOTAL_SIZE     0x38u
#define DMA_CHUNK_SIZE     0x3cu
#define DMA_TRANSFER_WIDTH 0x40u
#define DMA_CONTROL        0x44u
#define DMA_SRC_CONFIG     0x48u
#define DMA_DST_CONFIG     0x4cu
#define DMA_STATUS         0x50u
#define DMA_ERROR_CODE     0x54u
#define DMA_SHA2_DIGEST_0  0x58u

#define DMA_CTRL_GO            (1u << 31)
#define DMA_CTRL_INITIAL       (1u << 8)
#define DMA_CTRL_ABORT         (1u << 27)
#define DMA_CTRL_OPCODE_COPY   0u
#define DMA_CTRL_OPCODE_SHA256 1u
#define DMA_CTRL_OPCODE_SHA384 2u
#define DMA_CTRL_OPCODE_SHA512 3u

#define STATUS_BUSY     (1u << 0)
#define STATUS_DONE     (1u << 1)
#define STATUS_ABORTED  (1u << 2)
#define STATUS_ERROR    (1u << 3)
#define STATUS_SHA_VAL  (1u << 4)
#define STATUS_CHUNK    (1u << 5)
#define STATUS_STOP_MASK (STATUS_DONE | STATUS_ERROR | STATUS_ABORTED)

#define ERR_SRC_ADDR    (1u << 0)
#define ERR_DST_ADDR    (1u << 1)
#define ERR_OPCODE      (1u << 2)
#define ERR_SIZE        (1u << 3)
#define ERR_BUS         (1u << 4)
#define ERR_BASE_LIMIT  (1u << 5)
#define ERR_RANGE_VALID (1u << 6)
#define ERR_ASID        (1u << 7)

#define MUBI_TRUE       0x6u
#define MUBI_FALSE      0x9u
#define RANGE_BASE_VAL  0x40000000u
#define RANGE_LIMIT_VAL 0x4fffffffu

extern char vectors[];

volatile u32 g_irq_count;
volatile u32 g_last_intid;
volatile u32 g_dma_intr_state;
volatile u32 g_dma_status;
volatile u32 g_dma_error_code;
static int  g_fail;

static inline u32  dma_rd(u32 off);
static inline void dma_wr(u32 off, u32 val);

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
    uart_puts("[guest] VPLAN ");
    uart_puts(name);
    if (ok)
        uart_puts(" PASS\n");
    else {
        uart_puts(" FAIL\n");
        g_fail++;
    }
}

/* ---------------- memory helpers ---------------- */
static inline void wr32(u32 addr, u32 v) { *(volatile u32 *)(u64)addr = v; }
static inline u32  rd32(u32 addr) { return *(volatile u32 *)(u64)addr; }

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

/* ---------------- GIC / IRQ ---------------- */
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
            dma_wr(DMA_STATUS, 0x2eu);   /* W1C done/aborted/error/chunk_done */
            g_irq_count++;
        }
    }
    gic_eoir1(iar);
}

static int wait_irq(u32 want)
{
    volatile int i;
    for (i = 0; i < 10000000; i++)
        if (g_irq_count >= want)
            return 1;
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

/* ---------------- DMA helpers ---------------- */
static inline u32 dma_rd(u32 off) { return rd32(DMA_BASE + off); }
static inline void dma_wr(u32 off, u32 val) { wr32(DMA_BASE + off, val); }

static void clear_status(void)
{
    dma_wr(DMA_STATUS, 0x2eu);
}

static void cfg_dma(u32 src, u32 dst, u32 total, u32 chunk, u32 width,
                    u32 scfg, u32 dcfg, u32 intr_en)
{
    dma_wr(DMA_RANGE_BASE, RANGE_BASE_VAL);
    dma_wr(DMA_RANGE_LIMIT, RANGE_LIMIT_VAL);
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

static u32 dma_poll(u32 stop_mask)
{
    u32 v = 0;
    volatile int i;
    for (i = 0; i < 200000; i++) {
        v = dma_rd(DMA_STATUS);
        if ((v & stop_mask) != 0u)
            break;
    }
    return v;
}

static int copy_poll_check(const char *name, u32 src, u32 dst,
                           u32 total, u32 chunk, u32 width,
                           u32 scfg, u32 dcfg, u8 pattern)
{
    u32 st, ec;
    int ok;
    fill_bytes(src, total, pattern);
    zero_bytes(dst, total);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, total, chunk, width, scfg, dcfg, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    ok = ((st & STATUS_DONE) != 0u) && ((st & STATUS_ERROR) == 0u) &&
         (ec == 0u) && cmp_bytes(src, dst, total);
    report(name, ok);
    clear_status();
    return ok;
}

static int copy_multichunk_poll_check(const char *name, u32 src, u32 dst,
                                      u32 total, u32 chunk, u32 width,
                                      u32 scfg, u32 dcfg, u8 pattern)
{
    u32 st, ec;
    int ok = 1;
    int chunks = (int)(total / chunk);
    int c;

    fill_bytes(src, total, pattern);
    zero_bytes(dst, total);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, total, chunk, width, scfg, dcfg, 0u);
    for (c = 0; c < chunks; c++) {
        u32 ctrl = DMA_CTRL_GO | DMA_CTRL_OPCODE_COPY;
        if (c == 0)
            ctrl |= DMA_CTRL_INITIAL;
        dma_wr(DMA_CONTROL, ctrl);
        if (c == chunks - 1) {
            st = dma_poll(STATUS_DONE | STATUS_ERROR | STATUS_ABORTED);
            ec = dma_rd(DMA_ERROR_CODE);
            if (!(st & STATUS_DONE) || (st & STATUS_ERROR) || ec != 0u)
                ok = 0;
        } else {
            st = dma_poll(STATUS_CHUNK | STATUS_ERROR | STATUS_ABORTED);
            ec = dma_rd(DMA_ERROR_CODE);
            if (!(st & STATUS_CHUNK) || (st & STATUS_ERROR) || ec != 0u)
                ok = 0;
            dma_wr(DMA_STATUS, 0x2eu);
        }
    }
    if (ok && !cmp_bytes(src, dst, total))
        ok = 0;
    report(name, ok);
    clear_status();
    return ok;
}

static int copy_fixed_src_check(const char *name, u32 src, u32 dst,
                                u32 total, u32 width, u32 pattern)
{
    u32 st, ec, i, nwords;
    int ok;
    wr32(src, pattern);
    zero_bytes(dst, total);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, total, total, width, 0u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    ok = ((st & STATUS_DONE) != 0u) && ((st & STATUS_ERROR) == 0u) &&
         (ec == 0u);
    nwords = total / 4u;
    for (i = 0; ok && i < nwords; i++)
        if (rd32(dst + i * 4u) != pattern)
            ok = 0;
    report(name, ok);
    clear_status();
    return ok;
}

static u32 sha256_exp[8] = {
    0xfdeab9acu, 0xf3710362u, 0xbd2658cdu, 0xc9a29e8fu,
    0x9c757fcfu, 0x9811603au, 0x8c447cd1u, 0xd9151108u
};
static u32 sha384_exp[12] = {
    0x9f2c9eb7u, 0x116b3d7au, 0x4ba84a74u, 0xa4d4eff8u,
    0xa5efcf54u, 0xb6d7b662u, 0x693c3857u, 0x7914c73au,
    0x214766f0u, 0xa175339bu, 0xb0895a86u, 0x3824fc0au
};
static u32 sha512_exp[16] = {
    0xee4320ebu, 0xaf3fdb4fu, 0x2c832b13u, 0x7200c08eu,
    0x235e0fa7u, 0xbbd0eb17u, 0x40c7063bu, 0xa8a0d151u,
    0xda77e003u, 0x398e1714u, 0xa955d475u, 0xb05e3e95u,
    0x0b639503u, 0xb452ec18u, 0x5de4229bu, 0xc4873949u
};

static int sha2_test(const char *name, u32 opcode, u32 *exp, u32 words)
{
    const u32 src = 0x40150000u;
    const u32 dst = 0x40160000u;
    u32 i, st, ec;
    int ok;
    for (i = 0; i < 64u; i++)
        *(volatile u8 *)(u64)(src + i) = (u8)i;
    zero_bytes(dst, 64u);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, 64u, 64u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | opcode);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    ok = ((st & STATUS_DONE) != 0u) && ((st & STATUS_ERROR) == 0u) &&
         ((st & STATUS_SHA_VAL) != 0u) && (ec == 0u) &&
         cmp_bytes(src, dst, 64u);
    if (ok) {
        for (i = 0; i < words; i++) {
            if (dma_rd(DMA_SHA2_DIGEST_0 + i * 4u) != exp[i]) {
                ok = 0;
                break;
            }
        }
    }
    report(name, ok);
    clear_status();
    return ok;
}

/* ---------------- vplan cases ---------------- */
static void vplan_memory_smoke(void)
{
    int ok = 1;
    ok &= copy_poll_check("V1a dma_memory_smoke 4B 256B", 0x40100000u, 0x40200000u,
                          256u, 256u, 2u, 1u, 1u, 0x10);
    ok &= copy_poll_check("V1b dma_memory_smoke 1B 16B", 0x40101000u, 0x40201000u,
                          16u, 16u, 0u, 1u, 1u, 0x30);
    ok &= copy_poll_check("V1c dma_memory_smoke 2B 16B", 0x40102002u, 0x40202002u,
                          16u, 16u, 1u, 1u, 1u, 0x40);
    ok &= copy_multichunk_poll_check("V1d dma_memory_smoke multichunk", 0x40103000u, 0x40203000u,
                                     64u, 32u, 2u, 1u, 1u, 0x50);
    report("V1 dma_memory_smoke", ok);
}

static void vplan_generic_smoke(void)
{
    int ok = 1;
    ok &= copy_poll_check("V2a dma_generic_smoke 2B inc/inc", 0x40104000u, 0x40204000u,
                          16u, 16u, 1u, 1u, 1u, 0x60);
    ok &= copy_fixed_src_check("V2b dma_generic_smoke fixed-src", 0x40105000u, 0x40205000u,
                               16u, 2u, 0xa5b6c7d8u);
    ok &= copy_poll_check("V2c dma_generic_smoke wrap-src/dst bits", 0x40106000u, 0x40206000u,
                          16u, 16u, 2u, 3u, 3u, 0x80);
    report("V2 dma_generic_smoke", ok);
}

static void vplan_short_transfer(void)
{
    int ok = 1;
    ok &= copy_poll_check("V3a short width1 1B", 0x40107000u, 0x40207000u,
                          1u, 1u, 0u, 1u, 1u, 0x90);
    ok &= copy_poll_check("V3b short width1 7B", 0x40107100u, 0x40207100u,
                          7u, 7u, 0u, 1u, 1u, 0x91);
    ok &= copy_poll_check("V3c short width2 2B", 0x40107200u, 0x40207200u,
                          2u, 2u, 1u, 1u, 1u, 0x92);
    ok &= copy_poll_check("V3d short width2 6B", 0x40107300u, 0x40207300u,
                          6u, 6u, 1u, 1u, 1u, 0x93);
    ok &= copy_poll_check("V3e short width4 4B", 0x40107400u, 0x40207400u,
                          4u, 4u, 2u, 1u, 1u, 0x94);
    ok &= copy_poll_check("V3f short width4 12B", 0x40107500u, 0x40207500u,
                          12u, 12u, 2u, 1u, 1u, 0x95);
    report("V3 dma_short_transfer", ok);
}

static void vplan_longer_transfer(void)
{
    const u32 src = 0x40300000u;
    const u32 dst = 0x40400000u;
    const u32 len = 16u * 1024u;
    u32 i;
    int ok;

    for (i = 0; i < len; i++)
        *(volatile u8 *)(u64)(src + i) = (u8)(i * 7u + 3u);
    zero_bytes(dst, len);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, len, len, 2u, 1u, 1u, 0x1u);
    g_irq_count = 0;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    irq_start_wfi(DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    ok = wait_irq(1) && ((g_dma_intr_state & 0x1u) != 0u) &&
         ((g_dma_status & STATUS_DONE) != 0u) &&
         ((g_dma_status & STATUS_ERROR) == 0u) && (g_dma_error_code == 0u);
    if (ok && !cmp_bytes(src, dst, len))
        ok = 0;
    report("V4 dma_longer_transfer 16KiB + IRQ", ok);
    clear_status();
}

static void vplan_inline_sha2(void)
{
    int ok = 1;
    ok &= sha2_test("V5a inline SHA-256", DMA_CTRL_OPCODE_SHA256, sha256_exp, 8u);
    ok &= sha2_test("V5b inline SHA-384", DMA_CTRL_OPCODE_SHA384, sha384_exp, 12u);
    ok &= sha2_test("V5c inline SHA-512", DMA_CTRL_OPCODE_SHA512, sha512_exp, 16u);
    report("V5 dma_inline_sha2 (256/384/512)", ok);
}

static void vplan_config_lock(void)
{
    const u32 src = 0x40500000u;
    const u32 dst = 0x40600000u;
    const u32 len = 16u * 1024u;
    u32 st, ec, cfg_busy, src_after, size_after, width_after, cfg_done;
    int ok;

    for (u32 i = 0; i < len; i++)
        *(volatile u8 *)(u64)(src + i) = (u8)(i * 13u + 5u);
    zero_bytes(dst, len);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, len, len, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);

    cfg_busy = dma_rd(DMA_CFG_REGWEN);
    /* Attempt to change protected config registers while DMA is busy. */
    dma_wr(DMA_SRC_ADDR_LO, 0x40700000u);
    dma_wr(DMA_TOTAL_SIZE, 4u);
    dma_wr(DMA_TRANSFER_WIDTH, 0u);
    src_after   = dma_rd(DMA_SRC_ADDR_LO);
    size_after  = dma_rd(DMA_TOTAL_SIZE);
    width_after = dma_rd(DMA_TRANSFER_WIDTH);

    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    cfg_done = dma_rd(DMA_CFG_REGWEN);

    ok = (cfg_busy == MUBI_FALSE) &&
         (src_after == src) && (size_after == len) && (width_after == 2u) &&
         ((st & STATUS_DONE) != 0u) && ((st & STATUS_ERROR) == 0u) &&
         (ec == 0u) && (cfg_done == MUBI_TRUE) &&
         cmp_bytes(src, dst, len);
    if (!ok) {
        uart_puts("[guest] config_lock dbg: cfg_busy="); uart_puthex(cfg_busy);
        uart_puts(" src_after="); uart_puthex(src_after);
        uart_puts(" size_after="); uart_puthex(size_after);
        uart_puts(" width_after="); uart_puthex(width_after);
        uart_puts(" st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec);
        uart_puts(" cfg_done="); uart_puthex(cfg_done);
        uart_puts("\n");
    }
    report("V6 dma_config_lock (CFG_REGWEN)", ok);
    clear_status();
}

static void vplan_abort(void)
{
    const u32 src = 0x40700000u;
    const u32 dst = 0x40800000u;
    const u32 len = 32u * 1024u;
    u32 st, ec;
    int ok;

    for (u32 i = 0; i < len; i++)
        *(volatile u8 *)(u64)(src + i) = (u8)(i * 17u + 9u);
    zero_bytes(dst, len);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, len, len, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    /* Abort while the long transfer is in flight. */
    dma_wr(DMA_CONTROL, DMA_CTRL_ABORT);
    st = dma_poll(STATUS_STOP_MASK | STATUS_ABORTED);
    ec = dma_rd(DMA_ERROR_CODE);
    ok = ((st & STATUS_ABORTED) != 0u) && ((st & STATUS_ERROR) == 0u) &&
         (ec == 0u);
    if (!ok) {
        uart_puts("[guest] abort dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    report("V7 dma_abort (STATUS.aborted)", ok);
    clear_status();
}

static void vplan_illegal_range(void)
{
    u32 st, ec;
    int ok = 1;

    /* RANGE_VALID=0 -> range_valid_error (bit6) */
    cfg_dma(0x40108000u, 0x40208000u, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_RANGE_VALID, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    if (!((st & STATUS_ERROR) != 0u && (ec & ERR_RANGE_VALID) != 0u)) {
        ok = 0;
        uart_puts("[guest] illegal_range range_valid dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    clear_status();

    /* base > limit -> base_limit_error (bit5) */
    cfg_dma(0x40108000u, 0x40208000u, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_RANGE_BASE, 0x4fffffffu);
    dma_wr(DMA_RANGE_LIMIT, 0x40000000u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    if (!((st & STATUS_ERROR) != 0u && (ec & ERR_BASE_LIMIT) != 0u)) {
        ok = 0;
        uart_puts("[guest] illegal_range base_limit dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    clear_status();
    report("V8 dma_illegal_range (range_valid/base_limit)", ok);
}

static void vplan_memory_tl_error(void)
{
    u32 st, ec;
    int ok = 1;

    /* V10a: source address in TL error-injection region (0x40a0_0000) */
    fill_bytes(0x40220000u, 16u, 0x33);
    zero_bytes(0x40220010u, 16u);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(0x40a00000u, 0x40220010u, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    if (!((st & STATUS_ERROR) != 0u && (ec & ERR_BUS) != 0u)) {
        ok = 0;
        uart_puts("[guest] tl_error src dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    clear_status();

    /* V10b: destination address in TL error-injection region */
    fill_bytes(0x40220100u, 16u, 0x77);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(0x40220100u, 0x40a00010u, 16u, 16u, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    if (!((st & STATUS_ERROR) != 0u && (ec & ERR_BUS) != 0u)) {
        ok = 0;
        uart_puts("[guest] tl_error dst dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    clear_status();
    report("V10 dma_memory_tl_error (src/dst TL error)", ok);
}

static void vplan_abort_inflight_read(void)
{
    const u32 src_delay = 0x40b00000u;  /* TLUL response-delay region */
    const u32 dst       = 0x40230000u;
    const u32 src_new   = 0x40120000u;
    const u32 len       = 16u;
    u32 st, ec;
    int ok = 1;

    fill_bytes(src_delay, len, 0xA1);
    zero_bytes(dst, len);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src_delay, dst, len, len, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    /* Let the DMA issue the first (delayed) read, then abort. */
    (void)dma_rd(DMA_STATUS);
    dma_wr(DMA_CONTROL, DMA_CTRL_ABORT);
    st = dma_poll(STATUS_STOP_MASK | STATUS_ABORTED);
    ec = dma_rd(DMA_ERROR_CODE);
    if (!((st & STATUS_ABORTED) != 0u)) {
        ok = 0;
        uart_puts("[guest] abort_inflight dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    clear_status();

    /* Restart immediately with new normal source data; late response must not corrupt. */
    fill_bytes(src_new, len, 0x5C);
    zero_bytes(dst, len);
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src_new, dst, len, len, 2u, 1u, 1u, 0u);
    dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
    st = dma_poll(STATUS_STOP_MASK);
    ec = dma_rd(DMA_ERROR_CODE);
    if (!((st & STATUS_DONE) != 0u) || (st & STATUS_ERROR) != 0u ||
        ec != 0u || !cmp_bytes(src_new, dst, len)) {
        ok = 0;
        uart_puts("[guest] abort_inflight restart dbg: st="); uart_puthex(st);
        uart_puts(" ec="); uart_puthex(ec); uart_puts("\n");
    }
    clear_status();
    report("V11 dma_abort_inflight_read (delayed read + restart)", ok);
}

static void vplan_memory_stress(void)
{
    u32 lfsr = 0x13579bdfu;
    int it, ok = 1;

    for (it = 0; it < 20; it++) {
        u32 width_sel, width, total, src, dst, st, ec, i;
        int cmp = 1;

        lfsr ^= lfsr << 13; lfsr ^= lfsr >> 17; lfsr ^= lfsr << 5;
        width_sel = lfsr % 3u;          /* 0->1B, 1->2B, 2->4B */
        width = width_sel;
        total = 16u + ((lfsr >> 4) % 241u); /* 16..256 */
        total = (total / (1u << width)) * (1u << width);
        if (total < (1u << width)) total = 1u << width;
        src = 0x40110000u + ((lfsr >> 8) & 0x0ff0u);
        dst = 0x40210000u + ((lfsr >> 12) & 0x0ff0u);
        /* align src/dst to width to stay on valid paths */
        src &= ~((1u << width) - 1u);
        dst &= ~((1u << width) - 1u);

        for (i = 0; i < total; i++)
            *(volatile u8 *)(u64)(src + i) = (u8)(lfsr + i);
        for (i = 0; i < total; i++)
            *(volatile u8 *)(u64)(dst + i) = 0;
        asm volatile("dsb sy" ::: "memory");

        cfg_dma(src, dst, total, total, width, 1u, 1u, 0u);
        dma_wr(DMA_CONTROL, DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY);
        st = dma_poll(STATUS_STOP_MASK);
        ec = dma_rd(DMA_ERROR_CODE);
        if (!(st & STATUS_DONE) || (st & STATUS_ERROR) || ec != 0u)
            cmp = 0;
        for (i = 0; cmp && i < total; i++)
            if (*(volatile u8 *)(u64)(src + i) != *(volatile u8 *)(u64)(dst + i))
                cmp = 0;
        if (!cmp)
            ok = 0;
        clear_status();
    }
    report("V12 dma_memory_stress (20 random configs)", ok);
}

static void vplan_memory_region_lock(void)
{
    u32 rw_before, rw_locked, rw_read;
    u32 base_before, limit_before, valid_before;
    u32 base_after, limit_after, valid_after;
    int ok;

    dma_wr(DMA_RANGE_BASE, RANGE_BASE_VAL);
    dma_wr(DMA_RANGE_LIMIT, RANGE_LIMIT_VAL);
    dma_wr(DMA_RANGE_VALID, 1u);
    base_before  = dma_rd(DMA_RANGE_BASE);
    limit_before = dma_rd(DMA_RANGE_LIMIT);
    valid_before = dma_rd(DMA_RANGE_VALID);
    rw_before = dma_rd(DMA_RANGE_REGWEN);

    dma_wr(DMA_RANGE_REGWEN, MUBI_FALSE);
    rw_locked = dma_rd(DMA_RANGE_REGWEN);

    /* These writes must be ignored while RANGE_REGWEN is locked. */
    dma_wr(DMA_RANGE_BASE, 0x40100000u);
    dma_wr(DMA_RANGE_LIMIT, 0x40200000u);
    dma_wr(DMA_RANGE_VALID, 0u);
    base_after  = dma_rd(DMA_RANGE_BASE);
    limit_after = dma_rd(DMA_RANGE_LIMIT);
    valid_after = dma_rd(DMA_RANGE_VALID);
    rw_read     = dma_rd(DMA_RANGE_REGWEN);

    ok = (rw_before == MUBI_TRUE) && (rw_locked == MUBI_FALSE) &&
         (rw_read == MUBI_FALSE) &&
         (base_after == base_before) && (limit_after == limit_before) &&
         (valid_after == valid_before);
    if (!ok) {
        uart_puts("[guest] range_lock dbg: rw_before="); uart_puthex(rw_before);
        uart_puts(" rw_locked="); uart_puthex(rw_locked);
        uart_puts(" rw_read="); uart_puthex(rw_read);
        uart_puts(" base_after="); uart_puthex(base_after);
        uart_puts(" limit_after="); uart_puthex(limit_after);
        uart_puts(" valid_after="); uart_puthex(valid_after);
        uart_puts("\n");
    }
    report("V9 dma_memory_region_lock (RANGE_REGWEN)", ok);
}

int main(void)
{
    uart_puts("\n[guest] DMA vplan test start\n");
    g_irq_count = 0;
    g_last_intid = 0xffffffffu;
    g_dma_intr_state = 0;
    g_dma_status = 0;
    g_dma_error_code = 0;
    g_fail = 0;

    asm volatile("msr vbar_el1, %0" :: "r"((u64)vectors));
    asm volatile("isb" ::: "memory");
    gic_init();
    asm volatile("msr daifclr, #2" ::: "memory");
    asm volatile("isb" ::: "memory");

    vplan_memory_smoke();
    vplan_generic_smoke();
    vplan_short_transfer();
    vplan_longer_transfer();
    vplan_inline_sha2();
    vplan_config_lock();
    vplan_abort();
    vplan_illegal_range();
    vplan_memory_tl_error();
    vplan_abort_inflight_read();
    vplan_memory_stress();
    vplan_memory_region_lock();   /* last: cannot unlock without reset */

    asm volatile("dsb sy" ::: "memory");
    /* Write finish first so the UVM bridge sees it before UART PASS/FAIL. */
    *(volatile u32 *)(DMA_BASE + 0xF004u) = (g_fail == 0) ? 0u : 1u;
    if (g_fail == 0)
        uart_puts("[guest] DMA PASS\n");
    else
        uart_puts("[guest] DMA FAIL\n");
    for (;;)
        ;
    return 0;
}
