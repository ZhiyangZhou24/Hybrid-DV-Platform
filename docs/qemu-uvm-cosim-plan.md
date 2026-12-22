# QEMU → UVM 软硬协同仿真平台：工程落地方案

> 目标：QEMU 里跑真实 guest Linux + 真实设备驱动，UVM 里跑 DUT，
>      寄存器访问走 DPI/共享内存桥，DMA 走共享内存，中断反向注入。
> 本期范围：AXI 上的 DUT（xHCI / eMMC / SDIO），每次仿真一个 DUT。

## 0. 关键决策（已定，不再讨论）

| 决策 | 选择 | 理由 |
|---|---|---|
| 调用方向 | **全部 SV→C（`import "DPI-C"`）**，SV 每拍 poll | 无 C→SV 线程上下文问题；C 侧阻塞是纯内存操作 |
| 事务粒度 | 寄存器口**单笔**（QEMU MMIO 天然阻塞单发）；DMA 不经桥 | 复杂度放在 SV 侧 AXI responder，不放在桥上 |
| DMA 内存 | QEMU `memory-backend-file,share=on` 与 UVM DDR responder **同一块 mmap** | 数据面零跨语言调用；避免 SV 线程回调 QEMU 地址空间 |
| 中断 | DUT irq → SV 检测 → 写 shm + `write(eventfd)` → QEMU irq 线程 → `aio_bh_schedule_oneshot` → `qemu_set_irq` | 反向路径也能纯 SV→C 承载 |
| 虚拟平台 | aarch64 `virt` 机；DTB 用 `dumpdtb` → `dtc` 加节点 → `-dtb` | 不写 MachineClass；DTB 替代 BIOS 枚举 |
| QEMU 加速 | `-accel tcg,thread=single -smp 1 -icount shift=3,sleep=off` | vCPU 阻塞安全、可确定性重启 |
| 中间层 | **不做 TLM / SystemC** | 无现成 SystemC 模型；扁平化少一层调试面 |
| QEMU 版本 | 本树 v11.2.0-rc1（vanilla，无 remote-port 补丁） | 扁平方案不需要 remote-port |

## 1. 目录 / 文件清单

```
qemu/                                       （在本地分支改，upstream 文件尽量少动）
  include/hw/misc/axi-proxy.h     新增 ~50 行
  hw/misc/axi-proxy.c             新增 ~250 行
  hw/misc/Kconfig                 + CONFIG_AXI_PROXY
  hw/misc/meson.build             + system_ss.add(...)
  hw/arm/virt.c                   + 1 行 machine_class_allow_dynamic_sysbus_dev(mc, TYPE_AXI_PROXY)

shared/
  bridge_abi.h                    共享内存 ABI（QEMU 与 dpi_bridge.c 共用，纯 C）

sim/
  bridge/dpi_bridge.c             DPI-C 实现（被 simv 链接）
  bridge/dpi_bridge.h
  bridge/test_bridge.c            无 VCS 时的 C 桩（扮演 SV 端）
  sv/dpi_bridge.sv                uvm_component：poll + irq 监测
  sv/axi_item.sv                  AXI 事务类
  sv/axi_master_agent.sv          S_AXI driver（地址/数据/B 通道握手）
  sv/axi_slave_ddr.sv             M_AXI responder + mmap DDR
  sv/uvm_env.sv, sv/tb_top.sv
  Makefile, run.sh

tools/
  mkdtb.sh                        dumpdtb → dts → 插入节点 → dtb
  run_qemu.sh                     启动命令模板
```

## 2. 接口契约

### 2.1 共享内存 ABI（`shared/bridge_abi.h`）

```c
#define BRIDGE_MAGIC   0x55564D42u   /* 'UVMB' */
#define BRIDGE_VERSION 1
#define BRIDGE_MAX_DEV 8

/* AXI 响应编码，与 axi_item.resp 一致 */
enum { AXI_RESP_OKAY=0, AXI_RESP_EXOKAY=1, AXI_RESP_SLVERR=2, AXI_RESP_DECERR=3 };

typedef struct {
    uint32_t magic, version, struct_size, n_dev;
    uint32_t ready;                 /* SV attach 完成后置 1 */
    uint64_t ram_base, ram_size;    /* guest 物理地址基址/大小（DMA 地址换算用） */
    int32_t  notify_fd;             /* eventfd，SV 写它唤醒 QEMU */
    uint32_t pad0;

    struct {
        /* QEMU 写、SV 读 */
        volatile uint32_t req_seq;
        uint32_t addr;              /* 相对寄存器窗口基址的偏移 */
        uint32_t size;              /* 1/2/4/8 */
        uint32_t is_write;
        uint32_t pad1;
        uint64_t wdata;
        /* SV 写、QEMU 读 */
        volatile uint32_t rsp_seq;  /* == req_seq 表示完成 */
        volatile uint32_t resp;     /* AXI_RESP_* */
        uint64_t rdata;
        /* 中断电平 */
        volatile uint32_t irq_level;
        uint32_t pad2;
    } dev[BRIDGE_MAX_DEV];
} BridgeHeader;
```

