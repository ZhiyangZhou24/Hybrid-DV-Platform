/* PLAT-03 directed guest: default observer off, 2 vCPUs issuing simultaneous
 * MMIO (CPU0 level-IRQ arm/clear rounds, CPU1 continuous axi-proxy reads),
 * while QEMU IRQ polling timer/BH runs concurrently with MMIO callbacks.
 * Verifies exact IRQ count (no duplicate/dropped), final source clear, and
 * GIC clear/rearm state. */
#include "hdvsoc_platform_config.h"
#include "hdvsoc_address_map.h"

typedef unsigned int u32;
typedef unsigned long u64;

#define UART0_BASE 0x09000000UL
#define UART_DR 0x00
#define UART_FR 0x18
#define GICD_BASE 0x08000000UL
#define GICR_BASE 0x080A0000UL
#define PROXY_BASE HDVSOC_PROXY_BASE
#define FINISH_OFFSET (HDVSOC_DEBUG_BASE_OFFSET + HDVSOC_DEBUG_FINISH_OFFSET)
#define ROUNDS 12u

extern char vectors[];
extern void secondary_entry(void);

volatile u32 g_irq_count __attribute__((aligned(16)));
volatile u32 g_run_flag __attribute__((aligned(16)));
volatile u32 g_secondary_ready __attribute__((aligned(16)));
volatile u32 g_secondary_reads __attribute__((aligned(16)));

static inline void uart_putc(char c) {
  while (*(volatile u32 *)(UART0_BASE + UART_FR) & (1u << 5)) ;
  *(volatile u32 *)(UART0_BASE + UART_DR) = (u32)c;
}
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void uart_hex(u32 v) {
  static const char h[] = "0123456789abcdef";
  for (int i = 7; i >= 0; i--) uart_putc(h[(v >> (i * 4)) & 0xf]);
}
static inline void wr_dut(u32 off, u32 v) { *(volatile u32 *)(PROXY_BASE + off) = v; }
static inline u32 rd_dut(u32 off) { return *(volatile u32 *)(PROXY_BASE + off); }
static inline u32 gic_iar1(void) {
  u64 v; asm volatile("mrs %0, S3_0_C12_C12_0" : "=r"(v)); return (u32)v;
}
static inline void gic_eoir1(u32 id) {
  asm volatile("msr S3_0_C12_C12_1, %0" :: "r"((u64)id));
  asm volatile("isb" ::: "memory");
}
static inline void irq_unmask(void) { asm volatile("msr daifclr, #2; isb" ::: "memory"); }
static inline void irq_mask(void) { asm volatile("msr daifset, #2; isb" ::: "memory"); }

static void delay(u32 n) { for (volatile u32 i = 0; i < n; i++) ; }

static void gic_init(void) {
  volatile u32 *gicd = (volatile u32 *)GICD_BASE;
  volatile u32 *gicr = (volatile u32 *)GICR_BASE;
  u32 intid = hdvsoc_irq_lines[0].intid;
  u32 word = intid / 32u, bit = intid % 32u;
  u32 cfg_word = intid / 16u, cfg_pos = intid % 16u;
  u32 v = gicr[0x014u / 4];
  v &= ~(1u << 1);
  gicr[0x014u / 4] = v;
  while (gicr[0x014u / 4] & (1u << 2)) ;
  gicd[0] = 0;
  gicd[(0x080u + 4u * word) / 4] = (1u << bit);
  *(volatile unsigned char *)(GICD_BASE + 0x400u + intid) = 0;
  if (hdvsoc_irq_lines[0].trigger_edge)
    gicd[(0xc00u + 4u * cfg_word) / 4] |= (1u << (2u * cfg_pos + 1u));
  gicd[(0x100u + 4u * word) / 4] = (1u << bit);
  gicd[0] = (1u << 1);
  asm volatile("mrs x0, S3_0_C12_C12_5\n"
               "orr x0, x0, #1\n"
               "msr S3_0_C12_C12_5, x0\n"
               "isb\n" ::: "x0");
  asm volatile("msr S3_0_C4_C6_0, %0" :: "r"((u64)0xffu));
  asm volatile("msr S3_0_C12_C12_3, %0" :: "r"((u64)0u));
  asm volatile("msr S3_0_C12_C12_7, %0" :: "r"((u64)1u));
  asm volatile("isb" ::: "memory");
}
static void gic_mask_line(int enable) {
  volatile u32 *gicd = (volatile u32 *)GICD_BASE;
  u32 intid = hdvsoc_irq_lines[0].intid;
  u32 w = intid / 32u, bit = 1u << (intid % 32u);
  gicd[((enable ? 0x100u : 0x180u) + 4u * w) / 4] = bit;
}
static void gic_clear_pending(void) {
  volatile u32 *gicd = (volatile u32 *)GICD_BASE;
  u32 intid = hdvsoc_irq_lines[0].intid;
  u32 w = intid / 32u, bit = 1u << (intid % 32u);
  gicd[(0x280u + 4u * w) / 4] = bit;
}

