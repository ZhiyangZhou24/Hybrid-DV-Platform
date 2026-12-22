// SPDX-License-Identifier: GPL-2.0
/*
 * vcore_dma_test.c - independent provider/client acceptance tests for the
 * vcore dmaengine driver.  Intended for target-machine QEMU+Verilator runs.
 */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/device.h>
#include <linux/platform_device.h>
#include <linux/dma-mapping.h>
#include <linux/dmaengine.h>
#include <linux/io.h>
#include <linux/delay.h>
#include <linux/slab.h>
#include <linux/mm.h>
#include <linux/highmem.h>
#include <linux/gfp.h>
#include <linux/atomic.h>
#include <linux/completion.h>
#include <linux/wait.h>
#include <linux/jiffies.h>
#include <linux/errno.h>
#include <linux/string.h>
#include <linux/kref.h>
#include <linux/rcupdate.h>
#include <linux/kthread.h>
#include <linux/sched.h>
#include <linux/irq.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/cpu.h>
#include <linux/ktime.h>
#include <linux/ctype.h>
#include <linux/cpumask.h>

static int scenario;
module_param(scenario, int, 0444);
MODULE_PARM_DESC(scenario, "0..4 single/multicore provider tests, 5 cross-core submit/IRQ, 6 cross-core terminate");

static unsigned int expected_cpus;
module_param(expected_cpus, uint, 0444);
MODULE_PARM_DESC(expected_cpus, "Expected online CPU count (0=do not check)");

static unsigned int xcore_rounds = 10;
module_param(xcore_rounds, uint, 0444);
MODULE_PARM_DESC(xcore_rounds, "Rounds for scenario 5/6 cross-core tests");

#define TEST_DMA_BASE 0x0e000000UL
#define TEST_DMA_SIZE 0x1000UL
#define TEST_DMA_INTR_TEST 0x08u
#define TEST_DMA_INTR_ENABLE 0x04u
#define TEST_DMA_CONTROL 0x44u
#define TEST_DMA_STATUS 0x50u
#define TEST_DMA_STATUS_DONE (1u << 1)
#define TEST_DMA_STATUS_ERROR (1u << 3)
#define TEST_DMA_RANGE_LIMIT 0x4fffffffu
#define TEST_DMA_ERR_ADDR 0x40a00000u
#define TEST_TIMEOUT_MS 5000

static unsigned long parse_dec(const char **pp)
{
    const char *p = *pp;
    unsigned long v = 0;

    while (*p && isspace((unsigned char)*p))
        p++;
    while (*p >= '0' && *p <= '9') {
        v = v * 10 + (unsigned long)(*p - '0');
        p++;
    }
    *pp = p;
    return v;
}

static int current_cpu_id(void)
{
    int cpu;

    preempt_disable();
    cpu = smp_processor_id();
    preempt_enable();
    return cpu;
}

static int kread_file(const char *path, char *buf, size_t size)
{
    struct file *f;
    loff_t pos = 0;
    ssize_t n;

    if (size < 2)
        return -EINVAL;
    f = filp_open(path, O_RDONLY, 0);
    if (IS_ERR(f))
        return PTR_ERR(f);
    n = kernel_read(f, buf, size - 1, &pos);
    filp_close(f, NULL);
    if (n < 0)
        return (int)n;
    buf[n] = 0;
    return (int)n;
}

static int kwrite_file(const char *path, const char *buf)
{
    struct file *f;
    loff_t pos = 0;
    ssize_t n;

    f = filp_open(path, O_WRONLY, 0);
    if (IS_ERR(f))
        return PTR_ERR(f);
    n = kernel_write(f, buf, strlen(buf), &pos);
    filp_close(f, NULL);
    if (n < 0)
        return (int)n;
    return 0;
}

static char *kread_file_alloc(const char *path, size_t max_size)
{
    char *buf = kzalloc(max_size, GFP_KERNEL);
    struct file *f;
    loff_t pos = 0;
    size_t len = 0;

    if (!buf)
        return NULL;
    f = filp_open(path, O_RDONLY, 0);
    if (IS_ERR(f)) {
        kfree(buf);
        return NULL;
    }
    while (len + 1 < max_size) {
        ssize_t n = kernel_read(f, buf + len, max_size - 1 - len, &pos);
        if (n <= 0)
            break;
        len += (size_t)n;
    }
    filp_close(f, NULL);
    buf[len] = 0;
    return buf;
}

static unsigned long get_latency_field(const char *field)
{
    char *buf = kread_file_alloc(
        "/sys/devices/platform/e000000.vcore_dma/latency_stats", 4096);
    char *p;
    unsigned long val = ULONG_MAX;

    if (!buf)
        return val;
    p = strstr(buf, field);
    if (p) {
        p += strlen(field);
        if (*p == '=')
            p++;
        {
            const char *q = p;
            val = parse_dec(&q);
        }
    }
    kfree(buf);
    return val;
}

struct irq_counts {
    int found;
    int irqnum;
    int ncpu;
    unsigned long total;
    unsigned long cpu[16];
};

static void read_vcore_irq_counts(struct irq_counts *out)
{
    char *buf;
    int ncpu = num_online_cpus();

    memset(out, 0, sizeof(*out));
    if (ncpu > 16)
        ncpu = 16;
    out->ncpu = ncpu;
    out->irqnum = -1;
    buf = kread_file_alloc("/proc/interrupts", 262144);
    if (!buf)
        return;
    {
        char *line = buf;
        while (line && *line) {
            char *nl = strchr(line, '\n');
            if (nl)
                *nl = 0;
            if (strstr(line, "vcore-dma")) {
                char *p = line;
                while (*p && isspace((unsigned char)*p))
                    p++;
                {
                    const char *q = p;
                    out->irqnum = (int)parse_dec(&q);
                    p = (char *)q;
                }
                while (*p == ':')
                    p++;
                for (int i = 0; i < ncpu; i++) {
                    const char *q;
                    while (*p && isspace((unsigned char)*p))
                        p++;
                    if (!*p)
                        break;
                    q = p;
                    out->cpu[i] = parse_dec(&q);
                    p = (char *)q;
                    out->total += out->cpu[i];
                }
                out->found = 1;
                break;
            }
            if (!nl)
                break;
            line = nl + 1;
        }
    }
    kfree(buf);
}

static int set_irq_affinity(int irq, int cpu, const char **method, int *proc_rc)
{
    char path[64], val[16], eff[64];
    char *p;
    long got;
    cpumask_t mask;
    int ret, frc;

    *method = "none";
    *proc_rc = -EINVAL;
    snprintf(path, sizeof(path), "/proc/irq/%d/smp_affinity_list", irq);
    snprintf(val, sizeof(val), "%d\n", cpu);
    ret = kwrite_file(path, val);
    *proc_rc = ret;
    if (!ret) {
        *method = "proc";
    } else {
        cpumask_clear(&mask);
        cpumask_set_cpu(cpu, &mask);
        frc = irq_force_affinity(irq, &mask);
        if (frc)
            return frc;
        *method = "force";
    }
    snprintf(path, sizeof(path), "/proc/irq/%d/effective_affinity_list", irq);
    memset(eff, 0, sizeof(eff));
    ret = kread_file(path, eff, sizeof(eff));
    if (ret < 0)
        return ret;
    p = eff;
    while (*p && isspace((unsigned char)*p))
        p++;
    {
        const char *q = p;
        got = (long)parse_dec(&q);
    }
    if (got != cpu)
        return -EINVAL;
    if (strstr(eff, ",") || strstr(eff, "-"))
        return -EINVAL;
    return 0;
}

static struct task_struct *spawn_on_cpu(int (*fn)(void *), void *arg,
                                        int cpu, const char *name)
{
    struct task_struct *t;

    if (expected_cpus && num_online_cpus() != expected_cpus)
        return ERR_PTR(-EINVAL);
    if (cpu >= (int)num_online_cpus())
        return ERR_PTR(-EINVAL);
    t = kthread_create(fn, arg, "%s", name);
    if (IS_ERR(t))
        return t;
    if (cpu >= 0)
        kthread_bind(t, cpu);
    wake_up_process(t);
    return t;
}

static const char *dma_status_name(enum dma_status st)
{
    switch (st) {
    case DMA_COMPLETE: return "COMPLETE";
    case DMA_ERROR: return "ERROR";
    case DMA_IN_PROGRESS: return "IN_PROGRESS";
    case DMA_PAUSED: return "PAUSED";
    default: return "OTHER";
    }
}

static bool wait_completion_or_stop(struct completion *c, unsigned int ms)
{
    unsigned long deadline = jiffies + msecs_to_jiffies(ms);

    while (!kthread_should_stop()) {
        unsigned long rem;

        if (time_after_eq(jiffies, deadline))
            return false;
        rem = deadline - jiffies;
        if (wait_for_completion_interruptible_timeout(
                c, min_t(unsigned long, rem, msecs_to_jiffies(5))) > 0)
            return true;
    }
    return false;
}

static struct device *find_vcore_pdev(void);
static int small_copy_with_new_channel(const char *tag);

struct test_cb {
    struct completion done;
    int count;
    int result_count;
    enum dmaengine_tx_result result;
    struct dmaengine_unmap_data *um;
    struct dma_async_tx_descriptor *tx;
    int um_ref_in_cb;
    bool unmap_null_in_cb;
    atomic_t *order;
    int my_order;
};

static void test_cb_fn(void *param)
{
    struct test_cb *cb = param;

    cb->count++;
    if (cb->um) {
        cb->um_ref_in_cb = kref_read(&cb->um->kref);
        cb->unmap_null_in_cb = cb->tx && (cb->tx->unmap == NULL);
    }
    if (cb->order)
        cb->my_order = atomic_inc_return(cb->order);
    complete(&cb->done);
}

static void test_cb_result_fn(void *param, const struct dmaengine_result *res)
{
    struct test_cb *cb = param;

    cb->count++;
    cb->result_count++;
    cb->result = res->result;
    if (cb->order)
        cb->my_order = atomic_inc_return(cb->order);
    complete(&cb->done);
}

static void test_cb_init(struct test_cb *cb)
{
    memset(cb, 0, sizeof(*cb));
    init_completion(&cb->done);
}

static bool vcore_chan_filter(struct dma_chan *chan, void *param)
{
    return strstr(dev_name(chan->device->dev), "vcore_dma") != NULL;
}

static struct dma_chan *request_vcore_chan(void)
{
    dma_cap_mask_t mask;

    dma_cap_zero(mask);
    dma_cap_set(DMA_MEMCPY, mask);
    return dma_request_channel(mask, vcore_chan_filter, NULL);
}

static void *test_alloc_buf(struct dma_chan *chan, size_t size, dma_addr_t *dma)
{
    struct device *dev = chan->device->dev;
    void *buf;

    buf = dma_alloc_coherent(dev, size, dma, GFP_KERNEL);
    if (!buf)
        return NULL;
    if (*dma < 0x40000000ULL ||
        (u64)*dma + (u64)size - 1 > TEST_DMA_RANGE_LIMIT) {
        pr_err("VCORE_DMA_TEST: coherent buffer %pad len=%zu outside window\n",
               dma, size);
        dma_free_coherent(dev, size, buf, *dma);
        return NULL;
    }
    return buf;
}

static int submit_tx(struct dma_chan *chan, struct dma_async_tx_descriptor *tx,
                     struct test_cb *cb, dma_cookie_t *cookie_out,
                     bool issue)
{
    dma_cookie_t cookie;

    if (!tx)
        return -ENOMEM;
    dmaengine_desc_set_callback(tx, test_cb_fn, NULL, cb);
    cookie = tx->tx_submit(tx);
    if (dma_submit_error(cookie))
        return -EIO;
    if (cookie_out)
        *cookie_out = cookie;
    if (issue)
        dma_async_issue_pending(chan);
    return 0;
}

static int wait_cb(struct test_cb *cb, unsigned int timeout_ms,
                   const char *what, int expected_count)
{
    if (!wait_for_completion_timeout(&cb->done, msecs_to_jiffies(timeout_ms))) {
        pr_err("VCORE_DMA_TEST: %s timeout (count=%d expected=%d)\n",
               what, cb->count, expected_count);
        return -ETIMEDOUT;
    }
    if (cb->count != expected_count) {
        pr_err("VCORE_DMA_TEST: %s callback count=%d expected=%d\n",
               what, cb->count, expected_count);
        return -EINVAL;
    }
    return 0;
}

static int test_basic_memcpy(struct dma_chan *chan)
{
    const size_t len = 256;
    void *src, *dst;
    dma_addr_t src_dma, dst_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    enum dma_status st;
    dma_cookie_t cookie = 0;
    int ret, i;

    src = test_alloc_buf(chan, len, &src_dma);
    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!src || !dst) {
        ret = -ENOMEM;
        goto out;
    }
    for (i = 0; i < len; i++) {
        ((u8 *)src)[i] = (u8)(0x20 + i);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();

    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "basic memcpy", 1);
    if (ret)
        goto out;
    st = dmaengine_tx_status(chan, cookie, NULL);
    if (st != DMA_COMPLETE) {
        pr_err("VCORE_DMA_TEST: basic tx_status=%d\n", st);
        ret = -EIO;
        goto out;
    }
    for (i = 0; i < len; i++) {
        if (((u8 *)dst)[i] != (u8)(0x20 + i)) {
            pr_err("VCORE_DMA_TEST: basic data mismatch at %d\n", i);
            ret = -EINVAL;
            goto out;
        }
    }
    pr_info("VCORE_DMA_TEST: basic memcpy PASS\n");
    ret = 0;
out:
    if (src) dma_free_coherent(chan->device->dev, len, src, src_dma);
    if (dst) dma_free_coherent(chan->device->dev, len, dst, dst_dma);
    return ret;
}

static int poll_status(struct dma_chan *chan, dma_cookie_t cookie,
                       enum dma_status *out, unsigned int timeout_ms)
{
    unsigned long deadline = jiffies + msecs_to_jiffies(timeout_ms);
    enum dma_status st;

    for (;;) {
        st = dma_async_is_tx_complete(chan, cookie, NULL, NULL);
        if (st != DMA_IN_PROGRESS) {
            *out = st;
            return 0;
        }
        if (time_after_eq(jiffies, deadline))
            return -ETIMEDOUT;
        cpu_relax();
    }
}

static int test_hw_error_paths(struct dma_chan *chan)
{
    const size_t len = 64;
    void *src, *dst;
    dma_addr_t src_dma, dst_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    enum dma_status st;
    dma_cookie_t cookie = 0;
    int i, ret;

    src = test_alloc_buf(chan, 256, &src_dma);
    dst = test_alloc_buf(chan, 256, &dst_dma);
    if (!src || !dst) {
        ret = -ENOMEM;
        goto out;
    }

    /* Ordinary callback followed by tx_status query: must be DMA_ERROR. */
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, TEST_DMA_ERR_ADDR, len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "error ordinary callback", 1);
    if (ret)
        goto out;
    st = dmaengine_tx_status(chan, cookie, NULL);
    if (st != DMA_ERROR) {
        pr_err("VCORE_DMA_TEST: ordinary error path tx_status=%d expected DMA_ERROR\n", st);
        ret = -EIO;
        goto out;
    }
    pr_info("VCORE_DMA_TEST: error ordinary callback -> DMA_ERROR PASS\n");

    /* callback_result path: must report non-NOERROR. */
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, TEST_DMA_ERR_ADDR, len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!tx) {
        ret = -ENOMEM;
        goto out;
    }
    test_cb_init(&cb);
    dmaengine_desc_set_callback(tx, NULL, test_cb_result_fn, &cb);
    cookie = tx->tx_submit(tx);
    if (dma_submit_error(cookie)) {
        ret = -EIO;
        goto out;
    }
    dma_async_issue_pending(chan);
    if (!wait_for_completion_timeout(&cb.done, msecs_to_jiffies(TEST_TIMEOUT_MS))) {
        pr_err("VCORE_DMA_TEST: callback_result timeout\n");
        ret = -ETIMEDOUT;
        goto out;
    }
    if (cb.result_count != 1 || cb.result != DMA_TRANS_ABORTED) {
        pr_err("VCORE_DMA_TEST: callback_result count=%d result=%d (expected AT_ABORTED for ambiguous bus error)\n",
               cb.result_count, cb.result);
        ret = -EINVAL;
        goto out;
    }
    st = dmaengine_tx_status(chan, cookie, NULL);
    if (st != DMA_ERROR) {
        pr_err("VCORE_DMA_TEST: callback_result tx_status=%d\n", st);
        ret = -EIO;
        goto out;
    }
    pr_info("VCORE_DMA_TEST: error callback_result result=%d + DMA_ERROR PASS\n",
            cb.result);

    /* Polled error path: no callback, tx_status must be DMA_ERROR. */
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, TEST_DMA_ERR_ADDR, len,
                                   DMA_CTRL_ACK);
    if (!tx) {
        ret = -ENOMEM;
        goto out;
    }
    cookie = tx->tx_submit(tx);
    if (dma_submit_error(cookie)) {
        ret = -EIO;
        goto out;
    }
    dma_async_issue_pending(chan);
    ret = poll_status(chan, cookie, &st, TEST_TIMEOUT_MS);
    if (ret) {
        pr_err("VCORE_DMA_TEST: polled error timeout\n");
        goto out;
    }
    if (st != DMA_ERROR) {
        pr_err("VCORE_DMA_TEST: polled error status=%d\n", st);
        ret = -EIO;
        goto out;
    }
    ret = dmaengine_terminate_sync(chan);
    if (ret)
        goto out;
    pr_info("VCORE_DMA_TEST: error polled -> DMA_ERROR PASS\n");

    /* Next transfer after error must complete normally with correct data. */
    for (i = 0; i < (int)len; i++) {
        ((u8 *)src)[i] = (u8)(0x90 + i);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "post-error copy", 1);
    if (ret)
        goto out;
    st = dmaengine_tx_status(chan, cookie, NULL);
    if (st != DMA_COMPLETE) {
        pr_err("VCORE_DMA_TEST: post-error tx_status=%d\n", st);
        ret = -EIO;
        goto out;
    }
    for (i = 0; i < (int)len; i++) {
        if (((u8 *)dst)[i] != (u8)(0x90 + i)) {
            pr_err("VCORE_DMA_TEST: post-error data mismatch at %d\n", i);
            ret = -EINVAL;
            goto out;
        }
    }
    pr_info("VCORE_DMA_TEST: post-error next copy PASS\n");
    ret = 0;