约定：
- 内存序：`req_seq` 用 release 发布，`rsp_seq` 用 release 写、acquire 读（C11 `__atomic`）。
- 一次只有一笔 outstanding（per dev），够用；将来要并发再加队列。
- `addr` 是**窗口内偏移**，SV 端不用知道 guest 地址；只有 DDR responder 需要 `ram_base`。
- ABI 改动必须同时重编 QEMU 和 simv；attach 时校验 `magic + version + struct_size`。

### 2.2 DPI 函数（全部 `import "DPI-C"`，SV→C）

```c
int    dpi_bridge_attach(const char *path, int dev);   /* mmap + 校验，返回 0 成功 */
int    dpi_bridge_ready(int dev);                      /* 置 ready=1，QEMU 侧放行 */
int    dpi_bridge_poll(int dev, int *seq, int *addr, int *size,
                       int *is_write, long long *wdata); /* 有新请求返回 1 */
void   dpi_bridge_rsp(int dev, int seq, long long rdata, int resp);
void   dpi_bridge_set_irq(int dev, int level);
long long dpi_bridge_ram_base(int dev);
long long dpi_bridge_ram_size(int dev);
void  *dpi_bridge_ram_ptr(int dev);                    /* 仅供 C 侧/调试用 */
```

### 2.3 QEMU 侧：axi-proxy

- `MemoryRegionOps` 用 `.read_with_attrs/.write_with_attrs`，返回 `MemTxResult`
  （`resp != OKAY` → `MEMTX_ERROR` → guest data abort）。
- `.valid/.impl` 允许 1..8 字节访问。
- `realize` 里：`memory_region_init_io` + `sysbus_init_mmio` + `sysbus_init_irq`
  + attach shm + 起 irq 线程。
- 读/写回调：填 slot → `req_seq++`(release) → 自旋/futex 等 `rsp_seq == req_seq` → 返回。
- irq 线程：`read(notify_fd)` → `aio_bh_schedule_oneshot()` → BH 里 `qemu_set_irq(s->irq, irq_level & 1)`。
- 可选控制寄存器：窗口最后一个 4K 页留作 bridge ctrl（复位 DUT / 上报状态），二期再加。

### 2.4 SV 侧：dpi_bridge

```sv
class dpi_bridge extends uvm_component;
  axi_master_driver drv;          // 直接调 driver.do_transfer()，绕过 sequencer
  task run_phase();
    fork
      forever begin               // 请求服务
        @(posedge vif.axi_clk);
        if (dpi_bridge_poll(dev, seq, addr, size, wr, wdata)) begin
          item = axi_item::new(addr, size, wr, wdata);
          drv.do_transfer(item);  // 真实 AXI 时序，耗多个周期
          dpi_bridge_rsp(dev, seq, item.rdata, item.resp);
        end
      end
      forever begin               // 中断电平监测
        @(posedge vif.axi_clk);
        if (vif.irq !== last_irq) dpi_bridge_set_irq(dev, vif.irq);
      end
    join
  endtask
endclass
```

### 2.5 启动顺序

1. SV `initial`：`dpi_bridge_attach()`，清 slot，复位 DUT N 拍，释放，`dpi_bridge_ready()`，开始 poll。
2. QEMU：axi-proxy `realize` attach shm（不存在则创建 header + eventfd），起 irq 线程；
   vCPU 在第一次 MMIO 时阻塞等待 `ready`。
3. guest 第一条寄存器访问 → 桥 → UVM。

## 3. 里程碑

