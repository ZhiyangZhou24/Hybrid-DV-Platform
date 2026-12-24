// SPDX-License-Identifier: GPL-2.0
/*
 * bidir_axi_dma.c - AXI-11 Linux platform/misc driver for bidir_axi_dma.
 *
 * State/lifetime design (S3-R3-01/S3-R3-02):
 *  - All DMA/MMIO operations serialize on d->lock; only one coherent buffer
 *    and one DMA request exist. A buffer is never reused until the previous
 *    hardware request is confirmed idle AND its IRQ has been delivered and
 *    synchronized.
 *  - IRQ ownership uses active/fault flags + active_irq/late_irq counters.
 *    Timeout/signal/removal wake paths always quiesce busy; if idle cannot be
 *    confirmed the driver keeps a sticky fault and rejects reuse (-EBUSY)
 *    until hardware becomes idle and the late IRQ is observed+synchronized.
 *  - Raw MMIO writes to CTRL/IRQ_DELAY/IRQ_CLEAR are rejected so raw MMIO
 *    cannot start/steer DMA outside request ownership; descriptor/scratch
 *    MMIO writes are rejected while active/fault/busy.
 *  - struct bidir_dev is kref-managed: each open fd holds a reference; remove
 *    marks removing, deregisters misc, wakes/waits for in-flight ioctl/DMA,
 *    confirms hardware idle+IRQ sync, frees IRQ/DMA/iomap, and drops the
 *    driver reference. Old fds stay valid but return -ENODEV for any ioctl
 *    and free the object only on final close.
 */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/of_device.h>
#include <linux/io.h>
#include <linux/irq.h>
#include <linux/interrupt.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/uaccess.h>
#include <linux/dma-mapping.h>
#include <linux/mutex.h>
#include <linux/wait.h>
#include <linux/jiffies.h>
#include <linux/delay.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/kref.h>
#include <linux/sched.h>

#include "../uapi/bidir_axi_dma_uapi.h"

#define BIDIR_REG_CTRL          0x00
#define BIDIR_REG_STATUS        0x04
#define BIDIR_REG_DESC_LO       0x10
#define BIDIR_REG_DESC_HI       0x14
#define BIDIR_REG_SCRATCH       0x1c
#define BIDIR_REG_LAST_LEN      0x20
#define BIDIR_REG_IRQ_DELAY     0x2c
#define BIDIR_REG_IRQ_CLEAR     0x40
#define BIDIR_REG_LOCAL_SRAM    0x1000
#define BIDIR_REG_DEBUG_FINISH  0xf004

#define BIDIR_STATUS_BUSY       (1u << 0)
#define BIDIR_STATUS_DONE       (1u << 1)
#define BIDIR_STATUS_ERROR      (1u << 2)
#define BIDIR_STATUS_IRQ        (1u << 3)

#define BIDIR_BUF_SIZE          4096
#define BIDIR_DESC_OFF          0
#define BIDIR_SRC_OFF           0x100
#define BIDIR_DST_OFF           0x200
#define BIDIR_MAX_XFER          256
#define BIDIR_TIMEOUT_DELAY_CYC 2000000u
#define BIDIR_QUIESCE_MS        5000u
#define BIDIR_IRQ_SYNC_MS       1000u

struct bidir_dev {
    struct device *dev;
    void __iomem *base;
    int irq;
    struct miscdevice misc;
    struct kref refs;
    spinlock_t irq_lock;
    struct mutex lock;
    wait_queue_head_t wq;

    atomic_t raw_irqs;
    atomic_t active_irqs;
    atomic_t late_irqs;
    u32 active_status;
    bool active;
    bool fault;
    bool removing;
    u32 fault_late_mark;

    bool irq_requested;
    void *buf;
    dma_addr_t buf_dma;
    u64 desc_dma;
    u64 src_dma;
    u64 dst_dma;
};

static void bidir_free_kref(struct kref *ref)
{
    struct bidir_dev *d = container_of(ref, struct bidir_dev, refs);
    kfree(d);
}