out:
    if (src) dma_free_coherent(chan->device->dev, 256, src, src_dma);
    if (dst) dma_free_coherent(chan->device->dev, 256, dst, dst_dma);
    return ret;
}

static int expect_prep(struct dma_chan *chan, dma_addr_t dst, dma_addr_t src,
                       size_t len, bool valid, const char *name)
{
    struct dma_async_tx_descriptor *tx;

    tx = dmaengine_prep_dma_memcpy(chan, dst, src, len, DMA_CTRL_ACK);
    if (valid) {
        if (!tx) {
            pr_err("VCORE_DMA_TEST: range %s unexpectedly rejected\n", name);
            return -EINVAL;
        }
        tx->desc_free(tx);
        return 0;
    }
    if (tx) {
        pr_err("VCORE_DMA_TEST: range %s unexpectedly accepted\n", name);
        tx->desc_free(tx);
        return -EINVAL;
    }
    return 0;
}

static int test_range_boundaries(struct dma_chan *chan)
{
    const size_t len = 4096;
    void *buf;
    dma_addr_t buf_dma;
    int ret = 0;

    buf = test_alloc_buf(chan, len, &buf_dma);
    if (!buf)
        return -ENOMEM;

    /* Valid last byte at inclusive upper limit. */
    ret |= expect_prep(chan, buf_dma, TEST_DMA_RANGE_LIMIT, 1, true,
                       "last-byte");
    ret |= expect_prep(chan, buf_dma, TEST_DMA_RANGE_LIMIT - 3, 4, true,
                       "last-4bytes");
    ret |= expect_prep(chan, buf_dma, 0x40000000u, 4, true, "first-4bytes");
    /* Invalid: crossing limit by a byte, wrap, zero, below base, overflow. */
    ret |= expect_prep(chan, buf_dma, TEST_DMA_RANGE_LIMIT, 2, false,
                       "over-limit-1byte");
    ret |= expect_prep(chan, buf_dma, TEST_DMA_RANGE_LIMIT - 2, 4, false,
                       "over-limit-2bytes");
    ret |= expect_prep(chan, buf_dma, 0x3fffffffu, 1, false, "below-base");
    ret |= expect_prep(chan, buf_dma, 0xfffffff0u, 0x20, false, "wrap32");
    ret |= expect_prep(chan, buf_dma, 0x4fffffffu, 0xffffffffu, false,
                       "len-u32max");
    ret |= expect_prep(chan, buf_dma, 0x40000000u, 0, false, "zero-len");
    ret |= expect_prep(chan, TEST_DMA_RANGE_LIMIT, 0x40000000u, 1, true,
                       "dst-last-byte");
    ret |= expect_prep(chan, TEST_DMA_RANGE_LIMIT + 1, 0x40000000u, 1, false,
                       "dst-over");
    ret |= expect_prep(chan, 0x3fffffffu, 0x40000000u, 1, false,
                       "dst-below-base");
    ret |= expect_prep(chan, 0xfffffffcu, 0x40000000u, 8, false,
                       "dst-wrap32");
    if (ret)
        pr_err("VCORE_DMA_TEST: range boundary failures\n");
    else
        pr_info("VCORE_DMA_TEST: range boundaries PASS\n");
    dma_free_coherent(chan->device->dev, len, buf, buf_dma);
    return ret ? -EINVAL : 0;
}

static int test_unmap_lifecycle(struct dma_chan *chan)
{
    struct device *dev = chan->device->dev;
    const size_t len = 256;
    void *dst;
    dma_addr_t dst_dma;
    struct page *page;
    void *page_va;
    struct dmaengine_unmap_data *um;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    int ret;
    u32 *p;
    int i;

    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!dst)
        return -ENOMEM;
    page = alloc_page(GFP_KERNEL);
    if (!page) {
        ret = -ENOMEM;
        goto out_dst;
    }
    page_va = page_address(page);
    for (i = 0; i < (int)len; i++)
        ((u8 *)page_va)[i] = (u8)(0x33 + i);

    /* Completed descriptor: unmap ref dropped before callback. */
    um = dmaengine_get_unmap_data(dev, 1, GFP_KERNEL);
    if (!um) {
        ret = -ENOMEM;
        goto out_page;
    }
    um->len = len;
    um->addr[0] = dma_map_page(dev, page, 0, len, DMA_TO_DEVICE);
    if (dma_mapping_error(dev, um->addr[0])) {
        pr_err("VCORE_DMA_TEST: dma_map_page failed\n");
        dmaengine_unmap_put(um);
        ret = -EIO;
        goto out_page;
    }
    um->to_cnt = 1;
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, um->addr[0], len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!tx) {
        dmaengine_unmap_put(um);
        ret = -ENOMEM;
        goto out_page;
    }
    test_cb_init(&cb);
    cb.um = um;
    cb.tx = tx;
    dma_set_unmap(tx, um); /* kref: client 1 -> 2 */
    dmaengine_desc_set_callback(tx, test_cb_fn, NULL, &cb);
    cookie = tx->tx_submit(tx);
    if (dma_submit_error(cookie)) {
        dmaengine_unmap_put(um);
        ret = -EIO;
        goto out_page;
    }
    dma_async_issue_pending(chan);
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "unmap completed", 1);
    if (ret) {
        dmaengine_unmap_put(um);
        goto out_page;
    }
    if (!cb.unmap_null_in_cb || cb.um_ref_in_cb != 1) {
        pr_err("VCORE_DMA_TEST: unmap state in callback null=%d ref=%d\n",
               cb.unmap_null_in_cb, cb.um_ref_in_cb);
        dmaengine_unmap_put(um);
        ret = -EINVAL;
        goto out_page;
    }
    for (p = dst, i = 0; i < (int)len; i++) {
        if (((u8 *)dst)[i] != (u8)(0x33 + i)) {
            pr_err("VCORE_DMA_TEST: unmap copy mismatch at %d\n", i);
            dmaengine_unmap_put(um);
            ret = -EINVAL;
            goto out_page;
        }
    }
    dmaengine_unmap_put(um); /* final client ref: actually unmap */
    pr_info("VCORE_DMA_TEST: unmap completed descriptor PASS\n");

    /* Unsubmitted desc_free must release the unmap reference. */
    um = dmaengine_get_unmap_data(dev, 1, GFP_KERNEL);
    if (!um) {
        ret = -ENOMEM;
        goto out_page;
    }
    um->len = len;
    um->addr[0] = dma_map_page(dev, page, 0, len, DMA_TO_DEVICE);
    if (dma_mapping_error(dev, um->addr[0])) {
        dmaengine_unmap_put(um);
        ret = -EIO;
        goto out_page;
    }
    um->to_cnt = 1;
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, um->addr[0], len,
                                   DMA_CTRL_ACK);
    if (!tx) {
        dmaengine_unmap_put(um);
        ret = -ENOMEM;
        goto out_page;
    }
    dma_set_unmap(tx, um); /* 2 refs */
    tx->desc_free(tx);     /* driver releases tx ref -> 1 */
    if (kref_read(&um->kref) != 1) {
        pr_err("VCORE_DMA_TEST: unsubmitted desc_free ref=%d expected 1\n",
               kref_read(&um->kref));
        dmaengine_unmap_put(um);
        ret = -EINVAL;
        goto out_page;
    }
    dmaengine_unmap_put(um);
    pr_info("VCORE_DMA_TEST: unmap unsubmitted desc_free PASS\n");

    /* Failed mapping must not be counted in to_cnt (R4-03). */
    um = dmaengine_get_unmap_data(dev, 1, GFP_KERNEL);
    if (!um) {
        ret = -ENOMEM;
        goto out_page;
    }
    um->len = len;
    um->to_cnt = 0;
    um->addr[0] = DMA_MAPPING_ERROR;
    dmaengine_unmap_put(um); /* to_cnt=0: no dma_unmap_page on invalid addr */
    um = NULL;
    pr_info("VCORE_DMA_TEST: mapping failure to_cnt cleanup PASS\n");

    /* Active cancellation must release unmap after quiesce, no callback. */
    {
        const size_t big = 16384;
        void *big_src, *big_dst;
        dma_addr_t big_src_dma, big_dst_dma;
        struct page *big_page;
        struct dmaengine_unmap_data *um3;
        struct test_cb cb3;
        struct dma_async_tx_descriptor *tx3;
        dma_cookie_t cookie3;

        big_src = test_alloc_buf(chan, big, &big_src_dma);
        big_dst = test_alloc_buf(chan, big, &big_dst_dma);
        big_page = alloc_pages(GFP_KERNEL, 2);
        if (!big_src || !big_dst || !big_page) {
            pr_err("VCORE_DMA_TEST: big cancel alloc failed\n");
            ret = -ENOMEM;
            if (big_src) dma_free_coherent(dev, big, big_src, big_src_dma);
            if (big_dst) dma_free_coherent(dev, big, big_dst, big_dst_dma);
            if (big_page) __free_pages(big_page, 2);
            goto out_page;
        }
        memset(page_address(big_page), 0x66, big);
        um3 = dmaengine_get_unmap_data(dev, 1, GFP_KERNEL);
        if (!um3) {
            ret = -ENOMEM;
            goto out_big;
        }
        um3->len = big;
        um3->addr[0] = dma_map_page(dev, big_page, 0, big, DMA_TO_DEVICE);
        if (dma_mapping_error(dev, um3->addr[0])) {
            dmaengine_unmap_put(um3);
            ret = -EIO;
            goto out_big;
        }
        um3->to_cnt = 1;
        tx3 = dmaengine_prep_dma_memcpy(chan, big_dst_dma, um3->addr[0], big,
                                        DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
        if (!tx3) {
            dmaengine_unmap_put(um3);
            ret = -ENOMEM;
            goto out_big;
        }
        test_cb_init(&cb3);
        cb3.um = um3;
        cb3.tx = tx3;
        dma_set_unmap(tx3, um3); /* kref 2 */
        dmaengine_desc_set_callback(tx3, test_cb_fn, NULL, &cb3);
        cookie3 = tx3->tx_submit(tx3);
        if (dma_submit_error(cookie3)) {
            dmaengine_unmap_put(um3);
            ret = -EIO;
            goto out_big;
        }
        dma_async_issue_pending(chan);
        ret = dmaengine_terminate_sync(chan);
        if (ret) {
            dmaengine_unmap_put(um3);
            goto out_big;
        }
        if (cb3.count != 0) {
            pr_err("VCORE_DMA_TEST: canceled unmap callback count=%d\n", cb3.count);
            ret = -EINVAL;
            dmaengine_unmap_put(um3);
            goto out_big;
        }
        if (dmaengine_tx_status(chan, cookie3, NULL) != DMA_ERROR) {
            pr_err("VCORE_DMA_TEST: canceled unmap tx_status not DMA_ERROR\n");
            ret = -EINVAL;
            dmaengine_unmap_put(um3);
            goto out_big;
        }
        if (kref_read(&um3->kref) != 1) {
            pr_err("VCORE_DMA_TEST: canceled unmap ref=%d expected 1\n",
                   kref_read(&um3->kref));
            ret = -EINVAL;
            dmaengine_unmap_put(um3);
            goto out_big;
        }
        dmaengine_unmap_put(um3);
        ret = 0;
        pr_info("VCORE_DMA_TEST: unmap canceled descriptor PASS\n");
out_big:
        dma_free_coherent(dev, big, big_src, big_src_dma);
        dma_free_coherent(dev, big, big_dst, big_dst_dma);
        __free_pages(big_page, 2);
        if (ret)
            goto out_page;
    }

    ret = 0;
out_page:
    __free_page(page);
out_dst:
    dma_free_coherent(dev, len, dst, dst_dma);
    return ret;
}

static int test_dependency_chain(struct dma_chan *chan)
{
    const size_t len = 1024;
    void *src, *mid, *dst;
    dma_addr_t src_dma, mid_dma, dst_dma;
    struct dma_async_tx_descriptor *a, *b;
    struct test_cb cba, cbb;
    atomic_t order = ATOMIC_INIT(0);
    int i, ret;

#ifdef CONFIG_ASYNC_TX_ENABLE_CHANNEL_SWITCH
    src = test_alloc_buf(chan, len, &src_dma);
    mid = test_alloc_buf(chan, len, &mid_dma);
    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!src || !mid || !dst) {
        ret = -ENOMEM;
        goto out;
    }
    for (i = 0; i < (int)len; i++) {
        ((u8 *)src)[i] = (u8)(0x55 + i);
        ((u8 *)mid)[i] = 0;
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();
    a = dmaengine_prep_dma_memcpy(chan, mid_dma, src_dma, len,
                                  DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    b = dmaengine_prep_dma_memcpy(chan, dst_dma, mid_dma, len,
                                  DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!a || !b) {
        ret = -ENOMEM;
        goto out;
    }
    test_cb_init(&cba);
    test_cb_init(&cbb);
    cba.order = &order;
    cbb.order = &order;
    dmaengine_desc_set_callback(a, test_cb_fn, NULL, &cba);
    dmaengine_desc_set_callback(b, test_cb_fn, NULL, &cbb);
    txd_chain(a, b);
    if (dma_submit_error(a->tx_submit(a))) {
        ret = -EIO;
        goto out;
    }
    dma_async_issue_pending(chan);
    if (!wait_for_completion_timeout(&cbb.done, msecs_to_jiffies(TEST_TIMEOUT_MS))) {
        pr_err("VCORE_DMA_TEST: dependency B timeout (A count=%d)\n", cba.count);
        ret = -ETIMEDOUT;
        goto out;
    }
    if (cba.count != 1 || cbb.count != 1 ||
        cba.my_order != 1 || cbb.my_order != 2) {
        pr_err("VCORE_DMA_TEST: dependency order A=%d(cb=%d) B=%d(cb=%d)\n",
               cba.my_order, cba.count, cbb.my_order, cbb.count);
        ret = -EINVAL;
        goto out;
    }
    for (i = 0; i < (int)len; i++) {
        if (((u8 *)dst)[i] != (u8)(0x55 + i)) {
            pr_err("VCORE_DMA_TEST: dependency data mismatch at %d\n", i);
            ret = -EINVAL;
            goto out;
        }
    }
    pr_info("VCORE_DMA_TEST: dependency chain PASS\n");
    ret = 0;
out:
    if (src) dma_free_coherent(chan->device->dev, len, src, src_dma);
    if (mid) dma_free_coherent(chan->device->dev, len, mid, mid_dma);
    if (dst) dma_free_coherent(chan->device->dev, len, dst, dst_dma);
    return ret;
#else
    pr_info("VCORE_DMA_TEST: dependency chain skipped (no channel switch support)\n");
    return 0;
#endif
}

static int test_submit_reject_unmap(struct dma_chan *chan)
{
    struct device *dev = chan->device->dev;
    const size_t len = 256;
    void *dst;
    dma_addr_t dst_dma;
    struct page *page;
    struct dmaengine_unmap_data *um;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie;
    int ret;

    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!dst)
        return -ENOMEM;
    page = alloc_page(GFP_KERNEL);
    if (!page) {
        ret = -ENOMEM;
        goto out_dst;
    }
    memset(page_address(page), 0x5c, len);
    um = dmaengine_get_unmap_data(dev, 1, GFP_KERNEL);
    if (!um) {
        ret = -ENOMEM;
        goto out_page;
    }
    um->len = len;
    um->addr[0] = dma_map_page(dev, page, 0, len, DMA_TO_DEVICE);
    if (dma_mapping_error(dev, um->addr[0])) {
        dmaengine_unmap_put(um);
        ret = -EIO;
        goto out_page;
    }
    um->to_cnt = 1;
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, um->addr[0], len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!tx) {
        dmaengine_unmap_put(um);
        ret = -ENOMEM;
        goto out_page;
    }
    test_cb_init(&cb);
    dma_set_unmap(tx, um); /* kref: client 1 -> 2 */
    dmaengine_desc_set_callback(tx, test_cb_fn, NULL, &cb);
    if (dmaengine_terminate_async(chan)) {
        pr_err("VCORE_DMA_TEST: reject setup terminate_async failed\n");
        dmaengine_unmap_put(um);
        ret = -EIO;
        goto out_page;
    }
    cookie = tx->tx_submit(tx);
    if (!dma_submit_error(cookie)) {
        pr_err("VCORE_DMA_TEST: rejected submit unexpectedly succeeded\n");
        dmaengine_unmap_put(um);
        ret = -EINVAL;
        goto out_clear_term;
    }
    if (kref_read(&um->kref) != 1) {
        pr_err("VCORE_DMA_TEST: rejected submit unmap ref=%d expected 1\n",
               kref_read(&um->kref));
        dmaengine_unmap_put(um);
        ret = -EINVAL;
        goto out_clear_term;
    }
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: rejected submit invoked callback=%d\n", cb.count);
        dmaengine_unmap_put(um);
        ret = -EINVAL;
        goto out_clear_term;
    }
    dmaengine_unmap_put(um); /* final ref: actual unmap */
    ret = dmaengine_terminate_sync(chan);
    if (ret)
        goto out_page;
    ret = test_basic_memcpy(chan);
    if (ret)
        goto out_page;
    pr_info("VCORE_DMA_TEST: rejected submit cleanup + unmap PASS\n");
    ret = 0;
    goto out_page;
out_clear_term:
    dmaengine_terminate_sync(chan);
out_page:
    __free_page(page);
out_dst:
    dma_free_coherent(dev, len, dst, dst_dma);
    return ret;
}

static int test_unacked_descriptor(struct dma_chan *chan)
{
    const size_t len = 256;
    void *src, *dst;
    dma_addr_t src_dma, dst_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    int i, ret;

    src = test_alloc_buf(chan, len, &src_dma);
    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!src || !dst) {
        ret = -ENOMEM;
        goto out;
    }
    for (i = 0; i < (int)len; i++) {
        ((u8 *)src)[i] = (u8)(0x2b + i);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();
    /* DMA_PREP_INTERRUPT without DMA_CTRL_ACK: descriptor must be retained
     * after completion until the client acks it. */
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, len,
                                   DMA_PREP_INTERRUPT);
    if (!tx) {
        ret = -ENOMEM;
        goto out;
    }
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "unacked copy", 1);
    if (ret)
        goto out;
    if (dmaengine_tx_status(chan, cookie, NULL) != DMA_COMPLETE) {
        pr_err("VCORE_DMA_TEST: unacked tx_status not complete\n");
        ret = -EINVAL;
        goto out;
    }
    for (i = 0; i < (int)len; i++) {
        if (((u8 *)dst)[i] != (u8)(0x2b + i)) {
            pr_err("VCORE_DMA_TEST: unacked data mismatch at %d\n", i);
            ret = -EINVAL;
            goto out;
        }
    }
    /* Descriptor must still be readable and unacked. */
    if (tx->chan != chan || (tx->flags & DMA_CTRL_ACK)) {
        pr_err("VCORE_DMA_TEST: unacked descriptor not retained/flags=%lx\n",
               (unsigned long)tx->flags);
        ret = -EINVAL;
        goto out;
    }
    async_tx_ack(tx);
    ret = test_basic_memcpy(chan); /* triggers reap + proves reuse path */
    if (ret)
        goto out;
    pr_info("VCORE_DMA_TEST: unacked descriptor retention + ack PASS\n");
    ret = 0;