| # | 内容 | 工期 | 验收命令 / 判据 |
|---|---|---|---|
| **M0** | `bridge_abi.h` + `dpi_bridge.c` + `test_bridge.c`（C 桩扮演 SV） | 0.5d | `gcc test_bridge.c -o t && ./t` —— 两个进程通过 shm 完成 req/rsp 往返，seq/rdata 正确 |
| **M1** | `axi-proxy.c` + Kconfig/meson + virt.c 一行；HMP `xp` 触发真实 MMIO | 1–2d | `qemu-system-aarch64 -M virt -bios none -S -device axi-proxy,dev-id=0,base=0xe000000,size=0x10000 -monitor stdio`，HMP `xp /1wx 0xe000000` 打印 C 桩返回的 `0xdeadbeef`；`xp /1wx` 写触发 stub 打印 addr/data |
| **M2** | SV 侧：`dpi_bridge.sv` + `axi_master_agent.sv` + 一个寄存器 bank 当 DUT；guest 用 bare-metal ARM64 小程序 | 2–3d | VCS 仿真里日志 `[DPI] seq=.. t=.. addr=..` 与 driver 的 AXI 波形对齐；读回值正确；guest 写→DUT 收到 |
| **M3** | DTB 流程 + guest Linux（aarch64 kernel + initramfs） | 3–5d | guest 里 `devmem 0xe000000` 读值正确；写后回读一致；`/proc/device-tree` 有节点 |
| **M4** | 共享内存 DDR + DUT DMA + 中断反向注入 | 3–5d | guest 写 doorbell → DUT 读描述符/写回 → 拉 irq → guest ISR 命中（`/proc/interrupts` +1），数据比对正确 |
| **M5** | 接真实 DUT（先 eMMC 或 SDIO，最简器件侧模型） | 视 RTL | `lsblk` 看到盘 / `mmc_test` 通过；或 xHCI + `lsusb` 枚举 |
| **M6** | 问题复现 + 日志对齐 + 回归 | 持续 | 能在协同平台复现一个 FPGA 原型 bug，Verdi + 日志定位到 DUT 信号 |

依赖：M2 需要 VCS；M3 需要 aarch64 交叉工具链 + kernel/initramfs；M5 需要器件侧模型。

## 4. 工程要点 / 坑

1. **没有 VCS 时也能开发 QEMU 侧**：`test_bridge.c` 扮演 SV 端（读 shm、回 0xdeadbeef），
   先把 QEMU 侧全部逻辑验证干净。VCS 只影响 M2 之后的联调。
2. **`-bios none -S` 下 HMP `xp` 是否走 `MemoryRegionOps`**：M1 第一步先实测；
   若不行，直接上 bare-metal ARM64 镜像（几条 MMIO 指令）做 M2。
3. **HMP `xp` 是 4 字节对齐**，proxy 的 `.valid` 要接受 1/2/4/8。
4. **guest abort**：`SLVERR/DECERR` 必须返回 `MEMTX_ERROR`，不能返回 0。
5. **DMA 地址 = guest 物理地址**；`virt` 的 RAM base 用 `dumpdtb` 看 `/memory` 节点确认。
6. **DUT 复位 ≠ guest 重启**：guest `reboot` 不会复位 DUT；二期用保留偏移做 ctrl。
7. **确定性**：`-icount shift=3,sleep=off` + `thread=single`；QEMU 侧别用墙钟 timer。
8. **日志对齐**：`dpi_bridge_rsp` 打 `[DPI] seq=%08x t=%0t`，QEMU 侧 `-d trace` 里带同一个 seq，
   Verdi 里可按时间点跳转。
9. **不要在 SV 线程调 QEMU 地址空间**（`address_space_rw`）：会和阻塞在 `MemoryRegionOps`
   里的 vCPU 抢 BQL 死锁；DMA 只走共享内存。
10. **DTB 的 compatible 必须是内核真实驱动的字符串**（`generic-xhci` / `snps,dw-mshc` …），
    capability 位（`bus-width`、`cap-mmc-highspeed` 等）决定 guest 走哪个速率模式。

## 5. 待确认

- [ ] 仿真器确定是 VCS？（easyUVM/Makefile 里是 `vcs -full64 -sverilog ... -dpi`）
- [ ] 第一个真实 DUT：eMMC 还是 SDIO？（哪个 RTL 先到位 / 是否有器件侧模型）
- [ ] 是否有 aarch64 交叉工具链 + guest kernel 镜像来源
- [ ] 是否接受改 `hw/arm/virt.c` 一行（替代方案：自带一个最小 MachineClass）
- [ ] 寄存器窗口的 guest 物理地址（建议 0xe000000 起，避开 virt 机的已有设备）
