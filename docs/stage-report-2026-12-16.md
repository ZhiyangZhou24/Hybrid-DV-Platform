# QEMU + UVM 软硬协同仿真平台 —— 阶段性报告（M0–M4）

| 项目 | 内容 |
|---|---|
| 日期 | 2026-12-16 |
| 范围 | 公共平台搭建：QEMU axi-proxy ↔ 共享内存 ↔ DPI-C ↔ VCS/UVM；占位 DUT（寄存器 bank）；bare-metal guest（MMIO + GICv3 中断）；AXI slave / DDR responder + 共享内存 DDR |
| 仿真器 | Synopsys VCS O-2018.09-SP2_Full64（内置 UVM 1.1d，`-ntb_opts uvm`） |
| QEMU | 本地 `qemu/` v10.2.4（clean）+ `qemu-uvm-proxy-v10.2.4.patch`（已应用并编译） |
| Guest | AArch64 bare-metal（clang 18 `--target=aarch64-none-elf` + lld 19 编译） |
| 目标 DUT（后续） | USB3.0 控制器（xHCI）：S_AXI 寄存器口 + M_AXI DMA 口 + irq + USB3 链路侧 |

---

## 0. 摘要与状态

本阶段打通了完整的“QEMU 虚拟平台 ↔ SystemVerilog/UVM 仿真器”协同仿真基础平台，并用多组自动化测试验证：

| 里程碑 | 内容 | 状态 | 验证方式 |
|---|---|---|---|
| M0 | 共享内存 ABI + `dpi_bridge` C 库 + C 测试桩 | ✅ 完成 | `./bridge/test_bridge --selftest` → `selftest: PASS` |
| M1 | QEMU `axi-proxy` 设备（MemoryRegionOps + futex 阻塞 + irq 采样）+ `virt` 机器集成 | ✅ 完成（本地 QEMU v10.2.4 上重基于） | `xp /1wx 0x0e000000` → `0xdeadbeef` |
| M2 | SV/UVM 侧 `dpi_bridge.sv` + AXI master agent + 占位 DUT（`regbank_dut`） | ✅ 完成 | `make smoke` → `M2 SMOKE: PASS` |
| M3 | bare-metal AArch64 guest：MMIO 读/写（4B/8B） | ✅ 完成（Linux 未做） | `make guest-smoke` → `GUEST SMOKE: PASS` |
| M3/M4 | bare-metal GICv3 中断：同步中断 + 延迟中断（WFI 异步唤醒） | ✅ 完成 | `make irq-smoke` → `IRQ SMOKE: PASS` |
| M4 | AXI slave / DDR responder + 共享内存 RAM（`/dev/shm/uvm_ram`） | ✅ 完成（单元测试 + QEMU 共享 RAM 一致性） | `make ddr-unit` / `make ddr-share` → PASS |
| M5 | 真实 USB3 DUT / VIP 接入、DUT `M_AXI` DMA 接入 | ⏳ 待做 | — |
| M3+ | Linux guest + DTB + 驱动 probe | ⏳ 待 kernel 源码/工具链/initramfs | — |

### 已验证的关键结论

1. **所有跨语言调用都是 SV → C**（`import "DPI-C"`），没有 `export "DPI-C"`：vCPU 在 QEMU 的 C 代码里用 futex 阻塞，SV 侧每拍轮询共享内存、驱动 AXI 时序后再调 C 函数写回响应并 `futex_wake`。
2. **控制面与数据面分离**：寄存器访问走 432 字节共享内存槽（`/dev/shm/uvm_bridge`）；DMA 数据面直接共享 guest RAM（`/dev/shm/uvm_ram`），不经过 DPI 事务桥。
3. **中断支持两种触发路径**：MMIO 事务返回时采样 + 10 µs 虚拟定时器采样，可覆盖 CPU 忙/闲（WFI）两种场景；GICv3 SPI 48 对应 INTID 80，EL1 中断处理正常。
4. **AArch64 bare-metal guest 已能运行真实 CPU 指令**：`MMIO load/store → QEMU TCG → axi-proxy → 共享内存 → DPI → SV AXI driver → DUT` 全链路验证通过。

---

## 1. 总体架构

![Architecture](figures/architecture.svg)

### 1.1 进程 / 线程 / 内存模型

| 进程 | 角色 | 关键点 |
|---|---|---|
| **QEMU** `qemu-system-aarch64` | 运行 guest CPU（TCG）+ `axi-proxy` sysbus 设备 + GICv3 + guest RAM | vCPU 在 `MemoryRegionOps` 中以 futex 阻塞等待响应；每笔事务后及每 10 µs 虚拟定时器采样 `irq_level`；guest RAM 由 `memory-backend-file` 提供（`share=on`） |
| **simv**（VCS，单线程） | 运行 UVM 环境、AXI master agent、DUT（当前占位）、AXI slave/DDR responder | 每个 `posedge aclk` 调 `dpi_bridge_poll()`；完成 AXI 事务后调 `dpi_bridge_rsp()`；`irq` 变化时调 `dpi_bridge_set_irq()` |