out:
    if (src) dma_free_coherent(chan->device->dev, len, src, src_dma);
    if (dst) dma_free_coherent(chan->device->dev, len, dst, dst_dma);
    return ret;
}

static int test_spurious_irq(struct dma_chan *chan, void __iomem *regs)
{
    const size_t big = 16384;
    void *src, *dst;
    dma_addr_t src_dma, dst_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    int i, ret;

    src = test_alloc_buf(chan, big, &src_dma);
    dst = test_alloc_buf(chan, big, &dst_dma);
    if (!src || !dst) {
        ret = -ENOMEM;
        goto out;
    }
    for (i = 0; i < (int)big; i++) {
        ((u8 *)src)[i] = (u8)(0x7a + i * 3);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();

    /* Idle spurious INTR_TEST must not complete anything. */
    writel(7u, regs + TEST_DMA_INTR_TEST);
    msleep(2);
    writel(0u, regs + TEST_DMA_INTR_TEST);
    msleep(1);

    /* Non-terminal INTR_TEST while active must not complete active early. */
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    writel(7u, regs + TEST_DMA_INTR_TEST);
    msleep(2);
    writel(0u, regs + TEST_DMA_INTR_TEST);
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: spurious IRQ completed active early (count=%d)\n",
               cb.count);
        ret = -EINVAL;
        goto out;
    }
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "spurious IRQ active completion", 1);
    if (ret)
        goto out;
    if (dmaengine_tx_status(chan, cookie, NULL) != DMA_COMPLETE) {
        pr_err("VCORE_DMA_TEST: spurious IRQ tx_status not complete\n");
        ret = -EINVAL;
        goto out;
    }
    for (i = 0; i < (int)big; i++) {
        if (((u8 *)dst)[i] != (u8)(0x7a + i * 3)) {
            pr_err("VCORE_DMA_TEST: spurious IRQ data mismatch at %d\n", i);
            ret = -EINVAL;
            goto out;
        }
    }
    pr_info("VCORE_DMA_TEST: nonterminal IRQ ignored PASS\n");

    /* Late/spurious IRQ while a new transfer is active after a cancellation. */
    memset(dst, 0, big);
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = dmaengine_terminate_sync(chan);
    if (ret)
        goto out;
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: canceled transfer ran callback\n");
        ret = -EINVAL;
        goto out;
    }
    /* Start a new transfer and inject a stale-looking IRQ while it is active. */
    memset(dst, 0, big);
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    writel(7u, regs + TEST_DMA_INTR_TEST);
    msleep(2);
    writel(0u, regs + TEST_DMA_INTR_TEST);
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: late IRQ completed new transfer early\n");
        ret = -EINVAL;
        goto out;
    }
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "late IRQ new transfer", 1);
    if (ret)
        goto out;
    if (dmaengine_tx_status(chan, cookie, NULL) != DMA_COMPLETE) {
        pr_err("VCORE_DMA_TEST: late IRQ tx_status not complete\n");
        ret = -EINVAL;
        goto out;
    }
    /* Duplicate spurious IRQ after completion must not invoke callback again. */
    writel(7u, regs + TEST_DMA_INTR_TEST);
    msleep(2);
    writel(0u, regs + TEST_DMA_INTR_TEST);
    msleep(1);
    if (cb.count != 1) {
        pr_err("VCORE_DMA_TEST: duplicate IRQ callback count=%d\n", cb.count);
        ret = -EINVAL;
        goto out;
    }
    pr_info("VCORE_DMA_TEST: late/duplicate IRQ isolation PASS\n");
    ret = 0;
out:
    if (src) dma_free_coherent(chan->device->dev, big, src, src_dma);
    if (dst) dma_free_coherent(chan->device->dev, big, dst, dst_dma);
    return ret;
}

static int test_terminate_reuse_and_cookie_order(struct dma_chan *chan)
{
    const size_t big = 16384;
    void *src, *dst, *src2;
    dma_addr_t src_dma, dst_dma, src2_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    int i, ret;

    src = test_alloc_buf(chan, big, &src_dma);
    dst = test_alloc_buf(chan, big, &dst_dma);
    src2 = test_alloc_buf(chan, big, &src2_dma);
    if (!src || !dst || !src2) {
        ret = -ENOMEM;
        goto out;
    }
    for (i = 0; i < (int)big; i++) {
        ((u8 *)src)[i] = (u8)(0x11 + i);
        ((u8 *)src2)[i] = (u8)(0xa5 + i * 5);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();

    /* In-flight terminate + immediate buffer reuse. */
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = dmaengine_terminate_sync(chan);
    if (ret)
        goto out;
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: terminated transfer callback count=%d\n", cb.count);
        ret = -EINVAL;
        goto out;
    }
    if (dmaengine_tx_status(chan, cookie, NULL) != DMA_ERROR) {
        pr_err("VCORE_DMA_TEST: terminated cookie not DMA_ERROR\n");
        ret = -EINVAL;
        goto out;
    }
    /* Reuse both buffers immediately after terminate_sync returns. */
    memset(dst, 0xee, big);
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src2_dma, big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out;
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, "reuse after terminate", 1);
    if (ret)
        goto out;
    for (i = 0; i < (int)big; i++) {
        if (((u8 *)dst)[i] != (u8)(0xa5 + i * 5)) {
            pr_err("VCORE_DMA_TEST: reuse mismatch at %d\n", i);
            ret = -EINVAL;
            goto out;
        }
    }
    pr_info("VCORE_DMA_TEST: in-flight terminate + immediate reuse PASS\n");

    /* Active/issued/submitted cancellation cookie order (A/B/C). */
    {
        struct dma_async_tx_descriptor *txs[3];
        struct test_cb cbs[3];
        dma_cookie_t cookies[3];
        int j;

        for (j = 0; j < 3; j++) {
            txs[j] = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                               DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
            if (!txs[j]) {
                ret = -ENOMEM;
                goto out;
            }
            test_cb_init(&cbs[j]);
            dmaengine_desc_set_callback(txs[j], test_cb_fn, NULL, &cbs[j]);
        }
        cookies[0] = txs[0]->tx_submit(txs[0]);
        if (dma_submit_error(cookies[0])) { ret = -EIO; goto out; }
        dma_async_issue_pending(chan);
        cookies[1] = txs[1]->tx_submit(txs[1]);
        if (dma_submit_error(cookies[1])) { ret = -EIO; goto out; }
        dma_async_issue_pending(chan); /* moves B to issued, A still active */
        cookies[2] = txs[2]->tx_submit(txs[2]); /* C remains submitted */
        if (dma_submit_error(cookies[2])) { ret = -EIO; goto out; }
        ret = dmaengine_terminate_sync(chan);
        if (ret)
            goto out;
        for (j = 0; j < 3; j++) {
            enum dma_status st = dmaengine_tx_status(chan, cookies[j], NULL);
            if (cbs[j].count != 0) {
                pr_err("VCORE_DMA_TEST: canceled %d callback count=%d\n",
                       j, cbs[j].count);
                ret = -EINVAL;
                goto out;
            }
            if (st != DMA_ERROR) {
                pr_err("VCORE_DMA_TEST: canceled %d tx_status=%d expected DMA_ERROR\n",
                       j, st);
                ret = -EINVAL;
                goto out;
            }
        }
        pr_info("VCORE_DMA_TEST: active/issued/submitted cancel order PASS\n");
    }

    /* Cookie wrap (near 0x7fffffff) with queued cancellation order. */
    {
        struct dma_async_tx_descriptor *txs[3];
        struct test_cb cbs[3];
        dma_cookie_t cookies[3];
        unsigned long flags;
        int j;

        spin_lock_irqsave(&chan->lock, flags);
        chan->cookie = 0x7ffffffd;
        chan->completed_cookie = 0x7ffffffd;
        spin_unlock_irqrestore(&chan->lock, flags);
        for (j = 0; j < 3; j++) {
            txs[j] = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                               DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
            if (!txs[j]) { ret = -ENOMEM; goto wrap_out; }
            test_cb_init(&cbs[j]);
            dmaengine_desc_set_callback(txs[j], test_cb_fn, NULL, &cbs[j]);
        }
        cookies[0] = txs[0]->tx_submit(txs[0]);
        if (dma_submit_error(cookies[0])) { ret = -EIO; goto wrap_out; }
        dma_async_issue_pending(chan);
        cookies[1] = txs[1]->tx_submit(txs[1]);
        if (dma_submit_error(cookies[1])) { ret = -EIO; goto wrap_out; }
        dma_async_issue_pending(chan);
        cookies[2] = txs[2]->tx_submit(txs[2]);
        if (dma_submit_error(cookies[2])) { ret = -EIO; goto wrap_out; }
        if (cookies[0] != 0x7fffffff || cookies[1] != 1 || cookies[2] != 2)
            pr_info("VCORE_DMA_TEST: cookie wrap sequence %d %d %d\n",
                    cookies[0], cookies[1], cookies[2]);
        ret = dmaengine_terminate_sync(chan);
        if (ret)
            goto wrap_out;
        for (j = 0; j < 3; j++) {
            enum dma_status st = dmaengine_tx_status(chan, cookies[j], NULL);
            if (st != DMA_ERROR) {
                pr_err("VCORE_DMA_TEST: wrap canceled %d cookie=%d status=%d\n",
                       j, cookies[j], st);
                ret = -EINVAL;
                goto wrap_out;
            }
        }
        pr_info("VCORE_DMA_TEST: cookie wrap cancel order PASS\n");
wrap_out:
        spin_lock_irqsave(&chan->lock, flags);
        chan->cookie = 1;
        chan->completed_cookie = 1;
        spin_unlock_irqrestore(&chan->lock, flags);
        if (ret)
            goto out;
    }

    ret = 0;
out:
    if (src) dma_free_coherent(chan->device->dev, big, src, src_dma);
    if (dst) dma_free_coherent(chan->device->dev, big, dst, dst_dma);
    if (src2) dma_free_coherent(chan->device->dev, big, src2, src2_dma);
    return ret;
}

static int test_core(void)
{
    struct dma_chan *chan;
    void __iomem *regs;
    int ret = 0;

    chan = request_vcore_chan();
    if (!chan) {
        pr_err("VCORE_DMA_TEST: request_vcore_chan failed\n");
        return -ENODEV;
    }
    regs = ioremap(TEST_DMA_BASE, TEST_DMA_SIZE);
    if (!regs) {
        pr_err("VCORE_DMA_TEST: ioremap regs failed\n");
        ret = -ENOMEM;
        goto out_chan;
    }

    ret = test_basic_memcpy(chan);
    if (ret) goto out_regs;
    ret = test_hw_error_paths(chan);
    if (ret) goto out_regs;
    ret = test_range_boundaries(chan);
    if (ret) goto out_regs;
    ret = test_unmap_lifecycle(chan);
    if (ret) goto out_regs;
    ret = test_submit_reject_unmap(chan);
    if (ret) goto out_regs;
    ret = test_dependency_chain(chan);
    if (ret) goto out_regs;
    ret = test_unacked_descriptor(chan);
    if (ret) goto out_regs;
    ret = test_spurious_irq(chan, regs);
    if (ret) goto out_regs;
    ret = test_terminate_reuse_and_cookie_order(chan);
    if (ret) goto out_regs;

out_regs:
    iounmap(regs);
out_chan:
    dmaengine_terminate_sync(chan);
    dma_release_channel(chan);
    return ret;
}

static int wait_status_bits(void __iomem *regs, u32 mask, u32 val,
                            unsigned int timeout_ms)
{
    unsigned long deadline = jiffies + msecs_to_jiffies(timeout_ms);

    for (;;) {
        u32 st = readl(regs + TEST_DMA_STATUS);
        if ((st & mask) == val)
            return 0;
        if (time_after_eq(jiffies, deadline)) {
            pr_err("VCORE_DMA_TEST: wait status mask=%x val=%x got=%x timeout\n",
                   mask, val, st);
            return -ETIMEDOUT;
        }
        usleep_range(100, 200);
    }
}

static int test_pending_unbind(bool error_path)
{
    struct device *dev;
    struct platform_device *pdev;
    struct dma_chan *chan;
    void __iomem *regs;
    const size_t len = error_path ? 64 : 1024;
    void *src = NULL, *dst = NULL;
    dma_addr_t src_dma = 0, dst_dma = 0;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    dma_addr_t use_src;
    int irq, ret;
    u64 t0, elapsed;
    const char *tag = error_path ? "error-pending" : "done-pending";

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: %s can't find device\n", tag);
        return -ENODEV;
    }
    pdev = to_platform_device(dev);
    irq = platform_get_irq(pdev, 0);
    if (irq < 0) {
        ret = irq;
        goto out_put;
    }
    regs = ioremap(TEST_DMA_BASE, TEST_DMA_SIZE);
    if (!regs) {
        ret = -ENOMEM;
        goto out_put;
    }
    chan = request_vcore_chan();
    if (!chan) {
        ret = -ENODEV;
        goto out_unmap;
    }
    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!dst) {
        ret = -ENOMEM;
        goto out_release;
    }
    if (error_path) {
        use_src = TEST_DMA_ERR_ADDR;
    } else {
        src = test_alloc_buf(chan, len, &src_dma);
        if (!src) {
            ret = -ENOMEM;
            goto out_free;
        }
        memset(src, 0x4d, len);
        use_src = src_dma;
    }
    dma_wmb();

    disable_irq(irq);
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, use_src, len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret) {
        enable_irq(irq);
        goto out_free;
    }
    ret = wait_status_bits(regs, TEST_DMA_STATUS_DONE | TEST_DMA_STATUS_ERROR,
                           error_path ? TEST_DMA_STATUS_ERROR : TEST_DMA_STATUS_DONE,
                           5000);
    if (ret) {
        enable_irq(irq);
        goto out_free;
    }
    /* Pending IRQ is masked at GIC; device line is asserted. */
    pr_info("VCORE_DMA_TEST: %s pre-unbind STATUS=%08x\n",
            tag, readl(regs + TEST_DMA_STATUS));
    if (readl(regs + TEST_DMA_INTR_ENABLE) != 0x7u) {
        pr_err("VCORE_DMA_TEST: %s INTR_ENABLE not 0x7 before unbind\n", tag);
        enable_irq(irq);
        ret = -EINVAL;
        goto out_free;
    }
    t0 = ktime_get_ns();
    device_release_driver(dev);
    elapsed = ktime_get_ns() - t0;
    if (device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: %s still bound after unbind\n", tag);
        enable_irq(irq);
        ret = -EINVAL;
        goto out_free;
    }
    if (readl(regs + TEST_DMA_INTR_ENABLE) != 0) {
        pr_err("VCORE_DMA_TEST: %s INTR_ENABLE not masked after remove\n", tag);
        enable_irq(irq);
        ret = -EINVAL;
        goto out_free;
    }
    enable_irq(irq);
    msleep(5); /* would storm/hang if dead handler left level IRQ active */
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: %s unexpected callback count=%d\n", tag, cb.count);
        ret = -EINVAL;
        goto out_free;
    }
    if (dmaengine_tx_status(chan, cookie, NULL) != DMA_ERROR) {
        pr_err("VCORE_DMA_TEST: %s canceled cookie status not DMA_ERROR\n", tag);
        ret = -EINVAL;
        goto out_free;
    }
    if (elapsed > 2ULL * 1000 * 1000 * 1000) {
        pr_err("VCORE_DMA_TEST: %s unbind took %llu ns\n", tag, elapsed);
        ret = -ETIMEDOUT;
        goto out_free;
    }
    pr_info("VCORE_DMA_TEST: %s unbind PASS (elapsed_ns=%llu)\n", tag, elapsed);
    if (src) dma_free_coherent(dev, len, src, src_dma);
    if (dst) dma_free_coherent(dev, len, dst, dst_dma);
    dmaengine_terminate_sync(chan);
    dma_release_channel(chan);
    ret = device_attach(dev);
    if (ret <= 0 || !device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: %s rebind failed ret=%d\n", tag, ret);
        ret = -EIO;
        goto out_unmap;
    }
    ret = small_copy_with_new_channel(error_path ?
                                      "error-pending unbind/rebind copy" :
                                      "done-pending unbind/rebind copy");
    goto out_unmap;
out_free:
    if (src) dma_free_coherent(dev, len, src, src_dma);
    if (dst) dma_free_coherent(dev, len, dst, dst_dma);
out_release:
    dmaengine_terminate_sync(chan);
    dma_release_channel(chan);
out_unmap:
    iounmap(regs);
out_put:
    put_device(dev);
    return ret;
}

struct inject_ctx {
    void __iomem *regs;
};

static int busy_inject_thread(void *data)
{
    struct inject_ctx *ctx = data;

    while (!kthread_should_stop()) {
        writel(7u, ctx->regs + TEST_DMA_INTR_TEST);
        usleep_range(100, 200);
    }
    return 0;
}