void bad_exc_handler(void) {
  uart_puts("IRQ_RACE_UNEXPECTED_EXCEPTION\n");
  for (;;) ;
}
void irq_handler(void) {
  u32 iar = gic_iar1();
  if (iar < 1020u) {
    if (iar == hdvsoc_irq_lines[0].intid) {
      /* Level ISR: mask the line while clearing the source and yield time
       * for QEMU BH to lower GIC, avoiding legitimate re-pending before EOI;
       * then unmask.  Any stale/duplicate QEMU sampler re-assertion after
       * unmask still shows up as an extra interrupt in this directed test. */
      gic_mask_line(0);
      wr_dut(0x04u, 1u);       /* responder lowers SV IRQ line */
      gic_eoir1(iar);
      delay(20000u);
      gic_mask_line(1);
      g_irq_count++;
    } else {
      gic_eoir1(iar);
    }
  }
}

void secondary_main(void) {
  g_secondary_ready = 1;
  while (g_run_flag) {
    (void)rd_dut(0x08u);
    g_secondary_reads++;
  }
}

int main(void) {
  int ok = 1;
  u32 prev, timeout;
  asm volatile("msr vbar_el1, %0; isb" :: "r"((u64)(u64)vectors) : "memory");
  g_irq_count = 0;
  g_run_flag = 1;
  g_secondary_ready = 0;
  g_secondary_reads = 0;
  gic_init();

  /* PSCI_CPU_ON_64(1, secondary_entry, 0) */
  {
    register u64 x0 asm("x0") = 0xc4000003UL;
    register u64 x1 asm("x1") = 1UL;
    register u64 x2 asm("x2") = (u64)(u64)secondary_entry;
    register u64 x3 asm("x3") = 0UL;
    asm volatile("hvc #0" : "+r"(x0) : "r"(x1), "r"(x2), "r"(x3) : "memory");
    if (x0 != 0) {
      uart_puts("IRQ_RACE_PSCI_FAIL rc="); uart_hex((u32)x0); uart_puts("\n");
      ok = 0;
    }
  }
  timeout = 1000000u;
  while (!g_secondary_ready && timeout--) ;
  if (!g_secondary_ready) { uart_puts("IRQ_RACE_CPU1_FAIL\n"); ok = 0; }

  irq_unmask();
  for (u32 r = 0; r < ROUNDS; r++) {
    prev = g_irq_count;
    wr_dut(0x00u, 1u);              /* arm level IRQ via MMIO */
    timeout = 1000000u;
    while (g_irq_count == prev && timeout--) ;
    if (g_irq_count != prev + 1u) {
      uart_puts("IRQ_RACE_ROUND_FAIL r="); uart_hex(r);
      uart_puts(" count="); uart_hex(g_irq_count); uart_puts("\n");
      ok = 0;
    }
    /* Let timer/BH and CPU1 hammer stress any duplicate/stale deliver. */
    delay(20000u);
    if (g_irq_count != prev + 1u) {
      uart_puts("IRQ_RACE_DUPLICATE r="); uart_hex(r);
      uart_puts(" count="); uart_hex(g_irq_count); uart_puts("\n");
      ok = 0;
    }
  }
  /* Stop CPU1 MMIO hammer, verify no extra IRQ after source clear. */
  g_run_flag = 0;
  delay(20000u);
  prev = g_irq_count;
  gic_mask_line(0);
  gic_clear_pending();
  gic_mask_line(1);
  delay(50000u);
  if (g_irq_count != prev) {
    uart_puts("IRQ_RACE_RESET_STATE_FAIL\n");
    ok = 0;
  }
  /* One re-arm after GIC clear/re-enable. */
  wr_dut(0x00u, 1u);
  timeout = 1000000u;
  while (g_irq_count == prev && timeout--) ;
  if (g_irq_count != prev + 1u) {
    uart_puts("IRQ_RACE_REARM_FAIL count="); uart_hex(g_irq_count); uart_puts("\n");
    ok = 0;
  }

  if (ok) {
    uart_puts("IRQ_RACE_PASS count="); uart_hex(g_irq_count);
    uart_puts(" cpu1_reads="); uart_hex(g_secondary_reads); uart_puts("\n");
  } else {
    uart_puts("IRQ_RACE_FAIL\n");
  }
  wr_dut(FINISH_OFFSET, ok ? 0u : 1u);
  for (;;) ;
  return 0;
}
