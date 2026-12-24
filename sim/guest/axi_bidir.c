/* AXI2-BIDIR-001 guest: write descriptor to Guest RAM, trigger DUT START over
 * M_AXI, DUT reads descriptor via its own AXI master/S_AXI, then returns B and
 * result CSR. Guest checks result and writes finish page. */
typedef unsigned int  u32;
typedef unsigned long u64;
#define RAM_DESC   0x40000000UL
#define PROXY_BASE 0x0e000000UL
#define UART0_BASE 0x09000000UL
#define UART0_DR   0x00
#define UART0_FR   0x18
#define DESC_VALUE 0x123456789abcdef0UL
#define EXPECT_XOR 0x88888888u

static inline void uart_putc(char c)
{
    while (*(volatile u32 *)(UART0_BASE + UART0_FR) & (1u << 5))
        ;
    *(volatile u32 *)(UART0_BASE + UART0_DR) = (u32)c;
}
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }

int main(void) {
    *(volatile u64 *)RAM_DESC = DESC_VALUE;
    /* M_AXI START write; blocks on B until DUT's reverse descriptor read ends. */
    *(volatile u32 *)(PROXY_BASE + 0x10) = 1u;
    u32 got = *(volatile u32 *)(PROXY_BASE + 0x14);
    if (got != EXPECT_XOR) {
        uart_puts("GUEST_AXI2_BIDIR_FAIL\n");
        *(volatile u32 *)(PROXY_BASE + 0x0f004) = 1u;
    } else {
        uart_puts("GUEST_AXI2_BIDIR_PASS\n");
        *(volatile u32 *)(PROXY_BASE + 0x0f004) = 0u;
    }
    for (;;) ;
}