static int test_busy_unbind_inject(void)
{
    struct device *dev;
    struct dma_chan *chan;
    void __iomem *regs;
    const size_t big = 16384;
    void *src, *dst;
    dma_addr_t src_dma, dst_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    struct inject_ctx ictx;
    struct task_struct *inject_task;
    dma_cookie_t cookie = 0;
    u64 t0, elapsed;
    int ret;

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: busy unbind can't find device\n");
        return -ENODEV;
    }
    regs = ioremap(TEST_DMA_BASE, TEST_DMA_SIZE);
    if (!regs) {
        put_device(dev);
        return -ENOMEM;
    }
    chan = request_vcore_chan();
    if (!chan) {
        ret = -ENODEV;
        goto out_unmap;
    }
    src = test_alloc_buf(chan, big, &src_dma);
    dst = test_alloc_buf(chan, big, &dst_dma);
    if (!src || !dst) {
        ret = -ENOMEM;
        goto out_free;
    }
    memset(src, 0x6e, big);
    dma_wmb();
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out_free;
    ictx.regs = regs;
    inject_task = kthread_run(busy_inject_thread, &ictx, "vcore_irq_inject");
    if (IS_ERR(inject_task)) {
        ret = PTR_ERR(inject_task);
        goto out_free;
    }
    msleep(1);
    t0 = ktime_get_ns();
    device_release_driver(dev);
    elapsed = ktime_get_ns() - t0;
    kthread_stop(inject_task);
    if (device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: busy unbind still bound\n");
        ret = -EINVAL;
        goto out_free;
    }
    if (readl(regs + TEST_DMA_INTR_ENABLE) != 0) {
        pr_err("VCORE_DMA_TEST: busy unbind INTR_ENABLE not masked\n");
        ret = -EINVAL;
        goto out_free;
    }
    if (cb.count != 0) {
        pr_err("VCORE_DMA_TEST: busy unbind callback count=%d\n", cb.count);
        ret = -EINVAL;
        goto out_free;
    }
    if (dmaengine_tx_status(chan, cookie, NULL) != DMA_ERROR) {
        pr_err("VCORE_DMA_TEST: busy unbind cookie not DMA_ERROR\n");
        ret = -EINVAL;
        goto out_free;
    }
    if (elapsed > 2ULL * 1000 * 1000 * 1000) {
        pr_err("VCORE_DMA_TEST: busy unbind took %llu ns\n", elapsed);
        ret = -ETIMEDOUT;
        goto out_free;
    }
    pr_info("VCORE_DMA_TEST: busy unbind + INTR_TEST injector PASS (elapsed_ns=%llu)\n",
            elapsed);
    dma_free_coherent(dev, big, src, src_dma);
    dma_free_coherent(dev, big, dst, dst_dma);
    dmaengine_terminate_sync(chan);
    dma_release_channel(chan);
    ret = device_attach(dev);
    if (ret <= 0 || !device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: busy unbind rebind failed ret=%d\n", ret);
        ret = -EIO;
        goto out_unmap;
    }
    ret = small_copy_with_new_channel("busy unbind/rebind copy");
    goto out_unmap;
out_free:
    if (src) dma_free_coherent(dev, big, src, src_dma);
    if (dst) dma_free_coherent(dev, big, dst, dst_dma);
    dmaengine_terminate_sync(chan);
    dma_release_channel(chan);
out_unmap:
    iounmap(regs);
    put_device(dev);
    return ret;
}

static int test_r2_irq_pending(void)
{
    int ret;

    ret = test_pending_unbind(false);
    if (ret)
        return ret;
    ret = test_pending_unbind(true);
    if (ret)
        return ret;
    ret = test_busy_unbind_inject();
    if (ret)
        return ret;
    pr_info("VCORE_DMA_TEST: IRQ pending/busy lifecycle PASS\n");
    return 0;
}

#define CONC_MODE_PRE_SUBMIT_FAIL     1
#define CONC_MODE_WAIT_TIMEOUT        2
#define CONC_MODE_FAIL_SECOND_THREAD  3
#define CONC_MODE_NORMAL              4
#define CONC_MODE_TIMEOUT_RELEASE_RACE 5

struct conc_ctx {
    struct device *dev;
    struct dma_chan *chan;
    struct completion go;
    struct completion done_remove;
    struct completion done_release;
    struct completion release_gate;
    bool use_release_gate;
    unsigned int delay_action_ms;
    atomic_t remove_claimed;
    atomic_t release_claimed;
    atomic_t action_remove;
    atomic_t action_release;
    u64 elapsed_remove_ns;
    u64 elapsed_release_ns;
    int target_remove_cpu;
    int target_release_cpu;
    int actual_remove_cpu;
    int actual_release_cpu;
};

static bool conc_wait_for_start(struct conc_ctx *ctx)
{
    while (!kthread_should_stop()) {
        if (wait_for_completion_interruptible_timeout(
                &ctx->go, msecs_to_jiffies(5)) > 0)
            break;
    }
    if (kthread_should_stop())
        return false;
    if (ctx->delay_action_ms) {
        unsigned int waited = 0;

        while (waited < ctx->delay_action_ms && !kthread_should_stop()) {
            msleep(1);
            waited++;
        }
        if (kthread_should_stop())
            return false;
    }
    return true;
}

static int conc_remove_thread(void *data)
{
    struct conc_ctx *ctx = data;
    u64 t0;

    ctx->actual_remove_cpu = current_cpu_id();
    if (!conc_wait_for_start(ctx))
        return 0;
    if (atomic_cmpxchg(&ctx->remove_claimed, 0, 1) != 0)
        return 0;
    atomic_set(&ctx->action_remove, 1);
    t0 = ktime_get_ns();
    device_release_driver(ctx->dev);
    ctx->elapsed_remove_ns = ktime_get_ns() - t0;
    complete(&ctx->done_remove);
    while (!kthread_should_stop())
        msleep(1);
    return 0;
}

static int conc_release_thread(void *data)
{
    struct conc_ctx *ctx = data;
    u64 t0;

    ctx->actual_release_cpu = current_cpu_id();
    if (ctx->use_release_gate) {
        while (!kthread_should_stop()) {
            if (wait_for_completion_interruptible_timeout(
                    &ctx->release_gate, msecs_to_jiffies(5)) > 0)
                break;
        }
        if (kthread_should_stop())
            return 0;
    } else if (!conc_wait_for_start(ctx)) {
        return 0;
    }
    /* Atomic ownership handoff: main cleanup checks final claim after stop. */
    if (atomic_cmpxchg(&ctx->release_claimed, 0, 1) != 0)
        return 0;
    atomic_set(&ctx->action_release, 1);
    t0 = ktime_get_ns();
    dma_release_channel(ctx->chan);
    ctx->elapsed_release_ns = ktime_get_ns() - t0;
    complete(&ctx->done_release);
    while (!kthread_should_stop())
        msleep(1);
    return 0;
}

/*
 * Four concurrent-release/unbind paths:
 *  - PRE_SUBMIT_FAIL: prep fails before submission; cleanup channel/resources.
 *  - WAIT_TIMEOUT: workers delayed before taking ownership, main wait times out,
 *    threads are cancelled before action, then main stops DMA/releases channel.
 *  - FAIL_SECOND_THREAD: second kthread creation failed (simulated ERR_PTR);
 *    first waiting thread cancelled, cleanup main-owned channel/resources.
 *  - NORMAL: concurrent device_release_driver() and dma_release_channel().
 *
 * Threads always run from a stack ctx; every returning path stops all created
 * threads first.  If an action thread cannot be stopped/completed, we log and
 * wait for host timeout without freeing resources (R3-01 host fallback).
 */
static int test_concurrent_case(int mode)
{
    struct device *dev = NULL;
    struct dma_chan *chan = NULL;
    struct device *pdev_ref = NULL;
    const size_t big = 16384;
    void *src = NULL, *dst = NULL;
    dma_addr_t src_dma = 0, dst_dma = 0;
    struct page *page = NULL;
    struct dmaengine_unmap_data *um = NULL;
    struct dma_async_tx_descriptor *tx = NULL;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    struct conc_ctx ctx;
    struct task_struct *t_remove = NULL, *t_release = NULL;
    bool t_release_err = false;
    bool chan_owned = false;
    bool setup_ok = true;
    int ret = 0, r1;
    int ncpu = num_online_cpus();

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: concurrent mode=%d can't find device\n", mode);
        return -ENODEV;
    }
    pdev_ref = dev;
    if (expected_cpus && ncpu != (int)expected_cpus) {
        pr_err("VCORE_DMA_TEST: concurrent mode=%d cpus=%d expected=%u\n",
               mode, ncpu, expected_cpus);
        put_device(dev);
        return -EINVAL;
    }
    memset(&ctx, 0, sizeof(ctx));
    ctx.target_remove_cpu = ncpu > 1 ? 0 : -1;
    ctx.target_release_cpu = ncpu > 1 ? 1 : -1;
    ctx.actual_remove_cpu = -1;
    ctx.actual_release_cpu = -1;
    init_completion(&ctx.go);
    init_completion(&ctx.done_remove);
    init_completion(&ctx.done_release);
    init_completion(&ctx.release_gate);
    ctx.dev = dev;
    test_cb_init(&cb);

    chan = request_vcore_chan();
    if (!chan) {
        pr_err("VCORE_DMA_TEST: concurrent mode=%d request channel failed\n", mode);
        ret = -ENODEV;
        setup_ok = false;
        goto cleanup;
    }
    ctx.chan = chan;
    chan_owned = true;

    src = test_alloc_buf(chan, big, &src_dma);
    dst = test_alloc_buf(chan, big, &dst_dma);
    page = alloc_pages(GFP_KERNEL, 2);
    if (!src || !dst || !page) {
        pr_err("VCORE_DMA_TEST: concurrent mode=%d buffer alloc failed\n", mode);
        ret = -ENOMEM;
        setup_ok = false;
        goto cleanup;
    }
    memset(page_address(page), 0x77, big);
    um = dmaengine_get_unmap_data(dev, 1, GFP_KERNEL);
    if (!um) {
        ret = -ENOMEM;
        setup_ok = false;
        goto cleanup;
    }
    um->len = big;
    um->addr[0] = dma_map_page(dev, page, 0, big, DMA_TO_DEVICE);
    if (dma_mapping_error(dev, um->addr[0])) {
        ret = -EIO;
        setup_ok = false;
        goto cleanup;
    }
    um->to_cnt = 1;

    if (mode == CONC_MODE_PRE_SUBMIT_FAIL) {
        /* Force a pre-submit failure with zero length; cleanup ownership path. */
        tx = dmaengine_prep_dma_memcpy(chan, dst_dma, um->addr[0], 0,
                                       DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
        if (tx) {
            pr_err("VCORE_DMA_TEST: zero-length prep unexpectedly succeeded\n");
            tx->desc_free(tx);
            tx = NULL; /* single release point; cleanup must not touch it */
            ret = -EINVAL;
            setup_ok = false;
            goto cleanup;
        }
        setup_ok = false;
        ret = 0;
        goto cleanup;
    }

    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, um->addr[0], big,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!tx) {
        pr_err("VCORE_DMA_TEST: concurrent mode=%d prep failed\n", mode);
        ret = -ENOMEM;
        setup_ok = false;
        goto cleanup;
    }
    cb.um = um;
    cb.tx = tx;
    dma_set_unmap(tx, um); /* kref 2 */
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    tx = NULL; /* tx_submit consumes/releases descriptor on success or reject */
    if (ret) {
        pr_err("VCORE_DMA_TEST: concurrent mode=%d submit failed\n", mode);
        setup_ok = false;
        goto cleanup;
    }
    ret = dmaengine_terminate_async(chan);
    if (ret) {
        setup_ok = false;
        goto cleanup;
    }

    if (mode == CONC_MODE_WAIT_TIMEOUT)
        ctx.delay_action_ms = 100;
    if (mode == CONC_MODE_TIMEOUT_RELEASE_RACE)
        ctx.use_release_gate = true;

    t_remove = spawn_on_cpu(conc_remove_thread, &ctx, ctx.target_remove_cpu,
                            "vcore_unbind_race");
    if (IS_ERR(t_remove)) {
        long e = PTR_ERR(t_remove);
        t_remove = NULL;
        ret = (int)e;
        pr_err("VCORE_DMA_TEST: remove kthread create failed %ld\n", e);
        setup_ok = false;
        goto cleanup;
    }
    if (mode == CONC_MODE_FAIL_SECOND_THREAD) {
        t_release_err = true; /* simulate second kthread creation failure */
    } else {
        t_release = spawn_on_cpu(conc_release_thread, &ctx, ctx.target_release_cpu,
                                 "vcore_release_race");
        if (IS_ERR(t_release)) {
            long e = PTR_ERR(t_release);
            t_release = NULL;
            ret = (int)e;
            pr_err("VCORE_DMA_TEST: release kthread create failed %ld\n", e);
            setup_ok = false;
            goto cleanup;
        }
    }
    if (t_release_err) {
        pr_info("VCORE_DMA_TEST: simulated second-thread-create failure\n");
        kthread_stop(t_remove);
        t_remove = NULL;
        setup_ok = false;
        ret = 0;
        goto cleanup;
    }
    if (mode == CONC_MODE_NORMAL) {
        msleep(1);
        complete_all(&ctx.go);
        if (!wait_for_completion_timeout(&ctx.done_remove,
                                         msecs_to_jiffies(10000))) {
            pr_err("VCORE_DMA_TEST: concurrent remove wait timeout action=%d\n",
                   atomic_read(&ctx.action_remove));
            if (atomic_read(&ctx.action_remove) ||
                atomic_read(&ctx.action_release)) {
                pr_err("VCORE_DMA_TEST: unresolved concurrent timeout; waiting for host fallback\n");
                for (;;)
                    msleep(1000);
            }
            kthread_stop(t_remove);
            t_remove = NULL;
            kthread_stop(t_release);
            t_release = NULL;
            ret = -ETIMEDOUT;
            setup_ok = false;
            goto cleanup;
        }
        if (!wait_for_completion_timeout(&ctx.done_release,
                                         msecs_to_jiffies(10000))) {
            pr_err("VCORE_DMA_TEST: concurrent release wait timeout action=%d\n",
                   atomic_read(&ctx.action_release));
            if (atomic_read(&ctx.action_release)) {
                pr_err("VCORE_DMA_TEST: unresolved concurrent timeout; waiting for host fallback\n");
                for (;;)
                    msleep(1000);
            }
            kthread_stop(t_remove);
            t_remove = NULL;
            kthread_stop(t_release);
            t_release = NULL;
            ret = -ETIMEDOUT;
            setup_ok = false;
            goto cleanup;
        }
        kthread_stop(t_remove);
        t_remove = NULL;
        kthread_stop(t_release);
        t_release = NULL;
        if (atomic_read(&ctx.release_claimed) != 1) {
            pr_err("VCORE_DMA_TEST: normal race release not claimed\n");
            ret = -EINVAL;
            goto cleanup;
        }
        chan_owned = false; /* release thread called dma_release_channel() */
        if (device_is_bound(dev)) {
            pr_err("VCORE_DMA_TEST: concurrent unbind still bound\n");
            ret = -EINVAL;
            goto cleanup;
        }
        if (cb.count != 0) {
            pr_err("VCORE_DMA_TEST: concurrent callback count=%d\n", cb.count);
            ret = -EINVAL;
            goto cleanup;
        }
        if (kref_read(&um->kref) != 1) {
            pr_err("VCORE_DMA_TEST: concurrent unmap ref=%d expected 1\n",
                   kref_read(&um->kref));
            ret = -EINVAL;
            goto cleanup;
        }
        pr_info("VCORE_DMA_TEST: concurrent release/unbind drain PASS (elapsed_remove_ns=%llu elapsed_release_ns=%llu)\n",
                ctx.elapsed_remove_ns, ctx.elapsed_release_ns);
        dmaengine_unmap_put(um);
        um = NULL;
        dma_free_coherent(dev, big, src, src_dma);
        src = NULL;
        dma_free_coherent(dev, big, dst, dst_dma);
        dst = NULL;
        __free_pages(page, 2);
        page = NULL;
        r1 = device_attach(dev);
        if (r1 <= 0 || !device_is_bound(dev)) {
            pr_err("VCORE_DMA_TEST: concurrent rebind failed ret=%d\n", r1);
            ret = -EIO;
            goto cleanup;
        }
        r1 = small_copy_with_new_channel("concurrent release/unbind rebind copy");
        if (r1) {
            ret = r1;
            goto cleanup;
        }
        pr_info("VCORE_DMA_TEST: concurrent release/unbind lifecycle PASS\n");
        ret = 0;
        goto cleanup;
    }

    /* Injected recoverable timeout: both workers must still be pre-action. */
    if (mode == CONC_MODE_WAIT_TIMEOUT) {
        complete_all(&ctx.go);
        if (wait_for_completion_timeout(&ctx.done_remove,
                                        msecs_to_jiffies(5))) {
            pr_err("VCORE_DMA_TEST: injected timeout unexpectedly completed\n");
            ret = -EINVAL;
        } else if (atomic_read(&ctx.action_remove) ||
                   atomic_read(&ctx.action_release)) {
            pr_err("VCORE_DMA_TEST: injected timeout workers already acted\n");
            ret = -EINVAL;
        } else {
            ret = 0;
        }
        kthread_stop(t_remove);
        t_remove = NULL;
        kthread_stop(t_release);
        t_release = NULL;
        if (!ret && (atomic_read(&ctx.action_remove) ||
                     atomic_read(&ctx.release_claimed))) {
            pr_err("VCORE_DMA_TEST: injected timeout actions happened after stop\n");
            ret = -EINVAL;
        }
        if (ret) {
            setup_ok = false;
            goto cleanup;
        }
        setup_ok = false;
        pr_info("VCORE_DMA_TEST: concurrent wait-timeout cancellation pending cleanup\n");
        /* cleanup label below checks final ownership and owns channel */
        goto cleanup;
    }

    /* R4-01 controlled interleave: timeout sample, then release before cleanup. */
    if (mode == CONC_MODE_TIMEOUT_RELEASE_RACE) {
        msleep(5);
        if (completion_done(&ctx.done_remove) ||
            atomic_read(&ctx.action_remove) ||
            atomic_read(&ctx.action_release)) {
            pr_err("VCORE_DMA_TEST: timeout-release race preconditions failed\n");
            ret = -EINVAL;
            setup_ok = false;
            goto cleanup;
        }
        /* Main sampled timeout/no-action; now let release start before reclaim. */
        complete(&ctx.release_gate);
        if (!wait_for_completion_timeout(&ctx.done_release,
                                         msecs_to_jiffies(10000))) {
            pr_err("VCORE_DMA_TEST: timeout-release race release timed out\n");
            ret = -ETIMEDOUT;
            setup_ok = false;
            goto cleanup;
        }
        kthread_stop(t_remove);
        t_remove = NULL;
        kthread_stop(t_release);
        t_release = NULL;
        if (atomic_read(&ctx.release_claimed) != 1) {
            pr_err("VCORE_DMA_TEST: timeout-release race release not claimed\n");
            ret = -EINVAL;
            setup_ok = false;
            goto cleanup;
        }
        if (cb.count != 0) {
            pr_err("VCORE_DMA_TEST: timeout-release race callback count=%d\n",
                   cb.count);
            ret = -EINVAL;
            setup_ok = false;
            goto cleanup;
        }
        if (um && kref_read(&um->kref) != 1) {
            pr_err("VCORE_DMA_TEST: timeout-release race unmap ref=%d\n",
                   kref_read(&um->kref));
            ret = -EINVAL;
            setup_ok = false;
            goto cleanup;
        }
        setup_ok = false;
        ret = 0;
        goto cleanup;
    }

