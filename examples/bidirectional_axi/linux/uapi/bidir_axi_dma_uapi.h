/* SPDX-License-Identifier: GPL-2.0 */
/* AXI-11 bidir_axi_dma Linux driver userspace UAPI. */
#ifndef BIDIR_AXI_DMA_UAPI_H
#define BIDIR_AXI_DMA_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

struct bidir_axi_mmio_req {
    __u32 offset;   /* CSR byte offset (4-byte aligned) */
    __u32 write;    /* 0 = read, 1 = write then readback */
    __u32 wval;
    __u32 rval;
};

struct bidir_axi_dma_req {
    __u32 len;          /* 8..256, multiple of 8 */
    __u32 timeout_ms;   /* wait timeout for DMA completion IRQ */
    __u32 seed;         /* source pattern seed */
    __u32 delay_cycles; /* optional IRQ_DELAY test cycles (0=normal) */
    __u32 quiesce_ms;   /* timeout/signal busy quiesce bound (0=default) */
    __u32 status;       /* DUT STATUS snapshot */
    __u32 last_len;     /* DUT LAST_LEN */
    __u32 irq_delta;    /* active request IRQ attribution count */
    __u32 data_ok;      /* dst buffer == src buffer */
    __u32 sram_ok;      /* local SRAM (via M_AXI) == src buffer */
    __u32 busy_after;   /* DUT busy bit after completion/quiesce */
    __u32 recovered;    /* 1 if stale-fault recovery ran before request */
};

#define BIDIR_AXI_DMA_IOC_MAGIC 'B'
#define BIDIR_AXI_IOC_MMIO        _IOWR(BIDIR_AXI_DMA_IOC_MAGIC, 0, struct bidir_axi_mmio_req)
#define BIDIR_AXI_IOC_DMA_RUN     _IOWR(BIDIR_AXI_DMA_IOC_MAGIC, 1, struct bidir_axi_dma_req)
#define BIDIR_AXI_IOC_DMA_ERROR   _IOWR(BIDIR_AXI_DMA_IOC_MAGIC, 2, struct bidir_axi_dma_req)
#define BIDIR_AXI_IOC_DMA_TIMEOUT _IOWR(BIDIR_AXI_DMA_IOC_MAGIC, 3, struct bidir_axi_dma_req)
#define BIDIR_AXI_IOC_FINISH      _IO(BIDIR_AXI_DMA_IOC_MAGIC, 4)

#endif /* BIDIR_AXI_DMA_UAPI_H */
