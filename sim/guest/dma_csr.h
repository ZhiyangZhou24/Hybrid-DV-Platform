#pragma once
/* Common OpenTitan DMA programming sequence for AArch64 guests. */
/* DMA CSR offsets */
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
#define DMA_SHA2_DIGEST_0  0x58u

static inline u32 dma_rd(u32 off)
{
    return *(volatile u32 *)(DMA_BASE + off);
}

static inline void dma_wr(u32 off, u32 val)
{
    *(volatile u32 *)(DMA_BASE + off) = val;
}

/* ---------------- DMA helpers ---------------- */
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