两个进程通过 **两个共享内存文件**（`mmap MAP_SHARED`）通信：

| 共享内存 | 用途 | 大小/结构 |
|---|---|---|
| `/dev/shm/uvm_bridge` | 控制面：寄存器读写的请求/响应槽 + 中断电平 | `BridgeHeader`(432 B) + `BridgeDev[8]`(每槽 48 B) |
| `/dev/shm/uvm_ram` | 数据面：guest RAM 镜像，CPU 与 DDR responder 共享同一物理页 | 可配（测试用 1 MiB / 256 MiB） |

### 1.2 关键设计约束

- **SV 是唯一的主动方**：DPI 方向全部是 SV → C 的 `import "DPI-C"`。QEMU 侧从不回调仿真器，因此不存在“外部线程重入仿真内核”的未定义行为。
- **vCPU 阻塞语义**：`axi_proxy_xfer()` 写槽、`req_seq++`（release）、然后 `FUTEX_WAIT` 在 `rsp_seq` 上；SV 侧写回 `rdata/resp` 后 `rsp_seq = seq`（release）并 `FUTEX_WAKE`。
- **错误响应**：`resp != AXI_RESP_OKAY` 时 `axi_proxy_xfer()` 返回 `MEMTX_ERROR`，guest 收到 data abort；`SLVERR(2)` 与 `DECERR(3)` 都会触发。
- **中断通知**：SV 写 `irq_level`，QEMU 在每笔事务返回前调用 `axi_proxy_update_irq()`，并用 `QEMU_CLOCK_VIRTUAL` 10 µs 定时器周期采样（`axi_proxy_irq_tick`），再 `qemu_set_irq()`。
- **确定性**：当前测试未启用 `-icount`（QEMU 虚拟时钟按宿主时间推进）；`-icount` 与确定性/时间对齐是后续工作。
- **GIC 版本**：QEMU `virt` 对 ≤8 vCPU 默认 GICv2（`finalize_gic_version_do`）；所有测试脚本显式传 `-machine virt,uvm-proxy=on,gic-version=3`。

---

## 2. 数据通路与事务流程

![Data paths](figures/flows.svg)

### 2.1 ① 寄存器访问（控制面）

```
guest (MMIO load/store, 4B/8B)
  → QEMU TCG address_space_rw()
  → axi-proxy MemoryRegionOps
      · 填 BridgeDev{is_write, addr, size, wdata}，req_seq++ (release)
      · futex_wait(rsp_seq == seq)   // 阻塞 vCPU 线程
  → simv @(posedge aclk) dpi_bridge_poll() 发现 req_seq != rsp_seq
      · axi_item → axi_master_driver.do_transfer()
      · S_AXI AW/W/B 或 AR/R 握手 → DUT 寄存器读写
      · dpi_bridge_rsp(seq, rdata, resp)：写 rdata/resp，rsp_seq=seq (release)，futex_wake
  → QEMU vCPU 醒来：resp==OKAY 返回 rdata；否则 MEMTX_ERROR（guest abort）
```

### 2.2 ② DMA 数据通路（共享 RAM）

```
guest 在 guest RAM（= /dev/shm/uvm_ram）中准备描述符/数据
  DUT.M_AXI（master，M5 待接） → axi_slave_ddr.sv
      · INCR/FIXED/WRAP、wstrb、窄传输、AW/W 独立队列、outstanding AR、按 ID 乱序
      · 4K 越界 → SLVERR；地址越界 → DECERR
      · 通过 DPI RAM accessor（dpi_bridge_ram_valid/read64/write64）读写 mmap 的 /dev/shm/uvm_ram
  → 与 QEMU guest RAM 是同一份物理页（memory-backend-file, share=on）
```

> 当前 `regbank_dut` 占位还没有 `M_AXI` 口；`axi_slave_ddr` 已通过独立测试台 `ddr_tb.sv` 验证，QEMU 侧 `memory-backend-file` 共享一致性通过 `ddr-share` 验证。M5 接入真实 USB3 DUT 的 `M_AXI` 后即形成上图实线闭环。

### 2.3 ③ 中断通路

