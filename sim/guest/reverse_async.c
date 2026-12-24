/* HDVP AXI-06 real-QEMU guest: write descriptor in system RAM, issue forward
 * START write and wait for B (which the SV harness holds until its async
 * reverse read of the descriptor completes), then report PASS and write the
 * SV debug finish page. */
typedef unsigned int  u32;
typedef unsigned long u64;

#define RAM_DESC   0x40000000UL
#define PROXY_BASE 0x0e000000UL
#define UART0_BASE 0x09000000UL
#define UART0_DR   0x00
#define UART0_FR   0x18
#define DESC_VALUE 0x1122334455667788UL

static inline void uart_putc(char c)
{
    while (*(volatile u32 *)(UART0_BASE + UART0_FR) & (1u << 5))
        ;
    *(volatile u32 *)(UART0_BASE + UART0_DR) = (u32)c;
}

static void uart_puts(const char *s)
{
    while (*s) uart_putc(*s++);
}

int main(void)
{
    *(volatile u64 *)RAM_DESC = DESC_VALUE;
    /* Forward CPU write ("START"): QEMU blocks this vCPU until SV returns B. */
    *(volatile u32 *)(PROXY_BASE + 0x90) = 0x1u;
    uart_puts("GUEST_ASYNC_REVERSE_PASS\n");
    /* Debug/finish page (+0xf004) is intercepted by the SV bridge. */
    *(volatile u32 *)(PROXY_BASE + 0x0f004) = 0u;
    for (;;)
        ;
    return 0;
}