static irqreturn_t bidir_irq(int irq, void *data)
{
    struct bidir_dev *d = data;
    unsigned long flags;
    u32 st = readl(d->base + BIDIR_REG_STATUS);

    /* Clear the level IRQ at the DUT first. */
    writel(0, d->base + BIDIR_REG_IRQ_CLEAR);

    spin_lock_irqsave(&d->irq_lock, flags);
    atomic_inc(&d->raw_irqs);
    if (READ_ONCE(d->active) && !READ_ONCE(d->fault)) {
        d->active_status = st;
        atomic_inc(&d->active_irqs);
    } else {
        atomic_inc(&d->late_irqs);
    }
    spin_unlock_irqrestore(&d->irq_lock, flags);
    wake_up_interruptible(&d->wq);
    return IRQ_HANDLED;
}

static void bidir_clear_irq(struct bidir_dev *d)
{
    writel(0, d->base + BIDIR_REG_IRQ_CLEAR);
}

static void bidir_fill_pattern(void *buf, u32 len, u32 seed)
{
    u64 *p = buf;
    u32 words = len / 8u;
    u32 i;

    for (i = 0; i < words; i++) {
        u64 v = 0x0123456789abcdefULL ^ ((u64)seed << 32) ^
                ((u64)i * 0x1111111111111111ULL) ^ (u64)(seed + i);
        p[i] = v;
    }
}

static void bidir_active_clear_locked(struct bidir_dev *d)
{
    unsigned long flags;

    spin_lock_irqsave(&d->irq_lock, flags);
    WRITE_ONCE(d->active, false);
    WRITE_ONCE(d->fault, false);
    spin_unlock_irqrestore(&d->irq_lock, flags);
}

static int bidir_active_set_locked(struct bidir_dev *d)
{
    unsigned long flags;
    int ret = 0;

    spin_lock_irqsave(&d->irq_lock, flags);
    if (READ_ONCE(d->removing)) {
        ret = -ENODEV;
    } else {
        atomic_set(&d->active_irqs, 0);
        d->active_status = 0;
        WRITE_ONCE(d->fault, false);
        WRITE_ONCE(d->active, true);
    }
    spin_unlock_irqrestore(&d->irq_lock, flags);
    return ret;
}

static void bidir_set_fault_locked(struct bidir_dev *d)
{
    unsigned long flags;

    spin_lock_irqsave(&d->irq_lock, flags);
    d->fault_late_mark = (u32)atomic_read(&d->late_irqs);
    WRITE_ONCE(d->fault, true);
    spin_unlock_irqrestore(&d->irq_lock, flags);
}

/* Wait until DUT busy clears and old request IRQ is delivered+synchronized.
 * If busy cannot be confirmed idle within quiesce_ms, return -EBUSY and leave
 * active/fault ownership with the caller. On success active is cleared. */
static int bidir_quiesce_locked(struct bidir_dev *d, u32 quiesce_ms,
                                u32 *busy_after, u32 *irq_delta)
{
    unsigned long deadline, irq_deadline;
    u32 st;

    deadline = jiffies + msecs_to_jiffies(quiesce_ms ? quiesce_ms : BIDIR_QUIESCE_MS);
    for (;;) {
        st = readl(d->base + BIDIR_REG_STATUS);
        if (!(st & BIDIR_STATUS_BUSY))
            break;
        if (!time_before(jiffies, deadline))
            break;
        msleep(1);
        cond_resched();
    }
    *busy_after = st & BIDIR_STATUS_BUSY;
    if (*busy_after)
        return -EBUSY;

    /* Wait for the old request's IRQ handler to observe/clear the source. */
    irq_deadline = jiffies + msecs_to_jiffies(BIDIR_IRQ_SYNC_MS);
    while (!atomic_read(&d->active_irqs) && time_before(jiffies, irq_deadline)) {
        msleep(1);
        cond_resched();
    }
    if (!atomic_read(&d->active_irqs))
        return -EIO;

    synchronize_irq(d->irq);
    writel(0, d->base + BIDIR_REG_IRQ_DELAY);
    bidir_clear_irq(d);
    synchronize_irq(d->irq);
    st = readl(d->base + BIDIR_REG_STATUS);
    if (st & (BIDIR_STATUS_BUSY | BIDIR_STATUS_IRQ))
        return -EIO;

    *irq_delta = (u32)atomic_read(&d->active_irqs);
    bidir_active_clear_locked(d);
    return 0;
}

/* Recover a sticky fault only after hardware is idle and the late IRQ from the
 * faulted request has been observed and synchronized. Never touches buffer. */