```
DUT irq（0x40 写 1 立即拉高；或 0x48 写 N 后延迟 N 个 aclk 拉高）
  → dpi_bridge.sv irq_loop @(posedge aclk)：电平变化 → dpi_bridge_set_irq(dev, level)
      · 写 BridgeDev.irq_level
  → QEMU axi-proxy：
      · 每笔事务返回前 axi_proxy_update_irq()
      · 周期定时器（10 µs 虚拟时间）axi_proxy_irq_tick()
      · qemu_set_irq(s->irq, irq_level & 1)
  → GICv3：SPI 48（输入线 index 48 → INTID 48+32=80）→ EL1 IRQ 异常
  → 向量表 0x280（Current EL with SPx, IRQ）→ irq_handler()
      · ICC_IAR1_EL1 = 80
      · 写 DUT 0x40=0 清中断；写 ICC_EOIR1_EL1=80
  → 打印 [guest] IRQ PASS
```

验证了两种触发：
- **Phase 1**：写入 `0x40=1` 引发中断（vCPU 事务返回时已经 pending，直接进入 handler）。
- **Phase 2**：`0x48 = 500000`（延迟中断）+ `daifset #2` 屏蔽 IRQ + `wfi`；在 CPU 停机期间，QEMU 的 10 µs 周期定时器从共享内存采到 `irq_level=1` → `qemu_set_irq` → 唤醒 CPU；解除屏蔽后进入 handler。

---

## 3. 关键设计细节

### 3.1 共享内存 ABI（`shared/bridge_abi.h`）

- 魔数 `BRIDGE_MAGIC = 0x55564D42`（'UVMB'），版本 `1`，`BRIDGE_MAX_DEV = 8`。
- 结构按字节精确布局，并用 `static_assert` 固定：`sizeof(BridgeDev) == 48`，`sizeof(BridgeHeader) == 432`。

`BridgeDev`（每设备 48 B）：

| 偏移 | 字段 | 写入方 | 说明 |
|---|---|---|---|
| +0 | `req_seq` (volatile u32) | QEMU | 请求序号，`req_seq++` 发布（release） |
| +4 | `is_write` | QEMU | 1=写，0=读 |
| +8 | `addr` | QEMU | 相对寄存器窗口基址的偏移 |
| +12 | `size` | QEMU | 访问字节数：1/2/4/8 |
| +16 | `wdata` (u64) | QEMU | 写数据（低位有效） |
| +24 | `rsp_seq` (volatile u32) | SV | 响应序号，`= req_seq` 表示完成（release） |
| +28 | `resp` (volatile u32) | SV | AXI_RESP_OKAY=0 / EXOKAY=1 / SLVERR=2 / DECERR=3 |
| +32 | `rdata` (u64) | SV | 读数据 |
| +40 | `irq_level` (volatile u32) | SV | 中断电平 0/1 |
| +44 | `pad2` | — | 对齐 |

`BridgeHeader`（432 B）：`magic(+0)`、`version(+4)`、`struct_size(+8)`、`n_dev(+12)`、`ready(+16)`、`pad0(+20)`、`ram_base(+24)`、`ram_size(+32)`、`pad1(+40)`、`pad2(+44)`、`dev[8](+48)`。

约定：
- 单槽单 outstanding；一次只允许一笔寄存器事务。
- 内存序：`__atomic_*` release/acquire。
- attach 时校验 `magic + version + struct_size`，防止 QEMU / simv 版本错配。
- `ram_base/ram_size` 用于 DDR responder 的 GPA → 共享文件偏移换算。

### 3.2 QEMU 侧：`axi-proxy`（`qemu/hw/misc/axi-proxy.c`，约 260 行）

设备属性：

| 属性 | 默认 | 说明 |
|---|---|---|
| `dev-id` | 0 | 对应 `BridgeDev` 槽号 0..7 |
| `size` | 0x10000 | 寄存器窗口大小（64 KiB） |
| `shm-path` | `/dev/shm/uvm_bridge` | 桥共享内存路径 |

实现要点：
- `MemoryRegionOps` 使用 `.read_with_attrs` / `.write_with_attrs`，返回 `MemTxResult`；`size` 只接受 1/2/4/8。
- `axi_proxy_xfer()`：填槽 → `req_seq++`（release）→ `syscall(SYS_futex, &rsp_seq, FUTEX_WAIT, ...)` 循环等待；返回 `rdata`；`resp != OKAY` 时返回 `MEMTX_ERROR`。
- `realize`：`memory_region_init_io` + `sysbus_init_mmio` + `sysbus_init_irq` + attach shm + 创建 `irq_timer`（`QEMU_CLOCK_VIRTUAL` + 10 µs 周期）。
- IRQ：`axi_proxy_update_irq()` 读 `slot->irq_level & 1`，变化时 `qemu_set_irq()`；在 `axi_proxy_xfer()` 末尾和 `axi_proxy_irq_tick()` 中调用。
- `unrealize`：释放定时器、`munmap` 共享内存。
- 支持 `-device` 方式或由 `virt` 机器固定生成。

