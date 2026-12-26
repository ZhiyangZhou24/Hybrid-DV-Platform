/* AXI-19 generic multi-IRQ bare-metal guest (PLAT-05).
 *
 * Uses only generated platform config (HDVSOC_IRQ_COUNT / hdvsoc_irq_lines /
 * profile / AXI ID/RAM) and adapts GIC masks to arbitrary configured SPI/
 * INTID/trigger layouts (including SPI96+ => INTID128+, single-line and
 * 8-line profiles).  No fixed line indices beyond selecting configured level/
 * edge examples dynamically. */
#include "hdvsoc_platform_config.h"
#include "hdvsoc_address_map.h"

typedef unsigned int u32;
typedef unsigned long u64;

#define UART0_BASE 0x09000000UL
#define UART_DR 0x00
#define UART_FR 0x18
#define GICD_BASE 0x08000000UL
#define GICR_BASE 0x080A0000UL
#define GICD_CTLR 0x000u
#define GICR_WAKER 0x014u
#define PROXY_BASE HDVSOC_PROXY_BASE
#define FINISH_ADDR (HDVSOC_PROXY_BASE + HDVSOC_DEBUG_BASE_OFFSET + HDVSOC_DEBUG_FINISH_OFFSET)
#define GIC_MAX_WORDS 10u
#define GIC_MAX_CFG_WORDS 20u

extern char vectors[];

#define IRQ_IDX_MAX ((HDVSOC_IRQ_COUNT > 1) ? HDVSOC_IRQ_COUNT : 2)
volatile u32 g_irq_count[HDVSOC_IRQ_COUNT] __attribute__((aligned(16)));
volatile u32 g_irq_total __attribute__((aligned(16)));

static inline void uart_putc(char c) {
  while (*(volatile u32 *)(UART0_BASE + UART_FR) & (1u << 5)) ;
  *(volatile u32 *)(UART0_BASE + UART_DR) = (u32)c;
}
static void uart_puts(const char *s) { while (*s) uart_putc(*s++); }
static void uart_hex(u32 v) {
  static const char h[] = "0123456789abcdef";
  uart_puts("0x");
  for (int i = 7; i >= 0; i--) uart_putc(h[(v >> (i * 4)) & 0xf]);
}
static void report(const char *name, u32 line, int ok) {
  uart_puts("GUEST_AXI19_"); uart_puts(name);
  if (line != 0xffffffffu) {
    uart_puts(" line="); uart_hex(line);
  }
  uart_puts(ok ? " PASS\n" : " FAIL\n");
}
static void finish(u32 code) { *(volatile u32 *)FINISH_ADDR = code; }
static void wr_dut(u32 off, u32 val) { *(volatile u32 *)(PROXY_BASE + off) = val; }
static u32 rd_dut(u32 off) { return *(volatile u32 *)(PROXY_BASE + off); }
static inline u32 gic_iar1(void) {
  u64 v; asm volatile("mrs %0, S3_0_C12_C12_0" : "=r"(v)); return (u32)v;
}
static inline void gic_eoir1(u32 id) {
  asm volatile("msr S3_0_C12_C12_1, %0" :: "r"((u64)id));
  asm volatile("isb" ::: "memory");
}
static inline void irq_mask_all(void) {
  asm volatile("msr daifset, #2; isb" ::: "memory");
}
static inline void irq_unmask_all(void) {
  asm volatile("msr daifclr, #2; isb" ::: "memory");
}
static void delay_loops(u32 n) { for (volatile u32 d = 0; d < n; d++) ; }

