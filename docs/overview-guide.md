# QEMU + DPI-C + VCS/UVM 协同仿真平台导读（qemu-sv vcore）

> 2026-12-20 更新，面向熟悉 QEMU/C、刚接触 SV/UVM 的开发者。
>
> 本文适用于本包的 ABI v3 工程。下文命令以 `$HDVP_REPO_ROOT` 为仓库根（参见 [hdvp-workspace-guide.md](hdvp-workspace-guide.md)）。

**初版历史基线**　VCS 和 Verilator/UVM 各通过 22/22 项功能用例。复测命令见第 6 节，逐项结果与日志见第 7 节。升级时务必同时更新 QEMU、DPI 和仿真器，ABI v2 的控制文件不能复用。

## 双向 AXI（Sprint 1 契约）

- [bidirectional-axi.md](bidirectional-axi.md) 定义第一轮 M_AXI/S_AXI 端口、地址（正向 proxy offset / 反向系统物理地址）、字节通道、错误/复位/超时、能力协商与 AXI-06 非阻塞反向 API；地址表由 `platform/address-map.json` 生成，见 [address-map.md](address-map.md)。
- Sprint 2 通用双向 AXI BFM：[axi-interface.md](axi-interface.md)、[axi-master.md](axi-master.md)、[axi-slave.md](axi-slave.md)、[axi-backend.md](axi-backend.md)、[axi-error-policy.md](axi-error-policy.md)、[axi-verification-plan.md](axi-verification-plan.md)。

## P0-F 更新

默认保持异步。可选 [时间观测](time-observe.md)、[单核量子同步](quantum-sync.md)、[故障保护](quantum-faults.md) 与[时间精度验收](quantum-timing.md)。当前 33 项 DPI 声明（Sprint 1 AXI-06 新增 4 项非阻塞反向 API；Sprint 2 新增 `dpi_bridge_reverse_set_mmio` 显式 MMIO opt-in 配置，共享 ABI v3 布局不变；见 [bidirectional-axi.md](bidirectional-axi.md)、[axi-backend.md](axi-backend.md)）。后文的 24 项记录为升级前历史基线。

[反向访问](reverse-access.md) 启用时，设备槽 7 由 SV 发请求、QEMU 主循环响应。普通正向 MMIO 仍走槽 0。默认使用共享 RAM 的 OpenTitan DMA 可按 [地址路由说明](dma-routing.md) 启用 QEMU RAM、设备寄存器与 4 KiB SV 本地存储。源机实测及后续任务见[项目首页](../README.md)。

## 1. 从一笔 guest 访问看平台

AArch64 裸机程序在 QEMU `virt` 上执行。访问 `0x0e000000` 窗口时，`axi-proxy` 将读写交给另一个进程中的 SV 测试台。测试台按时钟驱动真实 RTL，随后把数据和总线响应交还给原请求线程。

```text
QEMU 进程                         共享文件                    仿真器进程
guest → axi-proxy → BridgeClient ── 请求环 ──────────────→ DPI poll → SV
                     等待线程 ←─── 响应环 ←────────────── DPI rsp  ← AXI B/R
                                   uvm_bridge                       │
guest ← GICv3 ← BH ← IRQ 采样 ←─── 信号位图 ←─────────────── DUT IRQ  │
                                                                    ▼
guest RAM ←────────────────────── uvm_ram ←→ DPI RAM ←→ TL-UL ←→ DMA
```

控制文件承载事务、状态和信号。默认 DMA 数据保存在另一份共享 RAM 中，无需逐字节经过事务环。SV 通过 `import "DPI-C"` 主动调用 C，QEMU 线程不直接调用 SV。两侧按事务交互，QEMU 虚拟时间与 RTL 时钟没有固定换算关系。

| 要追踪的问题 | 入口 |
|---|---|
| 两端如何解释同一块内存 | [bridge_abi.h](../shared/bridge_abi.h) 和 [ABI v3 说明](../docs/abi-v3.md) |
| 多个 vCPU 的请求如何配对 | [bridge_client.c](../shared/bridge_client.c) 和 [QEMU v10.2.4 补丁](../patches/qemu.patch) |
| SV 如何取得请求和访问 RAM | [dpi_bridge.c](../sim/bridge/dpi_bridge.c)、[cosim_dpi.svh](../sim/sv/cosim_dpi.svh)、[ram_dpi.svh](../sim/sv/ram_dpi.svh) |
| MMIO 如何变成 AXI 波形 | [dpi_bridge.sv](../sim/sv/dpi_bridge.sv)、[axi_master_agent.sv](../sim/sv/axi_master_agent.sv) |
| DMA 如何访问 guest 内存 | [dma_dut_wrapper.sv](../sim/sv/dma_dut_wrapper.sv)、[tlul_mem_shared.sv](../sim/sv/tlul_mem_shared.sv) |
| 软件如何驱动 DMA | [dma_test.c](../sim/guest/dma_test.c)、[dma_vplan_test.c](../sim/guest/dma_vplan_test.c) |
| 如何判定用例成败 | [run_tests.py](../sim/tests/run_tests.py) 和 [QEMU 测试辅助代码](../sim/qemu_test_io.py) |