`virt` 机器集成（重基于 v10.2.4 的改动，见 `qemu/qemu-uvm-proxy-v10.2.4.patch`）：
- 新增机器属性 `-machine virt,uvm-proxy=on`（`VirtMachineState.uvm_proxy`）。
- `create_uvm_proxy()`：窗口基址 **`0x0e000000`**、大小 `0x10000`、IRQ 接 `qdev_get_gpio_in(vms->gic, 48)`；在 `create_gic()` 之后例化。
- 宏：`VIRT_UVM_PROXY_BASE 0x0e000000`、`VIRT_UVM_PROXY_SIZE 0x10000`、`VIRT_UVM_PROXY_IRQ 48`。
- `hw/misc/Kconfig` 新增 `config AXI_PROXY`（`default y`），`hw/misc/meson.build` 添加源文件。
- `include/hw/misc/bridge_abi.h` 是指向 `../../../../shared/bridge_abi.h` 的 symlink（需保持 `<top>/qemu` 与 `<top>/shared/bridge_abi.h` 同级）。

GIC 映射说明：QEMU `arm_gicv3` 的 `gicv3_set_irq()` 对输入线 `irq` 映射到 `irq + GIC_INTERNAL(32)`；因此 `qdev_get_gpio_in(vms->gic, 48)` 对应 **SPI 48 / INTID 80**。

### 3.3 DPI-C 层（`sim/bridge/dpi_bridge.c/.h`）

全部函数都是 SV 侧 `import "DPI-C"`（声明集中于 `sim/sv/cosim_dpi.svh`）：

| 函数 | 说明 |
|---|---|
| `dpi_bridge_attach(path, dev)` | `open`/`ftruncate`/`mmap` `/dev/shm/uvm_bridge`；校验/初始化 header；绑定槽；返回 0 成功 |
| `dpi_bridge_ready(dev)` | 置 `header->ready = 1`（DUT 复位释放后由 SV 调用） |
| `dpi_bridge_poll(dev, &seq, &addr, &size, &is_write, &wdata)` | 检查 `req_seq != rsp_seq`；有请求返回 1 |
| `dpi_bridge_rsp(dev, seq, rdata, resp)` | 写 `rdata/resp`，`rsp_seq = seq`（release），`FUTEX_WAKE` |
| `dpi_bridge_set_irq(dev, level)` | 写 `irq_level` |
| `dpi_bridge_set_ram(base, size)` | 设置 `BridgeHeader.ram_base/ram_size` |
| `dpi_bridge_ram_map(path)` | `mmap` `/dev/shm/uvm_ram`（映射前需已 `set_ram`） |
| `dpi_bridge_ram_ptr/base/size` | 返回映射指针/基址/大小 |
| `dpi_bridge_ram_valid(off, len)` | 检查 `[off, off+len)` 是否在共享 RAM 内 |
| `dpi_bridge_ram_read64(off)` | 从共享 RAM 读 8 字节（little-endian 组装） |
| `dpi_bridge_ram_write64(off, data, strb)` | 按 `strb` 掩码写 8 字节 |

另有 `sim/bridge/test_bridge.c`：C 测试桩（扮演 SV 端），`--selftest` 做双进程 shm 往返验证；也可作为 M1 的 QEMU 端服务桩（偏移 0 返回 `0xdeadbeef`，支持 `SLVERR`）。

### 3.4 SV / UVM 侧（`sim/sv/`）

| 文件 | 说明 |
|---|---|
| `cosim_dpi.svh` | 所有 `import "DPI-C"` 声明（控制面 + RAM accessor） |
| `axi_if.sv` | 64-bit AXI4 接口（AW/W/B/AR/R 全部信号）+ `irq_if`；master 输出默认 0 |
| `axi_item.sv` | 单拍事务对象：`is_write/addr/size(log2)/wdata/rdata/resp` |
| `axi_master_agent.sv` | `axi_master_driver`：单拍 AXI 读写握手；按 `addr[2:0]` 做 byte-lane 移位与 `wstrb` 生成；`axi_master_agent` 封装 |
| `dpi_bridge.sv` | `uvm_component`：`run_phase` 中 `dpi_bridge_attach` → 等 `aresetn` → `dpi_bridge_ready` → `fork poll_loop / irq_loop`；支持 plusargs `DPI_SHM/DPI_DEV/DPI_RAM/DPI_RAM_BASE/DPI_RAM_SIZE` |
| `regbank_dut.sv` | 占位 DUT：4 KiB 寄存器 bank，AXI4 slave，64-bit：`0x00` 读 `0xdeadbeef`、`0x10..` RW 寄存器、`0x40` bit0 控制 irq、`0x48` 写 N 表示 N 个 aclk 后拉高 irq、`offset >= 0x1000` 返回 `SLVERR`；支持 INCR 多拍 |
| `uvm_env.sv` | `cosim_env`：创建 `axi_master_agent` 与 `dpi_bridge`，`connect_phase` 把 `agent.drv` 赋给 `bridge.drv` |
| `m2_smoke_test.sv` | 冒烟 test：只保持 objection，不主动发激励（激励全部来自 QEMU） |
| `tb_top.sv` | 250 MHz `aclk`（4 ns 周期）、20 拍复位、实例化 `regbank_dut`、`config_db` 注入 `s_axi_vif`/`irq_vif`、`run_test()` |
| `axi_slave_ddr.sv` | AXI4 slave / DDR responder（约 360 行）：AW/W/AR 队列；INCR/FIXED/WRAP；`wstrb`；多 outstanding AR + 按 ID 乱序完成；4K 跨界→SLVERR；越界→DECERR；后端用 DPI RAM accessor；plusargs `DDR_RD_LATENCY`/`DDR_ID_LAT_STEP` |
| `ddr_tb.sv` | `axi_slave_ddr` 独立测试台（不依赖 UVM/QEMU）：自带 AXI master BFM 与 9 项测试 |