/* Build GIC register masks dynamically from generated IRQ lines. */
static u32 g_igroupr[GIC_MAX_WORDS] __attribute__((aligned(16)));
static u32 g_isenabler[GIC_MAX_WORDS] __attribute__((aligned(16)));
static u32 g_icenabler[GIC_MAX_WORDS] __attribute__((aligned(16)));
static u32 g_icpendr[GIC_MAX_WORDS] __attribute__((aligned(16)));
static u32 g_icfgr[GIC_MAX_CFG_WORDS] __attribute__((aligned(16)));
static void gic_plan(void) {
  for (u32 i = 0; i < GIC_MAX_WORDS; i++) {
    g_igroupr[i] = g_isenabler[i] = g_icenabler[i] = g_icpendr[i] = 0;
  }
  for (u32 i = 0; i < GIC_MAX_CFG_WORDS; i++) g_icfgr[i] = 0;
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) {
    u32 intid = hdvsoc_irq_lines[n].intid;
    u32 word = intid / 32u, bit = intid % 32u;
    if (word >= GIC_MAX_WORDS) continue;
    g_igroupr[word] |= 1u << bit;
    g_isenabler[word] |= 1u << bit;
    g_icenabler[word] |= 1u << bit;
    g_icpendr[word] |= 1u << bit;
    if (hdvsoc_irq_lines[n].trigger_edge) {
      u32 cfg_word = intid / 16u;
      u32 pos = intid % 16u;
      if (cfg_word < GIC_MAX_CFG_WORDS)
        g_icfgr[cfg_word] |= 1u << (2u * pos + 1u);
    }
  }
}
static void gic_wake(void) {
  volatile u32 *gicr = (volatile u32 *)GICR_BASE;
  u32 v = gicr[GICR_WAKER / 4];
  v &= ~(1u << 1);
  gicr[GICR_WAKER / 4] = v;
  while (gicr[GICR_WAKER / 4] & (1u << 2)) ;
}
static void gic_start(void) {
  volatile u32 *gicd = (volatile u32 *)GICD_BASE;
  gic_wake();
  gicd[GICD_CTLR / 4] = 0;
  for (u32 w = 0; w < GIC_MAX_WORDS; w++) {
    if (g_igroupr[w]) gicd[(0x080u + 4u * w) / 4] = g_igroupr[w];
    if (g_isenabler[w]) gicd[(0x100u + 4u * w) / 4] = g_isenabler[w];
    if (g_icpendr[w]) gicd[(0x280u + 4u * w) / 4] = g_icpendr[w];
  }
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) {
    *(volatile unsigned char *)(GICD_BASE + 0x400u + hdvsoc_irq_lines[n].intid) = 0;
  }
  for (u32 w = 0; w < GIC_MAX_CFG_WORDS; w++) {
    if (g_icfgr[w]) gicd[(0xc00u + 4u * w) / 4] = g_icfgr[w];
  }
  gicd[GICD_CTLR / 4] = (1u << 1);
  asm volatile("mrs x0, S3_0_C12_C12_5\n"
               "orr x0, x0, #1\n"
               "msr S3_0_C12_C12_5, x0\n"
               "isb\n" ::: "x0");
  asm volatile("msr S3_0_C4_C6_0, %0" :: "r"((u64)0xffu));
  asm volatile("msr S3_0_C12_C12_3, %0" :: "r"((u64)0u));
  asm volatile("msr S3_0_C12_C12_7, %0" :: "r"((u64)1u));
  asm volatile("isb" ::: "memory");
}
static int line_is_level(u32 n) { return !hdvsoc_irq_lines[n].trigger_edge; }
static void gic_line_mask(u32 n, int enable) {
  volatile u32 *gicd = (volatile u32 *)GICD_BASE;
  u32 intid = hdvsoc_irq_lines[n].intid;
  u32 w = intid / 32u, bit = 1u << (intid % 32u);
  u32 base = enable ? 0x100u : 0x180u;
  gicd[(base + 4u * w) / 4] = bit;
}
static void gic_line_clear_pending(u32 n) {
  volatile u32 *gicd = (volatile u32 *)GICD_BASE;
  u32 intid = hdvsoc_irq_lines[n].intid;
  u32 w = intid / 32u, bit = 1u << (intid % 32u);
  gicd[(0x280u + 4u * w) / 4] = bit;
}
static void gic_all_mask(void) {
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) gic_line_mask(n, 0);
}
static void gic_all_unmask(void) {
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) gic_line_mask(n, 1);
}
static void gic_all_clear_pending(void) {
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) gic_line_clear_pending(n);
}
static int wait_irq_line(u32 n, u32 want_count, u32 max_loops) {
  volatile u32 i;
  for (i = 0; i < max_loops; i++) {
    if (g_irq_count[n] >= want_count) return 1;
  }
  return 0;
}
static void trigger_line(u32 n) {
  if (hdvsoc_irq_lines[n].trigger_edge)
    wr_dut(0x08u, 1u << n);       /* bounded edge pulse */
  else
    wr_dut(0x00u, 1u << n);       /* level set; ISR clears via 0x04 */
}
static void snapshot_counts(u32 *dst) {
  for (u32 i = 0; i < HDVSOC_IRQ_COUNT; i++) dst[i] = g_irq_count[i];
}
static int others_unchanged(const u32 *before, u32 n) {
  for (u32 i = 0; i < HDVSOC_IRQ_COUNT; i++) {
    if (i != n && g_irq_count[i] != before[i]) return 0;
  }
  return 1;
}

