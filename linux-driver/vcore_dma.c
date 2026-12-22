// SPDX-License-Identifier: GPL-2.0
/*
 * vcore_dma.c - Linux dmaengine provider for the qemu-sv vcore OpenTitan DMA.
 *
 * The OpenTitan DMA is a CSR-configured copy engine (no hardware descriptor
 * ring).  This driver exposes it through the Linux dmaengine API as a
 * single-channel MEMCPY provider.
 *
 * Reliability model (see docs/p0g-linux-driver.md):
 *  - IRQ status sampling, W1C and descriptor ownership are serialized by
 *    chan->lock; only terminal STATUS.DONE/ERROR completions are accepted.
 *  - Descriptor completion (unmap, result recording, cookie completion,
 *    callback) happens in tasklet context.
 *  - Termination is split into atomic device_terminate_all() (abort request,
 *    queue cancellation) and sleeping device_synchronize() (RTL drain barrier
 *    before any descriptor is unmapped/freed, then canceled cookies completed
 *    in submission order without callbacks).
 *  - The driver holds references to platform device/DMA device until the
 *    dmaengine device_release callback, so sysfs unbind cannot free resources
 *    while a client still holds the channel.
 */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/io.h>
#include <linux/interrupt.h>
#include <linux/completion.h>
#include <linux/dma-mapping.h>
#include <linux/dmaengine.h>
#include <linux/delay.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/spinlock.h>
#include <linux/jiffies.h>
#include <linux/errno.h>
#include <linux/ktime.h>
#include <linux/rcupdate.h>
#include <linux/sysfs.h>
#include <linux/kernel.h>
#include <linux/mutex.h>

/* Cookie/status/callback helpers private to the DMA engine core. */
#include "dmaengine.h"

#define DMA_INTR_STATE     0x00
#define DMA_INTR_TEST      0x08
#define DMA_INTR_ENABLE    0x04
#define DMA_SRC_ADDR_LO    0x10
#define DMA_SRC_ADDR_HI    0x14
#define DMA_DST_ADDR_LO    0x18
#define DMA_DST_ADDR_HI    0x1c
#define DMA_ADDR_SPACE_ID  0x20
#define DMA_RANGE_BASE     0x24
#define DMA_RANGE_LIMIT    0x28
#define DMA_RANGE_VALID    0x2c
#define DMA_TOTAL_SIZE     0x38
#define DMA_CHUNK_SIZE     0x3c
#define DMA_TRANSFER_WIDTH 0x40
#define DMA_CONTROL        0x44
#define DMA_SRC_CONFIG     0x48
#define DMA_DST_CONFIG     0x4c
#define DMA_STATUS         0x50
#define DMA_ERROR_CODE     0x54

#define DMA_CTRL_GO            (1u << 31)
#define DMA_CTRL_INITIAL       (1u << 8)
#define DMA_CTRL_ABORT         (1u << 27)
#define DMA_CTRL_OPCODE_COPY   0u

#define DMA_STATUS_BUSY        (1u << 0)
#define DMA_STATUS_DONE        (1u << 1)
#define DMA_STATUS_ABORTED     (1u << 2)
#define DMA_STATUS_ERROR       (1u << 3)
#define DMA_STATUS_CHUNK_DONE  (1u << 5)
#define DMA_STATUS_TERMINAL    (DMA_STATUS_DONE | DMA_STATUS_ERROR)
#define DMA_STATUS_W1C_ALL     0x2eu

#define DMA_ERR_SRC_ADDR       (1u << 0)
#define DMA_ERR_DST_ADDR       (1u << 1)
#define DMA_ERR_OPCODE         (1u << 2)
#define DMA_ERR_SIZE           (1u << 3)
#define DMA_ERR_BUS            (1u << 4)
#define DMA_ERR_BASE_LIMIT     (1u << 5)
#define DMA_ERR_RANGE_VALID    (1u << 6)
#define DMA_ERR_ASID           (1u << 7)

#define VCORE_DMA_BARRIER_LEN  4u
#define VCORE_DMA_RESULT_RING  32u
#define VCORE_DMA_SELFTEST_INJECT_LOST_IRQ  BIT(0)

static int self_test = 1;
module_param(self_test, int, 0444);
MODULE_PARM_DESC(self_test, "Run one direct DMA copy/error self-test during probe (probe-time only)");

static int self_test_inject;
module_param(self_test_inject, int, 0444);
MODULE_PARM_DESC(self_test_inject, "Self-test fault injection bitmask (bit0: lost IRQ; probe-time only)");

static unsigned int self_test_timeout_ms = 2000;
module_param(self_test_timeout_ms, uint, 0444);
MODULE_PARM_DESC(self_test_timeout_ms, "Self-test completion timeout in ms (probe-time only)");

static u32 range_base = 0x40000000u;
module_param(range_base, uint, 0444);
MODULE_PARM_DESC(range_base, "DMA allowed memory range base inclusive (probe-time only)");

static u32 range_limit = 0x4fffffffu;
module_param(range_limit, uint, 0444);
MODULE_PARM_DESC(range_limit, "DMA allowed memory range limit inclusive (probe-time only)");

struct vcore_dma_dev;

struct vcore_dma_result {
    dma_cookie_t cookie;
    u32 status;
    u32 error_code;
    enum dmaengine_tx_result result;
    bool canceled;
};

struct vcore_dma_desc {
    struct dma_async_tx_descriptor tx;
    struct list_head node;
    dma_addr_t src;
    dma_addr_t dst;
    size_t len;
    u32 width;
    u32 status;
    u32 error_code;
};

#define VCORE_DMA_TRACE_RING 32u

struct vcore_dma_trace_event {
    u64 seq;
    char kind;
    int active_cookie;
    int cookie;
    u32 status;
};

struct vcore_dma_chan {
    struct dma_chan chan;
    struct vcore_dma_dev *vdev;
    spinlock_t lock;
    struct list_head submitted;
    struct list_head issued;
    struct list_head completed;
    struct list_head canceled;
    struct list_head unacked;
    struct vcore_dma_desc *active;
    struct tasklet_struct task;

    bool terminating;
    bool quiescing;
    bool dead;
    bool needs_quiesce;
    /* Serializes sleeping synchronize/drain phases (R2-03). */
    struct mutex sync_lock;

    struct vcore_dma_result results[VCORE_DMA_RESULT_RING];
    u64 result_head;

    /* Latency instrumentation for DMA-10 (all protected by lock). */
    u64 start_count;
    u64 start_max_ns;
    u64 irq_count;
    u64 irq_max_ns;
    u64 nonterminal_irq_count;
    u64 barrier_count;

    /* Test-only trace/counters (protected by lock; default behavior unchanged). */
    struct vcore_dma_trace_event trace[VCORE_DMA_TRACE_RING];
    u64 trace_seq;
    u64 valid_irq_count;
    u64 empty_irq_count;
    u64 active_irq_count;
    u64 submit_count;
    u64 issue_count;
};