`dpi_bridge.sv` 的两条循环：

```systemverilog
task poll_loop();
  forever begin
    @(posedge vif.aclk);
    if (dpi_bridge_poll(dev_id, seq, addr, sz, is_write, wdata) != 0) begin
      it = new; it.is_write = ...; it.addr = addr; it.size = $clog2(sz); ...
      drv.do_transfer(it);
      dpi_bridge_rsp(dev_id, seq, it.rdata, it.resp);
    end
  end
endtask

task irq_loop();
  logic last_irq = 1'b0;
  forever begin
    @(posedge vif.aclk);
    if (irq_vif.irq !== last_irq) begin
      last_irq = irq_vif.irq;
      dpi_bridge_set_irq(dev_id, last_irq ? 1 : 0);
    end
  end
endtask
```

`axi_slave_ddr` 的延迟/乱序策略：每笔 AR 入队时 `delay = rd_latency + arid * id_lat_step`；每拍所有队列项 `delay--`；引擎只挑 `delay == 0` 的最早项发起读，因此高 ID 先到、低 ID 后到可能后发先至（`ddr_tb` 用 ID=1 先发、ID=0 后发验证 ID=0 的数据先返回）。

### 3.5 bare-metal AArch64 guest（`sim/guest/`）

| 文件 | 说明 |
|---|---|
| `start.S` | `msr spsel, #1` 选择 SP_EL1；`sp = 0x4ff00000`；`bl main`；死循环 `wfe` |
| `link.ld` | 入口 `_start`，代码/数据链接在 `0x40080000`（virt 机 RAM 基址 `0x40000000` + 512 KiB 内核偏移） |
| `main.c` | MMIO 测试：PL011 UART（`0x09000000`）打印；读 `0x0e000000` 得 `0xdeadbeef`；写/读 `0x0e000010`（4B）；写/读 `0x0e000018`（8B）；打印 `[guest] PASS` |
| `vectors.S` | EL1 异常向量表（0x800 对齐，16 项 × 0x80）：`0x280`（Current EL with SPx, IRQ）→ `irq_entry`（保存 x0–x19/x29/x30 → `bl irq_handler` → 恢复 → `eret`）；其余异常 → `bad_exc_entry` |
| `irq_test.c` | GICv3 初始化（GICD `0x08000000`、GICR `0x080A0000`）+ IRQ handler + 两个阶段测试：<br>**Phase 1**：`0x40=1` 立刻触发中断，handler 读 `ICC_IAR1_EL1` 应为 80，写 `0x40=0` 清中断，`ICC_EOIR1_EL1`；<br>**Phase 2**：`daifset #2` 屏蔽 IRQ → 写 `0x48=500000` 设置延迟中断 → `wfi`（被异步中断唤醒）→ `daifclr #2` → 进入 handler；|

GICv3 关键寄存器设置（`irq_test.c`）：
- 唤醒 redistributor：清 `GICR_WAKER.ProcessorSleep`（bit1），等待 `ChildrenAsleep`（bit2）为 0。
- 配置 INTID 80：`GICD_IGROUPR2` bit16=1（Group 1）、`GICD_IPRIORITYR[80..83]=0`、`GICD_ISENABLER2` bit16=1。
- `GICD_CTLR = 1 << 1`（EnableGrp1NS；DS=1 模式下 ARE 为 RAO/WI）。
- CPU 接口：`ICC_SRE_EL1 |= 1`（S3_0_C12_C12_5）、`ICC_PMR_EL1 = 0xff`（S3_0_C4_C6_0）、`ICC_BPR1_EL1=0`（S3_0_C12_C12_3）、`ICC_IGRPEN1_EL1=1`（S3_0_C12_C12_7）。
- 向量基址：`VBAR_EL1 = vectors`。
- IRQ handler 使用 `ICC_IAR1_EL1`（S3_0_C12_C12_0）/ `ICC_EOIR1_EL1`（S3_0_C12_C12_1）。

