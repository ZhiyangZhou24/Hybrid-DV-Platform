// SPDX-License-Identifier: GPL-2.0
/* Test helper: inject INTR_TEST writes while driver probe/selftest runs (R2-01). */
#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/io.h>
#include <linux/workqueue.h>
#include <linux/jiffies.h>
#include <linux/delay.h>

#define DMA_INTR_TEST_REG 0x08u

static unsigned int mask = 7;
module_param(mask, uint, 0444);
static unsigned int delay_ms = 2;
module_param(delay_ms, uint, 0444);
static unsigned int interval_ms = 10;
module_param(interval_ms, uint, 0444);
static unsigned int count = 3;
module_param(count, uint, 0444);

static void __iomem *regs;
static struct delayed_work inject_work;
static unsigned int done;

static void inject_fn(struct work_struct *work)
{
    unsigned int n = ++done;

    if (!regs)
        return;
    writel(mask, regs + DMA_INTR_TEST_REG);
    pr_info("VCORE_IRQ_INJECT: write #%u INTR_TEST=%x\n", n, mask);
    if (n < count)
        queue_delayed_work(system_percpu_wq, &inject_work,
                           msecs_to_jiffies(interval_ms));
}

static int __init vcore_irq_inject_init(void)
{
    regs = ioremap(0x0e000000UL, 0x1000);
    if (!regs) {
        pr_err("VCORE_IRQ_INJECT: ioremap failed\n");
        return -ENOMEM;
    }
    INIT_DELAYED_WORK(&inject_work, inject_fn);
    pr_info("VCORE_IRQ_INJECT: schedule mask=%x delay_ms=%u interval_ms=%u count=%u\n",
            mask, delay_ms, interval_ms, count);
    queue_delayed_work(system_percpu_wq, &inject_work, msecs_to_jiffies(delay_ms));
    return 0;
}

static void __exit vcore_irq_inject_exit(void)
{
    cancel_delayed_work_sync(&inject_work);
    if (regs)
        iounmap(regs);
    pr_info("VCORE_IRQ_INJECT: exit\n");
}

module_init(vcore_irq_inject_init);
module_exit(vcore_irq_inject_exit);
MODULE_LICENSE("GPL");
MODULE_AUTHOR("vcore");
MODULE_DESCRIPTION("vcore DMA INTR_TEST injector for R2-01/R2-02 tests");
