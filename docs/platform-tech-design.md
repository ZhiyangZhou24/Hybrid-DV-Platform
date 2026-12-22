# QEMU + UVM 协同仿真平台 —— 技术设计方案（v1）

> 仿真器：VCS（`-ntb_opts uvm-1.2`）
> 首个 DUT：USB3.0 控制器（xHCI），S_AXI 寄存器口 + M_AXI DMA 口 + irq + USB3 链路侧
> 首个里程碑只做"通路 + 寄存器面"，QEMU 侧参数化配置（机器/地址/内核）留到后面单独定

---

## 1. 进程 / 线程 / 内存模型

```
进程 A：qemu-system-aarch64                        进程 B：simv (VCS, 单线程)
┌──────────────────────────────────────────┐      ┌──────────────────────────────────────────────┐
│ main/vCPU 线程（thread=single, icount）   │      │ UVM 环境（仿真线程）                          │
│   TCG → address_space_rw                 │      │   dpi_bridge ─┬─ poll @(posedge axi_clk)      │
│     → axi-proxy.MemoryRegionOps          │      │                └─ irq 监测 @(posedge axi_clk) │
│         · 写 slot → req_seq++            │      │   axi_master_agent → S_AXI → DUT             │
│         · futex_wait(rsp_seq)  ◄─────────┼──────┼─── dpi_bridge_rsp() 写回 slot + futex_wake  │
│   irq 线程：read(eventfd) → BH →         │      │   axi_slave_ddr ← M_AXI ← DUT               │
│              qemu_set_irq → GIC          │      │   usb3 side: VIP / 简易模型                  │
└──────────────┬───────────────────────────┘      └───────────────┬──────────────────────────────┘
               │                                                  │
     ┌─────────▼──────────────────────────────────────────────────▼─────────┐
     │ /dev/shm/uvm_bridge : BridgeHeader + dev[N] slot（控制面）            │
     │ /dev/shm/uvm_ram    : guest RAM（数据面，QEMU memory-backend-file）   │
     │ eventfd             : 中断唤醒（SV 写 → QEMU irq 线程读）              │
     └──────────────────────────────────────────────────────────────────────┘
```

原则：
- **所有 DPI 调用都是 SV→C 的 `import`**；C 侧从不调进仿真器。
- **控制面走 shm slot，数据面走 shm RAM**；DPI 只服务寄存器口，DMA 不跨语言。
- vCPU 在 `MemoryRegionOps` 里用 **futex** 阻塞（比自旋省 CPU、延迟最低），
  SV 写回响应后 `FUTEX_WAKE`。

---

## 2. 共享内存 ABI —— `shared/bridge_abi.h`

```c
#ifndef BRIDGE_ABI_H
#define BRIDGE_ABI_H
#include <stdint.h>

#define BRIDGE_MAGIC    0x55564D42u   /* 'UVMB' */
#define BRIDGE_VERSION  1u
#define BRIDGE_MAX_DEV  8

enum { AXI_RESP_OKAY=0, AXI_RESP_EXOKAY=1, AXI_RESP_SLVERR=2, AXI_RESP_DECERR=3 };

typedef struct {
    volatile uint32_t req_seq;   /* QEMU 写 +1（release）        */
    uint32_t addr;               /* 相对寄存器窗口基址的偏移      */
    uint32_t size;               /* 1 / 2 / 4 / 8                */
    uint32_t is_write;
    uint32_t pad1;
    uint64_t wdata;

    volatile uint32_t rsp_seq;   /* SV 写完置 = req_seq（release）*/
    volatile uint32_t resp;      /* AXI_RESP_*                   */
    uint64_t rdata;

    volatile uint32_t irq_level; /* SV 写 0/1                    */
    uint32_t pad2;
} BridgeDev;

typedef struct {
    uint32_t magic, version, struct_size, n_dev;
    volatile uint32_t ready;     /* SV attach 完成后置 1 */
    uint32_t pad0;
    uint64_t ram_base, ram_size; /* guest 物理地址基址/大小 */
    int32_t  notify_fd;          /* eventfd */
    int32_t  pad1;
    BridgeDev dev[BRIDGE_MAX_DEV];
} BridgeHeader;
#endif
```