static int bidir_recover_if_needed_locked(struct bidir_dev *d, u32 *recovered)
{
    unsigned long deadline;
    u32 st, mark;
    unsigned long flags;

    if (!READ_ONCE(d->active) && !READ_ONCE(d->fault)) {
        st = readl(d->base + BIDIR_REG_STATUS);
        if (st & BIDIR_STATUS_BUSY)
            return -EBUSY;
        return 0;
    }
    if (READ_ONCE(d->removing))
        return -ENODEV;
    if (!READ_ONCE(d->fault)) {
        /* active without fault can only be in-flight in another ioctl;
         * mutex should prevent this, keep fault-safe rejection. */
        return -EBUSY;
    }
    st = readl(d->base + BIDIR_REG_STATUS);
    if (st & BIDIR_STATUS_BUSY)
        return -EBUSY;

    spin_lock_irqsave(&d->irq_lock, flags);
    mark = d->fault_late_mark;
    spin_unlock_irqrestore(&d->irq_lock, flags);
    deadline = jiffies + msecs_to_jiffies(BIDIR_IRQ_SYNC_MS);
    while ((u32)atomic_read(&d->late_irqs) == mark && time_before(jiffies, deadline)) {
        msleep(1);
        cond_resched();
    }
    if ((u32)atomic_read(&d->late_irqs) == mark)
        return -EBUSY;

    synchronize_irq(d->irq);
    writel(0, d->base + BIDIR_REG_IRQ_DELAY);
    bidir_clear_irq(d);
    synchronize_irq(d->irq);
    st = readl(d->base + BIDIR_REG_STATUS);
    if (st & (BIDIR_STATUS_BUSY | BIDIR_STATUS_IRQ))
        return -EBUSY;

    bidir_active_clear_locked(d);
    *recovered = 1;
    dev_warn(d->dev, "recovered stale DMA fault after idle+late-IRQ sync status=0x%x\n", st);
    return 0;
}