struct vcore_dma_dev {
    struct device *dev;
    void __iomem *base;
    int irq;
    bool irq_requested;
    bool latency_attr_created;
    bool trace_attr_created;
    bool registered;

    struct vcore_dma_chan chan;
    struct dma_device dma_dev;

    void *barrier_src;
    void *barrier_dst;
    dma_addr_t barrier_src_dma;
    dma_addr_t barrier_dst_dma;

    /* Direct probe self-test state (protected by chan.lock). */
    struct completion selftest_done;
    bool selftest_active;
    u32 selftest_status;
    u32 selftest_error;

    struct rcu_head rcu;
};

static struct vcore_dma_chan *to_vcore_chan(struct dma_chan *chan)
{
    return container_of(chan, struct vcore_dma_chan, chan);
}

static struct vcore_dma_desc *to_vcore_desc(struct dma_async_tx_descriptor *tx)
{
    return container_of(tx, struct vcore_dma_desc, tx);
}

/* Test-only trace ring: records lock-protected active cookie at enqueue/IRQ. */
static void vcore_dma_trace_locked(struct vcore_dma_chan *chan, char kind,
                                   const struct vcore_dma_desc *active,
                                   dma_cookie_t cookie, u32 status)
{
    struct vcore_dma_trace_event *e =
        &chan->trace[chan->trace_seq % VCORE_DMA_TRACE_RING];

    e->seq = chan->trace_seq++;
    e->kind = kind;
    e->active_cookie = active ? (int)active->tx.cookie : 0;
    e->cookie = (int)cookie;
    e->status = status;
}

static int vcore_dma_terminate_all(struct dma_chan *dchan);
static void vcore_dma_synchronize(struct dma_chan *dchan);

/* ---------------- address window / CSR helpers ---------------- */

static bool vcore_dma_window_valid(const struct vcore_dma_dev *vdev)
{
    return range_base <= range_limit;
}

static bool vcore_dma_range_ok(const struct vcore_dma_dev *vdev,
                               dma_addr_t addr, size_t len)
{
    u64 end;

    if (!vdev || !vcore_dma_window_valid(vdev))
        return false;
    if (!len || len > U32_MAX || addr > U32_MAX)
        return false;
    if (addr < range_base)
        return false;
    end = (u64)addr + (u64)len - 1;
    if (end > range_limit)
        return false;
    return true;
}

/*
 * Program the OpenTitan DMA CSRs for one transfer.  Caller must ensure the
 * hardware is idle and serialized (spinlock or quiesce barrier).  Range
 * validity and IRQ enable are parameters so the selftest error path and the
 * drain barrier reuse the exact same programming sequence.
 */
static void vcore_dma_program_locked(struct vcore_dma_dev *vdev,
                                     dma_addr_t src, dma_addr_t dst,
                                     u32 len, u32 width, bool range_valid,
                                     bool irq_enable)
{
    void __iomem *base = vdev->base;

    writel(DMA_STATUS_W1C_ALL, base + DMA_STATUS);
    writel(0u, base + DMA_INTR_TEST);
    writel(irq_enable ? 0x7u : 0u, base + DMA_INTR_ENABLE);
    writel(range_base, base + DMA_RANGE_BASE);
    writel(range_limit, base + DMA_RANGE_LIMIT);
    writel(range_valid ? 1u : 0u, base + DMA_RANGE_VALID);
    writel(0x77u, base + DMA_ADDR_SPACE_ID);
    writel(lower_32_bits(src), base + DMA_SRC_ADDR_LO);
    writel(upper_32_bits(src), base + DMA_SRC_ADDR_HI);
    writel(lower_32_bits(dst), base + DMA_DST_ADDR_LO);
    writel(upper_32_bits(dst), base + DMA_DST_ADDR_HI);
    writel(len, base + DMA_TOTAL_SIZE);
    writel(len, base + DMA_CHUNK_SIZE);
    writel(width, base + DMA_TRANSFER_WIDTH);
    writel(1u, base + DMA_SRC_CONFIG);
    writel(1u, base + DMA_DST_CONFIG);
    wmb();
}

static void vcore_dma_go(struct vcore_dma_dev *vdev)
{
    wmb();
    writel(DMA_CTRL_GO | DMA_CTRL_INITIAL | DMA_CTRL_OPCODE_COPY,
           vdev->base + DMA_CONTROL);
}

/*
 * Hardware quiesce barrier.  RTL dma.sv keeps tlul_req_outstanding for the
 * aborted request and DmaIdle refuses to start a new GO until that response
 * has arrived (dma.sv:147-155, 689-691).  Therefore, after ABORT, a small
 * transfer to driver-private barrier buffers can only complete after every
 * TL-UL response from the old transfer has been received.  tlul_mem_shared
 * performs RAM writes on request acceptance, before returning the response,
 * so completion of the barrier proves no old write is pending.
 *
 * Uses INT_ENABLE=0 and polls STATUS, so it is independent of IRQ delivery.
 * Called from sleeping context only; quiescing must already be set so the
 * IRQ handler ignores stale interrupts.
 */
static void vcore_dma_quiesce_barrier(struct vcore_dma_dev *vdev)
{
    void __iomem *base = vdev->base;
    u32 st;
    unsigned long warn_at;
    bool warned = false;

    /* Confirm the abort request was accepted by RTL. */
    warn_at = jiffies + msecs_to_jiffies(2000);
    for (;;) {
        st = readl(base + DMA_STATUS);
        if (st & (DMA_STATUS_ABORTED | DMA_STATUS_DONE | DMA_STATUS_ERROR))
            break;
        if (!warned && time_after_eq(jiffies, warn_at)) {
            dev_warn(vdev->dev, "quiesce: waiting for abort status (%08x)\n", st);
            warned = true;
        }
        usleep_range(100, 200);
    }

    /* Barrier transfer starts only after all old TL-UL responses returned. */
    {
        u64 count;
        unsigned long flags;

        spin_lock_irqsave(&vdev->chan.lock, flags);
        count = ++vdev->chan.barrier_count;
        spin_unlock_irqrestore(&vdev->chan.lock, flags);
        dev_info(vdev->dev, "quiesce: barrier start count=%llu\n", count);
    }
    vcore_dma_program_locked(vdev, vdev->barrier_src_dma, vdev->barrier_dst_dma,
                             VCORE_DMA_BARRIER_LEN, 2u, true, false);
    vcore_dma_go(vdev);

    warn_at = jiffies + msecs_to_jiffies(5000);
    warned = false;
    for (;;) {
        st = readl(base + DMA_STATUS);
        if (st & DMA_STATUS_TERMINAL)
            break;
        if (!warned && time_after_eq(jiffies, warn_at)) {
            dev_err(vdev->dev,
                    "quiesce: barrier timeout (status=%08x), keeping channel quarantined\n",
                    st);
            warned = true;
        }
        usleep_range(100, 200);
    }

    if (st & DMA_STATUS_ERROR)
        dev_err(vdev->dev, "quiesce: barrier error (status=%08x error=%08x)\n",
                st, readl(base + DMA_ERROR_CODE));

    writel(DMA_STATUS_W1C_ALL, base + DMA_STATUS);
    writel(0u, base + DMA_INTR_ENABLE);
    dev_info(vdev->dev, "quiesce: barrier done status=%08x\n", st);
}