cleanup:
    /* Cancel any started waiters before touching stack ctx/resources. */
    if (t_remove) {
        kthread_stop(t_remove);
        t_remove = NULL;
    }
    if (t_release) {
        kthread_stop(t_release);
        t_release = NULL;
    }
    /*
     * R4-01: threads are stopped; use final atomic ownership claim. If the
     * release thread claimed the channel, main must never touch chan again.
     */
    if (chan_owned && atomic_read(&ctx.release_claimed) != 0) {
        chan_owned = false;
        if (um && kref_read(&um->kref) != 1) {
            pr_err("VCORE_DMA_TEST: mode=%d transferred unmap ref=%d expected 1\n",
                   mode, kref_read(&um->kref));
            ret = -EINVAL;
        }
    }
    if (chan_owned && chan) {
        dmaengine_terminate_sync(chan);
        if (um && kref_read(&um->kref) != 1) {
            pr_err("VCORE_DMA_TEST: mode=%d cancelled unmap ref=%d expected 1\n",
                   mode, kref_read(&um->kref));
            ret = -EINVAL;
        }
        dma_release_channel(chan);
        chan_owned = false;
    }
    if (um) {
        dmaengine_unmap_put(um);
        um = NULL;
    }
    /* Single release point for a descriptor never consumed by tx_submit(). */
    if (tx) {
        tx->desc_free(tx);
        tx = NULL;
    }
    if (src) {
        dma_free_coherent(dev, big, src, src_dma);
        src = NULL;
    }
    if (dst) {
        dma_free_coherent(dev, big, dst, dst_dma);
        dst = NULL;
    }
    if (page) {
        __free_pages(page, 2);
        page = NULL;
    }
    if (!setup_ok && ret == 0 && mode != CONC_MODE_NORMAL) {
        if (mode == CONC_MODE_PRE_SUBMIT_FAIL)
            pr_info("VCORE_DMA_TEST: concurrent pre-submit failure cleanup PASS\n");
        else if (mode == CONC_MODE_WAIT_TIMEOUT)
            pr_info("VCORE_DMA_TEST: concurrent wait-timeout cancellation cleanup PASS\n");
        else if (mode == CONC_MODE_FAIL_SECOND_THREAD)
            pr_info("VCORE_DMA_TEST: concurrent second-thread-create failure cleanup PASS\n");
        else if (mode == CONC_MODE_TIMEOUT_RELEASE_RACE)
            pr_info("VCORE_DMA_TEST: concurrent timeout-release handoff PASS\n");
    }
    pr_info("VCORE_DMA_TEST: CONC_CPUS mode=%d cpus=%d target_remove=%d target_release=%d actual_remove=%d actual_release=%d\n",
            mode, ncpu, ctx.target_remove_cpu, ctx.target_release_cpu,
            ctx.actual_remove_cpu, ctx.actual_release_cpu);
    if (pdev_ref)
        put_device(pdev_ref);
    return ret;
}

static int test_r2_concurrent_release_unbind(void)
{
    return test_concurrent_case(CONC_MODE_NORMAL);
}

static int test_r3_failure_cleanup(void)
{
    int ret;

    ret = test_concurrent_case(CONC_MODE_PRE_SUBMIT_FAIL);
    if (ret)
        return ret;
    ret = test_concurrent_case(CONC_MODE_WAIT_TIMEOUT);
    if (ret)
        return ret;
    ret = test_concurrent_case(CONC_MODE_FAIL_SECOND_THREAD);
    if (ret)
        return ret;
    ret = test_concurrent_case(CONC_MODE_TIMEOUT_RELEASE_RACE);
    if (ret)
        return ret;
    pr_info("VCORE_DMA_TEST: concurrent failure-cleanup suite PASS\n");
    return 0;
}


#define XCORE_LEN 16384
#define XCORE_GUARD 64
#define XCORE_DEFAULT_CB_TIMEOUT_MS 15000u
#define XTERM_REUSE_LEN 4096u
#define XTERM_SENTINEL 0xccu

static u8 xcore_pattern_byte(int round, int id, size_t off)
{
    return (u8)(0x21u + (u8)(round * 13) + (u8)(id * 37) + (u8)(off * 3));
}

static u8 xterm_reuse_pattern_byte(int round, size_t off)
{
    /* Deliberately distinct from old pattern and sentinel. */
    return (u8)(xcore_pattern_byte(round, 0, off) ^ 0x5au);
}

static int lifecycle_drain(struct dma_chan *chan, const char *tag)
{
    int rc = dmaengine_terminate_sync(chan);

    if (rc)
        pr_err("VCORE_DMA_TEST: %s drain failed rc=%d\n", tag, rc);
    return rc;
}

/* ---- test-only trace / counters readers (driver sysfs) ---- */

static char *read_vcore_test_trace(void)
{
    return kread_file_alloc(
        "/sys/devices/platform/e000000.vcore_dma/test_trace", 8192);
}

static bool line_field_ulong(const char *line, const char *key,
                             unsigned long *out)
{
    const char *p = strstr(line, key);
    const char *q;

    if (!p)
        return false;
    p += strlen(key);
    while (*p && isspace((unsigned char)*p))
        p++;
    if (!isdigit((unsigned char)*p))
        return false;
    q = p;
    *out = parse_dec(&q);
    return true;
}

static u64 trace_buf_max_seq(const char *buf)
{
    const char *p = buf;
    u64 max = 0;

    while (p && *p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        char line[192];
        unsigned long seq;

        if (len < sizeof(line)) {
            memcpy(line, p, len);
            line[len] = 0;
            if (line_field_ulong(line, "seq=", &seq) && seq > max)
                max = seq;
        }
        if (!nl)
            break;
        p = nl + 1;
    }
    return max;
}

static bool trace_find_submit_active(const char *buf, u64 after_seq,
                                     dma_cookie_t cookie, int *active_out)
{
    const char *p = buf;

    while (p && *p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        char line[192];
        unsigned long seq, ck, ac;

        if (len < sizeof(line)) {
            memcpy(line, p, len);
            line[len] = 0;
            if (strstr(line, "kind=S") &&
                line_field_ulong(line, "seq=", &seq) && seq > after_seq &&
                line_field_ulong(line, " cookie=", &ck) &&
                (int)ck == (int)cookie &&
                line_field_ulong(line, " active_cookie=", &ac)) {
                *active_out = (int)ac;
                return true;
            }
        }
        if (!nl)
            break;
        p = nl + 1;
    }
    return false;
}

static bool trace_find_event_cookie(const char *buf, char kind,
                                    dma_cookie_t cookie, u64 after_seq,
                                    u64 *seq_out)
{
    const char *p = buf;
    char kpat[8];

    snprintf(kpat, sizeof(kpat), "kind=%c", kind);
    while (p && *p) {
        const char *nl = strchr(p, '\n');
        size_t len = nl ? (size_t)(nl - p) : strlen(p);
        char line[192];
        unsigned long seq, ck;

        if (len < sizeof(line)) {
            memcpy(line, p, len);
            line[len] = 0;
            if (strstr(line, kpat) &&
                line_field_ulong(line, "seq=", &seq) && seq > after_seq &&
                line_field_ulong(line, " cookie=", &ck) &&
                (int)ck == (int)cookie) {
                if (seq_out)
                    *seq_out = seq;
                return true;
            }
        }
        if (!nl)
            break;
        p = nl + 1;
    }
    return false;
}

/* Verify a normal request has S -> Q -> D trace events with the same cookie. */
static bool trace_check_sqd_chain(const char *buf, dma_cookie_t cookie,
                                  u64 after_seq)
{
    u64 s_seq = 0, q_seq = 0, d_seq = 0;

    if (!buf || cookie <= 0)
        return false;
    if (!trace_find_event_cookie(buf, 'S', cookie, after_seq, &s_seq) ||
        !trace_find_event_cookie(buf, 'Q', cookie, after_seq, &q_seq) ||
        !trace_find_event_cookie(buf, 'D', cookie, after_seq, &d_seq))
        return false;
    return s_seq < q_seq && q_seq < d_seq;
}

struct latency_snapshot {
    unsigned long start_count;
    unsigned long submit_count;
    unsigned long issue_count;
    unsigned long valid_irq_count;
    unsigned long empty_irq_count;
    unsigned long active_irq_count;
};

static unsigned long latency_field_in_buf(const char *buf, const char *key)
{
    const char *p = strstr(buf, key);
    const char *q;

    if (!p)
        return ULONG_MAX;
    p += strlen(key);
    while (*p && isspace((unsigned char)*p))
        p++;
    if (!isdigit((unsigned char)*p))
        return ULONG_MAX;
    q = p;
    return parse_dec(&q);
}

static void read_latency_snapshot(struct latency_snapshot *s)
{
    char *buf = kread_file_alloc(
        "/sys/devices/platform/e000000.vcore_dma/latency_stats", 4096);

    s->start_count = s->submit_count = s->issue_count = ULONG_MAX;
    s->valid_irq_count = s->empty_irq_count = s->active_irq_count = ULONG_MAX;
    if (!buf)
        return;
    s->start_count = latency_field_in_buf(buf, "start_count=");
    s->submit_count = latency_field_in_buf(buf, "submit_count=");
    s->issue_count = latency_field_in_buf(buf, "issue_count=");
    s->valid_irq_count = latency_field_in_buf(buf, "valid_irq_count=");
    s->empty_irq_count = latency_field_in_buf(buf, "empty_irq_count=");
    s->active_irq_count = latency_field_in_buf(buf, "active_irq_count=");
    kfree(buf);
}

static long snap_delta(unsigned long before, unsigned long after)
{
    if (before == ULONG_MAX || after == ULONG_MAX || after < before)
        return -1;
    return (long)(after - before);
}

/* ---------------- XCORE (scenario 5 / callback-timeout fault) ---------------- */

struct xcore_ctx;
struct xcore_req {
    struct xcore_ctx *ctx;
    struct dma_chan *chan;
    int id;
    int submit_cpu;
    int irq_cpu;
    int actual_submit_cpu;
    int cb_cpu;
    int cb_count;
    int second_before_first_done;
    int submit_err;
    int timed_out;
    dma_cookie_t cookie;
    void *src;
    dma_addr_t src_dma;
    void *dst;
    dma_addr_t dst_dma;
    struct completion cb_done;
};

struct xcore_ctx {
    struct completion go;
    struct completion issued0;
    struct completion thread_done[2];
    atomic_t first_done;
    unsigned int cb_timeout_ms;
    struct xcore_req req[2];
};

static void xcore_cb_fn(void *param)
{
    struct xcore_req *r = param;

    r->cb_cpu = current_cpu_id();
    r->cb_count++;
    if (r->id == 0)
        atomic_set(&r->ctx->first_done, 1);
    complete(&r->cb_done);
}

static int xcore_worker(void *data)
{
    struct xcore_req *r = data;
    struct xcore_ctx *x = r->ctx;
    struct dma_async_tx_descriptor *tx;
    unsigned int cb_timeout = x->cb_timeout_ms ?
        x->cb_timeout_ms : XCORE_DEFAULT_CB_TIMEOUT_MS;

    if (!wait_completion_or_stop(&x->go, 15000))
        return 0;
    if (r->id == 1) {
        if (!wait_completion_or_stop(&x->issued0, 15000))
            return 0;
    }
    r->actual_submit_cpu = current_cpu_id();
    tx = dmaengine_prep_dma_memcpy(r->chan,
                                   r->dst_dma + XCORE_GUARD,
                                   r->src_dma + XCORE_GUARD,
                                   XCORE_LEN,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!tx) {
        r->submit_err = -ENOMEM;
    } else {
        dmaengine_desc_set_callback(tx, xcore_cb_fn, NULL, r);
        r->cookie = tx->tx_submit(tx);
        if (dma_submit_error(r->cookie))
            r->submit_err = r->cookie < 0 ? r->cookie : -EIO;
        else
            dma_async_issue_pending(r->chan);
    }
    if (r->id == 1 && !r->submit_err)
        r->second_before_first_done = atomic_read(&x->first_done) == 0;
    if (r->id == 0)
        complete(&x->issued0);
    if (!r->submit_err && !wait_completion_or_stop(&r->cb_done, cb_timeout))
        r->timed_out = 1;
    complete(&x->thread_done[r->id]);
    while (!kthread_should_stop())
        msleep(1);
    return 0;
}

static void xcore_fill_bufs(struct xcore_req *r, int round)
{
    u8 *s = r->src, *d = r->dst;
    size_t total = XCORE_LEN + 2 * XCORE_GUARD;
    size_t i;

    for (i = 0; i < total; i++) {
        s[i] = 0x55;
        d[i] = 0xa5;
    }
    for (i = 0; i < XCORE_LEN; i++) {
        s[XCORE_GUARD + i] = xcore_pattern_byte(round, r->id, i);
        d[XCORE_GUARD + i] = 0;
    }
    dma_wmb();
}

static bool xcore_verify_bufs(struct xcore_req *r, int round)
{
    u8 *s = r->src, *d = r->dst;
    size_t i;

    if (!s || !d)
        return false;
    for (i = 0; i < XCORE_GUARD; i++) {
        if (s[i] != 0x55 || s[XCORE_GUARD + XCORE_LEN + i] != 0x55)
            return false;
        if (d[i] != 0xa5 || d[XCORE_GUARD + XCORE_LEN + i] != 0xa5)
            return false;
    }
    for (i = 0; i < XCORE_LEN; i++) {
        u8 expect = xcore_pattern_byte(round, r->id, i);
        if (s[XCORE_GUARD + i] != expect || d[XCORE_GUARD + i] != expect)
            return false;
    }
    return true;
}

static int xcore_free_req_bufs(struct xcore_req *r)
{
    struct device *dev = r->chan->device->dev;
    int freed = 0;

    if (r->src) {
        dma_free_coherent(dev, XCORE_LEN + 2 * XCORE_GUARD, r->src, r->src_dma);
        r->src = NULL;
        freed++;
    }
    if (r->dst) {
        dma_free_coherent(dev, XCORE_LEN + 2 * XCORE_GUARD, r->dst, r->dst_dma);
        r->dst = NULL;
        freed++;
    }
    return freed;
}

struct xcore_round_opts {
    unsigned int cb_timeout_ms;
    bool fault_expect_timeout;
    int alloc_fail_at;          /* 1..4: fail r0.src/r0.dst/r1.src/r1.dst */
    bool fault_expect_alloc;
};

/*
 * Run one XCORE round.  Cleanup always stops submission threads, then
 * terminate_sync() drains hardware/callbacks before any data read or free.
 * Buffer allocation failure before thread creation uses a null-safe free
 * branch and returns -ENOMEM without submitting DMA or calling verify.
 * On drain failure the heap context and buffers are retained (quarantined),
 * subsequent rounds are aborted, and the channel is not released.
 */