static int bidir_run_dma_locked(struct bidir_dev *d, struct bidir_axi_dma_req *req,
                                bool force_error, bool timeout_test)
{
    u64 *desc = d->buf;
    u8 *src = (u8 *)d->buf + BIDIR_SRC_OFF;
    u8 *dst = (u8 *)d->buf + BIDIR_DST_OFF;
    u32 len = req->len;
    u32 delay = req->delay_cycles;
    u32 qms = req->quiesce_ms ? req->quiesce_ms : BIDIR_QUIESCE_MS;
    long wait_j = 0;
    int ret, qret;
    u32 st = 0, last_len = 0, busy_after = 0, irq_delta = 0;
    u32 recovered = 0;
    bool data_ok = false, sram_ok = false;
    u32 i;

    if (!force_error && (len < 8 || len > BIDIR_MAX_XFER || (len & 7))) {
        dev_err(d->dev, "invalid DMA len=%u\n", len);
        return -EINVAL;
    }
    ret = bidir_recover_if_needed_locked(d, &recovered);
    if (ret) {
        req->busy_after = (readl(d->base + BIDIR_REG_STATUS) & BIDIR_STATUS_BUSY) ? 1u : 0u;
        req->status = readl(d->base + BIDIR_REG_STATUS);
        return ret;
    }
    if (READ_ONCE(d->removing))
        return -ENODEV;
    if (timeout_test && delay == 0)
        delay = BIDIR_TIMEOUT_DELAY_CYC;

    /* Buffer is exclusively owned here: previous request idle+IRQ synced. */
    memset(d->buf, 0, BIDIR_BUF_SIZE);
    desc[0] = (u64)d->src_dma;
    desc[1] = (u64)d->dst_dma;
    desc[2] = force_error ? 0ULL : (u64)len;
    desc[3] = 0x55aa55aa12345678ULL;
    if (!force_error)
        bidir_fill_pattern(src, len, req->seed);
    memset(dst, 0, BIDIR_MAX_XFER);
    dma_wmb();

    bidir_clear_irq(d);
    writel((u32)(d->desc_dma & 0xffffffffULL), d->base + BIDIR_REG_DESC_LO);
    writel((u32)(d->desc_dma >> 32), d->base + BIDIR_REG_DESC_HI);
    writel(delay, d->base + BIDIR_REG_IRQ_DELAY);
    wmb();

    ret = bidir_active_set_locked(d);
    if (ret)
        return ret;
    writel(1u, d->base + BIDIR_REG_CTRL);

    wait_j = msecs_to_jiffies(req->timeout_ms ? req->timeout_ms : 2000u);
    if (wait_j <= 0)
        wait_j = 1;
    ret = wait_event_interruptible_timeout(d->wq,
            atomic_read(&d->active_irqs) != 0 || READ_ONCE(d->removing), wait_j);

    if (READ_ONCE(d->removing)) {
        /* Unbind path: wait for in-flight request to stop safely; return
         * ENODEV regardless of whether the transfer completed. */
        qret = bidir_quiesce_locked(d, qms, &busy_after, &irq_delta);
        if (qret)
            bidir_set_fault_locked(d);
        req->status = readl(d->base + BIDIR_REG_STATUS);
        req->last_len = readl(d->base + BIDIR_REG_LAST_LEN);
        req->irq_delta = irq_delta;
        req->busy_after = busy_after;
        req->data_ok = 0;
        req->sram_ok = 0;
        req->recovered = recovered;
        return -ENODEV;
    }

    if (ret == 0) {
        /* Timeout: bounded quiesce; if still busy keep sticky fault and
         * refuse buffer reuse until idle + late IRQ sync. */
        qret = bidir_quiesce_locked(d, qms, &busy_after, &irq_delta);
        if (qret) {
            bidir_set_fault_locked(d);
            st = readl(d->base + BIDIR_REG_STATUS);
            last_len = readl(d->base + BIDIR_REG_LAST_LEN);
            irq_delta = (u32)atomic_read(&d->active_irqs);
            req->status = st;
            req->last_len = last_len;
            req->irq_delta = irq_delta;
            req->busy_after = st & BIDIR_STATUS_BUSY;
            req->data_ok = 0;
            req->sram_ok = 0;
            req->recovered = recovered;
            dev_warn(d->dev, "DMA timeout fault len=%u qret=%d status=0x%x busy_after=%u\n",
                     len, qret, st, req->busy_after);
        } else {
            st = readl(d->base + BIDIR_REG_STATUS);
            last_len = readl(d->base + BIDIR_REG_LAST_LEN);
            req->status = st;
            req->last_len = last_len;
            req->irq_delta = irq_delta;
            req->busy_after = 0;
            req->data_ok = 0;
            req->sram_ok = 0;
            req->recovered = recovered;
            dev_warn(d->dev, "DMA timeout synced len=%u status=0x%x irq_delta=%u\n",
                     len, st, irq_delta);
        }
        return -ETIMEDOUT;
    }

    if (ret < 0) {
        /* Signal interruption: quiesce before returning so next request never
         * overlaps the old DMA/IRQ. */
        qret = bidir_quiesce_locked(d, qms, &busy_after, &irq_delta);
        if (qret) {
            bidir_set_fault_locked(d);
            st = readl(d->base + BIDIR_REG_STATUS);
            last_len = readl(d->base + BIDIR_REG_LAST_LEN);
            irq_delta = (u32)atomic_read(&d->active_irqs);
            req->status = st;
            req->last_len = last_len;
            req->irq_delta = irq_delta;
            req->busy_after = st & BIDIR_STATUS_BUSY;
            dev_warn(d->dev, "DMA signal quiesce fault len=%u qret=%d busy_after=%u\n",
                     len, qret, req->busy_after);
        } else {
            st = readl(d->base + BIDIR_REG_STATUS);
            last_len = readl(d->base + BIDIR_REG_LAST_LEN);
            req->status = st;
            req->last_len = last_len;
            req->irq_delta = irq_delta;
            req->busy_after = 0;
        }
        req->data_ok = 0;
        req->sram_ok = 0;
        req->recovered = recovered;
        return ret;
    }

    /* Normal IRQ completion/error path: sync handler and clear ownership. */
    synchronize_irq(d->irq);
    st = readl(d->base + BIDIR_REG_STATUS);
    last_len = readl(d->base + BIDIR_REG_LAST_LEN);
    irq_delta = (u32)atomic_read(&d->active_irqs);
    busy_after = st & BIDIR_STATUS_BUSY;
    writel(0, d->base + BIDIR_REG_IRQ_DELAY);
    bidir_clear_irq(d);
    synchronize_irq(d->irq);

    if (busy_after) {
        /* Completion IRQ should coincide with busy=0; if not, fault-safe. */
        bidir_set_fault_locked(d);
        req->status = st;
        req->last_len = last_len;
        req->irq_delta = irq_delta;
        req->busy_after = busy_after;
        req->data_ok = 0;
        req->sram_ok = 0;
        req->recovered = recovered;
        return -EIO;
    }
    bidir_active_clear_locked(d);

    if (force_error || (st & BIDIR_STATUS_ERROR) ||
        (st & (BIDIR_STATUS_BUSY | BIDIR_STATUS_DONE)) != BIDIR_STATUS_DONE) {
        req->status = st;
        req->last_len = last_len;
        req->irq_delta = irq_delta;
        req->busy_after = 0;
        req->data_ok = 0;
        req->sram_ok = 0;
        req->recovered = recovered;
        dev_warn(d->dev, "DMA error path len=%u status=0x%x last_len=%u irq_delta=%u\n",
                 len, st, last_len, irq_delta);
        return -EIO;
    }

    if (last_len == len) {
        data_ok = (memcmp(src, dst, len) == 0);
        sram_ok = true;
        for (i = 0; i < len; i += 4) {
            u32 exp;
            u32 got = readl(d->base + BIDIR_REG_LOCAL_SRAM + i);
            memcpy(&exp, src + i, sizeof(exp));
            if (got != exp) {
                sram_ok = false;
                break;
            }
        }
    }
    req->status = st;
    req->last_len = last_len;
    req->irq_delta = irq_delta;
    req->busy_after = 0;
    req->data_ok = data_ok ? 1u : 0u;
    req->sram_ok = sram_ok ? 1u : 0u;
    req->recovered = recovered;
    if (!data_ok || !sram_ok)
        return -EIO;
    return 0;
}