/* ---------------- result/error handling ---------------- */

static enum dmaengine_tx_result vcore_dma_hw_result(u32 status, u32 error_code)
{
    if (status & DMA_STATUS_ERROR) {
        /*
         * RTL dma.sv has a single DmaBusErr bit for both read and write
         * response errors (dma.sv:955-956, 982-983), so a bus error cannot
         * be attributed to a direction.  Only source/destination address
         * configuration errors identify a side.  Use DMA_TRANS_ABORTED as a
         * generic failure (as arm-dma350 does) instead of falsely reporting
         * read/write direction; raw status/error/address are logged.
         */
        if (error_code == DMA_ERR_SRC_ADDR)
            return DMA_TRANS_READ_FAILED;
        if (error_code == DMA_ERR_DST_ADDR)
            return DMA_TRANS_WRITE_FAILED;
        return DMA_TRANS_ABORTED;
    }
    if (status & DMA_STATUS_DONE)
        return DMA_TRANS_NOERROR;
    return DMA_TRANS_ABORTED;
}

static void vcore_dma_record_result_locked(struct vcore_dma_chan *chan,
                                           struct vcore_dma_desc *desc,
                                           enum dmaengine_tx_result result,
                                           bool canceled)
{
    struct vcore_dma_result *r;

    r = &chan->results[chan->result_head % VCORE_DMA_RESULT_RING];
    r->cookie = desc->tx.cookie;
    r->status = desc->status;
    r->error_code = desc->error_code;
    r->result = result;
    r->canceled = canceled;
    chan->result_head++;
}

static bool vcore_dma_find_result_locked(struct vcore_dma_chan *chan,
                                         dma_cookie_t cookie,
                                         struct vcore_dma_result *out)
{
    u64 i;

    for (i = 0; i < VCORE_DMA_RESULT_RING && i < chan->result_head; i++) {
        u32 idx = (u32)((chan->result_head - 1u - i) % VCORE_DMA_RESULT_RING);
        if (chan->results[idx].cookie == cookie) {
            if (out)
                *out = chan->results[idx];
            return true;
        }
    }
    return false;
}

static void vcore_dma_complete_desc(struct vcore_dma_chan *chan,
                                    struct vcore_dma_desc *desc,
                                    bool invoke_callbacks)
{
    struct dmaengine_result res = {
        .result = DMA_TRANS_NOERROR,
        .residue = 0,
    };
    unsigned long flags;
    bool is_error = false;

    res.result = vcore_dma_hw_result(desc->status, desc->error_code);
    if ((desc->status & DMA_STATUS_ERROR) ||
        res.result != DMA_TRANS_NOERROR) {
        is_error = (desc->status & DMA_STATUS_ERROR) != 0;
        if (is_error)
            dev_err(chan->vdev->dev,
                    "descriptor error: cookie=%d status=%08x error_code=%08x result=%d src=%pad dst=%pad len=%zu width=%u\n",
                    desc->tx.cookie, desc->status, desc->error_code,
                    res.result, &desc->src, &desc->dst, desc->len, desc->width);
    }

    /* Provider contract: release mapping before completing the cookie. */
    dma_descriptor_unmap(&desc->tx);

    spin_lock_irqsave(&chan->lock, flags);
    if (desc->tx.cookie >= DMA_MIN_COOKIE) {
        dma_cookie_t cookie = desc->tx.cookie;

        vcore_dma_record_result_locked(chan, desc, res.result, false);
        /* dma_cookie_complete() clears desc->tx.cookie; preserve it for trace. */
        dma_cookie_complete(&desc->tx);
        vcore_dma_trace_locked(chan, 'D', NULL, cookie, desc->status);
    }
    spin_unlock_irqrestore(&chan->lock, flags);

    if (invoke_callbacks) {
        dmaengine_desc_get_callback_invoke(&desc->tx, &res);
        dma_run_dependencies(&desc->tx);
    }

    /*
     * DMA_CTRL_ACK clear means the descriptor must stay alive until the
     * client acknowledges it (async_tx_ack) and may still build dependency
     * chains on it.  With ACK set, free immediately.  Descriptors without
     * ACK are retained on chan->unacked and reaped once acknowledged or when
     * the channel is released.
     */
    spin_lock_irqsave(&chan->lock, flags);
    if (async_tx_test_ack(&desc->tx)) {
        spin_unlock_irqrestore(&chan->lock, flags);
        kfree(desc);
    } else {
        list_add_tail(&desc->node, &chan->unacked);
        spin_unlock_irqrestore(&chan->lock, flags);
    }
}

static void vcore_dma_reap_unacked(struct vcore_dma_chan *chan)
{
    struct vcore_dma_desc *desc, *tmp;
    LIST_HEAD(free_list);
    unsigned long flags;

    spin_lock_irqsave(&chan->lock, flags);
    list_for_each_entry_safe(desc, tmp, &chan->unacked, node) {
        if (async_tx_test_ack(&desc->tx)) {
            list_del_init(&desc->node);
            list_add_tail(&desc->node, &free_list);
        }
    }
    spin_unlock_irqrestore(&chan->lock, flags);

    list_for_each_entry_safe(desc, tmp, &free_list, node) {
        list_del_init(&desc->node);
        kfree(desc);
    }
}

static void vcore_dma_free_unacked(struct vcore_dma_chan *chan)
{
    struct vcore_dma_desc *desc, *tmp;
    LIST_HEAD(free_list);
    unsigned long flags;

    spin_lock_irqsave(&chan->lock, flags);
    list_splice_tail_init(&chan->unacked, &free_list);
    spin_unlock_irqrestore(&chan->lock, flags);
    list_for_each_entry_safe(desc, tmp, &free_list, node) {
        list_del_init(&desc->node);
        kfree(desc);
    }
}

static void vcore_dma_cancel_desc(struct vcore_dma_chan *chan,
                                  struct vcore_dma_desc *desc)
{
    unsigned long flags;
    enum dmaengine_tx_result result = DMA_TRANS_ABORTED;

    /*
     * Canceled descriptors have no callback and no dependency execution.
     * The mapping is released only after synchronize() proved hardware
     * quiescence.
     */
    dma_descriptor_unmap(&desc->tx);

    spin_lock_irqsave(&chan->lock, flags);
    if (desc->tx.cookie >= DMA_MIN_COOKIE) {
        vcore_dma_record_result_locked(chan, desc, result, true);
        dma_cookie_complete(&desc->tx);
    }
    spin_unlock_irqrestore(&chan->lock, flags);
    dev_dbg(chan->vdev->dev,
            "canceled descriptor: cookie=%d status=%08x error=%08x\n",
            desc->tx.cookie, desc->status, desc->error_code);
    kfree(desc);
}

/* ---------------- dmaengine operations ---------------- */

