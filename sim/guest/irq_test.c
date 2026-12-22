/*
 * irq_test.c - bare-metal AArch64 interrupt test for the QEMU/UVM platform.
 *
 * Validates the full interrupt path:
 *   regbank_dut.irq -> dpi_bridge_set_irq -> QEMU axi-proxy irq sampling
 *   -> qemu_set_irq -> GICv3 SPI 48 (INTID 80) -> EL1 IRQ vector -> handler
 *
 * Phase 1: guest writes DUT register 0x40 = 1 (raise irq) and checks that
 *          INTID 80 is taken.  The handler clears the DUT irq (0x40 = 0).
 * Phase 2: guest arms DUT register 0x48 = N (delayed irq after N clk cycles),
 *          masks IRQ, executes WFI, is woken by the async irq (QEMU's periodic
 *          irq timer picks up irq_level from shared memory), then unmasks and
 *          takes INTID 80.
 */
#include "irq_support.h"

int main(void)
{
    int ok = 1;

    uart_puts("\n[guest] IRQ test start\n");
    g_irq_count = 0;
    g_last_intid = 0xffffffffu;

    uart_puts("[guest] CurrentEL = ");
    uart_puthex(read_current_el());
    uart_puts("\n");

    asm volatile("msr vbar_el1, %0" :: "r"((u64)(u64)vectors));
    asm volatile("isb" ::: "memory");
    gic_init();

    uart_puts("[guest] GICv3 init done, unmasking IRQ\n");
    asm volatile("msr daifclr, #2" ::: "memory");
    asm volatile("isb" ::: "memory");

    /* ---- phase 1: irq raised by an MMIO write ---- */
    *(volatile u32 *)(DUT_BASE + 0x40) = 0;
    *(volatile u32 *)(DUT_BASE + 0x40) = 1;
    if (!wait_count(1) || g_last_intid != INTID_DUT) {
        uart_puts("[guest] phase1 FAIL count=");
        uart_puthex(g_irq_count);
        uart_puts(" intid=");
        uart_puthex(g_last_intid);
        uart_puts("\n");
        ok = 0;
    } else {
        uart_puts("[guest] phase1 PASS (irq during MMIO write, count=");
        uart_puthex(g_irq_count);
        uart_puts(")\n");
    }

    /* ---- phase 2: delayed irq while the CPU is halted in WFI ---- */
    uart_puts("[guest] phase2: arming delayed irq, entering wfi\n");
    asm volatile("msr daifset, #2" ::: "memory");   /* mask IRQ */
    asm volatile("isb" ::: "memory");
    *(volatile u32 *)(DUT_BASE + 0x48) = 500000u;   /* irq after 500k DUT clocks */
    asm volatile("dsb sy" ::: "memory");
    asm volatile("wfi" ::: "memory");               /* wake when irq becomes pending */
    asm volatile("msr daifclr, #2" ::: "memory");   /* unmask: take pending IRQ */
    asm volatile("isb" ::: "memory");
    if (!wait_count(2) || g_last_intid != INTID_DUT) {
        uart_puts("[guest] phase2 FAIL count=");
        uart_puthex(g_irq_count);
        uart_puts(" intid=");
        uart_puthex(g_last_intid);
        uart_puts("\n");
        ok = 0;
    } else {
        uart_puts("[guest] phase2 PASS (irq while CPU in wfi, count=");
        uart_puthex(g_irq_count);
        uart_puts(")\n");
    }

    /* Write finish first so the UVM bridge has seen it before the UART
     * success/failure line is emitted. */
    *(volatile u32 *)(DUT_BASE + 0xF004u) = ok ? 0u : 1u;
    if (ok)
        uart_puts("[guest] IRQ PASS\n");
    else
        uart_puts("[guest] IRQ FAIL\n");
    for (;;)
        ;
    return 0;
}