static int bidir_open(struct inode *inode, struct file *file)
{
    struct miscdevice *misc = file->private_data;
    struct bidir_dev *d = container_of(misc, struct bidir_dev, misc);

    (void)inode;
    if (READ_ONCE(d->removing))
        return -ENODEV;
    kref_get(&d->refs);
    file->private_data = d;
    return 0;
}

static int bidir_release(struct inode *inode, struct file *file)
{
    struct bidir_dev *d = file->private_data;

    (void)inode;
    kref_put(&d->refs, bidir_free_kref);
    return 0;
}

static long bidir_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
    struct bidir_dev *d = file->private_data;
    int ret = 0;

    if (READ_ONCE(d->removing))
        return -ENODEV;

    if (cmd == BIDIR_AXI_IOC_FINISH) {
        mutex_lock(&d->lock);
        if (READ_ONCE(d->removing)) {
            mutex_unlock(&d->lock);
            return -ENODEV;
        }
        if (READ_ONCE(d->active) || READ_ONCE(d->fault)) {
            mutex_unlock(&d->lock);
            return -EBUSY;
        }
        writel(0, d->base + BIDIR_REG_DEBUG_FINISH);
        mutex_unlock(&d->lock);
        return 0;
    }
    if (cmd == BIDIR_AXI_IOC_MMIO) {
        struct bidir_axi_mmio_req r;
        if (copy_from_user(&r, (void __user *)arg, sizeof(r)))
            return -EFAULT;
        if ((r.offset & 3u) || r.offset == BIDIR_REG_DEBUG_FINISH)
            return -EINVAL;
        switch (r.offset) {
        case BIDIR_REG_CTRL:
        case BIDIR_REG_STATUS:
        case BIDIR_REG_DESC_LO:
        case BIDIR_REG_DESC_HI:
        case BIDIR_REG_SCRATCH:
        case BIDIR_REG_LAST_LEN:
        case BIDIR_REG_IRQ_DELAY:
        case BIDIR_REG_IRQ_CLEAR:
            break;
        default:
            return -EINVAL;
        }
        if (r.write) {
            /* Raw MMIO must not start/steer/clear DMA outside request
             * ownership; only safe data CSRs are writable while idle. */
            if (r.offset == BIDIR_REG_CTRL || r.offset == BIDIR_REG_STATUS ||
                r.offset == BIDIR_REG_IRQ_DELAY || r.offset == BIDIR_REG_IRQ_CLEAR ||
                r.offset == BIDIR_REG_LAST_LEN)
                return -EPERM;
        }
        mutex_lock(&d->lock);
        if (READ_ONCE(d->removing)) {
            mutex_unlock(&d->lock);
            return -ENODEV;
        }
        if (r.write &&
            (READ_ONCE(d->active) || READ_ONCE(d->fault) ||
             (readl(d->base + BIDIR_REG_STATUS) & BIDIR_STATUS_BUSY))) {
            mutex_unlock(&d->lock);
            return -EBUSY;
        }
        if (r.write) {
            writel(r.wval, d->base + r.offset);
            wmb();
        }
        r.rval = readl(d->base + r.offset);
        mutex_unlock(&d->lock);
        if (copy_to_user((void __user *)arg, &r, sizeof(r)))
            return -EFAULT;
        return 0;
    }
    if (cmd == BIDIR_AXI_IOC_DMA_RUN || cmd == BIDIR_AXI_IOC_DMA_ERROR ||
        cmd == BIDIR_AXI_IOC_DMA_TIMEOUT) {
        struct bidir_axi_dma_req r;
        if (copy_from_user(&r, (void __user *)arg, sizeof(r)))
            return -EFAULT;
        mutex_lock(&d->lock);
        if (READ_ONCE(d->removing)) {
            mutex_unlock(&d->lock);
            return -ENODEV;
        }
        ret = bidir_run_dma_locked(d, &r, cmd == BIDIR_AXI_IOC_DMA_ERROR,
                                   cmd == BIDIR_AXI_IOC_DMA_TIMEOUT);
        mutex_unlock(&d->lock);
        if (copy_to_user((void __user *)arg, &r, sizeof(r)))
            return -EFAULT;
        return ret;
    }
    return -ENOTTY;
}