## 2. 进程启动与共享内存

### 2.1 谁初始化，谁连接

1. 先启动仿真器。`dpi_bridge_attach` 清空并初始化控制文件，按需调用 `dpi_bridge_ram_map` 映射 RAM。每次并行运行都应使用独立路径。
2. UVM 桥等待 `aresetn` 释放，再等两个时钟周期后置 ready。测试脚本等到就绪再启动 QEMU。
3. QEMU 先用 `fstat` 检查控制文件长度，再检查 magic `0x55564D42`、版本 3、结构大小和设备号。旧版 11040 字节的控制文件会被拒绝。

| 用途 | 仿真器侧 | QEMU 侧 |
|---|---|---|
| 控制文件，默认 `/dev/shm/uvm_bridge` | `+DPI_SHM=<path>` | `-global driver=axi-proxy,property=shm-path,value=<path>` |
| 设备槽 | `+DPI_DEV=<N>` | `axi-proxy` 的 `dev-id` 必须相同 |
| 共享 RAM，常用 `/dev/shm/uvm_ram` | `+DPI_RAM=<path>`、`+DPI_RAM_BASE`、`+DPI_RAM_SIZE` | `memory-backend-file` 指向同一文件并开启 `share=on`，容量与 guest 配置一致 |

### 2.2 ABI v3 布局

| 结构 | 字节数 | 用途 |
|---|---:|---|
| `BridgeHeader` | 13280 | 整个控制区，含 8 个设备槽和信号区 |
| `BridgeDev` | 1584 | 每槽独立的请求环、响应环、唤醒及生命周期状态 |
| `BridgeTxn` | 64 | 请求序号、地址、方向、大小、长度、数据及发起者属性 |
| `BridgeRsp` | 32 | 原请求序号、读数据及响应码等 |
| `BridgeSignals` | 536 | 双向电平和边沿计数等状态 |

每个环深度为 16，采用单生产者、单消费者（SPSC）布局。写方先填槽，再以 release 发布游标，读方以 acquire 观察游标后取数据。32 位环游标可以回绕。用于配对的 `seq` 独立于游标，完整 DPI 接口 `dpi_bridge_poll_txn` 和 `dpi_bridge_rsp_txn` 在 SV 中使用 `longint unsigned`。旧 `poll/rsp` 接口仅能表示 32 位编号，超出范围返回 `DECERR`。

### 2.3 多 vCPU、取消与重启

一个设备槽只允许一个活动的 `BridgeClient`，同一客户端可服务多个 vCPU。`axi-proxy` 启用 `memory_region_enable_lockless_io`，等待期间若持有 QEMU 大锁（BQL）则释放，返回时恢复。这样其他 vCPU 和定时器仍能运行。

- **提交**　客户端在互斥锁内分配 64 位 `seq` 并入队。先保存 `last_seq`，入队失败允许出现空号。正常重连沿用该计数，达到最大值后拒绝继续分配。未完成请求最多 16 个，额度耗尽时提交方等待。
- **响应**　dispatcher 通过 `rsp_wake` 和 futex 等待响应，按 `seq` 唤醒对应线程。即使两个核的响应顺序相反，读值也会送回正确的核。迟到或未知的响应不会额外释放额度。
- **正常停止**　客户端唤醒等待者并返回 `DECERR`，通过 `cancel_through` 公布取消范围。DPI 在取请求和发布响应前检查取消状态。已经由 DUT 接受的写操作仍有副作用。
- **异常恢复**　响应环持续满时，DPI 有限重试后置 `rsp_fault` 并通知客户端失败。若进程崩溃留下 `client_active` 或出现 `rsp_fault`，先停止旧的两端，再用新控制文件启动仿真器和 QEMU。切勿对活动文件再次调用 `dpi_bridge_attach`。

## 3. 从 MMIO 到 AXI