void bad_exc_handler(void) {
  uart_puts("GUEST_AXI19_UNEXPECTED_EXCEPTION\n");
  for (;;) ;
}

void irq_handler(void) {
  u32 iar = gic_iar1();
  if (iar >= 1020u) { gic_eoir1(iar); return; }
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) {
    if (iar == hdvsoc_irq_lines[n].intid) {
      if (line_is_level(n)) {
        gic_line_mask(n, 0);
        wr_dut(0x04u, 1u << n);
        gic_eoir1(iar);
        delay_loops(20000u);
        g_irq_count[n]++;
        g_irq_total++;
        gic_line_mask(n, 1);
      } else {
        g_irq_count[n]++;
        g_irq_total++;
        gic_eoir1(iar);
      }
      break;
    }
  }
}

int main(void) {
  u32 before[HDVSOC_IRQ_COUNT];
  u32 level_idx[IRQ_IDX_MAX], edge_idx[IRQ_IDX_MAX];
  u32 level_count = 0, edge_count = 0;
  int ok = 1;

  asm volatile("msr vbar_el1, %0; isb" :: "r"((u64)(u64)vectors) : "memory");
  for (u32 i = 0; i < HDVSOC_IRQ_COUNT; i++) {
    g_irq_count[i] = 0;
    if (line_is_level(i)) level_idx[level_count++] = i;
    else edge_idx[edge_count++] = i;
  }
  g_irq_total = 0;
  gic_plan();
  gic_start();
  irq_unmask_all();
  uart_puts("GUEST_AXI19_START profile=");
  uart_puts(HDVSOC_PLATFORM_PROFILE);
  uart_puts(" irq_count=");
  uart_hex(HDVSOC_IRQ_COUNT);
  uart_puts(" id_bits=");
  uart_hex(HDVSOC_AXI_ID_BITS);
  uart_puts(" ram_size=");
  uart_hex(HDVSOC_RAM_SIZE_MIB);
  uart_puts(" level_lines=");
  uart_hex(level_count);
  uart_puts(" edge_lines=");
  uart_hex(edge_count);
  uart_puts("\n");

  /* 1. Each configured line: independent trigger + repeat, isolation. */
  for (u32 n = 0; n < HDVSOC_IRQ_COUNT; n++) {
    int line_ok = 1;
    snapshot_counts(before);
    trigger_line(n);
    line_ok &= wait_irq_line(n, before[n] + 1, 600000u);
    if (line_is_level(n))
      line_ok &= (rd_dut(0x0c) & (1u << n)) == 0;
    line_ok &= others_unchanged(before, n);
    snapshot_counts(before);
    trigger_line(n);
    line_ok &= wait_irq_line(n, before[n] + 1, 600000u);
    if (line_is_level(n))
      line_ok &= (rd_dut(0x0c) & (1u << n)) == 0;
    line_ok &= others_unchanged(before, n);
    ok &= line_ok;
    report("SINGLE_LINE", n, line_ok);
  }

  /* 2. Concurrent same-trigger pair when available (first two level / edge). */
  if (level_count >= 2) {
    u32 a = level_idx[0], b = level_idx[1];
    snapshot_counts(before);
    wr_dut(0x00u, (1u << a) | (1u << b));
    ok &= wait_irq_line(a, before[a] + 1, 600000u);
    ok &= wait_irq_line(b, before[b] + 1, 600000u);
    ok &= (rd_dut(0x0c) & ((1u << a) | (1u << b))) == 0;
    for (u32 i = 0; i < HDVSOC_IRQ_COUNT; i++)
      if (i != a && i != b) ok &= g_irq_count[i] == before[i];
    report("LEVEL_PAIR_CONCURRENT", 0xffffffffu, ok);
  }
  if (edge_count >= 2) {
    u32 a = edge_idx[0], b = edge_idx[1];
    snapshot_counts(before);
    wr_dut(0x08u, (1u << a) | (1u << b));
    ok &= wait_irq_line(a, before[a] + 1, 600000u);
    ok &= wait_irq_line(b, before[b] + 1, 600000u);
    for (u32 i = 0; i < HDVSOC_IRQ_COUNT; i++)
      if (i != a && i != b) ok &= g_irq_count[i] == before[i];
    report("EDGE_PAIR_CONCURRENT", 0xffffffffu, ok);
  }

  /* 3. Mask one level line: pending stays while masked, delivers on unmask. */
  if (level_count >= 1) {
    u32 n = level_idx[0];
    snapshot_counts(before);
    gic_line_mask(n, 0);
    wr_dut(0x00u, 1u << n);
    delay_loops(200000u);
    ok &= g_irq_count[n] == before[n];
    ok &= (rd_dut(0x0c) & (1u << n)) == 1;
    gic_line_mask(n, 1);
    ok &= wait_irq_line(n, before[n] + 1, 600000u);
    ok &= (rd_dut(0x0c) & (1u << n)) == 0;
    report("LINE_MASK_UNMASK", n, ok);
  }

  /* 4. Masking one line must not block another configured line. */
  if (HDVSOC_IRQ_COUNT >= 2) {
    u32 masked = 0, other = (HDVSOC_IRQ_COUNT > 1) ? 1 : 0;
    int mask_ok = 1;
    snapshot_counts(before);
    gic_line_mask(masked, 0);
    trigger_line(other);
    mask_ok &= wait_irq_line(other, before[other] + 1, 600000u);
    delay_loops(50000u);
    mask_ok &= g_irq_count[masked] == before[masked];
    gic_line_mask(masked, 1);
    report("MASK_OTHER_LINE_WORKS", other, mask_ok);
    ok &= mask_ok;
  }

  /* 5. Clear pending + disable/re-enable then re-arm a configured line. */
  {
    u32 n = 0;
    u32 prior_total = g_irq_total;
    snapshot_counts(before);
    wr_dut(0x04u, (1u << HDVSOC_IRQ_COUNT) - 1u);
    gic_all_mask();
    gic_all_clear_pending();
    gic_all_unmask();
    delay_loops(100000u);
    ok &= g_irq_total == prior_total;
    trigger_line(n);
    ok &= wait_irq_line(n, before[n] + 1, 600000u);
    report("GIC_CLEAR_REARM", n, ok);
  }

  if (ok) {
    uart_puts("GUEST_AXI19_PASS total=");
    uart_hex(g_irq_total);
    uart_puts("\n");
    finish(0);
  } else {
    uart_puts("GUEST_AXI19_FAIL total=");
    uart_hex(g_irq_total);
    for (u32 i = 0; i < HDVSOC_IRQ_COUNT; i++) {
      uart_puts(" c"); uart_hex(i); uart_puts("="); uart_hex(g_irq_count[i]);
    }
    uart_puts("\n");
    finish(1);
  }
  for (;;) ;
  return 0;
}