static const struct file_operations bidir_fops = {
    .owner = THIS_MODULE,
    .open = bidir_open,
    .release = bidir_release,
    .unlocked_ioctl = bidir_ioctl,
#ifdef CONFIG_COMPAT
    .compat_ioctl = bidir_ioctl,
#endif
};

static void bidir_remove_wait_idle(struct bidir_dev *d)
{
    unsigned long deadline;
    u32 st, mark;

    /* Must not free coherent buffer until hardware is confirmed idle. */
    for (;;) {
        st = readl(d->base + BIDIR_REG_STATUS);
        if (!(st & BIDIR_STATUS_BUSY))
            break;
        msleep(1);
        cond_resched();
    }
    if (READ_ONCE(d->fault)) {
        unsigned long flags;
        spin_lock_irqsave(&d->irq_lock, flags);
        mark = d->fault_late_mark;
        spin_unlock_irqrestore(&d->irq_lock, flags);
        deadline = jiffies + msecs_to_jiffies(BIDIR_IRQ_SYNC_MS);
        while ((u32)atomic_read(&d->late_irqs) == mark && time_before(jiffies, deadline)) {
            msleep(1);
            cond_resched();
        }
    }
    synchronize_irq(d->irq);
    writel(0, d->base + BIDIR_REG_IRQ_DELAY);
    bidir_clear_irq(d);
    synchronize_irq(d->irq);
    bidir_active_clear_locked(d);
}