约定：
- `addr` 是**窗口内偏移**，SV 无需知道 guest 地址；DDR responder 用 `ram_base` 做 GPA→偏移换算。
- 单笔 outstanding；`req_seq/rsp_seq` 单调递增，用 `__atomic` 的 release/acquire。
- `magic + version + struct_size` 在 attach 时校验，防版本错配。

---

## 3. QEMU 侧 —— `hw/misc/axi-proxy.c`

### 3.1 设备属性

| 属性 | 说明 |
|---|---|
| `dev-id` | slot 编号 0..7 |
| `size` | 寄存器窗口大小（如 0x10000） |
| `shm-path` | 默认 `/dev/shm/uvm_bridge` |

设备只 `sysbus_init_mmio` + `sysbus_init_irq`。**IRQ 在 `virt.c` 里连线**（QEMU 命令行无法把 sysbus GPIO 接到 GIC SPI）：

```c
/* hw/arm/virt.c: machvirt_init() 里，固定实例化（一期固定地址） */
DeviceState *proxy = qdev_new(TYPE_AXI_PROXY);
qdev_prop_set_uint32(proxy, "dev-id", 0);
qdev_prop_set_uint32(proxy, "size", 0x10000);
sysbus_realize_and_unref(SYS_BUS_DEVICE(proxy), &error_fatal);
sysbus_mmio_map(SYS_BUS_DEVICE(proxy), 0, 0x0e000000);
sysbus_connect_irq(SYS_BUS_DEVICE(proxy), 0, qdev_get_gpio_in(vms->gic, 48));
```

### 3.2 关键代码

```c
typedef struct AxiProxyState {
    SysBusDevice parent_obj;
    MemoryRegion regs;
    qemu_irq irq;
    uint32_t dev_id, size;
    BridgeHeader *hdr;      /* mmap */
    BridgeDev    *slot;
    int notify_fd;
    QEMUBH *irq_bh;
    QemuThread irq_thread;
} AxiProxyState;

static MemTxResult bridge_xfer(AxiProxyState *s, uint32_t off, unsigned size,
                               int wr, uint64_t wdata, uint64_t *rdata)
{
    BridgeDev *d = s->slot;
    uint32_t seq = __atomic_load_n(&d->req_seq, __ATOMIC_RELAXED) + 1;

    d->addr = off; d->size = size; d->is_write = wr; d->wdata = wdata;
    __atomic_store_n(&d->req_seq, seq, __ATOMIC_RELEASE);

    /* 阻塞等响应：futex 在 shm 上，跨进程有效 */
    while (__atomic_load_n(&d->rsp_seq, __ATOMIC_ACQUIRE) != seq) {
        syscall(SYS_futex, (uint32_t *)&d->rsp_seq, FUTEX_WAIT, seq - 1, NULL, NULL, 0);
    }
    *rdata = d->rdata;
    return d->resp == AXI_RESP_OKAY ? MEMTX_OK : MEMTX_ERROR;
}

static MemTxResult axi_proxy_read(void *opaque, hwaddr addr, uint64_t *val,
                                  unsigned size, MemTxAttrs attrs)
{
    return bridge_xfer(opaque, (uint32_t)addr, size, 0, 0, val);
}
static MemTxResult axi_proxy_write(void *opaque, hwaddr addr, uint64_t val,
                                   unsigned size, MemTxAttrs attrs)
{
    uint64_t dummy;
    return bridge_xfer(opaque, (uint32_t)addr, size, 1, val, &dummy);
}
static const MemoryRegionOps axi_proxy_ops = {
    .read_with_attrs  = axi_proxy_read,
    .write_with_attrs = axi_proxy_write,
    .endianness = DEVICE_LITTLE_ENDIAN,
    .valid = { .min_access_size = 1, .max_access_size = 8 },
    .impl  = { .min_access_size = 1, .max_access_size = 8 },
};

/* 中断线程：eventfd → BH → qemu_set_irq */
static void *axi_irq_thread(void *opaque)
{
    AxiProxyState *s = opaque;
    for (;;) {
        uint64_t v; ssize_t n = read(s->notify_fd, &v, sizeof v);
        if (n != sizeof v) continue;
        aio_bh_schedule_oneshot(qemu_get_aio_context(), axi_irq_bh, s);
    }
    return NULL;
}
static void axi_irq_bh(void *opaque)
{
    AxiProxyState *s = opaque;
    qemu_set_irq(s->irq, __atomic_load_n(&s->slot->irq_level, __ATOMIC_ACQUIRE) & 1);
}
```