static void vcore_dma_start_next_locked(struct vcore_dma_chan *chan)
{
    struct vcore_dma_dev *vdev = chan->vdev;
    struct vcore_dma_desc *desc;
    u64 t0, dt;

    if (chan->active || chan->terminating || chan->quiescing ||
        chan->dead || list_empty(&chan->issued))
        return;

    desc = list_first_entry(&chan->issued, struct vcore_dma_desc, node);
    list_del_init(&desc->node);
    chan->active = desc;

    t0 = ktime_get_ns();
    vcore_dma_program_locked(vdev, desc->src, desc->dst, (u32)desc->len,
                             desc->width, true, true);
    vcore_dma_go(vdev);
    dt = ktime_get_ns() - t0;
    chan->start_count++;
    if (dt > chan->start_max_ns)
        chan->start_max_ns = dt;
    vcore_dma_trace_locked(chan, 'G', desc, desc->tx.cookie, 0);
}

static dma_cookie_t vcore_tx_submit(struct dma_async_tx_descriptor *tx)
{
    struct vcore_dma_desc *desc = to_vcore_desc(tx);
    struct vcore_dma_chan *chan = to_vcore_chan(tx->chan);
    unsigned long flags;
    dma_cookie_t cookie;

    spin_lock_irqsave(&chan->lock, flags);
    if (chan->dead || chan->terminating || chan->quiescing) {
        spin_unlock_irqrestore(&chan->lock, flags);
        /*
         * R2-04: the client must not use a descriptor after tx_submit(),
         * including a rejected submission.  Release the descriptor and any
         * attached dma_set_unmap() reference here, outside the lock.
         */
        dma_descriptor_unmap(&desc->tx);
        kfree(desc);
        return -ESHUTDOWN;
    }
    cookie = dma_cookie_assign(tx);
    list_add_tail(&desc->node, &chan->submitted);
    chan->submit_count++;
    vcore_dma_trace_locked(chan, 'S', chan->active, cookie, 0);
    spin_unlock_irqrestore(&chan->lock, flags);

    return cookie;
}

static int vcore_tx_desc_free(struct dma_async_tx_descriptor *tx)
{
    struct vcore_dma_desc *desc = to_vcore_desc(tx);

    dma_descriptor_unmap(&desc->tx);
    kfree(desc);
    return 0;
}

static irqreturn_t vcore_dma_irq(int irq, void *data)
{
    struct vcore_dma_dev *vdev = data;
    struct vcore_dma_chan *chan = &vdev->chan;
    struct vcore_dma_desc *desc;
    unsigned long flags;
    u32 intr, status, err;
    u64 t0, dt;

    spin_lock_irqsave(&chan->lock, flags);
    if (chan->quiescing || chan->dead) {
        spin_unlock_irqrestore(&chan->lock, flags);
        return IRQ_HANDLED;
    }

    t0 = ktime_get_ns();
    intr = readl(vdev->base + DMA_INTR_STATE);
    if (!(intr & 0x7u)) {
        chan->empty_irq_count++;
        vcore_dma_trace_locked(chan, 'E', chan->active, 0, 0);
        spin_unlock_irqrestore(&chan->lock, flags);
        return IRQ_NONE;
    }

    status = readl(vdev->base + DMA_STATUS);
    err = readl(vdev->base + DMA_ERROR_CODE);
    /*
     * INTR_TEST is a Status-type test latch that stays asserted until SW
     * writes 0.  Clear any test latch here so a spurious/test IRQ cannot
     * create a level-triggered interrupt storm; real status bits are
     * unaffected and are handled below.
     */
    writel(0u, vdev->base + DMA_INTR_TEST);

    /*
     * Only STATUS.DONE or STATUS.ERROR is a terminal completion.  A
     * chunk_done-only or INTR_TEST-only interrupt must neither complete
     * active DMAengine descriptors nor complete the probe selftest (R2-01).
     */
    if (!(status & DMA_STATUS_TERMINAL)) {
        chan->valid_irq_count++;
        chan->nonterminal_irq_count++;
        vcore_dma_trace_locked(chan, 'N', chan->active,
                               chan->active ? chan->active->tx.cookie : 0,
                               status);
        if (status & DMA_STATUS_CHUNK_DONE)
            writel(DMA_STATUS_CHUNK_DONE, vdev->base + DMA_STATUS);
        goto out_stats;
    }

    chan->valid_irq_count++;
    writel(DMA_STATUS_W1C_ALL, vdev->base + DMA_STATUS);
    if (vdev->selftest_active) {
        vdev->selftest_active = false;
        vdev->selftest_status = status;
        vdev->selftest_error = err;
        vcore_dma_trace_locked(chan, 'T', NULL, 0, status);
        complete(&vdev->selftest_done);
        goto out_stats;
    }

    if (chan->active) {
        desc = chan->active;
        vcore_dma_trace_locked(chan, 'Q', desc, desc->tx.cookie, status);
        chan->active = NULL;
        chan->active_irq_count++;
        desc->status = status;
        desc->error_code = err;
        list_add_tail(&desc->node, &chan->completed);
        vcore_dma_trace_locked(chan, 'C', NULL, desc->tx.cookie, status);
        tasklet_schedule(&chan->task);
    }

out_stats:
    dt = ktime_get_ns() - t0;
    chan->irq_count++;
    if (dt > chan->irq_max_ns)
        chan->irq_max_ns = dt;
    spin_unlock_irqrestore(&chan->lock, flags);
    return IRQ_HANDLED;
}

static void vcore_dma_tasklet(struct tasklet_struct *t)
{
    struct vcore_dma_chan *chan = from_tasklet(chan, t, task);
    struct vcore_dma_desc *desc, *tmp;
    LIST_HEAD(done);
    unsigned long flags;

    spin_lock_irqsave(&chan->lock, flags);
    list_splice_tail_init(&chan->completed, &done);
    vcore_dma_start_next_locked(chan);
    spin_unlock_irqrestore(&chan->lock, flags);

    list_for_each_entry_safe(desc, tmp, &done, node) {
        list_del_init(&desc->node);
        vcore_dma_complete_desc(chan, desc, true);
    }
    vcore_dma_reap_unacked(chan);
}

static int vcore_dma_alloc_chan_resources(struct dma_chan *dchan)
{
    return 0;
}

static void vcore_dma_free_chan_resources(struct dma_chan *dchan)
{
    struct vcore_dma_chan *chan = to_vcore_chan(dchan);

    vcore_dma_terminate_all(dchan);
    vcore_dma_synchronize(dchan);
    vcore_dma_reap_unacked(chan);
    vcore_dma_free_unacked(chan);
}

