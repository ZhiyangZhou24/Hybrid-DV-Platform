/* AXI-11 independent MMIO test guest: CSR writes/reads via forward M_AXI
 * only (DUT DMA/backend reverse path stays idle). */
#include "irq_support.h"

#define PROXY_BASE 0x0e000000UL
#define REG(off) (*(volatile u32 *)(PROXY_BASE + (off)))

static void finish(u32 code) { REG(0x0f004) = code; }

int main(void)
{
    int ok = 1;
    u32 v;

    REG(0x0000001c) = 0xa5a55a5au;
    v = REG(0x0000001c);
    if (v != 0xa5a55a5au) {
        uart_puts("GUEST_AXI_MMIO_SCRATCH1_FAIL\n");
        ok = 0;
    }
    REG(0x0000001c) = 0x12345678u;
    v = REG(0x0000001c);
    if (v != 0x12345678u) {
        uart_puts("GUEST_AXI_MMIO_SCRATCH2_FAIL\n");
        ok = 0;
    }
    REG(0x00000010) = 0x55667788u;
    REG(0x00000014) = 0x11223344u;
    if (REG(0x00000010) != 0x55667788u ||
        REG(0x00000014) != 0x11223344u) {
        uart_puts("GUEST_AXI_MMIO_DESC_FAIL\n");
        ok = 0;
    }
    if (REG(0x00000004) != 0u) { /* idle: busy=done=error=irq=0 */
        uart_puts("GUEST_AXI_MMIO_STATUS_FAIL\n");
        ok = 0;
    }
    if (ok) {
        uart_puts("GUEST_AXI_MMIO_PASS\n");
        finish(0);
    } else {
        uart_puts("GUEST_AXI_MMIO_FAIL\n");
        finish(1);
    }
    for (;;) ;
    return 0;
}