### 3.1 地址、属性与返回值

`../qemu/hw/arm/virt.c` 将窗口映射给 `../qemu/hw/misc/axi-proxy.c`。例如 guest 访问 `0x0e000044`，桥收到窗口内偏移 `0x44`。SV 桥在缩窄地址前检查范围，要求 `len == 1`、大小为 1/2/4/8 字节且自然对齐。这里的 `len` 是拍数，AXI 的单拍 `AxLEN` 编码为 0。

`MemTxAttrs.requester_id` 低 16 位进入 `master_id`。`attr[0]`、`attr[1]`、`attr[5]` 分别表示 secure、user、unspecified。`AxPROT` 通常取 `{1'b0, ~secure, ~user}`，unspecified 时取 `3'b011`。这些字段随事务传递，不能据此推断已实施访问控制。

窄写按地址低位移动写数据并生成 `WSTRB`，窄读从相应字节通道取值。普通访问将实际 `BRESP` 或 `RRESP` 连同原 `seq` 返回。QEMU 将非 `OKAY` 响应转换成 `MEMTX_ERROR`。

### 3.2 调试页和结束顺序

UVM 桥和独立 Verilator DMA 测试台共用 [vcore_mmio.svh](../sim/sv/vcore_mmio.svh)。默认偏移 `0xF000–0xF0FF` 整页由桥截获，含保留位置，均不访问 DUT。可用 `+DPI_DEBUG_BASE` 调整基址，guest 也要同步修改。

| 默认 guest 地址 | 操作 | 结果 |
|---|---|---|
| `0x0e00f000` | 读 | `0x56434F52`，即 `VCOR` |
| `0x0e00f004` | 写 | 提交结束码，0 表示成功 |
| `0x0e00f008` | 读 | 当前仿真时间 |
| `0x0e00f010` | 写 | 输出低 8 位字符 |

guest 写 finish 后，桥先回复该笔 MMIO，再发布 `VCORE_FINISH`。UVM 测试收到事件后释放 objection，让仿真自然结束。独立测试台调用 `$finish`。guest 的最后一条 UART PASS 可以出现在 finish 写之后，不能只凭一条打印判定成功。

### 3.3 UVM 观测点

[uvm_env.sv](../sim/sv/uvm_env.sv) 将 bridge 接到 AXI driver。UVM analysis port 将事务发布给订阅者。选择观测点时，关键在于读数据何时有效。

| 端口 | 发布时刻 | 适用场景 |
|---|---|---|
| `bridge.txn_ap` | 驱动前 | 观察原始请求及发起者属性 |
| `bridge.sync_ap` | 写在发起时，读在完成后，每笔 AXI 事务一次 | 默认接 `env.sync_mon`，读值可从 `rdata_beats` 匹配 |
| `axi_monitor.ap` | 从总线握手重建事务后 | 独立核对数据、响应及属性，连接 scoreboard 或覆盖率订阅者 |

[vcore_sync_monitor.sv](../sim/sv/vcore_sync_monitor.sv) 可按地址、数据、字节使能及发起者属性匹配并触发 `uvm_event`。`GUEST-SMOKE-01` 启用 `+CHECK_GUEST_SYNC`，分别检查按读值、读地址和写请求匹配的事件各触发一次。

### 3.4 AXI 组件的验证范围

- `axi_if.sv` 定义 64 位数据总线及 AW/W/B/AR/R 五个通道。`axi_item.sv` 描述事务和逐拍数据。driver 独立推进 AW 和 W，支持 W 先于 AW，也能处理等待 WVALID 才接收地址的从机。
- AXI 单元测试还可直接产生 FIXED、INCR、WRAP burst。跨 4 KiB 的 INCR 拆分后保留 `master_id`、`attr` 和 `prot`。QEMU MMIO 入口仍只接受单拍。
- [axi_monitor.sv](../sim/sv/axi_monitor.sv) 按字节通道还原窄访问。[协议检查器](../sim/sv/axi_protocol_checker.sv) 检查背压期间的信号稳定性、WLAST 和按 RID 跟踪的 RLAST，在预期末拍检查缺失或提前结束，仿真结束时还检查未完成事务。
- [axi_slave_ddr.sv](../sim/sv/axi_slave_ddr.sv) 是独立 AXI 内存模型，覆盖写掩码、多 ID 读、只读区域、故障注入及地址越界。在页末边界用例中，FIXED、越界 INCR、合法 WRAP 分别返回 `OKAY/SLVERR/OKAY`。DMA 数据路径使用下节的 TL-UL 内存模型。