static struct dma_async_tx_descriptor *
vcore_dma_prep_memcpy(struct dma_chan *dchan, dma_addr_t dst, dma_addr_t src,
                      size_t len, unsigned long flags)
{
    struct vcore_dma_chan *chan = to_vcore_chan(dchan);
    struct vcore_dma_dev *vdev = chan->vdev;
    struct vcore_dma_desc *desc;
    u64 addr_mask;

    if (READ_ONCE(chan->dead) || READ_ONCE(chan->terminating) ||
        READ_ONCE(chan->quiescing))
        return NULL;
    if (!vcore_dma_range_ok(vdev, src, len) ||
        !vcore_dma_range_ok(vdev, dst, len))
        return NULL;

    desc = kzalloc(sizeof(*desc), GFP_ATOMIC);
    if (!desc)
        return NULL;

    desc->src = src;
    desc->dst = dst;
    desc->len = len;

    /*
     * OpenTitan DMA supports 1/2/4-byte transfer widths and requires both
     * addresses and total length to be aligned to the selected width.
     */
    addr_mask = src | dst | (u64)len;
    if ((addr_mask & 0x3u) == 0)
        desc->width = 2u;
    else if ((addr_mask & 0x1u) == 0)
        desc->width = 1u;
    else
        desc->width = 0u;

    dma_async_tx_descriptor_init(&desc->tx, dchan);
    desc->tx.flags = flags;
    desc->tx.tx_submit = vcore_tx_submit;
    desc->tx.desc_free = vcore_tx_desc_free;
    return &desc->tx;
}

static enum dma_status vcore_dma_tx_status(struct dma_chan *dchan,
                                           dma_cookie_t cookie,
                                           struct dma_tx_state *txstate)
{
    struct vcore_dma_chan *chan = to_vcore_chan(dchan);
    struct vcore_dma_result result;
    enum dma_status st;
    unsigned long flags;
    bool found;

    spin_lock_irqsave(&chan->lock, flags);
    st = dma_cookie_status(dchan, cookie, txstate);
    found = vcore_dma_find_result_locked(chan, cookie, &result);
    spin_unlock_irqrestore(&chan->lock, flags);

    if (st == DMA_COMPLETE && found &&
        (result.canceled || result.result != DMA_TRANS_NOERROR)) {
        if (txstate)
            txstate->residue = 0;
        return DMA_ERROR;
    }
    return st;
}

static void vcore_dma_issue_pending(struct dma_chan *dchan)
{
    struct vcore_dma_chan *chan = to_vcore_chan(dchan);
    unsigned long flags;

    spin_lock_irqsave(&chan->lock, flags);
    if (!chan->dead && !chan->terminating && !chan->quiescing) {
        dma_cookie_t sub_cookie = 0;
        if (!list_empty(&chan->submitted))
            sub_cookie = list_first_entry(&chan->submitted,
                                          struct vcore_dma_desc, node)->tx.cookie;
        chan->issue_count++;
        vcore_dma_trace_locked(chan, 'I', chan->active, sub_cookie, 0);
        list_splice_tail_init(&chan->submitted, &chan->issued);
        vcore_dma_start_next_locked(chan);
    }
    spin_unlock_irqrestore(&chan->lock, flags);
    vcore_dma_reap_unacked(chan);
}

static int vcore_dma_terminate_all(struct dma_chan *dchan)
{
    struct vcore_dma_chan *chan = to_vcore_chan(dchan);
    struct vcore_dma_dev *vdev = chan->vdev;
    struct vcore_dma_desc *desc;
    unsigned long flags;

    spin_lock_irqsave(&chan->lock, flags);
    if (chan->terminating) {
        spin_unlock_irqrestore(&chan->lock, flags);
        return 0;
    }
    chan->terminating = true;

    if (chan->active) {
        desc = chan->active;
        chan->active = NULL;
        desc->status |= DMA_STATUS_ABORTED;
        /* R2-02: mask the level IRQ source before abort/quiesce ownership. */
        writel(0u, vdev->base + DMA_INTR_ENABLE);
        writel(DMA_CTRL_ABORT, vdev->base + DMA_CONTROL);
        chan->needs_quiesce = true;
        list_add_tail(&desc->node, &chan->canceled);
    }
    /*
     * Preserve cookie completion order: active, then issued FIFO, then
     * submitted FIFO.  These are all later than any completed-list cookies.
     */
    list_splice_tail_init(&chan->issued, &chan->canceled);
    list_splice_tail_init(&chan->submitted, &chan->canceled);
    list_for_each_entry(desc, &chan->canceled, node) {
        if (!(desc->status & DMA_STATUS_ABORTED))
            desc->status |= DMA_STATUS_ABORTED;
    }
    spin_unlock_irqrestore(&chan->lock, flags);
    return 0;
}

static void vcore_dma_synchronize(struct dma_chan *dchan)
{
    struct vcore_dma_chan *chan = to_vcore_chan(dchan);
    struct vcore_dma_dev *vdev = chan->vdev;
    struct vcore_dma_desc *desc, *tmp;
    LIST_HEAD(done_head);
    LIST_HEAD(canceled_head);
    unsigned long flags;
    bool need_drain;
    bool has_work;

    might_sleep();
    /* R2-03: one sleeper owns the whole drain/barrier round. */
    {
        bool contended = mutex_is_locked(&chan->sync_lock);
        if (contended)
            dev_info(vdev->dev,
                     "synchronize: serialized behind active drain caller\n");
        mutex_lock(&chan->sync_lock);
    }

    spin_lock_irqsave(&chan->lock, flags);
    has_work = chan->active || !list_empty(&chan->issued) ||
               !list_empty(&chan->submitted);
    spin_unlock_irqrestore(&chan->lock, flags);
    if (has_work && !chan->terminating)
        vcore_dma_terminate_all(dchan);

    /* No callbacks may be running or scheduled after this point. */
    tasklet_kill(&chan->task);

    spin_lock_irqsave(&chan->lock, flags);
    list_splice_tail_init(&chan->completed, &done_head);
    need_drain = chan->needs_quiesce;
    if (need_drain) {
        chan->quiescing = true;
        writel(0u, vdev->base + DMA_INTR_ENABLE);
    }
    spin_unlock_irqrestore(&chan->lock, flags);

    if (need_drain) {
        /* R2-02: wait out any in-flight handler outside the lock. */
        synchronize_irq(vdev->irq);
    }

    /* Descriptors already completed by hardware still get callbacks. */
    list_for_each_entry_safe(desc, tmp, &done_head, node) {
        list_del_init(&desc->node);
        vcore_dma_complete_desc(chan, desc, true);
    }

    vcore_dma_reap_unacked(chan);

    /* Prove no old hardware access remains before releasing canceled descs. */
    if (need_drain) {
        vcore_dma_quiesce_barrier(vdev);
        spin_lock_irqsave(&chan->lock, flags);
        chan->needs_quiesce = false;
        chan->quiescing = false;
        spin_unlock_irqrestore(&chan->lock, flags);
    }

    spin_lock_irqsave(&chan->lock, flags);
    list_splice_tail_init(&chan->canceled, &canceled_head);
    spin_unlock_irqrestore(&chan->lock, flags);

    list_for_each_entry_safe(desc, tmp, &canceled_head, node) {
        list_del_init(&desc->node);
        vcore_dma_cancel_desc(chan, desc);
    }

    spin_lock_irqsave(&chan->lock, flags);
    chan->terminating = false;
    spin_unlock_irqrestore(&chan->lock, flags);
    mutex_unlock(&chan->sync_lock);
}