编译命令（`sim/Makefile` 中 `A64_CFLAGS`/`LD_LLD`）：

```bash
clang --target=aarch64-none-elf -ffreestanding -nostdlib -O2 \
      -fno-stack-protector -mgeneral-regs-only -c guest/main.c -o guest/main.o
ld.lld -T guest/link.ld -o guest/guest.elf guest/start.o guest/main.o
```

（本机 `ld.lld` 位于 `../.deps/bin/ld.lld`，Makefile 会自动查找。）

### 3.6 构建与运行

**QEMU 构建**（本地已有 `qemu/build/qemu-system-aarch64`，可直接运行）：

```bash
cd qemu
export PKG_CONFIG_PATH=$PWD/../.deps/qemu-sysroot/usr/lib/x86_64-linux-gnu/pkgconfig
export PKG_CONFIG_SYSROOT_DIR=$PWD/../.deps/qemu-sysroot
./configure --target-list=aarch64-softmmu --disable-docs --disable-werror \
  --python=/usr/bin/python3 \
  --extra-cflags="-I$PWD/../.deps/qemu-sysroot/usr/include/x86_64-linux-gnu" \
  --disable-libusb --disable-usb-redir --disable-gcrypt
ninja -C build qemu-system-aarch64
```

**simv 构建与测试**（`sim/Makefile`）：

| 目标 | 作用 | 依赖 |
|---|---|---|
| `make`（或 `make simv`） | 编译 UVM 环境 `simv`（VCS + UVM 1.1d，`dpi_bridge.c` 以 `-CFLAGS` 链接） | VCS |
| `make smoke` | M2 冒烟：simv + QEMU HMP/gdbstub 驱动读/写/SLVERR/irq | simv + QEMU |
| `make guest-smoke` | bare-metal guest MMIO 4B/8B 测试 | `guest/guest.elf` |
| `make irq-smoke` | bare-metal GICv3 中断测试（Phase1 + Phase2 WFI） | `guest/irq_test.elf` |
| `make ddr-unit` | AXI slave/DDR responder 独立单测（`ddr_tb.sv`） | 创建 `/dev/shm/uvm_ram` 1 MiB |
| `make ddr-share` | QEMU `memory-backend-file,share=on` ↔ `/dev/shm/uvm_ram` 双向一致性 | QEMU + `bridge/test_bridge` |
| `make clean` | 清理 simv/simv_ddr/csrc/guest .o/共享内存文件 | — |

**QEMU 启动模板**（测试脚本中使用）：

```bash
qemu-system-aarch64 \
  -M virt,uvm-proxy=on,gic-version=3 -cpu cortex-a57 -m 256 \
  -kernel guest/guest.elf \
  -serial file:/tmp/guest_uart.log \
  -display none -monitor none
```

（需要 RAM 共享时追加：
`-object memory-backend-file,id=ram,size=256M,mem-path=/dev/shm/uvm_ram,share=on -machine memory-backend=ram`）

**测试脚本**：

| 文件 | 说明 |
|---|---|
| `sim/m2_smoke.py` | 启动 simv，等待 `bridge ready`；启动 QEMU（`-S` + gdbstub + monitor unix socket）；HMP `xp /1wx 0x0e000000` 读 `0xdeadbeef`；gdbstub `M` 写 `0x0e000010=0x12345678` 再读回；`xp 0x0e001000` 验证 `Cannot access memory`；写 `0x40=1/0` 检查 irq 日志 |
| `sim/guest_smoke.py` | 启动 simv + QEMU 运行 `guest/guest.elf`；等待 UART `[guest] PASS`；核对 UART 输出与 simv 日志的 4B/8B 事务 |
| `sim/irq_smoke.py` | 启动 simv + QEMU 运行 `guest/irq_test.elf`；等待 UART `[guest] IRQ PASS`；核对 `0x40=1`、`0x48=0x7a120`、`irq -> 1/0` |
| `sim/ddr_share_test.py` | 启动 `bridge/test_bridge` + QEMU（`-object memory-backend-file ... share=on`）；gdbstub 写 `0x40001000` 验证宿主文件偏移 `0x1000`；宿主写文件偏移 `0x2000` 验证 QEMU `xp /1gx 0x40002000` |

---

## 4. 验证结果