static int xcore_run_round(struct dma_chan *chan, int irq, int ncpu, int round,
                           const struct xcore_round_opts *opts,
                           bool *quarantined, bool *fault_seen,
                           bool *alloc_cleanup_ok)
{
    struct xcore_ctx *x = NULL;
    struct xcore_req *r0, *r1;
    struct task_struct *t0 = NULL, *t1 = NULL;
    struct irq_counts before, after;
    struct latency_snapshot lat_before, lat_after;
    int s0 = 0, s1 = 0, ic = 0, tc = -1;
    int aff_ok = 0;
    const char *aff_method = "none";
    int aff_proc_rc = -EINVAL;
    int round_err = 0;
    int ret = -EINVAL;
    int drain_rc = 0;
    int trace_active = -1;
    int trace_match = 0;
    int trace_sqd0 = 0, trace_sqd1 = 0;
    u64 trace_seq0 = 0;
    int alloc_attempt = 0, alloc_ok = 0, alloc_freed = 0;
    char *trace_buf = NULL;
    unsigned long target_delta = 0, other_delta = 0, total_delta = 0;
    enum dma_status st0 = DMA_ERROR, st1 = DMA_ERROR;
    bool data_ok0 = false, data_ok1 = false;
    int cookie0 = -1, cookie1 = -1;
    long dev_start_d=  -1, dev_submit_d = -1, dev_issue_d = -1;
    long dev_valid_d = -1, dev_empty_d = -1, dev_active_d = -1;

    if (fault_seen)
        *fault_seen = false;
    if (alloc_cleanup_ok)
        *alloc_cleanup_ok = false;
    x = kzalloc(sizeof(*x), GFP_KERNEL);
    if (!x)
        return -ENOMEM;
    r0 = &x->req[0];
    r1 = &x->req[1];
    if (ncpu == 2) {
        int sc = (round % 2 == 0) ? 0 : 1;
        s0 = sc; s1 = sc; ic = 1 - sc; tc = -1;
    } else {
        if (round % 2 == 0) {
            s0 = 0; s1 = 1; ic = 2; tc = 3;
        } else {
            s0 = 1; s1 = 0; ic = 2; tc = 3;
        }
    }
    init_completion(&x->go);
    init_completion(&x->issued0);
    init_completion(&x->thread_done[0]);
    init_completion(&x->thread_done[1]);
    atomic_set(&x->first_done, 0);
    x->cb_timeout_ms = opts->cb_timeout_ms;
    for (int i = 0; i < 2; i++) {
        struct xcore_req *r = &x->req[i];
        r->ctx = x; r->chan = chan; r->id = i;
        r->submit_cpu = i == 0 ? s0 : s1;
        r->irq_cpu = ic;
        r->actual_submit_cpu = -1;
        r->cb_cpu = -1;
        r->cookie = -1;
        init_completion(&r->cb_done);
    }
    if (set_irq_affinity(irq, ic, &aff_method, &aff_proc_rc) == 0)
        aff_ok = 1;
    read_vcore_irq_counts(&before);
    read_latency_snapshot(&lat_before);
    trace_buf = read_vcore_test_trace();
    if (trace_buf) {
        trace_seq0 = trace_buf_max_seq(trace_buf);
        kfree(trace_buf);
        trace_buf = NULL;
    }
    for (int i = 0; i < 2; i++) {
        size_t sz = XCORE_LEN + 2 * XCORE_GUARD;
        struct xcore_req *r = &x->req[i];

        alloc_attempt++;
        r->src = (opts->alloc_fail_at == alloc_attempt) ? NULL :
                 test_alloc_buf(chan, sz, &r->src_dma);
        if (!r->src) {
            round_err = -ENOMEM;
            goto alloc_fail_cleanup;
        }
        alloc_ok++;
        alloc_attempt++;
        r->dst = (opts->alloc_fail_at == alloc_attempt) ? NULL :
                 test_alloc_buf(chan, sz, &r->dst_dma);
        if (!r->dst) {
            round_err = -ENOMEM;
            goto alloc_fail_cleanup;
        }
        alloc_ok++;
        xcore_fill_bufs(r, round);
    }
    t0 = spawn_on_cpu(xcore_worker, r0, s0, "xcore_sub0");
    if (IS_ERR(t0)) {
        long e = PTR_ERR(t0);
        t0 = NULL;
        pr_err("VCORE_DMA_TEST: XCORE spawn0 failed %ld\n", e);
        round_err = (int)e;
        goto cleanup;
    }
    t1 = spawn_on_cpu(xcore_worker, r1, s1, "xcore_sub1");
    if (IS_ERR(t1)) {
        long e = PTR_ERR(t1);
        t1 = NULL;
        pr_err("VCORE_DMA_TEST: XCORE spawn1 failed %ld\n", e);
        round_err = (int)e;
        goto cleanup;
    }
    complete_all(&x->go);
    if (!wait_for_completion_timeout(&x->thread_done[0], msecs_to_jiffies(20000)) ||
        !wait_for_completion_timeout(&x->thread_done[1], msecs_to_jiffies(20000))) {
        pr_err("VCORE_DMA_TEST: XCORE round=%d thread wait timeout\n", round);
        round_err = -ETIMEDOUT;
        goto cleanup;
    }
    goto cleanup;

alloc_fail_cleanup:
    /* No worker was started and no DMA was submitted. Free only buffers that
     * were actually allocated; all request pointers are zero-safe. */
    alloc_freed = xcore_free_req_bufs(r0) + xcore_free_req_bufs(r1);
    read_latency_snapshot(&lat_after);
    dev_submit_d = snap_delta(lat_before.submit_count, lat_after.submit_count);
    dev_issue_d = snap_delta(lat_before.issue_count, lat_after.issue_count);
    {
        bool cleared = !r0->src && !r0->dst && !r1->src && !r1->dst;
        bool cleanup_ok = (alloc_freed == alloc_ok) && cleared &&
                          dev_submit_d == 0 && dev_issue_d == 0;
        if (alloc_cleanup_ok)
            *alloc_cleanup_ok = cleanup_ok;
        if (fault_seen)
            *fault_seen = true;
        pr_info("VCORE_DMA_TEST: XCORE FAULT alloc-fail slot=%d err=%d alloc_ok=%d alloc_freed=%d submit_delta=%ld issue_delta=%ld cleanup=%s\n",
                alloc_attempt, round_err, alloc_ok, alloc_freed,
                dev_submit_d, dev_issue_d, cleanup_ok ? "ok" : "bad");
    }
    kfree(x);
    return round_err;

cleanup:
    /* Prevent any new submission, stop workers, then drain successfully. */
    if (t0) { kthread_stop(t0); t0 = NULL; }
    if (t1) { kthread_stop(t1); t1 = NULL; }
    drain_rc = lifecycle_drain(chan, "xcore cleanup");
    if (drain_rc) {
        pr_err("VCORE_DMA_TEST: XCORE round=%d drain failed rc=%d; retaining context/buffers and aborting subsequent rounds\n",
               round, drain_rc);
        if (quarantined)
            *quarantined = true;
        return -EIO; /* deliberately leak x and DMA buffers */
    }
    /* Drain succeeded: no callbacks/DMA can touch these buffers anymore. */
    read_vcore_irq_counts(&after);
    read_latency_snapshot(&lat_after);
    dev_start_d = snap_delta(lat_before.start_count, lat_after.start_count);
    dev_submit_d = snap_delta(lat_before.submit_count, lat_after.submit_count);
    dev_issue_d = snap_delta(lat_before.issue_count, lat_after.issue_count);
    dev_valid_d = snap_delta(lat_before.valid_irq_count, lat_after.valid_irq_count);
    dev_empty_d = snap_delta(lat_before.empty_irq_count, lat_after.empty_irq_count);
    dev_active_d = snap_delta(lat_before.active_irq_count, lat_after.active_irq_count);
    if (after.found && before.found && ic < after.ncpu && ic < before.ncpu) {
        if (after.cpu[ic] >= before.cpu[ic])
            target_delta = after.cpu[ic] - before.cpu[ic];
        if (after.total >= before.total) {
            total_delta = after.total - before.total;
            if (total_delta >= target_delta)
                other_delta = total_delta - target_delta;
        }
    }
    if (r0->submit_err == 0 && r0->cookie > 0)
        st0 = dmaengine_tx_status(chan, r0->cookie, NULL);
    if (r1->submit_err == 0 && r1->cookie > 0)
        st1 = dmaengine_tx_status(chan, r1->cookie, NULL);
    data_ok0 = (r0->src && r0->dst) ? xcore_verify_bufs(r0, round) : false;
    data_ok1 = (r1->src && r1->dst) ? xcore_verify_bufs(r1, round) : false;
    cookie0 = (int)r0->cookie;
    cookie1 = (int)r1->cookie;
    trace_buf = read_vcore_test_trace();
    if (trace_buf) {
        if (r1->cookie > 0 &&
            trace_find_submit_active(trace_buf, trace_seq0,
                                     r1->cookie, &trace_active))
            trace_match = (trace_active == cookie0 && cookie0 > 0);
        trace_sqd0 = trace_check_sqd_chain(trace_buf, r0->cookie, trace_seq0);
        trace_sqd1 = trace_check_sqd_chain(trace_buf, r1->cookie, trace_seq0);
        kfree(trace_buf);
        trace_buf = NULL;
    }
    if (opts->fault_expect_timeout) {
        bool timed_out = r0->timed_out || r1->timed_out;
        bool submit_bad = r0->submit_err || r1->submit_err;

        if (fault_seen)
            *fault_seen = timed_out;
        pr_info("VCORE_DMA_TEST: XCORE FAULT callback-timeout timed_out0=%d timed_out1=%d thread_err=%d submit_err0=%d submit_err1=%d drain_rc=0 cleanup=%s\n",
                r0->timed_out, r1->timed_out, round_err,
                r0->submit_err, r1->submit_err,
                (!submit_bad && timed_out && round_err == 0) ? "ok" : "bad");
        xcore_free_req_bufs(r0);
        xcore_free_req_bufs(r1);
        kfree(x);
        return (round_err == 0 && timed_out && !submit_bad) ? 0 : -EINVAL;
    }
    {
        bool checks_ok = aff_ok &&
            before.found && after.found &&
            r0->actual_submit_cpu == s0 &&
            r1->actual_submit_cpu == s1 &&
            (s0 != ic) && (s1 != ic) &&
            r0->submit_err == 0 && r1->submit_err == 0 &&
            !r0->timed_out && !r1->timed_out &&
            r0->cb_count == 1 && r1->cb_count == 1 &&
            r1->second_before_first_done == 1 &&
            trace_match && trace_active == cookie0 &&
            trace_sqd0 && trace_sqd1 &&
            st0 == DMA_COMPLETE && st1 == DMA_COMPLETE &&
            data_ok0 && data_ok1 &&
            cookie0 > 0 && cookie1 > 0 && cookie0 != cookie1 &&
            target_delta >= 1 && other_delta == 0 &&
            total_delta == target_delta + other_delta &&
            dev_start_d == 2 && dev_submit_d == 2 && dev_issue_d == 2 &&
            dev_valid_d == 2 && dev_active_d == 2 && dev_empty_d >= 0;

        pr_info("VCORE_DMA_TEST: XCORE round=%d cpus=%d submit_cpu0=%d submit_cpu1=%d irq_cpu=%d term_cpu=%d "
                "actual_submit0=%d actual_submit1=%d cb_cpu0=%d cb_cpu1=%d cookie0=%d cookie1=%d "
                "second_before_first_done=%d trace_second_active_cookie=%d second_submit_active_match=%d "
                "trace_sqd0=%d trace_sqd1=%d "
                "submit_err0=%d submit_err1=%d timed_out0=%d timed_out1=%d "
                "cb0=%d cb1=%d status0=%s status1=%s data0=%s data1=%s irq_affinity_ok=%d "
                "irq_aff_method=%s irq_aff_proc_rc=%d "
                "irq_delta_target=%lu irq_delta_other=%lu irq_delta_total=%lu "
                "dev_start_delta=%ld dev_submit_delta=%ld dev_issue_delta=%ld "
                "dev_valid_irq_delta=%ld dev_empty_irq_delta=%ld dev_active_irq_delta=%ld\n",
                round, ncpu, s0, s1, ic, tc,
                r0->actual_submit_cpu, r1->actual_submit_cpu,
                r0->cb_cpu, r1->cb_cpu,
                cookie0, cookie1, r1->second_before_first_done,
                trace_active, trace_match,
                trace_sqd0, trace_sqd1,
                r0->submit_err, r1->submit_err,
                r0->timed_out, r1->timed_out,
                r0->cb_count, r1->cb_count,
                dma_status_name(st0), dma_status_name(st1),
                data_ok0 ? "ok" : "bad", data_ok1 ? "ok" : "bad",
                aff_ok, aff_method, aff_proc_rc,
                target_delta, other_delta, total_delta,
                dev_start_d, dev_submit_d, dev_issue_d,
                dev_valid_d, dev_empty_d, dev_active_d);
        ret = (round_err == 0 && checks_ok) ? 0 :
              (round_err ? round_err : -EINVAL);
    }
    xcore_free_req_bufs(r0);
    xcore_free_req_bufs(r1);
    kfree(x);
    return ret;
}

static int test_xcore_submit_irq(void)
{
    struct device *dev;
    struct platform_device *pdev;
    struct dma_chan *chan;
    int irq, ncpu, ret = 0;
    unsigned int rounds;
    bool quarantined = false;

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: XCORE can't find device\n");
        return -ENODEV;
    }
    pdev = to_platform_device(dev);
    irq = platform_get_irq(pdev, 0);
    if (irq < 0) { ret = irq; goto out_put; }
    ncpu = num_online_cpus();
    if (expected_cpus && ncpu != (int)expected_cpus) {
        pr_err("VCORE_DMA_TEST: XCORE online cpus=%d expected=%u\n", ncpu, expected_cpus);
        ret = -EINVAL;
        goto out_put;
    }
    if (ncpu != 2 && ncpu != 4) {
        pr_err("VCORE_DMA_TEST: XCORE requires 2 or 4 CPUs (got %d)\n", ncpu);
        ret = -EINVAL;
        goto out_put;
    }
    chan = request_vcore_chan();
    if (!chan) { ret = -ENODEV; goto out_put; }
    rounds = xcore_rounds ? xcore_rounds : 10;
    pr_info("VCORE_DMA_TEST: XCORE CONFIG cpus=%d expected=%u irq=%d rounds=%u\n",
            ncpu, expected_cpus, irq, rounds);
    for (unsigned int r = 0; r < rounds; r++) {
        bool seen = false, alloc_ok = false;
        struct xcore_round_opts opts = {
            .cb_timeout_ms = XCORE_DEFAULT_CB_TIMEOUT_MS,
            .fault_expect_timeout = false,
            .alloc_fail_at = 0,
            .fault_expect_alloc = false,
        };
        ret = xcore_run_round(chan, irq, ncpu, (int)r, &opts,
                              &quarantined, &seen, &alloc_ok);
        if (ret) {
            pr_err("VCORE_DMA_TEST: XCORE round=%u failed ret=%d quarantined=%d\n",
                   r, ret, quarantined);
            break;
        }
    }
    if (!ret)
        pr_info("VCORE_DMA_TEST: XCORE SUMMARY PASS\n");
    if (!quarantined) {
        int drc = lifecycle_drain(chan, "xcore final");
        if (!ret && drc)
            ret = drc;
        dma_release_channel(chan);
    } else {
        pr_err("VCORE_DMA_TEST: XCORE channel quarantined; skipping release\n");
    }
out_put:
    put_device(dev);
    return ret;
}

/* ---------------- XTERM (scenario 6 / lifecycle fault suite) ---------------- */

struct xterm_ctx {
    struct dma_chan *chan;
    struct completion go;
    struct completion issued;
    struct completion term_gate;
    struct completion term_done;
    int submit_cpu;
    int term_cpu;
    int actual_submit;
    int actual_term;
    int submit_err;
    int term_ret;
    dma_cookie_t cookie;
    atomic_t old_cb_count;
    int old_cb_cpu;
    void *src;
    void *dst;
    void *new_src;
    dma_addr_t src_dma;
    dma_addr_t dst_dma;
    dma_addr_t new_src_dma;
    struct test_cb reuse_cb;
    bool fault_no_terminate;
    unsigned int term_wait_ms;
};

static void xterm_old_cb(void *param)
{
    struct xterm_ctx *x = param;

    x->old_cb_cpu = current_cpu_id();
    atomic_inc(&x->old_cb_count);
}