## 4. OpenTitan DMA 适配与中断

```text
平台 S_AXI（64-bit，单拍）
        │
        ▼
  axi2tlul_bridge  ──► DMA 的 tl_d 口（TL-UL，32-bit，CSR）
                          │
                          ▼
                   OpenTitan DMA (dma)
                          │
                    host_tl_h_o（TL-UL master）
                          │
                          ▼
                   tlul_mem_shared  ──► DPI RAM accessor ──► /dev/shm/uvm_ram
                          │
       intr_dma_{done,chunk_done,error} ── OR ──► irq
```

### 4.1 CSR 地址保护

[axi2tlul_bridge.sv](../sim/sv/axi2tlul_bridge.sv) 在把地址交给 32 位 TL-UL 寄存器接口之前，检查整个访问是否落在 DMA 窗口 `[0x000, 0x200)`。越界直接返回 `DECERR`，避免高位被截断后误写低地址寄存器。合法的 8 字节访问拆为两次 32 位操作，写掩码来自 `WSTRB`。`tlul_cmd_intg_gen` 生成完整性字段，TL-UL `d_error` 映射为 `SLVERR`。

[DMA-CSR-GUARD-01](../sim/tests/dma_csr_guard_test.py) 通过 QEMU `-S -gdb stdio` 读取 `0x200`，再分别读写 `0x244` 和 `0x238`。五笔非法访问都要收到 GDB 错误 `E14`。[日志检查](../sim/smoke_checks.py) 还逐笔核对方向、偏移、宽度、数据和 `resp=3`。最后回读合法寄存器，确认没有别名写入。调试页已在 AXI 之前截获，因此仍可用于结束测试。

### 4.2 数据通路

guest 把源地址、目标地址和长度写入 CSR 后，DMA 通过 `host_tl_h_o` 发出 `Get`、`PutFullData` 或 `PutPartialData`。`tlul_mem_shared` 用 `addr - dpi_bridge_ram_base()` 计算文件偏移，经 `dpi_bridge_ram_read32/write32` 直接读写 guest RAM，再由 `tlul_rsp_intg_gen` 生成响应完整性字段。越界访问返回 `d_error`，软件可观察到 `DmaBusErr`。当前 wrapper 主要验证 host 接口，`ctn` 和 `sys` 端口固定接线，外部触发输入置零。

### 4.3 从 DMA 完成到 WFI 唤醒

1. wrapper 将 done、chunk_done、error 三路中断取或。`dpi_bridge_set_irq` 把设备 N 的电平写到 SV→QEMU 位图的 **第 56+N 位**。通用信号只使用位 0–55，反向仍有 64 位。`irq-line` 仅覆盖 QEMU 采样位，不能改变 SV 发布位。
2. QEMU 在事务后和每 10 µs 虚拟时间采样，通过原子电平状态和 bottom half（BH）调用 `qemu_set_irq`。默认接 GICv3 SPI 48，即 INTID 80。默认电平采样可能漏掉短脉冲。单核 quantum 可启用 irq-edge 补获上升沿，多个上升沿可能合并。
3. guest 从 `WFI` 唤醒，`irq_handler` 读取 `INTR_STATE`、`STATUS` 和 `ERROR_CODE`，写 `STATUS` 的 W1C 位清除状态，再向 GIC 写 EOI。若 DMA 已完成但 guest 挂起，可沿这三步依次检查中断使能、位图和 GIC 配置。

## 5. Guest 软件与覆盖范围

`sim/guest/start.S`、`vectors.S` 和 `link.ld` 提供启动、异常入口和链接布局。当前回归运行裸机程序，未覆盖 Linux 驱动。

| guest 地址 | 用途 |
|---|---|
| `0x08000000`、`0x080a0000` | GICv3 Distributor 和 Redistributor |
| `0x09000000` | PL011 UART，输出软件日志 |
| `0x0e000000` | proxy 基址，由仿真顶层选择 regbank 或 DMA |
| `0x40000000–0x4fffffff` | 256 MiB RAM，程序链接到 `0x40080000` |

`main.c` 验证 4/8 字节 MMIO，`irq_test.c` 验证同步中断和 WFI 唤醒，`smp_overlap.S` 让两个 vCPU 并发访问代理。两个 DMA 程序各自对应一项 L3 用例，下面的 T/V 编号是程序内部子场景。