| 测试命令 | 结果 | 关键输出 |
|---|---|---|
| `cd sim/bridge && gcc ... test_bridge.c dpi_bridge.c && ./test_bridge --selftest` | ✅ PASS | `selftest child: OK` / `selftest: PASS` |
| `make smoke` | ✅ PASS | `[2/4] read offset 0x000 -> 0xdeadbeef OK`<br>`[3/4] write 0x12345678 to offset 0x010, read back OK`<br>`[4/4] irq raise/clear propagated OK`<br>`M2 SMOKE: PASS` |
| `make guest-smoke` | ✅ PASS | UART: `read32 offset 0x00 = 0xdeadbeef`、`read32 offset 0x10 = 0x11223344`、`read64 offset 0x18 = 0x0123456789abcdef`、`[guest] PASS`<br>`GUEST SMOKE: PASS` |
| `make irq-smoke` | ✅ PASS | UART: `CurrentEL = 0x1`、`phase1 PASS (count=1)`、`phase2 PASS (irq while CPU in wfi, count=2)`、`[guest] IRQ PASS`<br>`IRQ SMOKE: PASS` |
| `make ddr-unit` | ✅ PASS | `DDR_TB: ram mapped base=0x40000000 size=0x100000`<br>`DDR TEST: PASS`（9 项全部通过） |
| `make ddr-share` | ✅ PASS | `[1/2] QEMU gdbstub write -> /dev/shm/uvm_ram offset 0x1000 OK`<br>`[2/2] host mmap write -> QEMU GPA 0x40002000 read OK`<br>`DDR SHARE TEST: PASS` |

`ddr_tb.sv` 覆盖的 9 项：

1. 单拍 8B 写/读 + 宿主 mmap 内容核对
2. 4B 窄写 + `wstrb=0xF0` 局部写合并
3. INCR 4 拍 burst 写/读
4. WRAP 4 拍 burst（0x210 起，回绕至 0x200/0x208）
5. FIXED 4 拍 burst
6. 两笔 outstanding AR（ID=1 先发、ID=0 后发）→ 先返回 ID=0（按 ID 乱序）
7. 4KB 跨界读/写 → `SLVERR(2)`
8. 越界地址读写 → `DECERR(3)`
9. C accessor `dpi_bridge_ram_write64` 写 → AXI 读一致

关键时序观测（`make irq-smoke` 的 simv 日志）：

```
WR addr=0x00000040 size=4 wdata=0x1        → (handler) WR addr=0x40 wdata=0x0   irq 1 → 0
WR addr=0x00000048 size=4 wdata=0x7a120    → (无后续 MMIO；约 2s 仿真时间后) irq -> 1
                                            → (handler) WR addr=0x40 wdata=0x0   irq -> 0
```

—— 证明异步中断路径依赖的是 QEMU 的周期定时采样，而非“下一笔 MMIO 顺带采样”。

---

## 5. 已知限制 / 未完成项

| 项 | 说明 |
|---|---|
| 真实 DUT（USB3 控制器） | 目前 `DUT` 为 `regbank_dut` 占位；`M_AXI` 口尚未接入 `axi_slave_ddr`（M5） |
| USB3 器件侧模型 / VIP | 工作区尚无可用的 USB3 VIP 或器件侧模型 |
| Linux guest + DTB | 尚无 aarch64 交叉工具链 / kernel / initramfs；`guest` 目前是 bare-metal。DTB 节点（`compatible`, `reg`, `interrupts = <GIC_SPI 48 ...>`）待做 |
| `-icount` / 确定性 | 测试脚本未加 `-icount shift=N,sleep=off`；当前 `QEMU_CLOCK_VIRTUAL` 按宿主时间推进，回归确定性/时间对齐待补 |
| AXI master agent | 仅支持单拍（寄存器口），未支持 burst / outstanding（DMA 侧由 `axi_slave_ddr` 支持 AXI4 burst） |
| `axi_slave_ddr` 接入 UVM env | 目前以独立 `ddr_tb.sv` 测试；尚未放进 `cosim_env`（等真实 DUT 的 `M_AXI` 接入时一并完成） |
| UVM 监视器 / scoreboard / SVA / 覆盖率 | 当前仅 driver + 打印日志；协议断言、scoreboard、覆盖率待加 |
| UVM 版本 | VCS `-ntb_opts uvm` 默认 UVM-1.1d；如需 1.2 可切 `-ntb_opts uvm-1.2` |
| regbank_dut 细节 | `0x00` 写会覆盖 ID 寄存器内容；后续真实 DUT 不需要该逻辑 |
| 多 DUT | ABI 支持 `dev[8]` / `dev-id`，目前只使用 dev 0 |

---

## 6. 下一步计划