static ssize_t latency_stats_show(struct device *dev,
                                  struct device_attribute *attr, char *buf)
{
    struct vcore_dma_dev *vdev = dev_get_drvdata(dev);
    struct vcore_dma_chan *chan;
    unsigned long flags;
    u64 start_count, start_max, irq_count, irq_max, nonterminal, barrier_count;
    u64 valid_irq, empty_irq, active_irq, submit_count, issue_count;

    if (!vdev)
        return -ENODEV;
    chan = &vdev->chan;
    spin_lock_irqsave(&chan->lock, flags);
    start_count = chan->start_count;
    start_max = chan->start_max_ns;
    irq_count = chan->irq_count;
    irq_max = chan->irq_max_ns;
    nonterminal = chan->nonterminal_irq_count;
    barrier_count = chan->barrier_count;
    valid_irq = chan->valid_irq_count;
    empty_irq = chan->empty_irq_count;
    active_irq = chan->active_irq_count;
    submit_count = chan->submit_count;
    issue_count = chan->issue_count;
    spin_unlock_irqrestore(&chan->lock, flags);
    return sysfs_emit(buf,
                      "start_count=%llu start_max_ns=%llu irq_count=%llu irq_max_ns=%llu nonterminal_irq_count=%llu barrier_count=%llu valid_irq_count=%llu empty_irq_count=%llu active_irq_count=%llu submit_count=%llu issue_count=%llu\n",
                      start_count, start_max, irq_count, irq_max, nonterminal,
                      barrier_count, valid_irq, empty_irq, active_irq,
                      submit_count, issue_count);
}
static DEVICE_ATTR_RO(latency_stats);

static ssize_t test_trace_show(struct device *dev,
                               struct device_attribute *attr, char *buf)
{
    struct vcore_dma_dev *vdev = dev_get_drvdata(dev);
    struct vcore_dma_chan *chan;
    unsigned long flags;
    u64 start, seq;
    size_t off = 0;

    if (!vdev)
        return -ENODEV;
    chan = &vdev->chan;
    spin_lock_irqsave(&chan->lock, flags);
    seq = chan->trace_seq;
    start = seq > VCORE_DMA_TRACE_RING ? seq - VCORE_DMA_TRACE_RING : 0;
    for (u64 i = start; i < seq; i++) {
        struct vcore_dma_trace_event *e =
            &chan->trace[i % VCORE_DMA_TRACE_RING];
        if (off + 96 >= PAGE_SIZE)
            break;
        off += sysfs_emit_at(buf, off,
                             "seq=%llu kind=%c active_cookie=%d cookie=%d status=%08x\n",
                             e->seq, e->kind, e->active_cookie, e->cookie,
                             e->status);
    }
    spin_unlock_irqrestore(&chan->lock, flags);
    return off;
}
static DEVICE_ATTR_RO(test_trace);

static void vcore_dma_device_release(struct dma_device *dma_dev)
{
    struct vcore_dma_dev *vdev =
        container_of(dma_dev, struct vcore_dma_dev, dma_dev);

    tasklet_kill(&vdev->chan.task);
    if (vdev->latency_attr_created && vdev->dev) {
        device_remove_file(vdev->dev, &dev_attr_latency_stats);
        vdev->latency_attr_created = false;
    }
    if (vdev->trace_attr_created && vdev->dev) {
        device_remove_file(vdev->dev, &dev_attr_test_trace);
        vdev->trace_attr_created = false;
    }
    if (vdev->base) {
        writel(0u, vdev->base + DMA_INTR_ENABLE);
        writel(DMA_STATUS_W1C_ALL, vdev->base + DMA_STATUS);
    }
    if (vdev->irq_requested) {
        free_irq(vdev->irq, vdev);
        vdev->irq_requested = false;
    }
    tasklet_kill(&vdev->chan.task);
    if (vdev->barrier_src)
        dma_free_coherent(vdev->dev, VCORE_DMA_BARRIER_LEN,
                          vdev->barrier_src, vdev->barrier_src_dma);
    if (vdev->barrier_dst)
        dma_free_coherent(vdev->dev, VCORE_DMA_BARRIER_LEN,
                          vdev->barrier_dst, vdev->barrier_dst_dma);
    if (vdev->base)
        iounmap(vdev->base);
    if (vdev->dev)
        put_device(vdev->dev);
    kfree_rcu(vdev, rcu);
}

/* ---------------- direct probe self-test (legacy P0-G test) ---------------- */

static void vcore_dma_selftest_prepare_irq(struct vcore_dma_dev *vdev)
{
    struct vcore_dma_chan *chan = &vdev->chan;
    unsigned long flags;

    /* R2-01: mask and clear old IRQ sources before publishing selftest state. */
    spin_lock_irqsave(&chan->lock, flags);
    writel(0u, vdev->base + DMA_INTR_ENABLE);
    writel(DMA_STATUS_W1C_ALL, vdev->base + DMA_STATUS);
    writel(0u, vdev->base + DMA_INTR_TEST);
    vdev->selftest_active = false;
    spin_unlock_irqrestore(&chan->lock, flags);
    synchronize_irq(vdev->irq);
}

static void vcore_dma_selftest_quiesce(struct vcore_dma_dev *vdev)
{
    struct vcore_dma_chan *chan = &vdev->chan;
    unsigned long flags;

    spin_lock_irqsave(&chan->lock, flags);
    chan->quiescing = true;
    writel(0u, vdev->base + DMA_INTR_ENABLE);
    writel(DMA_CTRL_ABORT, vdev->base + DMA_CONTROL);
    vdev->selftest_active = false;
    spin_unlock_irqrestore(&chan->lock, flags);
    synchronize_irq(vdev->irq);

    vcore_dma_quiesce_barrier(vdev);

    spin_lock_irqsave(&chan->lock, flags);
    chan->quiescing = false;
    spin_unlock_irqrestore(&chan->lock, flags);
}

