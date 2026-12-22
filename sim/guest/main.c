/*
 * main.c - bare-metal AArch64 guest for the QEMU/UVM co-simulation platform.
 *
 * Runs on the QEMU 'virt' machine CPU and performs real MMIO accesses to the
 * axi-proxy register window (0x0e000000), which are forwarded over shared
 * memory to the VCS/UVM side and to the placeholder DUT (regbank_dut).
 */
typedef unsigned int  u32;
typedef unsigned long u64;

#define UART0_BASE 0x09000000UL
#define UART_DR    0x00
#define UART_FR    0x18
#define DUT_BASE   0x0e000000UL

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

static void mmio_write32(u64 off, u32 v)
{
    *(volatile u32 *)(DUT_BASE + off) = v;
}

static u32 mmio_read32(u64 off)
{
    return *(volatile u32 *)(DUT_BASE + off);
}

int main(void)
{
    u32 v;
    u64 v64;
    int ok = 1;

    uart_puts("\n[guest] bare-metal start\n");

    v = mmio_read32(0x00);
    uart_puts("[guest] read32  offset 0x00 = ");
    uart_puthex(v);
    uart_puts("\n");
    if (v != 0xdeadbeefu) {
        uart_puts("[guest] FAIL: expected 0xdeadbeef\n");
        ok = 0;
    }

    mmio_write32(0x10, 0x11223344u);
    v = mmio_read32(0x10);
    uart_puts("[guest] read32  offset 0x10 = ");
    uart_puthex(v);
    uart_puts("\n");
    if (v != 0x11223344u) {
        uart_puts("[guest] FAIL: write/readback mismatch\n");
        ok = 0;
    }

    *(volatile u64 *)(DUT_BASE + 0x18) = 0x0123456789abcdefUL;
    v64 = *(volatile u64 *)(DUT_BASE + 0x18);
    uart_puts("[guest] read64  offset 0x18 = ");
    uart_puthex(v64);
    uart_puts("\n");
    if (v64 != 0x0123456789abcdefUL) {
        uart_puts("[guest] FAIL: 64-bit write/readback mismatch\n");
        ok = 0;
    }

    /* Debug/finish page: write finish first so the UVM bridge has seen it
     * before the guest reports PASS/FAIL to the UART. */
    mmio_write32(0xF004, ok ? 0u : 1u);
    if (ok)
        uart_puts("[guest] PASS\n");
    else
        uart_puts("[guest] FAIL\n");
    for (;;)
        ;
    return 0;
}