要点 / 坑：
- `read_with_attrs` 返回 `MemTxResult`：`SLVERR/DECERR` → `MEMTX_ERROR` → guest data abort。
  不要返回 0，否则软件会死循环。
- 地址天然是相对偏移（`MemoryRegion` 内部已是 region 内偏移）。
- 若 `futex` 不可用（某些内核/映射方式），退化为 `usleep(20)` 轮询。
- 窗口最后 4K 页可留作 bridge ctrl（DUT 复位/状态），二期再加。
- `thread=single` 时 vCPU 阻塞在主循环线程里是安全的；BH 在普通运行期被 `aio_poll` 处理。

---

## 4. DPI-C 实现 —— `sim/bridge/dpi_bridge.c`

```c
static BridgeHeader *g_hdr;
static int  g_dev;
static void *g_ram;

static BridgeDev *slot(void) { return &g_hdr->dev[g_dev]; }

int dpi_bridge_attach(const char *path, int dev)
{
    int fd = open(path, O_RDWR);
    if (fd < 0) return -1;
    g_hdr = mmap(NULL, sizeof(BridgeHeader), PROT_READ|PROT_WRITE, MAP_SHARED, fd, 0);
    if (g_hdr->magic != BRIDGE_MAGIC || g_hdr->version != BRIDGE_VERSION ||
        g_hdr->struct_size != sizeof(BridgeHeader)) return -2;
    g_dev = dev;
    /* mmap guest RAM */
    int rfd = open("/dev/shm/uvm_ram", O_RDWR);
    g_ram = mmap(NULL, g_hdr->ram_size, PROT_READ|PROT_WRITE, MAP_SHARED, rfd, 0);
    return 0;
}
int dpi_bridge_ready(int dev) { __atomic_store_n(&g_hdr->ready, 1, __ATOMIC_RELEASE); return 0; }

int dpi_bridge_poll(int dev, int *seq, int *addr, int *size, int *is_write,
                    long long *wdata)
{
    BridgeDev *d = &g_hdr->dev[dev];
    uint32_t rs = __atomic_load_n(&d->req_seq, __ATOMIC_ACQUIRE);
    if (rs == __atomic_load_n(&d->rsp_seq, __ATOMIC_ACQUIRE)) return 0;
    *seq = (int)rs; *addr = (int)d->addr; *size = (int)d->size;
    *is_write = (int)d->is_write; *wdata = (long long)d->wdata;
    return 1;
}

void dpi_bridge_rsp(int dev, int seq, long long rdata, int resp)
{
    BridgeDev *d = &g_hdr->dev[dev];
    d->rdata = (uint64_t)rdata;
    d->resp  = (uint32_t)resp;
    __atomic_store_n(&d->rsp_seq, (uint32_t)seq, __ATOMIC_RELEASE);
    syscall(SYS_futex, (uint32_t *)&d->rsp_seq, FUTEX_WAKE, 1, NULL, NULL, 0);
}

void dpi_bridge_set_irq(int dev, int level)
{
    BridgeDev *d = &g_hdr->dev[dev];
    __atomic_store_n(&d->irq_level, (uint32_t)(level & 1), __ATOMIC_RELEASE);
    uint64_t one = 1;
    ssize_t r = write(g_hdr->notify_fd, &one, sizeof one); (void)r;
}
```