| [dma_test.c](../sim/guest/dma_test.c) | 检查内容 |
|---|---|
| T1–T3 | 256 B 拷贝和完成中断，1/2 字节宽度的 16 B 拷贝，半字地址偏移 +2 |
| T4–T5 | 固定源地址，多 chunk 源地址回绕，chunk_done 后重启并等待 done |
| T6 | inline SHA-256，同时核对摘要与拷贝数据 |
| T7a–T7g | 范围无效、非法 ASID、零长度、非法操作码、上下界颠倒、地址未对齐和总线越界 |
| T8 | 错误中断唤醒 WFI |

| [dma_vplan_test.c](../sim/guest/dma_vplan_test.c) | 检查内容 |
|---|---|
| V1–V4 | 内存模式、通用配置、短传输和 16 KiB 长传输加中断 |
| V5 | SHA-256/384/512 摘要及数据 |
| V6–V9 | 忙时配置锁、abort、非法范围、范围寄存器锁。V9 会锁住后续配置，因此最后执行 |
| V10–V12 | 源和目的 TL 错误注入、读请求未完成时中止并立即重启、20 组确定性随机配置 |

## 6. 在本机复测

以下命令均针对当前工程。QEMU 使用 v10.2.4 加本仓库 `patches/qemu.patch`，OpenTitan 源码位于 `third_party/opentitan`（`$OT_DIR`）。先确认执行目录与环境，避免误用旧工作空间的二进制。

```bash
cd "$HDVP_REPO_ROOT"
python3 -B sim/tests/run_tests.py --list
```

### 6.1 ABI 或客户端源码变更后

`shared/` 是本仓库 ABI 与 BridgeClient 的唯一权威。`make prepare-qemu` 生成的
`$QEMU_WORKTREE` 中 bridge 文件通过符号链接指向本仓库 `shared/`；修改共享 ABI
或客户端后同时重编 QEMU 与仿真器：

```bash
source "$HDVP_REPO_ROOT/env.sh"
make prepare-qemu
ninja -C "$QEMU_WORKTREE/build" qemu-system-aarch64
make -C "$SIM_DIR" bridge-restart-test
```

### 6.2 VCS/UVM 完整功能回归

```bash
# 先按本机配置加载 VCS 环境
cd "$HDVP_REPO_ROOT/sim"
mkdir -p tests/results
out=$(mktemp -d "$PWD/tests/results/vcs-XXXXXXXX")
set -o pipefail
python3 tests/run_tests.py --json "$out/functional.json" 2>&1 | tee "$out/run.log"
```

需要 VCS 许可证和 guest 交叉工具链。默认执行构建和 DPI 声明校验。只有在确认 `simv`、`simv_dma`、DPI 头和 guest 产物均与源码匹配时才用 `--no-build`。若在编译阶段报许可证连接失败，先检查环境和许可证服务，再判断是否存在 RTL 失败。

### 6.3 Verilator/UVM 完整功能回归

```bash
cd "$HDVP_REPO_ROOT"
make -C sim test-verilator-uvm
```

[run_uvm_verilator.sh](../sim/run_uvm_verilator.sh) 使用 Accellera UVM 和原有 SV/UVM 测试台。`UVM_NO_DPI` 关闭 UVM 库自身的 DPI 依赖，平台的 DPI-C 桥仍在运行。工具和源码路径可通过 `VERILATOR`、`UVM_SRC`、`OT_DIR` 指定，`UVM_BUILD_DIR` 默认位于 `~/.cache/qemu-sv-vcore/uvm`。

### 6.4 只复测独立 DMA 测试台

```bash
cd "$HDVP_REPO_ROOT"
make -C sim dma-guard-verilator-qemu dma-verilator-qemu dma-vplan-verilator-qemu
```

这三个目标使用 [dma_qemu_tb.sv](../sim/sv/dma_qemu_tb.sv)，分别运行 CSR 保护、T1–T8 和 V1–V12。它们保留 QEMU、DPI 和 DMA RTL，跳过 UVM 环境，适合单独定位适配层问题。

## 7. 回归证据与测试清单

2026-12-20 的两轮功能回归共用同一份 22 项清单。两份 JSON 中每项均为 `ok=true`、`rc=0`、`timed_out=false`。两份构建日志均记录了 24 项 DPI 声明匹配。

| 环境 | 构建与结果 | 原始记录 |
|---|---|---|
| VCS O-2018.09-SP2 Full64 | 历史记录 22/22 通过（结果归档于旧工作空间，不随仓库分发） | 旧工作空间只读证据 |
| Verilator 5.052 + Accellera UVM | 历史记录 22/22 通过（结果归档于旧工作空间，不随仓库分发） | 旧工作空间只读证据 |

