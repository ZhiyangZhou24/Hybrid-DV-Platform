/* Exercise the real OpenTitan DMA host port across four address windows. */
typedef unsigned int u32;
#define DMA_BASE 0x0e000000UL
#include "dma_csr.h"

#define WORD(addr) (*(volatile u32 *)(unsigned long)(addr))
#define SRC 0x40100000u
#define DST 0x40200000u
#define QRAM 0x48000000u
#define LOCAL 0x30000000u
#define IBRD 0x09000024u

static int copy(u32 src, u32 dst, u32 count, u32 width, int error)
{
    asm volatile("dsb sy" ::: "memory");
    cfg_dma(src, dst, count, count, width, 1, 1, 0);
    dma_wr(DMA_CONTROL, 0x80000100u);
    u32 st = dma_poll(0xa);
    u32 ec = dma_rd(DMA_ERROR_CODE);
    asm volatile("dsb sy" ::: "memory");
    return error ? ((st & 0xa) == 8 && ec == 0x10) : ((st & 0xa) == 2 && ec == 0);
}

static int test(void)
{
    WORD(SRC) = 0x13572468;
    WORD(SRC+4) = 0x9abcdef0;
    /* One transfer crosses from direct RAM into the QEMU-only half. */
    if (!copy(SRC, QRAM-4, 8, 2, 0) || WORD(QRAM-4) != WORD(SRC) ||
        WORD(QRAM) != WORD(SRC+4)) return 1;
    if (!copy(QRAM-4, DST, 8, 2, 0) || WORD(DST) != WORD(SRC) ||
        WORD(DST+4) != WORD(SRC+4)) return 2;
    WORD(QRAM+8) = 0xaabbccdd;
    if (!copy(SRC+1, QRAM+9, 1, 0, 0) || WORD(QRAM+8) != 0xaabb24dd) return 3;
    if (!copy(SRC+2, QRAM+10, 2, 1, 0) || WORD(QRAM+8) != 0x135724dd) return 4;
    WORD(QRAM+12) = 0xff000000;
    if (!copy(SRC, QRAM+12, 3, 2, 0) || WORD(QRAM+12) != 0xff572468) return 13;
    if (!copy(QRAM+8, LOCAL+4092, 4, 2, 0) ||
        !copy(LOCAL+4092, DST, 4, 2, 0) || WORD(DST) != 0x135724dd) return 5;

    u32 saved = WORD(IBRD);
    WORD(SRC) = 0x4567;
    if (!copy(SRC, IBRD, 4, 2, 0) || WORD(IBRD) != 0x4567) return 6;
    WORD(IBRD) = 0x3210;
    if (!copy(IBRD, DST, 4, 2, 0) || WORD(DST) != 0x3210) return 7;
    if (!copy(SRC, IBRD, 1, 0, 1) || WORD(IBRD) != 0x3210) return 8;
    if (!copy(IBRD+4, DST, 4, 2, 1)) return 14;
    WORD(IBRD) = saved;

    WORD(DST) = 0xbadc0ffe;
    if (!copy(LOCAL+4096, DST, 4, 2, 1) || WORD(DST) != 0xbadc0ffe) return 9;
    if (!copy(SRC, 0x50000000, 4, 2, 1)) return 10;
    if (!copy(0x40a00000, DST, 4, 2, 1) || WORD(DST) != 0xbadc0ffe) return 11;
    if (!copy(QRAM, DST, 4, 2, 0) || WORD(DST) != 0x9abcdef0) return 12;
    return 0;
}

int main(void)
{
    int rc = test();
    dma_wr(0xf004, rc);
    const char *s = rc ? "DMA ROUTE FAIL\n" : "DMA ROUTE PASS\n";
    while (*s) WORD(0x09000000) = *s++;
    for (;;) asm volatile("wfi");
}