VCS 编译：把 `dpi_bridge.c` 作为 C 文件直接给 VCS，加 `-CFLAGS "-std=gnu11 -O2" -LDFLAGS "-lpthread"`。

---

## 5. SV/UVM 侧

### 5.1 `dpi_bridge.sv`（`uvm_component`）

```sv
import "DPI-C" function int  dpi_bridge_attach(string path, int dev);
import "DPI-C" function int  dpi_bridge_ready(int dev);
import "DPI-C" function int  dpi_bridge_poll(int dev, output int seq, output int addr,
                                             output int size, output int is_write,
                                             output longint wdata);
import "DPI-C" function void dpi_bridge_rsp(int dev, int seq, longint rdata, int resp);
import "DPI-C" function void dpi_bridge_set_irq(int dev, int level);

class dpi_bridge extends uvm_component;
  `uvm_component_utils(dpi_bridge)
  int dev = 0;
  virtual axi_if vif;
  axi_master_driver drv;
  bit last_irq;

  function new(string name, uvm_component parent); super.new(name, parent); endfunction

  task run_phase(uvm_phase phase);
    if (dpi_bridge_attach("/dev/shm/uvm_bridge", dev) != 0)
      `uvm_fatal("DPI", "attach failed")
    fork
      forever begin                                  // 请求服务
        @(posedge vif.aclk);
        begin
          int seq, addr, size, wr; longint wdata;
          if (dpi_bridge_poll(dev, seq, addr, size, wr, wdata)) begin
            axi_item it = axi_item::new(...);
            it.addr = addr; it.size = size; it.is_write = wr; it.wdata = wdata;
            drv.do_transfer(it);                     // 真实 AXI 时序
            dpi_bridge_rsp(dev, seq, it.rdata, it.resp);
          end
        end
      end
      forever begin                                  // 中断监测
        @(posedge vif.aclk);
        if (vif.irq !== last_irq) begin
          last_irq = vif.irq;
          dpi_bridge_set_irq(dev, last_irq);
        end
      end
    join
  endtask
endclass
```

`dpi_bridge_ready()` 在 `tb_top` 里 DUT 复位释放之后调（不要再放别的复位逻辑里）。

### 5.2 `axi_item.sv` / `axi_master_agent.sv`

```sv
class axi_item extends uvm_sequence_item;
  rand bit        is_write;
  rand bit [31:0] addr;
  rand bit [2:0]  size;     // 1<<size bytes
  rand bit [7:0]  len;      // beats-1
  rand bit [2:0]  burst;    // 0 FIXED 1 INCR 2 WRAP
  rand bit [3:0]  id;
  rand bit [63:0] wdata[$];
  rand bit [7:0]  wstrb[$];
  bit [63:0]      rdata[$];
  bit [1:0]       resp;
  time            t_start, t_end;
  `uvm_object_utils(axi_item)
endclass

class axi_master_driver extends uvm_component;
  virtual axi_if vif;
  // 支持由 dpi_bridge 直接调用（QEMU 请求），也支持 UVM sequence（纯 UVM 测试）
  task automatic do_transfer(axi_item t);
    if (t.is_write) do_write(t); else do_read(t);
  endtask
  task automatic do_write(axi_item t);
    @(posedge vif.aclk);
    vif.awaddr <= t.addr; vif.awlen <= t.len; vif.awsize <= t.size;
    vif.awburst <= t.burst; vif.awid <= t.id; vif.awvalid <= 1;
    do @(posedge vif.aclk); while (!vif.awready);
    vif.awvalid <= 0;
    foreach (t.wdata[i]) begin
      vif.wdata <= t.wdata[i]; vif.wstrb <= t.wstrb[i];
      vif.wlast <= (i == t.len); vif.wvalid <= 1;
      do @(posedge vif.aclk); while (!vif.wready);
      vif.wvalid <= 0;
    end
    do @(posedge vif.aclk); while (!vif.bvalid);
    t.resp = vif.bresp;
    vif.bready <= 1; @(posedge vif.aclk); vif.bready <= 0;
  endtask
  task automatic do_read(axi_item t);
    /* 对称：AR 握手 → 逐拍收 R，收集 rdata，最后一拍取 rresp */
  endtask