1. **M5：真实 DUT 接入**
   - 将 USB3 控制器（或带 DMA 的中间模型）的 `S_AXI` 接 `axi_master_agent`，`M_AXI` 接 `axi_slave_ddr`；
   - 在 `sim/sv/tb_top.sv` 中实例化 `axi_slave_ddr` 并连 `m_axi_if`；
   - 若 USB3 VIP / 器件模型就位，在 DUT 的 USB3 侧接入。
2. **Linux guest / DTB 阶段**（等 kernel 源码 + 工具链 + initramfs 就绪）
   - dump `virt` DTB → 在 `/soc/` 添加设备节点（`generic-xhci` 等）→ `dtc` 编回 `-dtb`；
   - 在 QEMU 中启动 Linux，`bash`/`devmem`/`lsusb` 验证；
   - 驱动 probe 验证中断号 SPI 48 与设备树一致。
3. **平台增强**
   - 加 `-icount` 与时间戳对齐日志（QEMU trace + SV `$time`）；
   - 增加 AXI SVA、UVM monitor/scoreboard、覆盖率；
   - 完善 DDR responder 的异常注入能力（plusarg 注入 SLVERR/DECERR 到指定地址）。

---

## 7. 文件与路径索引

### 平台代码（`uvm-qemu-cosim-full/`）

```
qemu/
  qemu-uvm-proxy-v10.2.4.patch   本地 v10.2.4 重基补丁（当前已应用）
  qemu-uvm-proxy.patch           原始 v11.2.0-rc1 补丁
shared/
  bridge_abi.h                   共享内存 ABI（canonical；qemu/include/hw/misc/bridge_abi.h -> 它）
sim/
  Makefile                       simv / guest / smoke / irq / ddr 目标
  m2_smoke.py                     M2 冒烟测试
  guest_smoke.py                  bare-metal MMIO 冒烟
  irq_smoke.py                    bare-metal GICv3 中断测试
  ddr_share_test.py               QEMU <-> /dev/shm/uvm_ram 共享一致性
  bridge/
    dpi_bridge.h / dpi_bridge.c   DPI-C 实现（控制面 + RAM accessor）
    test_bridge.c                  C 测试桩（--selftest）
  sv/
    cosim_dpi.svh                 全部 DPI import 声明
    axi_if.sv                     AXI4 + irq 接口
    axi_item.sv                   事务对象
    axi_master_agent.sv           AXI master driver
    dpi_bridge.sv                 UVM 组件（poll + irq 循环）
    regbank_dut.sv                占位 DUT（寄存器 bank）
    axi_slave_ddr.sv              AXI4 slave / DDR responder
    ddr_tb.sv                     DDR responder 独立测试台
    uvm_env.sv / m2_smoke_test.sv / tb_top.sv   UVM 环境与 top
  guest/
    start.S / link.ld / main.c    bare-metal 入口 / 链接 / MMIO 测试
    vectors.S / irq_test.c        EL1 向量表 / GICv3 中断测试
docs/
  stage-report-2026-12-16.md      本报告
  figures/architecture.svg        总体架构图
  figures/flows.svg               三条数据通路图
  platform-tech-design.md         技术设计 v1
  qemu-uvm-cosim-plan.md          项目计划与里程碑
```

### 关键常量速查

| 量 | 值 |
|---|---|
| QEMU `axi-proxy` 寄存器窗口 | GPA `0x0e000000`，大小 `0x10000`，属性 `-machine virt,uvm-proxy=on` |
| GIC IRQ | `qdev_get_gpio_in(vms->gic, 48)` → GICv3 SPI 48 / INTID 80；DTB 里 `interrupts = <0x0 48 0x4>` |
| QEMU GICv3 地址（QEMU virt） | GICD `0x08000000`，GICR `0x080A0000`，ITS `0x08080000` |
| QEMU UART（PL011） | `0x09000000` |
| guest RAM 基址 | `0x40000000` |
| bare-metal ELF 加载地址 | `0x40080000`，栈顶 `0x4ff00000` |
| `regbank_dut` 寄存器 | `0x00` ID=`0xdeadbeef`；`0x10..` RW；`0x40` irq 控制；`0x48` 延迟 irq（N 个 aclk）；`>=0x1000` SLVERR |
| 共享内存桥 | `/dev/shm/uvm_bridge`，`BridgeHeader` 432 B，`BridgeDev` 48 B/slot，最多 8 个设备 |
| 共享 RAM | `/dev/shm/uvm_ram`（`memory-backend-file,share=on`） |
| DPI 版本/库 | VCS O-2018.09-SP2，UVM 1.1d；clang 18 + lld 19（bare-metal） |
| AXI 时钟 | `aclk` 250 MHz（周期 4 ns），复位 20 拍 |

---

*报告生成：2026-12-16 · 基于工作区 `/home/joey/workspace/uvm/uvm-qemu-cosim-full`*