对由 guest 写 finish 的 UVM 联仿用例，检查自然退出、进程返回码、唯一且为零的 `VCORE_FINISH`、唯一且为零的 `UVM_ERROR` 和 `UVM_FATAL` 汇总，以及用例自己的数据和日志断言。负向用例会主动制造错误，必须命中预期错误条件才能通过。

| 层级 | 用例 | 检查重点 |
|---|---|---|
| L0 | `ABI-SELFTEST-01` | 控制区初始化、环、信号和时间 |
| L0 | `ABI-NEG-01` | 非法参数、边界、越界及 RAM 文件加载和导出 |
| L0 | `ABI-ORDER-01` | 顺序、字段透传、多设备及信号 |
| L0 | `BRIDGE-RESTART-01` | 重连后隔离旧响应 |
| L0 | `BRIDGE-LIFECYCLE-01` | 游标回绕、入队失败、取消与响应分发停滞 |
| L0 | `SMOKE-CHECKS-01` | 拒绝冲突的结束标志、UVM 汇总和错误的 DMA 响应 |
| L0 | `AXI-PROXY-MT-01` | 多线程提交、额度、背压和响应分发 |
| L1 | `AXI-MASTER-01` | 单拍、burst、窄访问和错误返回 |
| L1 | `AXI-UVM-01` | monitor、scoreboard、覆盖率和协议检查 |
| L1 | `AXI-AW-W-01` | AW/W 独立推进和 W 提前到达 |
| L1 | `AXI-CHECKER-01` | 注入 AW 不稳定、RLAST 提前或缺失 |
| L1 | `SIG-IF-01` | 多路电平、事件和短脉冲 |
| L1 | `VCORE-SYNC-01` | 地址、数据、字节使能匹配与事件触发 |
| L2 | `RTL-DDR-01` | DDR burst、掩码、ID、4 KiB 边界和区域权限 |
| L2 | `DDR-SHARE-01` | QEMU 与 host 共享 RAM 一致性 |
| L3 | `M2-SMOKE-01` | regbank MMIO、错误响应和 IRQ |
| L3 | `GUEST-SMOKE-01` | guest 4/8 字节 MMIO 及读写同步 |
| L3 | `IRQ-SMOKE-01` | GICv3 同步中断和 WFI 异步唤醒 |
| L3 | `QEMU-SMP-OVERLAP-01` | 双核并发 MMIO、逆序响应和每核读值 |
| L3 | `DMA-CSR-GUARD-01` | CSR 窗口越界和别名写保护 |
| L3 | `DMA-VPLAN-01` | DMA V1–V12 |
| L3 | `DMA-SMOKE-01` | DMA T1–T8 |

## 8. 性能与验证边界

[性能脚本](../sim/perf/run_perf.py) 将桥、RTL、MMIO 和 DMA 分开测量。功能回归通过只能说明上述检查满足预期。比较性能时应记录模拟器版本、构建选项、主机和工作量，并在 ABI v3 上重新采样。

| Case | 测什么 | 默认规模 |
|---|---|---|
| `perf_bridge` (P1) | 纯 ABI v3 环 + DPI poll/rsp（C mock 生产者 + 最小 SV tb，不含 QEMU/RTL） | 100k txns |
| `perf_rtl` (P2) | 独立 `simv_ddr` 固定 DDR burst（不含 QEMU） | 固定 workload |
| `perf_mmio` (P3) | QEMU + guest + `simv` + `regbank_dut` 固定写+回读循环 | 10k 次（20001 txns） |
| `perf_dma` (P4) | QEMU + guest + `simv_dma` + OpenTitan DMA 固定拷贝 + 校验 | 4 × 4096B |

[12 月 18 日性能基线](../sim/perf/baselines/baseline-2026-12-18-all.json) 早于本次 ABI 升级，仅供历史对照。当前结果也不覆盖多设备同时接入真实 DUT、Linux 全系统启动或 QEMU 与 RTL 的周期级时间同步。

进一步阅读可从 [SV/UVM 入门](../docs/sv-uvm-guide-for-qemu-dev.md)、[并发测试设计](../docs/axi-proxy-concurrency-tests.md) 和 [DMA 验证计划映射](../docs/dma-vplan-cpu-mapping.md) 开始。涉及二进制布局和重启语义时，以 [ABI v3](../docs/abi-v3.md) 及当前源码为准。