endclass
```

> 正式实现需处理：`awvalid`/`wvalid` 分开发（AXI 允许 AW 与 W 顺序任意）、`bresp` 与 `rresp` 聚合、
> `bready` 提前一拍置位、`awready` 在复位期间未就绪等。

### 5.3 `axi_slave_ddr.sv`（接 DUT 的 `M_AXI`）

- 反应式 slave：监测 AR/AW，按 `len/size/burst` 拆拍，`wstrb` 掩码写入，
  **直接读写 `dpi_bridge` mmap 的 guest RAM**（C 侧给一个指针/或通过 accessor 函数）。
- 支持：`INCR/WRAP/FIXED`、`AW/W` 任意先后、`wstrb` 部分写、**outstanding 与按 ID 乱序**、
  `SLVERR/DECERR` 注入、4K 边界检查、可配置读延迟。
- 内存地址换算：`offset = gpa - ram_base`，越界返回 `DECERR`。
- 与 QEMU 的一致性靠共享内存（同文件同页），无需额外同步。

### 5.4 `tb_top.sv`

```sv
module tb_top;
  logic aclk = 0, aresetn = 0;
  always #2 aclk = ~aclk;            // 250MHz

  axi_if s_axi_if(.aclk(aclk), .aresetn(aresetn));
  axi_if m_axi_if(.aclk(aclk), .aresetn(aresetn));
  usb3_if pipe_if();                 // 先 tie-off / 简易模型，VIP 后接

  usb3_ctrl dut ( .s_axi(s_axi_if), .m_axi(m_axi_if), .irq(irq), .pipe(pipe_if) ...);

  initial begin
    repeat (20) @(posedge aclk);
    aresetn = 1;
    uvm_config_db#(virtual axi_if)::set(null, "*", "s_axi_vif", s_axi_if);
    ...
    run_test();
  end
endmodule
```

---

## 6. 事务时序（三条路径）

**① 寄存器读（guest → QEMU → DPI → AXI → DUT）**

```
guest ldr  → TCG MMIO → axi_proxy_read → slot.req_seq++ → futex_wait
simv @(posedge aclk) → dpi_bridge_poll=1 → do_read: AR 握手 → R 拍 → rdata
        → dpi_bridge_rsp → rsp_seq=seq → futex_wake
QEMU vCPU 醒来 → 返回读值 → guest 继续
```

**② DMA（DUT M_AXI ↔ shm RAM，不经 DPI）**

```
guest 把 TRB/数据写入 RAM（= shm）
guest 写 doorbell（走 ①）
DUT DMA → M_AXI → axi_slave_ddr → 直接读写 shm RAM
DUT 写 completion event 到 RAM → 拉 irq（走 ③）
```

**③ 中断（DUT irq → SV → QEMU → GIC）**

```
DUT irq 0→1 → SV @(aclk) 检测 → dpi_bridge_set_irq → irq_level=1 + write(eventfd)
QEMU irq 线程 read() 返回 → aio_bh_schedule_oneshot → BH: qemu_set_irq(gic spi 48, 1)
guest ISR 读状态寄存器（走 ①）→ DUT 清 irq → 0 → 同上反向
```

---

## 7. 构建与运行

**VCS**

```bash
vcs -full64 -sverilog -ntb_opts uvm-1.2 -timescale=1ns/1ps -debug_pp \
    -CFLAGS "-std=gnu11 -O2 -I../shared" -LDFLAGS "-lpthread" \
    ../shared/bridge_abi.h sim/bridge/dpi_bridge.c \
    sim/sv/dpi_bridge.sv sim/sv/axi_item.sv sim/sv/axi_master_agent.sv \
    sim/sv/axi_slave_ddr.sv sim/sv/uvm_env.sv sim/sv/tb_top.sv \
    dut/usb3_ctrl_rtl.v ... \
    -o simv