static int bidir_probe(struct platform_device *pdev)
{
    struct device *dev = &pdev->dev;
    struct resource *res;
    struct bidir_dev *d;
    int irq, ret;

    d = kzalloc(sizeof(*d), GFP_KERNEL);
    if (!d)
        return -ENOMEM;
    d->dev = dev;
    kref_init(&d->refs);
    spin_lock_init(&d->irq_lock);
    mutex_init(&d->lock);
    init_waitqueue_head(&d->wq);
    atomic_set(&d->raw_irqs, 0);
    atomic_set(&d->active_irqs, 0);
    atomic_set(&d->late_irqs, 0);

    res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
    if (!res) {
        dev_err(dev, "missing IORESOURCE_MEM\n");
        ret = -ENODEV;
        goto err_free;
    }
    d->base = ioremap(res->start, resource_size(res));
    if (!d->base) {
        dev_err(dev, "ioremap failed\n");
        ret = -ENOMEM;
        goto err_free;
    }
    irq = platform_get_irq(pdev, 0);
    if (irq < 0) {
        dev_err(dev, "platform_get_irq failed: %d\n", irq);
        ret = irq;
        goto err_unmap;
    }
    d->irq = irq;

    ret = dma_set_mask_and_coherent(dev, DMA_BIT_MASK(32));
    if (ret) {
        dev_err(dev, "dma_set_mask_and_coherent failed: %d\n", ret);
        goto err_unmap;
    }
    d->buf = dma_alloc_coherent(dev, BIDIR_BUF_SIZE, &d->buf_dma, GFP_KERNEL);
    if (!d->buf) {
        dev_err(dev, "dma_alloc_coherent failed\n");
        ret = -ENOMEM;
        goto err_unmap;
    }
    d->desc_dma = (u64)d->buf_dma + BIDIR_DESC_OFF;
    d->src_dma = (u64)d->buf_dma + BIDIR_SRC_OFF;
    d->dst_dma = (u64)d->buf_dma + BIDIR_DST_OFF;

    ret = request_irq(d->irq, bidir_irq, 0, "bidir-axi-dma", d);
    if (ret) {
        dev_err(dev, "request_irq(%d) failed: %d\n", d->irq, ret);
        goto err_free_buf;
    }
    d->irq_requested = true;

    writel(0, d->base + BIDIR_REG_IRQ_DELAY);
    bidir_clear_irq(d);

    d->misc.minor = MISC_DYNAMIC_MINOR;
    d->misc.name = "bidir_axi_dma";
    d->misc.fops = &bidir_fops;
    d->misc.parent = dev;
    ret = misc_register(&d->misc);
    if (ret) {
        dev_err(dev, "misc_register failed: %d\n", ret);
        goto err_free_irq;
    }
    platform_set_drvdata(pdev, d);
    dev_info(dev, "probe: regs=%pR irq=%d buf_dma=%pad /dev/bidir_axi_dma ready\n",
             res, d->irq, &d->buf_dma);
    return 0;

err_free_irq:
    writel(0, d->base + BIDIR_REG_IRQ_DELAY);
    bidir_clear_irq(d);
    free_irq(d->irq, d);
    d->irq_requested = false;
err_free_buf:
    dma_free_coherent(dev, BIDIR_BUF_SIZE, d->buf, d->buf_dma);
err_unmap:
    iounmap(d->base);
err_free:
    kfree(d);
    return ret;
}

static void bidir_remove(struct platform_device *pdev)
{
    struct bidir_dev *d = platform_get_drvdata(pdev);
    unsigned long flags;

    if (!d)
        return;
    dev_info(d->dev, "remove: removing=1 active=%d fault=%d refs=%u\n",
             READ_ONCE(d->active), READ_ONCE(d->fault), kref_read(&d->refs));
    spin_lock_irqsave(&d->irq_lock, flags);
    WRITE_ONCE(d->removing, true);
    spin_unlock_irqrestore(&d->irq_lock, flags);
    wake_up_interruptible_all(&d->wq);

    misc_deregister(&d->misc);
    /* Wait for any in-flight ioctl to observe removing, quiesce DMA and
     * release d->lock. */
    mutex_lock(&d->lock);
    bidir_remove_wait_idle(d);
    if (d->irq_requested) {
        writel(0, d->base + BIDIR_REG_IRQ_DELAY);
        bidir_clear_irq(d);
        free_irq(d->irq, d);
        d->irq_requested = false;
    }
    if (d->buf) {
        dma_free_coherent(d->dev, BIDIR_BUF_SIZE, d->buf, d->buf_dma);
        d->buf = NULL;
    }
    if (d->base) {
        iounmap(d->base);
        d->base = NULL;
    }
    mutex_unlock(&d->lock);
    platform_set_drvdata(pdev, NULL);
    dev_info(d->dev, "remove: hardware idle, resources released, dropping driver ref\n");
    kref_put(&d->refs, bidir_free_kref);
}

static const struct of_device_id bidir_of_match[] = {
    { .compatible = "vcore,bidir-axi-dma" },
    { }
};
MODULE_DEVICE_TABLE(of, bidir_of_match);

static struct platform_driver bidir_driver = {
    .driver = {
        .name = "bidir-axi-dma",
        .of_match_table = bidir_of_match,
    },
    .probe = bidir_probe,
    .remove = bidir_remove,
};
module_platform_driver(bidir_driver);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("vcore");
MODULE_DESCRIPTION("AXI-11 bidir_axi_dma example Linux platform/misc driver");