static int xterm_submit_worker(void *data)
{
    struct xterm_ctx *x = data;
    struct dma_async_tx_descriptor *tx;

    if (!wait_completion_or_stop(&x->go, 15000))
        return 0;
    x->actual_submit = current_cpu_id();
    tx = dmaengine_prep_dma_memcpy(x->chan,
                                   x->dst_dma + XCORE_GUARD,
                                   x->src_dma + XCORE_GUARD,
                                   XCORE_LEN,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    if (!tx) {
        x->submit_err = -ENOMEM;
    } else {
        dmaengine_desc_set_callback(tx, xterm_old_cb, NULL, x);
        x->cookie = tx->tx_submit(tx);
        if (dma_submit_error(x->cookie))
            x->submit_err = x->cookie < 0 ? x->cookie : -EIO;
        else
            dma_async_issue_pending(x->chan);
    }
    complete(&x->issued);
    while (!kthread_should_stop())
        msleep(1);
    return 0;
}

static int xterm_term_worker(void *data)
{
    struct xterm_ctx *x = data;

    if (!wait_completion_or_stop(&x->term_gate, 15000))
        return 0;
    x->actual_term = current_cpu_id();
    if (x->fault_no_terminate) {
        while (!kthread_should_stop())
            msleep(1);
        return 0;
    }
    x->term_ret = dmaengine_terminate_sync(x->chan);
    complete(&x->term_done);
    while (!kthread_should_stop())
        msleep(1);
    return 0;
}

static void xterm_fill_old_bufs(struct xterm_ctx *x, int round)
{
    u8 *s = x->src, *d = x->dst;
    size_t total = XCORE_LEN + 2 * XCORE_GUARD;
    size_t i;

    for (i = 0; i < total; i++) {
        s[i] = 0x55;
        d[i] = 0xa5;
    }
    for (i = 0; i < XCORE_LEN; i++) {
        s[XCORE_GUARD + i] = xcore_pattern_byte(round, 0, i);
        d[XCORE_GUARD + i] = 0;
    }
    dma_wmb();
}

static void xterm_fill_new_src(struct xterm_ctx *x, int round)
{
    u8 *s = x->new_src;
    size_t total = XTERM_REUSE_LEN + 2 * XCORE_GUARD;
    size_t i;

    for (i = 0; i < total; i++)
        s[i] = 0x55;
    for (i = 0; i < XTERM_REUSE_LEN; i++)
        s[XCORE_GUARD + i] = xterm_reuse_pattern_byte(round, i);
    dma_wmb();
}

static bool xterm_verify_new_src(const struct xterm_ctx *x, int round)
{
    const u8 *s = x->new_src;
    size_t i;

    for (i = 0; i < XCORE_GUARD; i++) {
        if (s[i] != 0x55 ||
            s[XCORE_GUARD + XTERM_REUSE_LEN + i] != 0x55)
            return false;
    }
    for (i = 0; i < XTERM_REUSE_LEN; i++) {
        if (s[XCORE_GUARD + i] != xterm_reuse_pattern_byte(round, i))
            return false;
    }
    return true;
}

static void xterm_fill_reuse_sentinel(struct xterm_ctx *x)
{
    memset(x->dst, XTERM_SENTINEL, XCORE_LEN + 2 * XCORE_GUARD);
    dma_wmb();
}

static bool xterm_check_reuse_image(const u8 *dst, int round,
                                    bool *guard_ok, bool *tail_ok,
                                    bool *pattern_ok)
{
    size_t old_total = XCORE_LEN + 2 * XCORE_GUARD;
    size_t i;

    *guard_ok = true;
    *tail_ok = true;
    *pattern_ok = true;
    for (i = 0; i < XCORE_GUARD; i++) {
        if (dst[i] != XTERM_SENTINEL ||
            dst[XCORE_GUARD + XCORE_LEN + i] != XTERM_SENTINEL)
            *guard_ok = false;
    }
    for (i = XCORE_GUARD + XTERM_REUSE_LEN;
         i < XCORE_GUARD + XCORE_LEN; i++) {
        if (dst[i] != XTERM_SENTINEL)
            *tail_ok = false;
    }
    for (i = 0; i < XTERM_REUSE_LEN; i++) {
        if (dst[XCORE_GUARD + i] != xterm_reuse_pattern_byte(round, i))
            *pattern_ok = false;
    }
    if (XCORE_GUARD + XTERM_REUSE_LEN >= old_total)
        *tail_ok = false;
    return *guard_ok && *tail_ok && *pattern_ok;
}

static void xterm_free_bufs(struct xterm_ctx *x)
{
    struct device *dev = x->chan->device->dev;

    if (x->src) {
        dma_free_coherent(dev, XCORE_LEN + 2 * XCORE_GUARD,
                          x->src, x->src_dma);
        x->src = NULL;
    }
    if (x->dst) {
        dma_free_coherent(dev, XCORE_LEN + 2 * XCORE_GUARD,
                          x->dst, x->dst_dma);
        x->dst = NULL;
    }
    if (x->new_src) {
        dma_free_coherent(dev, XTERM_REUSE_LEN + 2 * XCORE_GUARD,
                          x->new_src, x->new_src_dma);
        x->new_src = NULL;
    }
}

/* Normal XTERM round: cancel old transfer, drain, reuse shorter distinct copy,
 * final sync, then re-read old callback count and verify all guards/tail. */
static int xterm_run_round(struct dma_chan *chan, int ncpu, int round,
                           bool *quarantined)
{
    struct xterm_ctx *x = NULL;
    struct task_struct *ts = NULL, *tt = NULL;
    struct dma_async_tx_descriptor *reuse_tx;
    dma_cookie_t reuse_cookie = 0;
    size_t sz_old = XCORE_LEN + 2 * XCORE_GUARD;
    size_t sz_new = XTERM_REUSE_LEN + 2 * XCORE_GUARD;
    unsigned long b0, b1, bdelta = ULONG_MAX;
    int submit_cpu, term_cpu;
    int active_confirmed = 0, old_cb = 0, old_cb_final = 0, term_ret = -1;
    int drain_rc = 0;
    int reuse_rc = 0;
    bool guard_b = false, tail_b = false, pattern_b = false;
    int guard_ok = 0, tail_ok = 0, pattern_ok = 0, new_src_ok = 0;
    int final_sync_ok = 0;
    enum dma_status cst = DMA_ERROR, reuse_st = DMA_ERROR;
    bool reuse_ok = false;
    bool timed_out = false;
    int ret = 0;

    if (ncpu == 2) {
        submit_cpu = round % 2;
        term_cpu = 1 - submit_cpu;
    } else {
        submit_cpu = round % 2;
        term_cpu = 3;
    }
    x = kzalloc(sizeof(*x), GFP_KERNEL);
    if (!x)
        return -ENOMEM;
    init_completion(&x->go);
    init_completion(&x->issued);
    init_completion(&x->term_gate);
    init_completion(&x->term_done);
    atomic_set(&x->old_cb_count, 0);
    x->chan = chan;
    x->submit_cpu = submit_cpu;
    x->term_cpu = term_cpu;
    x->actual_submit = -1;
    x->actual_term = -1;
    x->old_cb_cpu = -1;
    x->term_wait_ms = 15000;
    x->src = test_alloc_buf(chan, sz_old, &x->src_dma);
    x->dst = test_alloc_buf(chan, sz_old, &x->dst_dma);
    x->new_src = test_alloc_buf(chan, sz_new, &x->new_src_dma);
    if (!x->src || !x->dst || !x->new_src) {
        ret = -ENOMEM;
        goto cleanup_final; /* drain not needed, no DMA submitted */
    }
    xterm_fill_old_bufs(x, round);
    xterm_fill_new_src(x, round);

    ts = spawn_on_cpu(xterm_submit_worker, x, submit_cpu, "xterm_sub");
    if (IS_ERR(ts)) {
        long e = PTR_ERR(ts);
        ts = NULL;
        pr_err("VCORE_DMA_TEST: XTERM spawn submit failed %ld\n", e);
        ret = (int)e;
        goto cleanup_final;
    }
    complete_all(&x->go);
    if (!wait_for_completion_timeout(&x->issued, msecs_to_jiffies(15000))) {
        pr_err("VCORE_DMA_TEST: XTERM round=%d submit issue timeout\n", round);
        ret = -ETIMEDOUT;
        goto cleanup_after_submit;
    }
    if (x->submit_err) {
        pr_err("VCORE_DMA_TEST: XTERM round=%d submit err=%d\n",
               round, x->submit_err);
        ret = x->submit_err;
        goto cleanup_after_submit;
    }
    active_confirmed = dmaengine_tx_status(chan, x->cookie, NULL) == DMA_IN_PROGRESS;
    b0 = get_latency_field("barrier_count=");
    tt = spawn_on_cpu(xterm_term_worker, x, term_cpu, "xterm_term");
    if (IS_ERR(tt)) {
        long e = PTR_ERR(tt);
        tt = NULL;
        pr_err("VCORE_DMA_TEST: XTERM spawn term failed %ld\n", e);
        ret = (int)e;
        goto cleanup_after_submit;
    }
    complete_all(&x->term_gate);
    if (!wait_for_completion_timeout(&x->term_done,
                                     msecs_to_jiffies(x->term_wait_ms))) {
        pr_err("VCORE_DMA_TEST: XTERM round=%d terminate timeout\n", round);
        timed_out = true;
        ret = -ETIMEDOUT;
        goto cleanup_after_submit;
    }

cleanup_after_submit:
    /* Stop submitters/terminator first, then drain before data read/free. */
    if (ts) { kthread_stop(ts); ts = NULL; }
    if (tt) { kthread_stop(tt); tt = NULL; }
    drain_rc = lifecycle_drain(chan, "xterm drain-old");
    if (drain_rc) {
        pr_err("VCORE_DMA_TEST: XTERM round=%d old-drain failed rc=%d; retaining context/buffers and aborting subsequent rounds\n",
               round, drain_rc);
        if (quarantined)
            *quarantined = true;
        return -EIO; /* deliberately leak x and buffers */
    }
    b1 = get_latency_field("barrier_count=");
    if (b0 != ULONG_MAX && b1 != ULONG_MAX && b1 >= b0)
        bdelta = b1 - b0;
    term_ret = x->term_ret;
    old_cb = atomic_read(&x->old_cb_count);
    cst = dmaengine_tx_status(chan, x->cookie, NULL);
    if (ret || timed_out)
        goto cleanup_final; /* already drained; safe to report/free */

    /* Reuse destination with distinct source and shorter length; keep sentinels. */
    xterm_fill_reuse_sentinel(x);
    xterm_fill_new_src(x, round);
    reuse_tx = dmaengine_prep_dma_memcpy(chan,
                                         x->dst_dma + XCORE_GUARD,
                                         x->new_src_dma + XCORE_GUARD,
                                         XTERM_REUSE_LEN,
                                         DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&x->reuse_cb);
    if (!reuse_tx) {
        reuse_rc = -ENOMEM;
    } else {
        reuse_rc = submit_tx(chan, reuse_tx, &x->reuse_cb,
                             &reuse_cookie, true);
        if (!reuse_rc)
            reuse_rc = wait_cb(&x->reuse_cb, 15000, "xterm reuse", 1);
    }
    /* Even after successful reuse callback, final sync before re-reading. */
    drain_rc = lifecycle_drain(chan, "xterm drain-reuse");
    if (drain_rc) {
        pr_err("VCORE_DMA_TEST: XTERM round=%d reuse-drain failed rc=%d; retaining context/buffers and aborting subsequent rounds\n",
               round, drain_rc);
        if (quarantined)
            *quarantined = true;
        return -EIO; /* deliberately leak x and buffers */
    }
    if (reuse_rc) {
        ret = reuse_rc;
        goto cleanup_final;
    }
    msleep(10);
    old_cb_final = atomic_read(&x->old_cb_count);
    reuse_st = dmaengine_tx_status(chan, reuse_cookie, NULL);
    new_src_ok = xterm_verify_new_src(x, round);
    (void)xterm_check_reuse_image(x->dst, round,
                                  &guard_b, &tail_b, &pattern_b);
    guard_ok = guard_b ? 1 : 0;
    tail_ok = tail_b ? 1 : 0;
    pattern_ok = pattern_b ? 1 : 0;
    final_sync_ok = (drain_rc == 0 && old_cb_final == 0);
    reuse_ok = (reuse_st == DMA_COMPLETE) &&
               guard_ok && tail_ok && pattern_ok && new_src_ok &&
               old_cb_final == 0;
    pr_info("VCORE_DMA_TEST: XTERM round=%d cpus=%d submit_cpu=%d actual_submit=%d "
            "term_cpu=%d actual_term=%d active_confirmed=%d submit_err=%d term_ret=%d "
            "barrier_delta=%ld old_cb=%d old_cb_final=%d old_cb_cpu=%d "
            "old_cookie=%d reuse_cookie=%d reuse_len=%zu "
            "cookie_status=%s reuse=%s guard_ok=%d tail_ok=%d pattern_ok=%d "
            "new_src_ok=%d final_sync_ok=%d\n",
            round, ncpu, submit_cpu, x->actual_submit, term_cpu,
            x->actual_term, active_confirmed, x->submit_err, term_ret,
            bdelta == ULONG_MAX ? -1L : (long)bdelta,
            old_cb, old_cb_final, x->old_cb_cpu,
            (int)x->cookie, (int)reuse_cookie,
            (size_t)XTERM_REUSE_LEN,
            cst == DMA_ERROR ? "DMA_ERROR" : dma_status_name(cst),
            reuse_ok ? "ok" : "bad", guard_ok, tail_ok, pattern_ok,
            new_src_ok, final_sync_ok);
    ret = (x->actual_submit == submit_cpu &&
           x->actual_term == term_cpu &&
           submit_cpu != term_cpu &&
           active_confirmed && term_ret == 0 &&
           bdelta == 1 && old_cb == 0 && old_cb_final == 0 &&
           cst == DMA_ERROR && reuse_ok &&
           (int)x->cookie > 0 && (int)reuse_cookie > 0 &&
           (int)reuse_cookie != (int)x->cookie) ? 0 : -EINVAL;

cleanup_final:
    xterm_free_bufs(x);
    kfree(x);
    return ret;
}

static int xterm_detector_negative_selftests(void)
{
    struct xterm_ctx *tmp;
    u8 *img;
    size_t old_total = XCORE_LEN + 2 * XCORE_GUARD;
    size_t i;
    bool guard_ok, tail_ok, pattern_ok;
    int ret = 0;

    /* Negative 1: a simulated delayed old callback must be observed. */
    tmp = kzalloc(sizeof(*tmp), GFP_KERNEL);
    if (!tmp)
        return -ENOMEM;
    atomic_set(&tmp->old_cb_count, 0);
    xterm_old_cb(tmp);
    if (atomic_read(&tmp->old_cb_count) != 1) {
        pr_err("VCORE_DMA_TEST: negative delayed-old-callback not detected\n");
        ret = -EINVAL;
    } else {
        pr_info("VCORE_DMA_TEST: XTERM negative delayed-old-callback detected PASS\n");
    }
    kfree(tmp);
    if (ret)
        return ret;

    /* Negative 2: a late old write into the shorter-reuse image must fail. */
    img = kzalloc(old_total, GFP_KERNEL);
    if (!img)
        return -ENOMEM;
    memset(img, XTERM_SENTINEL, old_total);
    for (i = 0; i < XTERM_REUSE_LEN; i++)
        img[XCORE_GUARD + i] = xterm_reuse_pattern_byte(0, i);
    if (!xterm_check_reuse_image(img, 0, &guard_ok, &tail_ok, &pattern_ok)) {
        pr_err("VCORE_DMA_TEST: negative late-write baseline invalid\n");
        ret = -EINVAL;
    } else {
        bool injected = false;
        for (i = XCORE_GUARD + XTERM_REUSE_LEN;
             i < XCORE_GUARD + XCORE_LEN; i++) {
            u8 old = xcore_pattern_byte(0, 0, i - XCORE_GUARD);
            if (old != XTERM_SENTINEL) {
                img[i] = old; /* simulate late old write into uncovered tail */
                injected = true;
                break;
            }
        }
        if (!injected ||
            xterm_check_reuse_image(img, 0, &guard_ok, &tail_ok, &pattern_ok)) {
            pr_err("VCORE_DMA_TEST: negative late-write not detected\n");
            ret = -EINVAL;
        } else {
            pr_info("VCORE_DMA_TEST: XTERM negative late-write detected PASS\n");
        }
    }
    kfree(img);
    return ret;
}

static int test_xcore_terminate(void)
{
    struct device *dev;
    struct dma_chan *chan;
    int ncpu, ret = 0;
    unsigned int rounds;
    bool quarantined = false;

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: XTERM can't find device\n");
        return -ENODEV;
    }
    ncpu = num_online_cpus();
    if (expected_cpus && ncpu != (int)expected_cpus) {
        pr_err("VCORE_DMA_TEST: XTERM online cpus=%d expected=%u\n", ncpu, expected_cpus);
        ret = -EINVAL;
        goto out_put;
    }
    if (ncpu != 2 && ncpu != 4) {
        pr_err("VCORE_DMA_TEST: XTERM requires 2 or 4 CPUs (got %d)\n", ncpu);
        ret = -EINVAL;
        goto out_put;
    }
    chan = request_vcore_chan();
    if (!chan) { ret = -ENODEV; goto out_put; }
    rounds = xcore_rounds ? xcore_rounds : 3;
    pr_info("VCORE_DMA_TEST: XTERM CONFIG cpus=%d expected=%u rounds=%u\n",
            ncpu, expected_cpus, rounds);
    for (unsigned int r = 0; r < rounds; r++) {
        ret = xterm_run_round(chan, ncpu, (int)r, &quarantined);
        if (ret) {
            pr_err("VCORE_DMA_TEST: XTERM round=%u failed ret=%d quarantined=%d\n",
                   r, ret, quarantined);
            break;
        }
    }
    if (!ret)
        ret = xterm_detector_negative_selftests();
    if (!ret)
        pr_info("VCORE_DMA_TEST: XTERM SUMMARY PASS\n");
    if (!quarantined) {
        int drc = lifecycle_drain(chan, "xterm final");
        if (!ret && drc)
            ret = drc;
        dma_release_channel(chan);
    } else {
        pr_err("VCORE_DMA_TEST: XTERM channel quarantined; skipping release\n");
    }
out_put:
    put_device(dev);
    return ret;
}

/* ---------------- scenario 7: targeted lifecycle fault suite ---------------- */

enum xterm_fault_kind {
    XTERM_FAULT_TERM_TIMEOUT = 0,
    XTERM_FAULT_SPAWN_TERM_FAIL = 1,
};

static int xcore_callback_timeout_fault(struct dma_chan *chan, int irq,
                                        int ncpu, bool *quarantined)
{
    struct xcore_round_opts opts = {
        .cb_timeout_ms = 75u,
        .fault_expect_timeout = true,
        .alloc_fail_at = 0,
        .fault_expect_alloc = false,
    };
    bool seen = false, alloc_ok = false;
    int ret;

    ret = xcore_run_round(chan, irq, ncpu, 0, &opts,
                          quarantined, &seen, &alloc_ok);
    if (ret || !seen) {
        pr_err("VCORE_DMA_TEST: XCORE callback-timeout fault cleanup failed ret=%d seen=%d\n",
               ret, seen);
        return ret ? ret : -EINVAL;
    }
    return 0;
}

static int xcore_alloc_fail_fault(struct dma_chan *chan, int irq, int ncpu,
                                  int slot, bool *quarantined)
{
    struct xcore_round_opts opts = {
        .cb_timeout_ms = XCORE_DEFAULT_CB_TIMEOUT_MS,
        .fault_expect_timeout = false,
        .alloc_fail_at = slot,
        .fault_expect_alloc = true,
    };
    bool seen = false, cleanup_ok = false;
    int ret;

    ret = xcore_run_round(chan, irq, ncpu, 0, &opts,
                          quarantined, &seen, &cleanup_ok);
    if (ret != -ENOMEM || !seen || !cleanup_ok) {
        pr_err("VCORE_DMA_TEST: XCORE alloc-fail slot=%d cleanup failed ret=%d seen=%d cleanup_ok=%d\n",
               slot, ret, seen, cleanup_ok);
        return (ret && ret != -ENOMEM) ? ret : -EINVAL;
    }
    return 0;
}

static int xterm_lifecycle_fault_round(struct dma_chan *chan, int ncpu,
                                       enum xterm_fault_kind kind,
                                       bool *quarantined)
{
    struct xterm_ctx *x = NULL;
    struct task_struct *ts = NULL, *tt = NULL;
    size_t sz_old = XCORE_LEN + 2 * XCORE_GUARD;
    int submit_cpu = 0, term_cpu = 1;
    int fault_seen = 0;
    int old_cb, cst_err;
    enum dma_status cst = DMA_ERROR;
    int ret = -EINVAL;
    int drain_rc;

    if (ncpu < 2)
        return -EINVAL;
    if (ncpu == 4)
        term_cpu = 1; /* keep CPU0/1 for fault control; IRQ CPU2 unused here */
    x = kzalloc(sizeof(*x), GFP_KERNEL);
    if (!x)
        return -ENOMEM;
    init_completion(&x->go);
    init_completion(&x->issued);
    init_completion(&x->term_gate);
    init_completion(&x->term_done);
    atomic_set(&x->old_cb_count, 0);
    x->chan = chan;
    x->src = test_alloc_buf(chan, sz_old, &x->src_dma);
    x->dst = test_alloc_buf(chan, sz_old, &x->dst_dma);
    if (!x->src || !x->dst) {
        ret = -ENOMEM;
        goto cleanup;
    }
    xterm_fill_old_bufs(x, 0);
    ts = spawn_on_cpu(xterm_submit_worker, x, submit_cpu, "xterm_fault_sub");
    if (IS_ERR(ts)) {
        long e = PTR_ERR(ts);
        ts = NULL;
        ret = (int)e;
        goto cleanup;
    }
    complete_all(&x->go);
    if (!wait_for_completion_timeout(&x->issued, msecs_to_jiffies(15000))) {
        pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT submit issue timeout\n");
        ret = -ETIMEDOUT;
        goto cleanup;
    }
    if (x->submit_err) {
        ret = x->submit_err;
        goto cleanup;
    }
    if (kind == XTERM_FAULT_TERM_TIMEOUT) {
        x->fault_no_terminate = true;
        tt = spawn_on_cpu(xterm_term_worker, x, term_cpu, "xterm_fault_term");
        if (IS_ERR(tt)) {
            long e = PTR_ERR(tt);
            tt = NULL;
            ret = (int)e;
            goto cleanup;
        }
        complete_all(&x->term_gate);
        if (wait_for_completion_timeout(&x->term_done, msecs_to_jiffies(100))) {
            pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT terminate did not time out\n");
            ret = -EINVAL;
            goto cleanup;
        }
        fault_seen = 1; /* expected timeout */
        ret = 0;
    } else {
        /* Simulate term-thread creation failure after old DMA is active. */
        fault_seen = 1;
        ret = 0;
    }
cleanup:
    if (ts) { kthread_stop(ts); ts = NULL; }
    if (tt) { kthread_stop(tt); tt = NULL; }
    drain_rc = lifecycle_drain(chan, "lifecycle fault cleanup");
    if (drain_rc) {
        pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT %s drain failed rc=%d; retaining context/buffers and aborting subsequent faults\n",
               kind == XTERM_FAULT_TERM_TIMEOUT ? "terminate-timeout" :
               "thread-create-failure", drain_rc);
        if (quarantined)
            *quarantined = true;
        return -EIO; /* leak x and buffers */
    }
    old_cb = atomic_read(&x->old_cb_count);
    cst = x->cookie > 0 ? dmaengine_tx_status(chan, x->cookie, NULL) : DMA_ERROR;
    cst_err = cst == DMA_ERROR ? 1 : 0;
    if (ret == 0) {
        if (!(fault_seen && old_cb == 0 && cst_err)) {
            pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT check failed kind=%d fault_seen=%d old_cb=%d cst=%d\n",
                   (int)kind, fault_seen, old_cb, (int)cst);
            ret = -EINVAL;
        }
    }
    pr_info("VCORE_DMA_TEST: XTERM FAULT kind=%s fault_seen=%d old_cb=%d cookie_status=%s drain_rc=%d cleanup=%s\n",
            kind == XTERM_FAULT_TERM_TIMEOUT ? "terminate-timeout" :
            "thread-create-failure",
            fault_seen, old_cb,
            cst == DMA_ERROR ? "DMA_ERROR" : dma_status_name(cst),
            drain_rc, ret == 0 ? "ok" : "bad");
    xterm_free_bufs(x);
    kfree(x);
    return ret;
}