```

**QEMU**

```bash
cd qemu && meson setup build --target-list=aarch64-softmmu && ninja -C build
```

**运行**

```bash
# 1) 建 shm 与 RAM 后端
rm -f /dev/shm/uvm_bridge /dev/shm/uvm_ram
qemu-system-aarch64 -M virt -cpu cortex-a57 -smp 1 -m 1024 \
  -accel tcg,thread=single -icount shift=3,sleep=off -nographic \
  -object memory-backend-file,id=ram,size=1024M,mem-path=/dev/shm/uvm_ram,share=on \
  -machine memory-backend=ram ...
```

> 顺序：simv 先起（attach shm、复位 DUT、置 ready），QEMU 后起（attach 已存在的 shm）。
> 若 QEMU 先起，需由 QEMU 创建 shm（加一个 `-object` 或由 `axi-proxy` 首次打开时创建），
> 一期约定 **simv 先起**，`run.sh` 里用 `sleep`/检查 `ready` 保证。

---

## 8. 验证计划（首期）

| 阶段 | 测试 | 通过判据 |
|---|---|---|
| T0 | C 桩 + QEMU HMP `xp` | `xp /1wx 0xe000000` 得 `0xdeadbeef`；写触发桩打印 |
| T1 | bare-metal ARM64 读/写寄存器 | 读回正确，写后能读回（用 DUT 寄存器模型或寄存器 bank） |
| T2 | UVM 侧 AXI 时序 | 波形里 AW/W/B、AR/R 合规；SVA 无报错 |
| T3 | DTB + guest Linux `devmem` | `/dev/mem` 读写一致；`/proc/device-tree` 节点存在 |
| T4 | DMA + 中断 | guest 写 doorbell → DMA 读 TRB → 写 event → 中断计数 +1 |
| T5 | USB3 侧接入（VIP/模型） | `lsusb` 枚举；或最少 `xhci` 驱动 probe 成功 |

---

## 9. 风险 / 待决

| 风险 | 缓解 |
|---|---|
| QEMU 命令行不能把 sysbus IRQ 接到 GIC | 改 `hw/arm/virt.c` 固定例化并连线（一期接受改 1 个 upstream 文件） |
| `-bios none -S` 下 HMP `xp` 是否走 device MMIO | T0 第一步实测；不行就上 bare-metal 镜像 |
| futex 在 shm 上跨进程唤醒失效 | 保留 `usleep(20)` 退路，可运行时配置 |
| 单线程 TCG 下 BH 延迟（guest 死循环时） | 依赖 `icount` 周期性让出；必要时改 `async_run_on_cpu` |
| SV 侧 AXI 握手写得不对（`bready` 时机、AW/W 乱序） | 用 AXI SVA checker 抓；driver 先写最简单的阻塞模式 |
| shm 版本错配 | `magic/version/struct_size` 校验，attach 失败即 fatal |
| 首期 guest kernel/initramfs 未定 | 不在本方案范围，后续单独定 |

---

## 10. 公开参考实现（网络调研，2026-xx 整理）

同类方案已有多个公开实现，架构与本方案高度一致，可作对照与背书：

| 项目 | 路线 | 关键点 | 可借鉴 |
|---|---|---|---|
| **LiteX QEMU co-sim**（PR #2468, 2026） https://enjoy-digital.github.io/posts/qemu-litex-cosim/ | QEMU 跑 CPU，Verilator 跑 SoC，TCP 桥 | 固定 32 字节报文；`op` 0=read/1=write/2=IRQ poll；**响应里附带中断位图**；main RAM 用 `memory-backend-file` 共享（DMA 一致）；阻塞单拍 MMIO，无 burst | IRQ 随响应附带；协议极简 |
| **Stony Brook VM-HDL Co-Sim**（arXiv 2501.14815 / TR839） | QEMU PCIe 伪设备 ↔ ZeroMQ ↔ HDL 侧 PCIe simulation bridge（AXI slave/master + irq pin），VCS | **每周期 poll 通道**；QEMU 侧把通道 fd 注册进 main loop 处理 HDL→VMM 的访问/中断；数据：host→device 读 RTT 实际 0.85µs / 仿真 72.4ms；应用 32µs / 6.02s；调试迭代 25× 快；明确“仿真时间≠真实时间，不能做性能评估” | AXI 侧桥接形态、fd 注册模式、性能预期 |
| **qemu2sv**（SVHackathon2014B） https://github.com/SVHackathon2014B/qemu2sv | QEMU `hw/char` socket 设备 + SV `import "DPI-C" context function` 轮询 + `export "DPI-C" function` 回调 | SV 主动 `socket_start()`；C 再调回 SV 导出函数。仅单笔读写、无 burst/irq、无时间同步 | 最小可跑示例；`context import` + export function 混合模式 |
| **texane/vpcie** | QEMU PCIe 请求转发（TCP）+ GHDL/VHDL 设备 | 早期方案，PCIe 层转发 | 历史参考 |
| **Xilinx systemctlm-cosim-demo / libsystemctlm-soc** | QEMU(remote-port 补丁) ↔ SystemC TLM ↔ RTL | 即第二篇专利的 TLM 路线；已在本目录 | 若将来要走 TLM 路线 |
| **cosim-gen**（FZI） | FIRRTL/hw → SystemC 模型 → remote-port → QEMU | 自动生成 | 自动化思路 |
| **Aldec QEMU Bridge + AXI BFM**（商业） | QEMU ↔ TLM↔AXI BFM ↔ Riviera-PRO | 事务级、带 transaction recorder | 产品形态参考 |
| **Synopsys DVCon《C you on the faster side》** | DPI 性能与线程规范 | export 总是 context；**imported function 不能调 exported task；context imported task 才能调 exported task**；少调用/窄类型/64bit 友好、避免 4-state & packed；C 侧多线程 | DPI 写法准则 |
| **asicpoint DPI 访谈** | IEEE 1800-2017 §35.8/§35.9 | context import task → exported task 可等待；disable 协议返 1 + `svAckDisabledState`；Verilator 5.052 拒绝 timed export | C→SV 的准确边界 |
| **pulpino `tb/mem_dpi.svh`** | `import "DPI-C" function int mem_poll(...)` | 典型的 SV 轮询 C 队列样例 | 接口形态 |

### 对本方案的校准

1. **pull / 阻塞单拍 MMIO / 共享内存 RAM / 每周期 poll** —— 四个公开实现都这么做，决策确认无误。
2. **中断可达性**：LiteX 用“IRQ poll” op 让 QEMU 主动问；Stony Brook 把 fd 注册进 QEMU main loop。我们两者都做：
   `eventfd` 异步唤醒 + **每个响应里附带 `irq_level`**（采纳 LiteX 做法，减少漏报）。
3. **性能预期**：Stony Brook 实测每笔读仿真时间 72.4ms、应用 32µs→6.02s；
   LiteX 内存测试 0.15s vs Verilator 15.3s（100×）。→
   **只做功能性验证，不做性能评估**；guest 用极小 initramfs，避免 systemd/长启动。
4. **没有找到任何公开材料解决我们剩下的部分**：AXI slave responder 的 outstanding/ID/乱序、
   USB3/eMMC/SDIO 器件侧模型、icount 时间对齐与确定性 —— 这些是本项目要自研的。