static int vcore_dma_selftest_one(struct vcore_dma_dev *vdev, bool error_path)
{
    struct device *dev = vdev->dev;
    void __iomem *base = vdev->base;
    size_t len = 256;
    void *src = NULL, *dst = NULL;
    dma_addr_t src_dma = 0, dst_dma = 0;
    u32 i, st, ec;
    unsigned long timeout;
    unsigned long flags;
    unsigned int timeout_ms = self_test_timeout_ms ? self_test_timeout_ms : 2000;
    bool inject_lost_irq = !error_path &&
        (self_test_inject & VCORE_DMA_SELFTEST_INJECT_LOST_IRQ);
    bool irq_enable = !inject_lost_irq;
    bool started = false;
    int ret = 0;

    src = dma_alloc_coherent(dev, len, &src_dma, GFP_KERNEL);
    dst = dma_alloc_coherent(dev, len, &dst_dma, GFP_KERNEL);
    if (!src || !dst) {
        dev_err(dev, "VCORE_DMA_SELFTEST: dma_alloc_coherent failed\n");
        ret = -ENOMEM;
        goto out_free;
    }
    if (!vcore_dma_range_ok(vdev, src_dma, len) ||
        !vcore_dma_range_ok(vdev, dst_dma, len)) {
        dev_err(dev, "VCORE_DMA_SELFTEST: buffer outside DMA window src=%pad dst=%pad\n",
                &src_dma, &dst_dma);
        ret = -ERANGE;
        goto out_free;
    }

    dev_info(dev, "VCORE_DMA_SELFTEST: %s src_dma=%pad dst_dma=%pad len=%zu irq=%d\n",
             error_path ? "error-path" : "copy", &src_dma, &dst_dma, len, vdev->irq);

    for (i = 0; i < len; i++) {
        ((u8 *)src)[i] = (u8)(0x40u + i);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();

    vcore_dma_selftest_prepare_irq(vdev);
    vdev->selftest_status = 0;
    vdev->selftest_error = 0;
    reinit_completion(&vdev->selftest_done);

    /*
     * R2-01: serialize state publication and GO under the same lock; the
     * selftest still completes only on terminal DONE/ERROR.
     */
    spin_lock_irqsave(&vdev->chan.lock, flags);
    vdev->selftest_status = 0;
    vdev->selftest_error = 0;
    vcore_dma_program_locked(vdev, src_dma, dst_dma, (u32)len, 2u,
                             !error_path, irq_enable);
    vdev->selftest_active = true;
    vcore_dma_go(vdev);
    started = true;
    spin_unlock_irqrestore(&vdev->chan.lock, flags);

    timeout = wait_for_completion_timeout(&vdev->selftest_done,
                                          msecs_to_jiffies(timeout_ms));
    spin_lock_irqsave(&vdev->chan.lock, flags);
    vdev->selftest_active = false;
    st = vdev->selftest_status;
    ec = vdev->selftest_error;
    spin_unlock_irqrestore(&vdev->chan.lock, flags);

    if (!timeout) {
        dev_err(dev, "VCORE_DMA_SELFTEST: %s timeout after %u ms (status=%08x err=%08x inject=%d)\n",
                error_path ? "error-path" : "copy", timeout_ms,
                readl(base + DMA_STATUS), readl(base + DMA_ERROR_CODE),
                self_test_inject);
        ret = -ETIMEDOUT;
    } else if (error_path) {
        if (!(st & DMA_STATUS_ERROR) || !(ec & DMA_ERR_RANGE_VALID)) {
            dev_err(dev, "VCORE_DMA_SELFTEST: error-path bad status=%08x err=%08x\n",
                    st, ec);
            ret = -EIO;
        } else {
            dev_info(dev, "VCORE_DMA_SELFTEST: error-path PASS (status=%08x err=%08x)\n",
                     st, ec);
        }
    } else {
        if (!(st & DMA_STATUS_DONE) || (st & DMA_STATUS_ERROR) || ec != 0) {
            dev_err(dev, "VCORE_DMA_SELFTEST: copy bad status=%08x err=%08x\n", st, ec);
            ret = -EIO;
        } else {
            dma_rmb();
            for (i = 0; i < len; i++) {
                if (((u8 *)dst)[i] != (u8)(0x40u + i)) {
                    dev_err(dev, "VCORE_DMA_SELFTEST: data mismatch at %u got=%02x want=%02x\n",
                            i, ((u8 *)dst)[i], (u8)(0x40u + i));
                    ret = -EINVAL;
                    break;
                }
            }
        }
    }

    if (started && ret != 0)
        vcore_dma_selftest_quiesce(vdev);
    else
        writel(DMA_STATUS_W1C_ALL, base + DMA_STATUS);
out_free:
    if (src)
        dma_free_coherent(dev, len, src, src_dma);
    if (dst)
        dma_free_coherent(dev, len, dst, dst_dma);
    return ret;
}

static int vcore_dma_selftest(struct vcore_dma_dev *vdev)
{
    int ret;

    ret = vcore_dma_selftest_one(vdev, false);
    if (ret == 0)
        ret = vcore_dma_selftest_one(vdev, true);
    if (ret == 0)
        dev_info(vdev->dev, "VCORE_DMA_SELFTEST: PASS\n");
    else
        dev_err(vdev->dev, "VCORE_DMA_SELFTEST: FAIL err=%d\n", ret);
    return ret;
}

/* ---------------- probe/remove/lifetime ---------------- */

static void vcore_dma_teardown_resources(struct vcore_dma_dev *vdev)
{
    tasklet_kill(&vdev->chan.task);
    if (vdev->latency_attr_created && vdev->dev) {
        device_remove_file(vdev->dev, &dev_attr_latency_stats);
        vdev->latency_attr_created = false;
    }
    if (vdev->trace_attr_created && vdev->dev) {
        device_remove_file(vdev->dev, &dev_attr_test_trace);
        vdev->trace_attr_created = false;
    }
    if (vdev->base) {
        writel(0u, vdev->base + DMA_INTR_ENABLE);
        writel(DMA_STATUS_W1C_ALL, vdev->base + DMA_STATUS);
    }
    if (vdev->irq_requested) {
        free_irq(vdev->irq, vdev);
        vdev->irq_requested = false;
    }
    tasklet_kill(&vdev->chan.task);
    if (vdev->barrier_src)
        dma_free_coherent(vdev->dev, VCORE_DMA_BARRIER_LEN,
                          vdev->barrier_src, vdev->barrier_src_dma);
    if (vdev->barrier_dst)
        dma_free_coherent(vdev->dev, VCORE_DMA_BARRIER_LEN,
                          vdev->barrier_dst, vdev->barrier_dst_dma);
    if (vdev->base)
        iounmap(vdev->base);
    if (vdev->dev)
        put_device(vdev->dev);
}

static int vcore_dma_probe(struct platform_device *pdev)
{
    struct device *dev = &pdev->dev;
    struct vcore_dma_dev *vdev;
    struct dma_device *dma_dev;
    struct dma_chan *dchan;
    struct resource *res;
    int irq, ret;

    if (!vcore_dma_window_valid(NULL)) {
        dev_err(dev, "probe: invalid DMA range %08x..%08x\n",
                range_base, range_limit);
        return -EINVAL;
    }

    vdev = kzalloc(sizeof(*vdev), GFP_KERNEL);
    if (!vdev)
        return -ENOMEM;
    vdev->dev = get_device(dev);

    res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
    if (!res) {
        dev_err(dev, "probe: missing IORESOURCE_MEM\n");
        ret = -ENODEV;
        goto err_put;
    }
    vdev->base = ioremap(res->start, resource_size(res));
    if (!vdev->base) {
        dev_err(dev, "probe: ioremap failed\n");
        ret = -ENOMEM;
        goto err_put;
    }

    irq = platform_get_irq(pdev, 0);
    if (irq < 0) {
        dev_err(dev, "probe: platform_get_irq failed: %d\n", irq);
        ret = irq;
        goto err_unmap;
    }
    vdev->irq = irq;

    init_completion(&vdev->selftest_done);
    spin_lock_init(&vdev->chan.lock);
    mutex_init(&vdev->chan.sync_lock);
    INIT_LIST_HEAD(&vdev->chan.submitted);
    INIT_LIST_HEAD(&vdev->chan.issued);
    INIT_LIST_HEAD(&vdev->chan.completed);
    INIT_LIST_HEAD(&vdev->chan.canceled);
    INIT_LIST_HEAD(&vdev->chan.unacked);
    vdev->chan.vdev = vdev;
    tasklet_setup(&vdev->chan.task, vcore_dma_tasklet);

    ret = dma_set_mask_and_coherent(dev, DMA_BIT_MASK(32));
    if (ret) {
        dev_err(dev, "probe: dma_set_mask_and_coherent failed: %d\n", ret);
        goto err_unmap;
    }

    ret = request_irq(vdev->irq, vcore_dma_irq, 0, "vcore-dma", vdev);
    if (ret) {
        dev_err(dev, "probe: request_irq(%d) failed: %d\n", vdev->irq, ret);
        goto err_unmap;
    }
    vdev->irq_requested = true;

    vdev->barrier_src = dma_alloc_coherent(dev, VCORE_DMA_BARRIER_LEN,
                                           &vdev->barrier_src_dma, GFP_KERNEL);
    vdev->barrier_dst = dma_alloc_coherent(dev, VCORE_DMA_BARRIER_LEN,
                                           &vdev->barrier_dst_dma, GFP_KERNEL);
    if (!vdev->barrier_src || !vdev->barrier_dst ||
        !vcore_dma_range_ok(vdev, vdev->barrier_src_dma, VCORE_DMA_BARRIER_LEN) ||
        !vcore_dma_range_ok(vdev, vdev->barrier_dst_dma, VCORE_DMA_BARRIER_LEN)) {
        dev_err(dev, "probe: barrier buffer allocation/range failed\n");
        ret = -ENOMEM;
        goto err_resources;
    }
    memset(vdev->barrier_src, 0x5a, VCORE_DMA_BARRIER_LEN);
    memset(vdev->barrier_dst, 0, VCORE_DMA_BARRIER_LEN);
    dma_wmb();

    dev_info(dev, "probe: regs=%pa irq=%d range=%08x..%08x\n",
             &res->start, vdev->irq, range_base, range_limit);

    if (self_test) {
        ret = vcore_dma_selftest(vdev);
        if (ret) {
            dev_err(dev, "probe: self-test failed (%d), not registering dmaengine\n",
                    ret);
            goto err_resources;
        }
    }

    dma_dev = &vdev->dma_dev;
    INIT_LIST_HEAD(&dma_dev->channels);
    dma_dev->dev = dev;
    dma_dev->copy_align = DMAENGINE_ALIGN_1_BYTE;
    dma_dev->directions = BIT(DMA_MEM_TO_MEM);
    dma_dev->residue_granularity = DMA_RESIDUE_GRANULARITY_DESCRIPTOR;
    dma_dev->src_addr_widths = BIT(DMA_SLAVE_BUSWIDTH_1_BYTE) |
                               BIT(DMA_SLAVE_BUSWIDTH_2_BYTES) |
                               BIT(DMA_SLAVE_BUSWIDTH_4_BYTES);
    dma_dev->dst_addr_widths = dma_dev->src_addr_widths;
    dma_cap_set(DMA_MEMCPY, dma_dev->cap_mask);

    dma_dev->device_alloc_chan_resources = vcore_dma_alloc_chan_resources;
    dma_dev->device_free_chan_resources = vcore_dma_free_chan_resources;
    dma_dev->device_prep_dma_memcpy = vcore_dma_prep_memcpy;
    dma_dev->device_tx_status = vcore_dma_tx_status;
    dma_dev->device_issue_pending = vcore_dma_issue_pending;
    dma_dev->device_terminate_all = vcore_dma_terminate_all;
    dma_dev->device_synchronize = vcore_dma_synchronize;
    dma_dev->device_release = vcore_dma_device_release;

    dchan = &vdev->chan.chan;
    dchan->device = dma_dev;
    dma_cookie_init(dchan);
    list_add_tail(&dchan->device_node, &dma_dev->channels);

    ret = dma_async_device_register(dma_dev);
    if (ret) {
        dev_err(dev, "probe: dma_async_device_register failed: %d\n", ret);
        list_del_init(&dchan->device_node);
        goto err_resources;
    }
    vdev->registered = true;
    platform_set_drvdata(pdev, vdev);

    if (device_create_file(dev, &dev_attr_latency_stats) == 0)
        vdev->latency_attr_created = true;
    if (device_create_file(dev, &dev_attr_test_trace) == 0)
        vdev->trace_attr_created = true;

    dev_info(dev, "registered dmaengine device dma%d (channel dma%dchan0, irq=%d)\n",
             dma_dev->dev_id, dma_dev->dev_id, vdev->irq);
    return 0;

err_resources:
    vcore_dma_teardown_resources(vdev);
    kfree(vdev);
    return ret;
err_unmap:
    iounmap(vdev->base);
err_put:
    put_device(vdev->dev);
    kfree(vdev);
    return ret;
}

static void vcore_dma_remove(struct platform_device *pdev)
{
    struct vcore_dma_dev *vdev = platform_get_drvdata(pdev);
    struct vcore_dma_chan *chan;
    unsigned long flags;

    if (!vdev)
        return;
    platform_set_drvdata(pdev, NULL);

    chan = &vdev->chan;
    /* R2-02: mask the level IRQ source in the same lock as ownership switch. */
    spin_lock_irqsave(&chan->lock, flags);
    chan->dead = true;
    writel(0u, vdev->base + DMA_INTR_ENABLE);
    spin_unlock_irqrestore(&chan->lock, flags);
    synchronize_irq(vdev->irq);

    vcore_dma_terminate_all(&chan->chan);
    vcore_dma_synchronize(&chan->chan);
    tasklet_kill(&chan->task);

    if (vdev->base) {
        writel(0u, vdev->base + DMA_INTR_ENABLE);
        writel(DMA_STATUS_W1C_ALL, vdev->base + DMA_STATUS);
    }

    dev_info(&pdev->dev, "remove: unregistering dmaengine device\n");
    /*
     * After unregister, device_release may free vdev synchronously; do not
     * access vdev below this point.
     */
    dma_async_device_unregister(&vdev->dma_dev);
}

static const struct of_device_id vcore_dma_of_match[] = {
    { .compatible = "vcore,opentitan-dma" },
    { }
};
MODULE_DEVICE_TABLE(of, vcore_dma_of_match);

static struct platform_driver vcore_dma_driver = {
    .driver = {
        .name = "vcore-opentitan-dma",
        .of_match_table = vcore_dma_of_match,
    },
    .probe = vcore_dma_probe,
    .remove = vcore_dma_remove,
};
module_platform_driver(vcore_dma_driver);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("vcore");
MODULE_DESCRIPTION("qemu-sv vcore OpenTitan DMA dmaengine driver");