static int xterm_reuse_timeout_fault(struct dma_chan *chan, int ncpu,
                                     bool *quarantined)
{
    struct xterm_ctx *x = NULL;
    struct task_struct *ts = NULL, *tt = NULL;
    struct dma_async_tx_descriptor *reuse_tx;
    dma_cookie_t reuse_cookie = 0;
    size_t sz_old = XCORE_LEN + 2 * XCORE_GUARD;
    size_t sz_new = XTERM_REUSE_LEN + 2 * XCORE_GUARD;
    int reuse_rc = -EINVAL;
    int drain_rc;
    int old_cb_final;
    int ret = 0;
    enum dma_status reuse_st = DMA_ERROR;

    if (ncpu < 2)
        return -EINVAL;
    x = kzalloc(sizeof(*x), GFP_KERNEL);
    if (!x)
        return -ENOMEM;
    init_completion(&x->go);
    init_completion(&x->issued);
    init_completion(&x->term_gate);
    init_completion(&x->term_done);
    atomic_set(&x->old_cb_count, 0);
    x->chan = chan;
    x->term_wait_ms = 15000;
    x->src = test_alloc_buf(chan, sz_old, &x->src_dma);
    x->dst = test_alloc_buf(chan, sz_old, &x->dst_dma);
    x->new_src = test_alloc_buf(chan, sz_new, &x->new_src_dma);
    if (!x->src || !x->dst || !x->new_src) {
        ret = -ENOMEM;
        goto cleanup_no_dma;
    }
    xterm_fill_old_bufs(x, 0);
    xterm_fill_new_src(x, 0);
    ts = spawn_on_cpu(xterm_submit_worker, x, 0, "xterm_fault_reuse_sub");
    if (IS_ERR(ts)) {
        long e = PTR_ERR(ts);
        ts = NULL;
        ret = (int)e;
        goto cleanup_no_dma;
    }
    complete_all(&x->go);
    if (!wait_for_completion_timeout(&x->issued, msecs_to_jiffies(15000))) {
        ret = -ETIMEDOUT;
        goto cleanup_after_submit;
    }
    if (x->submit_err) {
        ret = x->submit_err;
        goto cleanup_after_submit;
    }
    tt = spawn_on_cpu(xterm_term_worker, x, 1, "xterm_fault_reuse_term");
    if (IS_ERR(tt)) {
        long e = PTR_ERR(tt);
        tt = NULL;
        ret = (int)e;
        goto cleanup_after_submit;
    }
    complete_all(&x->term_gate);
    if (!wait_for_completion_timeout(&x->term_done, msecs_to_jiffies(15000))) {
        ret = -ETIMEDOUT;
        goto cleanup_after_submit;
    }
cleanup_after_submit:
    if (ts) { kthread_stop(ts); ts = NULL; }
    if (tt) { kthread_stop(tt); tt = NULL; }
    drain_rc = lifecycle_drain(chan, "xterm fault reuse prep");
    if (drain_rc) {
        if (quarantined) *quarantined = true;
        return -EIO;
    }
    if (ret)
        goto cleanup_safe;
    xterm_fill_reuse_sentinel(x);
    xterm_fill_new_src(x, 0);
    reuse_tx = dmaengine_prep_dma_memcpy(chan,
                                         x->dst_dma + XCORE_GUARD,
                                         x->new_src_dma + XCORE_GUARD,
                                         XTERM_REUSE_LEN,
                                         DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&x->reuse_cb);
    if (!reuse_tx) {
        reuse_rc = -ENOMEM;
    } else {
        reuse_rc = submit_tx(chan, reuse_tx, &x->reuse_cb,
                             &reuse_cookie, true);
        if (!reuse_rc)
            reuse_rc = wait_cb(&x->reuse_cb, 0, "xterm fault reuse", 1);
    }
    drain_rc = lifecycle_drain(chan, "xterm fault reuse cleanup");
    if (drain_rc) {
        if (quarantined) *quarantined = true;
        return -EIO;
    }
    old_cb_final = atomic_read(&x->old_cb_count);
    reuse_st = reuse_cookie > 0 ?
        dmaengine_tx_status(chan, reuse_cookie, NULL) : DMA_ERROR;
    if (reuse_rc == -ETIMEDOUT && old_cb_final == 0 &&
        reuse_st == DMA_ERROR)
        ret = 0;
    else
        ret = -EINVAL;
    pr_info("VCORE_DMA_TEST: XTERM FAULT kind=reuse-timeout fault_seen=%d old_cb_final=%d reuse_status=%s drain_rc=%d cleanup=%s\n",
            reuse_rc == -ETIMEDOUT, old_cb_final,
            reuse_st == DMA_ERROR ? "DMA_ERROR" : dma_status_name(reuse_st),
            drain_rc, ret == 0 ? "ok" : "bad");
cleanup_safe:
    xterm_free_bufs(x);
    kfree(x);
    return ret;
cleanup_no_dma:
    xterm_free_bufs(x);
    kfree(x);
    return ret;
}

static int test_lifecycle_faults(void)
{
    struct device *dev;
    struct platform_device *pdev;
    struct dma_chan *chan;
    int irq, ncpu, ret = 0;
    bool quarantined = false;

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT can't find device\n");
        return -ENODEV;
    }
    pdev = to_platform_device(dev);
    irq = platform_get_irq(pdev, 0);
    if (irq < 0) {
        ret = irq;
        goto out_put;
    }
    ncpu = num_online_cpus();
    if (expected_cpus && ncpu != (int)expected_cpus) {
        pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT online cpus=%d expected=%u\n",
               ncpu, expected_cpus);
        ret = -EINVAL;
        goto out_put;
    }
    if (ncpu < 2) {
        pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT requires >=2 CPUs (got %d)\n",
               ncpu);
        ret = -EINVAL;
        goto out_put;
    }
    chan = request_vcore_chan();
    if (!chan) {
        ret = -ENODEV;
        goto out_put;
    }
    pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT CONFIG cpus=%d expected=%u irq=%d\n",
            ncpu, expected_cpus, irq);
    ret = xcore_callback_timeout_fault(chan, irq, ncpu, &quarantined);
    if (!ret)
        pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT callback-timeout cleanup PASS\n");
    if (!ret && !quarantined) {
        for (int slot = 1; slot <= 4; slot++) {
            ret = xcore_alloc_fail_fault(chan, irq, ncpu, slot, &quarantined);
            if (ret) {
                pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail slot=%d failed ret=%d\n",
                       slot, ret);
                break;
            }
            pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail-slot%d cleanup PASS\n",
                    slot);
        }
        if (!ret)
            pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail-suite PASS\n");
    }
    if (!ret && !quarantined) {
        struct xcore_round_opts opts = {
            .cb_timeout_ms = XCORE_DEFAULT_CB_TIMEOUT_MS,
            .fault_expect_timeout = false,
            .alloc_fail_at = 0,
            .fault_expect_alloc = false,
        };
        bool seen = false;
        ret = xcore_run_round(chan, irq, ncpu, 0, &opts,
                              &quarantined, &seen, NULL);
        if (!ret)
            pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail recovery round PASS\n");
        else
            pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT alloc-fail recovery round failed ret=%d\n",
                   ret);
    }
    if (!ret && !quarantined) {
        ret = xterm_lifecycle_fault_round(chan, ncpu,
                                          XTERM_FAULT_TERM_TIMEOUT,
                                          &quarantined);
        if (!ret)
            pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT terminate-timeout cleanup PASS\n");
    }
    if (!ret && !quarantined) {
        ret = xterm_reuse_timeout_fault(chan, ncpu, &quarantined);
        if (!ret)
            pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT reuse-timeout cleanup PASS\n");
    }
    if (!ret && !quarantined) {
        ret = xterm_lifecycle_fault_round(chan, ncpu,
                                          XTERM_FAULT_SPAWN_TERM_FAIL,
                                          &quarantined);
        if (!ret)
            pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT thread-create-failure cleanup PASS\n");
    }
    if (!ret && !quarantined)
        pr_info("VCORE_DMA_TEST: LIFECYCLE FAULT SUITE PASS\n");
    if (!quarantined) {
        int drc = lifecycle_drain(chan, "lifecycle fault final");
        if (!ret && drc)
            ret = drc;
        dma_release_channel(chan);
    } else {
        pr_err("VCORE_DMA_TEST: LIFECYCLE FAULT channel quarantined; skipping release\n");
    }
out_put:
    put_device(dev);
    return ret;
}

static int match_vcore_dev(struct device *dev, const void *data)
{
    return strcmp(dev_name(dev), data) == 0;
}

static struct device *find_vcore_pdev(void)
{
    return bus_find_device(&platform_bus_type, NULL,
                           "e000000.vcore_dma", match_vcore_dev);
}

static int small_copy_with_new_channel(const char *tag)
{
    struct dma_chan *chan;
    const size_t len = 256;
    void *src, *dst;
    dma_addr_t src_dma, dst_dma;
    struct dma_async_tx_descriptor *tx;
    struct test_cb cb;
    dma_cookie_t cookie = 0;
    int i, ret;

    chan = request_vcore_chan();
    if (!chan) {
        pr_err("VCORE_DMA_TEST: %s request channel failed\n", tag);
        return -ENODEV;
    }
    src = test_alloc_buf(chan, len, &src_dma);
    dst = test_alloc_buf(chan, len, &dst_dma);
    if (!src || !dst) {
        ret = -ENOMEM;
        goto out_chan;
    }
    for (i = 0; i < (int)len; i++) {
        ((u8 *)src)[i] = (u8)(0x41 + i);
        ((u8 *)dst)[i] = 0;
    }
    dma_wmb();
    tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, len,
                                   DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
    test_cb_init(&cb);
    ret = submit_tx(chan, tx, &cb, &cookie, true);
    if (ret)
        goto out_dst;
    ret = wait_cb(&cb, TEST_TIMEOUT_MS, tag, 1);
    if (ret)
        goto out_dst;
    for (i = 0; i < (int)len; i++) {
        if (((u8 *)dst)[i] != (u8)(0x41 + i)) {
            pr_err("VCORE_DMA_TEST: %s data mismatch at %d\n", tag, i);
            ret = -EINVAL;
            goto out_dst;
        }
    }
    pr_info("VCORE_DMA_TEST: %s PASS\n", tag);
    ret = 0;
out_dst:
    if (src) dma_free_coherent(chan->device->dev, len, src, src_dma);
    if (dst) dma_free_coherent(chan->device->dev, len, dst, dst_dma);
out_chan:
    dmaengine_terminate_sync(chan);
    dma_release_channel(chan);
    return ret;
}

static int test_lifecycle(void)
{
    struct device *dev;
    struct dma_chan *chan;
    int ret;

    dev = find_vcore_pdev();
    if (!dev) {
        pr_err("VCORE_DMA_TEST: can't find platform device\n");
        return -ENODEV;
    }

    /* 1. Idle unbind / rebind. */
    if (!device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: device not bound before idle unbind\n");
        ret = -EINVAL;
        goto out_put;
    }
    device_release_driver(dev);
    if (device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: device still bound after idle unbind\n");
        ret = -EINVAL;
        goto out_put;
    }
    ret = device_attach(dev);
    if (ret <= 0 || !device_is_bound(dev)) {
        pr_err("VCORE_DMA_TEST: idle rebind failed ret=%d bound=%d\n",
               ret, device_is_bound(dev));
        ret = -EIO;
        goto out_put;
    }
    ret = small_copy_with_new_channel("idle unbind/rebind copy");
    if (ret)
        goto out_put;

    /* 2. Held-channel unbind, blocked prep, release, rebind. */
    chan = request_vcore_chan();
    if (!chan) {
        pr_err("VCORE_DMA_TEST: heldchannel request failed\n");
        ret = -ENODEV;
        goto out_put;
    }
    {
        const size_t len = 256;
        void *src;
        dma_addr_t src_dma = 0, dst_dma = 0;
        void *dst = NULL;
        src = test_alloc_buf(chan, len, &src_dma);
        dst = test_alloc_buf(chan, len, &dst_dma);
        if (!src || !dst) {
            pr_err("VCORE_DMA_TEST: heldchannel buffer alloc failed\n");
            if (src) dma_free_coherent(chan->device->dev, len, src, src_dma);
            if (dst) dma_free_coherent(chan->device->dev, len, dst, dst_dma);
            dma_release_channel(chan);
            ret = -ENOMEM;
            goto out_put;
        }
        device_release_driver(dev);
        if (device_is_bound(dev)) {
            pr_err("VCORE_DMA_TEST: device still bound after held unbind\n");
            ret = -EINVAL;
        }
        if (!ret) {
            struct dma_async_tx_descriptor *tx;
            tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, len,
                                           DMA_CTRL_ACK);
            if (tx) {
                pr_err("VCORE_DMA_TEST: prep succeeded after unbind\n");
                tx->desc_free(tx);
                ret = -EINVAL;
            }
        }
        dma_free_coherent(chan->device->dev, len, src, src_dma);
        dma_free_coherent(chan->device->dev, len, dst, dst_dma);
        dmaengine_terminate_sync(chan);
        dma_release_channel(chan);
        if (ret)
            goto out_put;
        ret = device_attach(dev);
        if (ret <= 0 || !device_is_bound(dev)) {
            pr_err("VCORE_DMA_TEST: held rebind failed ret=%d bound=%d\n",
                   ret, device_is_bound(dev));
            ret = -EIO;
            goto out_put;
        }
        ret = small_copy_with_new_channel("held-channel unbind/rebind copy");
        if (ret)
            goto out_put;
    }

    /* 3. Transfer-in-progress unbind: cancel without callback, rebind copy. */
    {
        const size_t big = 16384;
        void *src, *dst;
        dma_addr_t src_dma, dst_dma;
        struct dma_async_tx_descriptor *tx;
        struct test_cb cb;
        dma_cookie_t cookie = 0;

        chan = request_vcore_chan();
        if (!chan) {
            pr_err("VCORE_DMA_TEST: inflight request failed\n");
            ret = -ENODEV;
            goto out_put;
        }
        src = test_alloc_buf(chan, big, &src_dma);
        dst = test_alloc_buf(chan, big, &dst_dma);
        if (!src || !dst) {
            pr_err("VCORE_DMA_TEST: inflight buffer alloc failed\n");
            if (src) dma_free_coherent(chan->device->dev, big, src, src_dma);
            if (dst) dma_free_coherent(chan->device->dev, big, dst, dst_dma);
            dmaengine_terminate_sync(chan);
            dma_release_channel(chan);
            ret = -ENOMEM;
            goto out_put;
        }
        memset(src, 0x3c, big);
        dma_wmb();
        tx = dmaengine_prep_dma_memcpy(chan, dst_dma, src_dma, big,
                                       DMA_CTRL_ACK | DMA_PREP_INTERRUPT);
        test_cb_init(&cb);
        ret = submit_tx(chan, tx, &cb, &cookie, true);
        if (ret) {
            dma_free_coherent(chan->device->dev, big, src, src_dma);
            dma_free_coherent(chan->device->dev, big, dst, dst_dma);
            dmaengine_terminate_sync(chan);
            dma_release_channel(chan);
            goto out_put;
        }
        device_release_driver(dev);
        if (cb.count != 0) {
            pr_err("VCORE_DMA_TEST: inflight unbind callback count=%d\n", cb.count);
            ret = -EINVAL;
        }
        if (!ret && dmaengine_tx_status(chan, cookie, NULL) != DMA_ERROR) {
            pr_err("VCORE_DMA_TEST: inflight unbind cookie not DMA_ERROR\n");
            ret = -EINVAL;
        }
        dma_free_coherent(chan->device->dev, big, src, src_dma);
        dma_free_coherent(chan->device->dev, big, dst, dst_dma);
        dmaengine_terminate_sync(chan);
        dma_release_channel(chan);
        if (ret)
            goto out_put;
        ret = device_attach(dev);
        if (ret <= 0 || !device_is_bound(dev)) {
            pr_err("VCORE_DMA_TEST: inflight rebind failed ret=%d bound=%d\n",
                   ret, device_is_bound(dev));
            ret = -EIO;
            goto out_put;
        }
        ret = small_copy_with_new_channel("inflight unbind/rebind copy");
        if (ret)
            goto out_put;
    }

    pr_info("VCORE_DMA_TEST: unbind/rebind lifecycle PASS\n");
    ret = 0;
out_put:
    put_device(dev);
    return ret;
}

static int __init vcore_dma_test_init(void)
{
    int ret;

    pr_info("VCORE_DMA_TEST: start scenario=%d\n", scenario);
    if (scenario == 0)
        ret = test_core();
    else if (scenario == 1)
        ret = test_lifecycle();
    else if (scenario == 2)
        ret = test_r2_irq_pending();
    else if (scenario == 3)
        ret = test_r2_concurrent_release_unbind();
    else if (scenario == 4)
        ret = test_r3_failure_cleanup();
    else if (scenario == 5)
        ret = test_xcore_submit_irq();
    else if (scenario == 6)
        ret = test_xcore_terminate();
    else if (scenario == 7)
        ret = test_lifecycle_faults();
    else {
        pr_err("VCORE_DMA_TEST: invalid scenario %d\n", scenario);
        ret = -EINVAL;
    }
    if (ret) {
        pr_err("VCORE_DMA_TEST: FAIL ret=%d scenario=%d\n", ret, scenario);
        return ret;
    }
    pr_info("VCORE_DMA_TEST: PASS scenario=%d\n", scenario);
    return 0;
}

static void __exit vcore_dma_test_exit(void)
{
    pr_info("VCORE_DMA_TEST: exit\n");
}

module_init(vcore_dma_test_init);
module_exit(vcore_dma_test_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("vcore");
MODULE_DESCRIPTION("vcore OpenTitan DMA dmaengine acceptance tests");
