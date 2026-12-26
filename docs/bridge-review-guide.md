# Bridge 实现 Review Guide：QEMU ↔ SV 共享内存 + DPI-C 双向桥

日期：2026-12-25
适用代码树：`feature/bidirectional-axi`（HEAD `fc200f9` + 未提交 P0/AXI-12..17 工作树）
默认实现：**ABI v3 共享内存桥**（`shared/bridge_abi.h` + `shared/bridge_client.c` + `sim/bridge/dpi_bridge.c` + `patches/qemu.patch`）
新增协议：**ABI v4 opt-in 协议头**（`shared/bridge_abi_v4.h`，已通过单元回归，但尚未接入 QEMU/DPI/`qemu_soc` 默认链路）
默认数据通路：**全事务路径**（DUT/DMA 的 DDR/MMIO 访问都经 AXI/反向事务到 QEMU AddressSpace）；AXI-15 Direct RAM 仅为显式 opt-in 性能/差分路径。

> 阅读目标：review 时能回答三个问题：  
> 1. **跨进程共享内存**是否严格满足布局、原子序、环形队列和所有权规则？  
> 2. **QEMU 世界和 SV 世界**是否会互相等死、丢失请求/响应、错配 seq 或漏 IRQ？  
> 3. **错误、复位、取消、重启、异常退出**是否安全隔离，且不污染下一次运行？

---

## 1. 一分钟心智模型：两个进程、一块共享内存、一条 DPI 边界

平台不是一个进程，而是两个独立世界通过共享内存协作：

```text
┌──────────────────────────── QEMU 进程 ────────────────────────────┐
│                                                                   │
│  Guest CPU / RAM / GICv3 / MMIO Devices                          │
│        │                                                          │
│        │ MMIO 0x0e000000（axi-proxy 窗口）                        │
│        ▼                                                          │
│  axi-proxy  ──►  BridgeClient（多生产者、seq、credit、dispatcher）  │
│                        │                                          │
│                        │ mmap 共享文件（+ 可选共享 RAM 文件）       │
│                        ▼                                          │
└────────────────────────┼──────────────────────────────────────────┘
                         │  ABI v3 BridgeHeader（13280B）
                         │  req_q / rsp_q / signals / slot7 reverse
┌────────────────────────┼──────────────────────────────────────────┐
│ SV 仿真器进程（Verilator / VCS）      ▼                           │
│                                                                   │
│  SystemVerilog（qemu_soc / qemu_axi_master / qemu_axi_slave）      │
│        │  import "DPI-C"（仅 SV → C，没有 C → SV export）          │
│        ▼                                                          │
│  dpi_bridge.c  ──►  mmap 的 BridgeHeader / 共享 RAM               │
│                       │                                           │
│                       ▼                                           │
│                 RTL DUT（AXI Slave CSR + AXI Master DMA + SRAM）   │
└───────────────────────────────────────────────────────────────────┘
```

关键认知：

- **QEMU 不直接调用 SystemVerilog**：QEMU 只操作共享内存；SV 通过 `import "DPI-C"` 调用 `dpi_bridge.c`，由 C 代码读写共享内存。
- **正向（Forward）**：QEMU CPU 访问代理窗口 → QEMU 把请求放入正向队列 → SV 拉取并驱动 `M_AXI` 给 DUT → DUT 响应 → SV 写回正向响应队列 → QEMU 唤醒等待线程。
- **反向（Reverse）**：DUT 的 AXI Master 发起访问 → SV `qemu_axi_slave`/backend 通过 DPI 把请求放入槽 7 反向队列 → QEMU 主循环取请求访问自己的 AddressSpace → QEMU 把响应放回槽 7 → SV poll 到响应后返回给 DUT。
- **默认全事务路径**：DUT 不直接 map 共享 DDR；DDR/MMIO 都是 AXI 事务，经 QEMU AddressSpace 完成。共享 RAM 直访（AXI-15 `axi_direct_ram_backend`）仅显式 opt-in，不作为默认。
- **ABI v4 是下一步协议**：`shared/bridge_abi_v4.h` 定义了四队列/信用/payload/事件/协商/generation，但当前 QEMU `axi-proxy`、`dpi_bridge.c`、`qemu_soc` 仍走 ABI v3。详见 §7.5。

---

## 2. 文件地图与建议阅读顺序

建议先读协议/共享内存，再读 QEMU client，再读 DPI/SV 适配，最后看 BFM 和测试。

| 顺序 | 文件 | 作用 | 重点看什么 |
|---|---|---|---|
| 1 | `shared/bridge_abi.h` | ABI v3 布局与内联环操作 | 结构体大小/偏移、SPSC req/rsp 环、`last_seq/cancel_through/rsp_fault`、slot 7 reverse 常量、`BridgeSignals` |
| 2 | `docs/abi-v3.md`、`docs/bidirectional-axi.md` | ABI/接口契约 | 正向/反向端口、地址、错误码、复位、超时、槽 7 所有权 |
| 3 | `shared/bridge_client.h/.c` | QEMU 侧客户端 | 多生产者锁、seq 分配、in-flight credit、dispatcher/futex、waiters、timeout/fault/cancel |
| 4 | `patches/qemu.patch`（`hw/misc/axi-proxy.c`、`hw/arm/virt.c`） | QEMU 设备端 | 共享文件校验/attach、BQL release、lockless MMIO、`reverse_tick`、IRQ timer/BH、多 IRQ、地址策略 |
| 5 | `sim/bridge/dpi_bridge.h/.c` | SV 侧 DPI 实现 | attach/ready、poll/rsp、reverse 非阻塞/阻塞 API、策略、signals/events、RAM map、时间/quantum |
| 6 | `sim/sv/cosim_dpi.svh`、`sim/sv/ram_dpi.svh` | SV DPI 声明 | 声明与 C 原型一致；纯 SV→C；禁止新增 export |
| 7 | `sim/sv/qemu_soc.sv`、`sim/sv/qemu_soc_if.sv` | 通用平台组件 | M_AXI/S_AXI/IRQ 向量、modports、reset/enable、默认接 `axi_qemu_backend` |
| 8 | `sim/sv/qemu_axi_master.sv` | 正向 BFM/桥适配 | 正向 poll、debug/finish 截获、ID/stale/reset、`M_RSP/Q_REPLY` 回复 |
| 9 | `sim/sv/qemu_axi_slave.sv` | 反向 S_AXI BFM | AW/W/AR/R 五通道、backend 仲裁、错误矩阵、reset/fault、AXI-13 `ENABLE_BURST` |
| 10 | `sim/sv/axi_qemu_backend.sv`、`axi_mock_backend.sv`、`axi_direct_ram_backend.sv` | 后端抽象 | 非阻塞 reverse API、策略校验、fault/错误分离、direct RAM 显式授权/H02 |
| 11 | `sim/tests/axi_bidir_tb.sv`、`axi_backend_qemu_tb.sv`、`axi_soc_tb.sv` | 真实闭环示例 | 一笔正向 + 一笔反向的完整时序 |
| 12 | `shared/bridge_abi_v4.h`、`sim/tests/test_abi_v4.c` | ABI v4 协议（R4 修复） | 四队列/信用/payload 所有权生命周期（producer→queue→consumer→return，descriptor payload_lease 绑定、high-bit 消费者交接 token、入队失败回滚、提前 release/复用拒绝）/slot state lock/有界 lease/cancel 排空/RECLAIM/事件 generation/op_gate/control_lock 代次绑定/严格单侧 ack；当前未接入默认 QEMU/DPI |

---

## 3. 当前平台架构（默认全事务路径）

```text
                         ┌──────────────────────── QEMU 进程 ────────────────────────┐
                         │                                                           │
                         │  Guest CPU / RAM / GICv3 / PL011 / MMIO Devices          │
                         │       │                                                   │
                         │       │ MMIO 0x0e000000 (axi-proxy window)                │
                         │       ▼                                                   │
                         │  ┌─────────────┐   ┌──────────────────────────────────┐   │
                         │  │  axi-proxy  │──►│ BridgeClient                     │   │
                         │  │ forward     │   │  mutex / seq / credit≤16 /       │   │
                         │  │ reverse     │   │  dispatcher / waiters / futex    │   │
                         │  │ multi-IRQ   │   └──────────────┬───────────────────┘   │
                         │  └─────────────┘                  │                       │
                         │        ▲                          │ mmap shared file      │
                         │        │ address_space_rw         │                       │
                         │        │                          ▼                       │
                         │  QEMU System AddressSpace    ABI v3 BridgeHeader          │
                         │  (RAM / MMIO / GIC / PL011)  ┌──────────────────────┐     │
                         │        ▲                     │ slot0 fwd req/rsp    │     │
                         │        │                     │ slot7 rev req/rsp    │     │
                         │        │                     │ 64-bit signals/events│     │
                         │        │                     │ sync/time fields     │     │
                         │        │                     └──────────┬───────────┘     │
                         └────────┼────────────────────────────────┼─────────────────┘
                                  │ reverse 响应                    │ 正向请求/响应
                                  │                                 │
┌─────────────────────────────────┼─────────────────────────────────▼─────────────────┐
│ SV 仿真器进程（Verilator / VCS） │                                                   │
│                                  │   DPI-C（SV→C）                                  │
│                                  └────────► dpi_bridge.c                          │
│                                              ▲                                    │
│                                              │                                    │
│   ┌──────────────────────────────────────────┴──────────────────────────────┐     │
│   │ qemu_soc.sv / qemu_soc_if.sv                                            │     │
│   │    ├─ qemu_axi_master（Forward M_AXI）───► M_AXI ──► DUT AXI Slave CSR │     │
│   │    └─ qemu_axi_slave（Reverse S_AXI）◄─── S_AXI ◄── DUT AXI Master DMA  │     │
│   └──────────────────────────────┬─────────────────────────────────────────┘     │
│                                  │ backend contract                                 │
│                    ┌─────────────┴─────────────┐                                  │
│                    ▼                           ▼                                  │
│          axi_qemu_backend（默认）      axi_mock_backend（纯 SV 验证）              │
│          非阻塞 reverse DPI             AXI-15 direct RAM backend（显式 opt-in）  │
│                    │                                                              │
│                    ▼                                                              │
│          RTL DUT：AXI Slave CSR + AXI Master DMA + Local SRAM                     │
│                                                                                   │
│          可选：AXI-13 Burst（qemu_axi_slave ENABLE_BURST=1，RAM INCR）             │
│          可选：AXI-14 multi-outstanding manager / AXI-17 multi-port router        │
└───────────────────────────────────────────────────────────────────────────────────┘

额外回路：
  DUT IRQ ──► qemu_soc（IRQ_LINES[0..7]）──► DPI 信号矩阵 bits 56+ ──► QEMU irq timer
           ──► irq_bh（BQL 上下文）──► GICv3 SPI48.. / INTID80..
  CPU 访问 0x0e00f000..0x0e00f0ff debug/finish 页 ──► qemu_axi_master 在转发 DUT 前截获
```

**默认架构要点：**

- `qemu_soc` 默认实例化 `axi_qemu_backend`，反向访问不直接映射共享 DDR；它通过非阻塞 reverse DPI 进入 ABI v3 槽 7，最终由 QEMU `address_space_rw()` 访问 QEMU Guest RAM/授权 MMIO。
- `qemu_axi_slave` 默认 `ENABLE_BURST=0`，即单拍子集；`ENABLE_BURST=1` 才开启 AXI-13 RAM INCR burst，且 burst 仍逐拍走 backend 事务路径。
- `axi_direct_ram_backend` 仅由 AXI-15/16 独立测试显式例化；不属于默认 `qemu_soc` 链路。
- `qemu_axi_master` 在把请求驱动到 `M_AXI` 之前，先检查 debug/finish 页（默认偏移 `0xF000..0xF0FF`）；finish 写先回应该笔 BridgeRsp，再发布 `VCORE_FINISH` 并置 `finished`。

---

## 4. 两个世界的同步（Review 的核心）

QEMU 进程和 SV 仿真器进程各有独立的时间、线程和内存视图，桥的正确性依赖以下几组同步契约。

### 4.1 两个世界对照

| 维度 | QEMU 世界 | SV 世界 |
|---|---|---|
| 执行模型 | TCG vCPU 线程 + 主循环 + 设备/定时器/BH | 时钟沿驱动的 RTL/Verilator/VCS；可有多测试线程 |
| 时间 | QEMU 虚拟时间（可 `icount`/定时器） | SV 仿真时间（`$time` / `aclk` 周期） |
| 默认关系 | **异步**：互不等待，仅靠事务/共享内存握手 | **异步**：DPI 调用立即返回，不阻塞时钟（非阻塞 API） |
| 锁 | QEMU BQL；MMIO 等待时显式释放 BQL | SV 时钟/状态机在 posedge 推进；DPI 是同步函数调用 |
| 访问共享方式 | `mmap` 共享控制文件；`BridgeClient` 多线程访问 | `import "DPI-C"` 调 `dpi_bridge.c`；SPSC 消费者 |
| 时间戳 | `BridgeHeader.qemu_time_ns`（observe/quantum） | `BridgeHeader.sv_time_ps`（`dpi_bridge_set_sim_time`） |
| 中断 | 采样 64-bit 信号矩阵 → 虚拟定时器 → BH → `qemu_set_irq` | `dpi_bridge_set_signal`/`set_irq_at` 写 level + rising events |

### 4.2 共享内存布局与 SPSC 规则（ABI v3）

| 结构 | 大小 | 作用 |
|---|---:|---|
| `BridgeHeader` | 13280 B | 整个控制区：magic/version/struct_size/caps/ready/time/signals/8 个 `BridgeDev` |
| `BridgeDev` | 1584 B | 每设备槽：`req_head/tail`、`rsp_head/tail`、`rsp_wake`、`client_active`、`last_seq`、`cancel_through`、`rsp_fault`、`req_q[16]`、`rsp_q[16]` |
| `BridgeTxn` | 64 B | 正向/反向请求：seq/flags/size/len/attr/master_id/addr/wdata/wstrb/timestamp |
| `BridgeRsp` | 32 B | 响应：seq/resp/rdata/timestamp |
| `BridgeSignals` | 536 B | 64-bit 双向 level、每个信号 rising edge 事件计数、变化 seq |

同步规则：

- **SPSC 环**：正向槽（slot0）`req_q` 是 QEMU 生产者/SV 消费者，`rsp_q` 是 SV 生产者/QEMU 消费者；反向槽（slot7）方向相反：`req_q` 是 SV 生产者/QEMU 消费者，`rsp_q` 是 QEMU 生产者/SV 消费者；深度 16；索引是 free-running 32-bit，slot 用 `& 15`；读写用 release/acquire 原子操作；写方先填 payload，再发布 tail；读方观察 tail 后取 payload，再发布 head。
- **64-bit seq 独立于 32-bit 环游标**：`BridgeClient` 分配前先持久化 `last_seq`（release），入队失败允许空号但**绝不复用**；达到 `UINT64_MAX` 后拒绝新请求。环游标回绕不导致 seq 混淆。
- **8 个设备槽 + 槽 7 反向**：默认正向使用普通槽（`qemu_soc` 用 slot0）；`BRIDGE_REVERSE_DEV=7` 在 reverse 启用时保留。`client_active`: 0 free、1 forward、2 reverse offer、3 reverse active。槽 7 只能由一个 SV 发起者/一种 API 模式占用。
- **取消与故障**：`cancel_through` 公布已取消的 seq 范围，DPI poll 跳过、rsp 前检查；`rsp_fault` 是 sticky 发布/会话故障；`BridgeClient` 把故障转为等待者 `DECERR` 并停止该槽；恢复必须新建 shm/重新 attach，不能在活跃映射上二次 attach。

### 4.3 启动/握手时序

```text
时间 ─────────────────────────────────────────────────────────────────────────►

SV 进程（先启动）
  dpi_bridge_attach()
    ├─ open/truncate/mmap 控制文件
    ├─ memset 清零 BridgeHeader
    ├─ magic/version=3/struct_size/n_dev/caps
    └─ ready = 0
  dpi_bridge_reverse_enable()   （可选，在 ready 前）
    └─ caps |= BRIDGE_CAP_REVERSE；slot7 client_active: 0 → 2(OFFER)
  aresetn 释放，DUT out of reset
  dpi_bridge_ready(dev)         （可重复调用）
    └─ ready = 1
  进入 poll/响应服务循环

QEMU 进程（后启动，由 supervisor 在 SV ready 后拉起）
  axi-proxy realize
    ├─ 打开同一个 shm 文件
    ├─ 校验 size == sizeof(BridgeHeader)
    ├─ 校验 magic / version==3 / struct_size
    ├─ BridgeClient init/start
    │    └─ CAS slot.client_active: 0 → 1（forward owner）
    ├─ 若 -global axi-proxy.reverse=on:
    │    └─ 要求 cap REVERSE + slot7 OFFER(2)；CAS 2 → 3(ACTIVE)
    └─ 启动 irq timer / reverse timer（如启用）/ 开始 guest 执行
```

关键顺序不变量：

- **SV 必须先初始化共享文件，QEMU 后 attach**；QEMU 校验失败必须拒绝启动。
- 启动器/supervisor 规范要求 **SV 先初始化共享文件，并在 reset 释放、SV 测试台 ready marker 后，才拉起 QEMU**；QEMU attach 会校验 magic/version/struct_size，但当前 `axi-proxy` 实现本身**不强制检查 `hdr->ready==1`**，因此启动顺序由 launcher/supervisor 保证（review 时需要确认这一点）。
- 每次运行使用**全新的 shm 控制文件和 RAM 文件**；不复用崩溃/残留会话的旧映射。
- 反向 API 只能在 `dpi_bridge_reverse_enable()` 且 QEMU 接受（slot7 `ACTIVE=3`）后使用；阻塞 API 与异步 API 在同一会话内不能混用。

### 4.4 正向事务同步：futex / dispatcher / credit

- QEMU 侧多 vCPU/设备线程可同时进入 `axi-proxy`；`BridgeClient` 用 `c->lock` 串行化 `seq` 分配与 `req_q` push（保持 SPSC 环对 SV 是单生产者视图）。
- `BridgeClient` 维护最多 16 个 in-flight waiter（`waiters[i]`），每个 waiter 对应一个 `seq`；`in_flight==max_outstanding` 时新 producer 在 `credit_cond` 等待。
- SV `dpi_bridge_rsp_txn()` 把响应写入 `rsp_q` 后递增 `rsp_wake` 并 `futex(FUTEX_WAKE)`。
- QEMU dispatcher 线程等待 `rsp_wake`（Linux futex，超时 100 ms 便于检查 stop），醒来后先**读取 wake word**，再排空 `rsp_q`；响应按 `seq` 找到 waiter，写 `rdata/resp/done`，broadcast `rsp_cond`。这个“load-before-drain”顺序避免 wake race 丢失。
- `bridge_client_xfer()` 等待自己有 deadline 的 `pthread_cond_timedwait`；超时/停止/故障走 `quantum_fail_locked()`：置 `failed`、`sync_flags|=BRIDGE_SYNC_FAILED`、槽 `rsp_fault=1`、取消等待者。超时不自动重试有副作用的 MMIO。
- **BQL 释放**：QEMU `axi_proxy_xfer()` 在调用 `bridge_client_xfer()` 前保存 `bql_locked()`，释放 BQL，返回后重新获取；`memory_region_enable_lockless_io(&s->regs)` 允许多线程进入设备。这样 vCPU 等待慢 SV 时，其他 vCPU、定时器、DMA/设备线程仍可运行；proxy 状态由 `BridgeClient` 自己的锁/waiter 表保护，IRQ 通过 BH 回到 BQL 上下文驱动。

### 4.5 反向事务同步：主循环 realtime timer

- QEMU `axi-proxy` 在 `reverse=on` 时创建 `QEMU_CLOCK_REALTIME` 定时器 `reverse_timer`；`reverse_tick()` 每隔约 50 µs（宿主时间）运行一次，**不依赖 vCPU 前进**，用于服务 SV 发来的槽 7 请求。
- 每次 tick 最多 pop 一笔 `BridgeTxn`（slot7），校验 `seq == reverse_seq+1`、shape/flags/wstrb/空 attr/master_id、`reverse_addr_allowed()`，然后调用 `address_space_rw(&address_space_memory, ...)` 访问 QEMU 系统地址空间，最后 push `BridgeRsp` 到 slot7 `rsp_q`；若没有请求或出错按约定重排 timer/置 fault。
- QEMU 侧反向策略在 `reverse_tick` 内**独立再次检查**：guest RAM 允许；PL011 UARTIBRD 仅当 `reverse-mmio=on`；proxy 自身、GIC、PCIe、secure、未授权 MMIO 拒绝为 DECERR。不能只依赖 SV 侧检查。
- SV 侧使用**非阻塞** reverse API（`dpi_bridge_reverse_try_submit` / `poll_response` / `abort` / `status`）：
  - `try_submit` 立即返回 seq（0）或 busy(1)/DECERR(3)/fault(-1)/arg(-2)，不 sleep；
  - 等待期间 SV 正常推进时钟、处理 IRQ、继续正向事务；每个时钟/调度点调用 `poll_response(seq)`，返回 0 继续等待，返回 1 得到 result/resp，负值进入 sticky fault；
  - 超时由 SV/上层用单调时钟或周期计数判定后调用 `abort(seq)`；`abort` 置 session fault，迟到响应不能匹配新请求；
  - 旧阻塞 `dpi_bridge_reverse()` 仅兼容历史参考路径：它在调用线程内循环/休眠等待，期间 SV 时钟不前进；新代码不得混用两种 API。

### 4.6 IRQ / 信号同步

- ABI v3 `BridgeSignals` 有 64 位 SV→QEMU level、64 位 QEMU→SV level；每一位有 rising-edge 事件计数（`sv_to_qemu_events[64]`），并带变化 seq。
- 约定：bits 0..55 是通用信号；bits 56..63 保留给设备 IRQ（dev N → 56+N）。P0 AXI-19 多路 IRQ 参数化 `qemu_soc`/`qemu_soc_if` 的 `IRQ_LINES` 和 `IRQ_SIGNAL_BASE`；平台配置强制 signal 位于 56..63 且连续，QEMU 参数同时生成 `axi-proxy.irq-line=<首 signal>`。
- QEMU 侧 `axi-proxy` 在每笔 MMIO 后和虚拟时间约 10 µs 的 `irq_timer` 采样信号；`irq_lock` 始终序列化所有采样者（timer/MMIO 回调）与 BH 对 `irq_level/irq_out/irq_seen` 的访问，BH 按锁定快照驱动 GIC（不再解锁后重读可变电平），与 observer 开关无关。边缘/电平 mask 与短脉冲合并语义见 AXI-19；`make qemu-irq-race-test` 定向覆盖 observer=off、双 vCPU 并发 MMIO、timer/BH 竞争、最终电平与 GIC clear/rearm。
- Review 注意：SV 侧 `set_signal` 写 level 和 event counter 需使用原子操作；IRQ 是电平/边沿语义，不是跨世界共享时钟的逐周期同步；在 SV 仿真结束前要确保 IRQ 已传播或被测试台显式等待。

### 4.7 时间同步模式（默认 off）

| 模式 | 机制 | 适用/限制 |
|---|---|---|
| `off`（默认） | 两世界独立推进，不同步；只有事务握手 | 最快；驱动轮询/超时是宿主/虚拟时间行为，不保证固定时序 |
| `observe` | SV 每拍发布 `sv_time_ps`；QEMU 在 MMIO 后/IRQ timer 采样 `qemu_time_ns`；不阻塞 | 只做被动偏差/延迟观测；不限制推进 |
| `quantum`（原型） | 单核 + icount 半窗口握手；QEMU 等待 SV 到达 deadline；SV 领先超窗置 FAILED；DONE/FAILED 标志 | 仅 dev0/单核/单时钟域；依赖 QEMU 10.2.4 定时器/icount 语义；不模拟真实 CPI/缓存/总线争用，不保证重复运行事务序列相同 |
| `sync_flags` | `QUANTUM/DONE/FAILED/OBSERVE` 位共享 | 任一侧失败都不得继续复用旧映射；恢复需重启 |

### 4.8 复位、fault、取消、重启、实例隔离

- **复位**：SV `aresetn=0` 时不得发布 `ready`；新运行必须新建 shm 和 RAM 映射。反向 pending 的请求在复位/超时时必须 abort，`qemu_axi_master` 若已出队正向请求，会按阶段发送唯一终结响应（未发 AXI 握手=DECERR 取消；已发握手=SLVERR+session fault+stale ID；已捕获 B/R=真实完成）。
- **fault 语义**：`rsp_fault`/`BRIDGE_SYNC_FAILED` 是 sticky；错误响应（OKAY/SLVERR/DECERR）与传输/会话 fault 分离；会话 fault 需重新 attach/重启两端，不能重试有副作用的访问。
- **取消**：`BridgeClient` stop/cancel 写 `cancel_through`，唤醒等待者；DPI 跳过已取消请求并在发布响应前检查；已经发生的写副作用保留。
- **实例隔离**：`scripts/axi_instance.py` 管理全局锁、独立 shm/RAM/socket/日志路径、session xattr/pin 身份、残留备份清理；`scripts/sim_supervisor.py` 管理 QEMU/SV 进程组、超时和整体退出；并行实例不得复用同名文件。
- **Review 重点**：任何路径都不能在未知/残留会话上继续发布请求；清理必须只作用于当前实例身份（见 `docs/axi-instance-isolation.md`）。

---

## 5. 例子 A：一笔正向传输（Guest CPU 写 DUT CSR）

场景：guest CPU 执行一次 8 字节写，目标地址 `0x0e000048`（proxy 窗口基址 `0x0e000000` + 偏移 `0x48`），数据 `0x0123456789abcdef`。DUT 在 AXI Slave CSR 上处理这笔写。

### 5.1 逐步过程

1. **Guest CPU 发起 MMIO**：CPU 执行 store `0x0123456789abcdef -> 0x0e000048`；QEMU 把该地址路由到 `axi-proxy` 的 MemoryRegion（64 KiB 窗口）。
2. **QEMU axi-proxy 构造请求**：`axi_proxy_xfer(s, off=0x48, size=8, is_write=true, wdata=..., attrs)`：
   - 填充 `BridgeTxn`：`flags=BRIDGE_TXN_F_WRITE`、`size=8`、`len=1`、`addr=0x48`、`wdata=0x0123456789abcdef`、`wstrb=0xff`（`((1<<8)-1)<<(0x48&7)=0xff`）；
   - `master_id = attrs.requester_id`，`attr = bridge_attr_pack(...)`；
   - `t.timestamp_ps` 读取共享头 `sv_time_ps`（观测模式下有意义）。
3. **QEMU 等待前释放 BQL**：`axi_proxy_xfer` 记录 `had_bql`，`bql_unlock()` 后调用 `bridge_client_xfer()`；其他 vCPU/定时器/设备可继续运行。
4. **BridgeClient 提交并等待**：
   - 在 `c->lock` 下等待 `in_flight < max_outstanding`（≤16），找空 waiter slot；
   - 分配 `seq = ++dev->last_seq`（先 release store 持久化，再填 waiter）；`t.seq = seq`；
   - `bridge_dev_req_push(dev, &t)` 把请求写入 slot0 `req_q[tail & 15]`，release 发布 `req_tail`；
   - producer 在 `rsp_cond` 上等待（默认/配置超时），`in_flight++`。
5. **SV 拉取请求**：`qemu_axi_master` 在 `Q_IDLE` 的时钟沿调用 `dpi_bridge_poll_txn(0, seq, addr, size, len, is_write, wdata, wstrb, attr, master_id, ts)`：
   - DPI 在 slot0 检查 `req_head != req_tail`，acquire 读 tail，复制槽，release 发布 `req_head`；跳过 `seq <= cancel_through`；
   - 返回 `addr=0x48`、`size=8`、`len=1`、`is_write=1`、`wdata=...`、`attr/master_id/ts`。
6. **debug/finish 页优先级**：`qemu_axi_master` 先调用 `vcore_mmio::valid_beat()` 和 `debug_access()`。本例 `0x48` 不在 debug 页 `0xF000..0xF0FF`，继续走 DUT；若访问 `0x0e00f000..` 则由桥直接回复，不进入 DUT（finish 写先回 BridgeRsp 再 `VCORE_FINISH`）。
7. **驱动 M_AXI 写**：`qemu_axi_master` 选择 AXI ID（优先 `master_id` 低位并避开 stale ID），置 `core_req_valid` → `axi_master_bfm`：
   - 驱动 AW：`awaddr=0x48`、`awsize=3`（8B）、`awlen=0`、`awburst=INCR`、`awvalid`，等待 `awready`；
   - 驱动 W：`wdata` 放在对应 lane（偏移 0x48 lane0，无需移位）、`wstrb=0xff`、`wlast=1`、`wvalid`，等待 `wready`；
   - AW/W 独立握手（允许先到/同拍/背压）；DUT AXI Slave 接收并返回 `bvalid/bresp=OKAY/bid`。
8. **正向响应回传**：`axi_master_bfm` 捕获 B，`qemu_axi_master` 在 `Q_WAIT_RSP` 捕获响应后进入 `Q_REPLY`，调用 `dpi_bridge_rsp_txn(0, seq, rdata=0, resp=OKAY)`：
   - DPI 写 slot0 `rsp_q`（检查 `seq <= cancel_through`/`rsp_fault`，满时重试最多 1000 次后置 fault），release 发布 `rsp_tail`，递增 `rsp_wake` 并 futex wake。
9. **QEMU 唤醒退出**：dispatcher 线程从 futex 醒来，先读 `rsp_wake`，再排空 `rsp_q`，按 `seq` 找到 waiter，写入 `rdata=0/resp=OKAY/done=true`，broadcast；`bridge_client_xfer()` 返回；`axi_proxy_xfer` 重新 `bql_lock()`；`axi-proxy` 将 AXI_OKAY 映射为 `MEMTX_OK`，guest CPU 继续执行。
10. **清理阶段**：`axi_master_bfm` 清 `awvalid/wvalid/bvalid` 状态；`Q_REPLY` 清 `bridge_inflight`；等待下一次 `enable`/reset/结束。

读操作的区别：请求 `flags` 无 `WRITE`，BFM 驱动 AR（`arsize/arlen=0`），DUT 返回 R（`rdata/rresp/rlast`）；`qemu_axi_master` 按 `cur_lane`/`cur_size` 把 R 数据右对齐掩码后填入 `BridgeRsp.rdata`，其余同步路径相同。

### 5.2 正向时序图

```mermaid
sequenceDiagram
    participant CPU as QEMU Guest vCPU
    participant PX as QEMU axi-proxy / BridgeClient
    participant SHM as ABI v3 shm + dpi_bridge.c
    participant BFM as SV qemu_axi_master
    participant DUT as DUT AXI Slave CSR

    CPU->>PX: MMIO write 0x0e000048 = 0x0123456789abcdef
    Note over PX: t.addr=0x48 t.size=8 t.len=1 t.flags=WRITE<br/>t.wstrb=0xff t.seq=++last_seq
    PX->>SHM: push slot0 req_q (release tail)
    Note over PX: bql_unlock()<br/>等待 rsp_cond
    SHM->>BFM: dpi_bridge_poll_txn(0,...) 返回请求
    BFM->>DUT: AW(addr=0x48,size=3,len=0) 与 W(data,wstrb=0xff,last=1)
    DUT-->>BFM: B(resp=OKAY, bid)
    Note over BFM: Q_WAIT_RSP 捕获 -> Q_REPLY
    BFM->>SHM: dpi_bridge_rsp_txn(0, seq, rdata=0, resp=OKAY)
    SHM->>PX: rsp_q + rsp_wake futex
    PX->>CPU: waiter done; bql_lock(); MEMTX_OK
```

---

## 6. 例子 B：一笔反向传输（DUT AXI Master 读 QEMU RAM）

场景：DUT 内置 AXI Master DMA 通过 `S_AXI` 读 QEMU guest RAM 的 8 字节，系统物理地址 `0x40000100`（默认 guest RAM 基址 `0x40000000` 内）。默认 backend 是 `axi_qemu_backend`（全事务路径）。

### 6.1 逐步过程

1. **DUT 发起 S_AXI 读**：DUT AXI Master 驱动 `arvalid=1`，`araddr=0x40000100`、`arsize=3`（8B）、`arlen=0`、`arburst=INCR`、`arid=...`；等待 `arready`。
2. **`qemu_axi_slave` 捕获并仲裁**：`S_IDLE` 捕获 AR 到 `ar_buf_*`，按读写轮询仲裁选中读请求，置 `rd_active_q`，向 backend 驱动 `be_req_valid=1`、`be_req_write=0`、`be_req_addr=0x40000100`、`be_req_size=8`、`be_req_wstrb=0`；`be_req_valid` 握手后只提交一次，进入 `S_RD_RSP`。
3. **`axi_qemu_backend` 本地策略检查**：
   - 检查 size ∈ {1,2,4,8}、对齐、无 64-bit 溢出、写掩码合法；
   - 调用生成策略 `hdvsoc_reverse_async_policy_allowed(0x40000100, 8)` → 命中 guest RAM，允许；
   - 如果需要 MMIO（如 `0x09000024`），还必须 `mmio_enable=1` 且 `hdvsoc_reverse_mmio_policy_allowed(...)` 通过；然后调用 `dpi_bridge_reverse_set_mmio(mmio_enable)`；
   - 不满足策略 → 本地 `DECERR`，不发布反向请求，不消耗 seq。
4. **DPI `try_submit` 发布反向请求**：`dpi_bridge_reverse_try_submit(addr=0x40000100, size=8, is_write=0, data, &seq)`：
   - 检查 `BRIDGE_CAP_REVERSE`、slot7 `client_active == ACTIVE(3)`、session 未 fault、不是 BLOCKING 模式、`g_reverse_pending==0`；
   - `reverse_async_policy_valid` 再次校验（本地防线，QEMU 还会独立校验）；
   - `seq = ++slot7.last_seq`（非 0、单调、不复用）；填 `BridgeTxn{seq, addr=0x40000100, size=8, len=1, flags=0(读)}`；
   - `bridge_dev_req_push(slot7, &t)` 写入 slot7 `req_q`；置 `g_reverse_pending=1`、`g_reverse_pending_seq=seq`；返回 `seq`（0=OK）。
5. **backend 等待但 SV 不停钟**：`axi_qemu_backend` 进入 `B_WAIT`，记录 `pending_seq`；每个 SV 时钟调用 `dpi_bridge_reverse_poll_response(seq, &rdata, &resp)`。在 QEMU 响应前返回 0：
   - SV 时钟继续推进（DUT 其他逻辑/IRQ/正向事务仍可运行）；
   - 不 sleep、不阻塞、不重复提交；若上层有 timeout_cycles 到期，调用 `dpi_bridge_reverse_abort(seq)` 并置 sticky `fault`。
6. **QEMU `reverse_tick` 取请求**：约 50 µs 宿主时间后，QEMU 主循环 `reverse_tick()` 运行（realtime timer，不依赖 vCPU 前进）：
   - 检查 slot0/slot7 `rsp_fault`；`bridge_dev_req_pop(slot7, &t)` 取出请求；
   - 检查 `t.seq == reverse_seq + 1`、`t.len==1`、`t.attr==0`、`t.master_id==0`、flags/size/align/wstrb 形状合法；
   - `reverse_addr_allowed(s, t.addr, t.size, write)` 再校验地址策略（guest RAM 允许；PL011 UARTIBRD 仅 `reverse-mmio=on`；proxy/GIC/PCIe/secure/未授权地址拒绝）；
   - 调用 `address_space_rw(&address_space_memory, 0x40000100, MEMTXATTRS_UNSPECIFIED, buf, 8, read)` 读取 QEMU Guest RAM；映射 `MemTxResult`：`MEMTX_OK→OKAY`、`MEMTX_DECODE_ERROR→DECERR`、其他错误→`SLVERR`；
   - 填 `BridgeRsp{seq=t.seq, resp, rdata=ldq_le_p(buf)}`，`bridge_dev_rsp_push(slot7, &r)`；出错/seq 不连续/`rsp_fault` 则置 fault 并 abort session。
7. **DPI poll 取响应**：SV 下一次 `dpi_bridge_reverse_poll_response(seq,...)`：
   - session 健康且 `slot7.rsp_q` 有响应；检查响应的 `seq == pending_seq` 且 resp ∈ {OKAY, SLVERR, DECERR}；
   - 返回 1，填 `result=0x...`、`resp`；清除 `g_reverse_pending`。
8. **返回 DUT**：`axi_qemu_backend` 在 `B_RESP` 驱动 `rsp_valid/rsp_rdata/rsp_resp`；`qemu_axi_slave` 在 `S_RD_RSP` 捕获，按 `rd_lane` 把数据放到 AXI R lane，输出 `rid=arid/rdata/rresp/rlast=1`；DUT 收到 R 拍完成读事务。

### 6.2 反向写与 MMIO

- **反向写**：DUT 驱动 AW+W → `qemu_axi_slave` 缓存/提交 `be_req_write=1` → `axi_qemu_backend` `try_submit(is_write=1, data)` → QEMU `reverse_tick` 校验 `flags=WRITE`、`wstrb=((1<<size)-1)` 后 `address_space_rw(..., write=true)` → `BridgeRsp` → backend → B 响应回 DUT。
- **MMIO 反向**：默认 `reverse-mmio=off`，SV `mmio_enable=0`，任何 PL011/其他 MMIO 都本地 DECERR；显式 opt-in 必须同时满足：
  1. QEMU 启动参数 `-global axi-proxy.reverse-mmio=on`；
  2. SV 发送 `dpi_bridge_reverse_set_mmio(1)`（`axi_qemu_backend` 的 `mmio_enable=1`）；
  3. 地址/宽度命中生成白名单 `PL011 UARTIBRD 0x09000024 / 4B`（只允许 4 字节、full-width 读写）；
  4. 两侧策略函数一致（生成头 `hdvsoc_reverse_mmio_policy_allowed`）。
- **busy / 错误 / 取消**：
  - 已有 pending 时再次 `try_submit` 返回 `BUSY(1)`：不分配 seq、不 push，调用者不得重复提交；`axi_qemu_backend` 将其作为 `SLVERR` 返回、session 健康；
  - 本地 policy 失败返回 `DECERR(3)`：不分配 seq、不 push；
  - wrong seq/畸形响应/超时 abort/`rsp_fault`/`sync_flags FAILED` → `DPI_REVERSE_ERR_FAULT(-1)` 或 sticky fault，迟到响应被隔离，必须新建 shm 重连；
  - 参数错误/无 pending/错误 seq（健康 session）→ `DPI_REVERSE_ERR_ARG(-2)`，不改变 pending/环/seq，修正后可继续 poll。

### 6.3 反向时序图

```mermaid
sequenceDiagram
    participant DUT as DUT AXI Master DMA
    participant SLV as SV qemu_axi_slave
    participant BE as axi_qemu_backend
    participant SHM as ABI v3 slot7 + dpi_bridge.c
    participant QEMU as QEMU axi-proxy / reverse_tick
    participant AS as QEMU AddressSpace

    DUT->>SLV: AR 0x40000100 size=8 len=0
    SLV->>BE: be_req read addr=0x40000100 size=8
    BE->>BE: local shape + policy check
    BE->>SHM: dpi_bridge_reverse_try_submit(...)
    SHM->>SHM: slot7 seq=++last_seq; push req_q
    Note over BE: B_WAIT<br/>SV 时钟继续推进/IRQ
    SHM-->>BE: poll_response(seq) -> 0 (等待)
    QEMU->>SHM: reverse_tick (realtime ~50us)
    SHM-->>QEMU: pop slot7 BridgeTxn
    QEMU->>QEMU: seq/shape + reverse_addr_allowed
    QEMU->>AS: address_space_rw(0x40000100, 8, read)
    AS-->>QEMU: data + MemTxResult
    QEMU->>SHM: push slot7 BridgeRsp(seq,rdata,resp)
    SHM-->>BE: poll_response -> 1 (rdata, resp)
    BE->>SLV: be_rsp_valid/rdata/resp
    SLV->>DUT: R beat (rid, rdata, rlast=1)
```

---

## 7. Review 清单（按模块）

### 7.1 ABI v3 布局与共享内存

- [ ] `sizeof(BridgeTxn)==64` / `BridgeRsp==32` / `BridgeDev==1584` / `BridgeSignals==536` / `BridgeHeader==13280` 静态断言与字段偏移一致；`BRIDGE_VERSION=3`。
- [ ] magic/version/struct_size 检查覆盖 QEMU attach 和 `BridgeClient` init；旧版本/错误大小拒绝。
- [ ] SPSC 环使用 release/acquire；tail 在数据写完后发布；head 在数据读完、seq 校验后发布；空/满/回绕边界正确。
- [ ] 32-bit 环游标回绕不会导致 slot 覆盖；64-bit `seq` 不复用；`last_seq` 在发布前持久化；空号不会让 dispatcher 错配 waiter。
- [ ] `cancel_through` 只在取消时发布；DPI skip/publish 检查；`rsp_fault` sticky 且阻止后续请求；响应环满的重试/失败路径有界。
- [ ] slot7 reverse 所有权：`0→2(OFFER)→3(ACTIVE)` CAS；未启用时槽 7 不参与正向 poll；反向 owner/API 模式不混用。
- [ ] 信号矩阵 64-bit level、rising events、变化 seq 的原子序；bits 56..63 保留不冲突；多 IRQ 配置一致。

### 7.2 QEMU `BridgeClient` 与 `axi-proxy`

- [ ] 多 producer 下 `seq` 分配、`req_q` push 受 `c->lock` 保护，保持对 SV 的单生产者视图；credit 上限 ≤16，等待 credit 时释放锁且不丢唤醒。
- [ ] dispatcher 的 load-wake-before-drain 顺序正确，futex wait 超时可响应 stop；响应按 `seq` 匹配 waiter，未知/迟到响应计数/处理明确。
- [ ] `response_timeout_ms` 到期 → `quantum_fail_locked`/fault，不自动重试；waiter 唤醒结果一致（`DECERR/ret=-1`）；stop/cancel/idle 条件无死锁/use-after-free。
- [ ] `axi_proxy_xfer` 保存/释放/恢复 BQL 平衡；lockless MMIO 下 proxy 状态访问线程安全；IRQ `qemu_set_irq` 只在 `irq_bh`（BQL 上下文）执行，不在分线程按错误上下文直接调用。
- [ ] `reverse_tick` 在 realtime timer 上，不依赖 vCPU；每次最多一笔；seq 连续性/形状/`wstrb`/attr 校验；QEMU 侧独立地址策略（RAM/PL011 opt-in/proxy/GIC/PCIe/secure 拒绝）；`MemTxResult` 到 AXI resp 映射正确。
- [ ] unplug/unrealize 清理 timer/observer/client；unrealize 正确设置 fault/释放；多 IRQ 属性范围/连接正确；`virt` 内存布局与 guard 一致。

### 7.3 DPI / SV 适配与 BFM

- [ ] `dpi_bridge.c` attach 清零旧 shm、初始化字段/caps/ready=0；每次新运行新建映射；`ready` 置位时机在 reset 释放后；QEMU 不会早于 ready 发请求。
- [ ] `dpi_bridge_poll_txn` 不消费 slot7（reverse 启用时）、跳过 cancel、复制字段完整（含 attr/master_id/timestamp）；`dpi_bridge_rsp_txn` 保持 seq/resp 合法、满环重试/故障有界。
- [ ] 非阻塞 reverse API 的返回码矩阵完全符合契约（0/1/3/-1/-2），不 sleep/不阻塞；busy 不重复提交；wrong seq arg 不改状态；fault sticky；abort 后迟到响应隔离；阻塞 vs 异步 API 所有权互斥。
- [ ] 生成策略 header 在 SV backend 和 QEMU reverse_tick 两侧使用同一套规则；MMIO 默认关闭/双重 opt-in/白名单宽度/对齐；proxy 回访和跨窗口/越界拒绝为 DECERR。
- [ ] `qemu_axi_master`：debug/finish 页优先截获；`valid_beat`/size/len/ID/stale/reset 语义；`Q_REPLY` 只回一次 BridgeRsp；AW/W 独立背压、B/R 检查、错误码归一化；reset 三种阶段（cancel/abort+session fault+stale ID/complete）符合文档。
- [ ] `qemu_axi_slave`：AW/W/AR 捕获与轮询仲裁；单拍错误矩阵（非对齐、超界、稀疏/越位 WSTRB、零 strobe、未支持 burst）；B/R 背压稳定；backend fault sticky；reset 清状态；AXI-13 `ENABLE_BURST` 默认不改变旧行为，Burst 仅 RAM INCR、4KiB/对齐/中途错误/WLAST 语义正确。
- [ ] backend 契约：`be_req_valid` 只提交一次；正常错误 vs `rsp_fault` 分离；`axi_qemu_backend` 从不调用阻塞式 `dpi_bridge_reverse()`；`axi_direct_ram_backend` 仅显式授权/owner/mapped RAM，默认全事务路径不启用。
- [x] AXI-14（R2-01/R3-04）：stale 非 LAST 不释放 tombstone，记录协议错误并保持 stale fault/ID 隔离；旧尾拍 LAST=1 仅按序消费 stale tombstone，不得完成新同 ID 请求；`stale_drain_ack` 清空 tombstone 与 stale fault，live fault 仍需 reset/restart；同 ID 多旧槽测试通过；**stale 故障期间保留无关 live 槽 completion**（live B 恰好完成/槽位回收，同 ID+通道仍由 tombstone 阻塞，drain 后复用），live 非 LAST 仍全流隔离。
- [x] AXI-17（R2-02）：地址译码使用 65 位排他末端，顶部溢出 `0xffffffffffffffff/1` 与 `0xfffffffffffffff8/8` 不命中目标 0；窗口溢出初始化拒绝；未映射时目标 valid=0、DECERR、计数准确；合法窗口最后一拍正常路由。

### 7.4 两个世界的同步与系统行为

- [ ] ready/startup order、reverse handshake、每 run 新 shm、shm/RAM 文件隔离、锁/session 身份/清理（`axi_instance.py`、`sim_supervisor.py`）无竞态。
- [ ] BQL 释放后其他 vCPU/定时器/设备仍推进；SV 等待反向响应时时钟继续推进；无 DPI sleep；无跨进程锁反转/死锁；超时/fault 后两端都能退出/重启。
- [ ] 正向/反向 IRQ：信号 level/rising event/多变 IRQ 映射/SV-to-QEMU 位与 GIC SPI 对应；QEMU 采样时机/边沿/短脉冲/合并行为符合文档；IRQ BH 在 BQL 下执行。
- [ ] 时间模式：off 不阻塞；observe 只读时间不改变推进；quantum 约束窗口、DONE/FAILED、单核/单时钟限制、失败不继续；时间戳单位/换算（ps vs ns）正确。
- [ ] 复位/取消/重启路径：不静默丢弃等待者、不重试有副作用请求、旧响应/旧 ID 不污染新事务、旧会话不能复用。

### 7.5 ABI v4（R4 修复：独立 opt-in 协议，尚未接入默认链路）

- [x] 未协商/REJECTED 状态拒绝所有数据面提交（`ERR_NOT_NEGOTIATED`）；协商成功先发布元数据再打开 `op_gate=ACTIVE`。
- [x] 四独立队列（fwd_req/fwd_rsp/rev_req/rev_rsp）信用/SPSC release/acquire/满空回绕正确；`op_gate` 高 16 位 phase、低 16 位活跃操作数。
- [x] payload 池/租约/所有权（R2-03/R3-01/R3-03/R4-01）：payload.state 高位为瞬态槽锁，并新增 QUEUED/CONSUMER 所有权相位；alloc/commit/release/cancel 及 descriptor 校验在锁内完成身份/状态检查与元数据修改（commit 取得独占权后才写 seq），消除 validate→CAS ABA；alloc lease 有界 1..`0x7fffffff`（bit31 保留给消费者交接 token），耗尽返回 `ERR_LEASE_EXHAUSTED=-17` 不绕回；`BridgeV4Txn/Rsp.reserved` 改为同偏移 `payload_lease` 绑定 descriptor 租约，push 校验 `slot/gen/seq/lease/beats` 并在取 credit/检查队列前建立 `QUEUED` 在途引用，`NO_CREDIT/FULL` 失败回滚回精确 READY；提前 release/cancel/重复 push/分配复用返回 `ERR_PAYLOAD_IN_USE=-18`；pop 校验 QUEUED 绑定并把 `payload.owner` 与 popped descriptor 的 `payload_lease` 轮换为 `bit31|allocation_lease` 消费者 token、状态转 CONSUMER；消费者读取后必须用 `payload_return_txn/rsp`（或 `payload_return`）显式归还并释放，producer descriptor 副本/旧 handle/token 无法提前 release/return 或复活；同 generation/slot/seq 新 lease ABA、四队列 fwd/rev request/response、入队失败回滚、pop 前后确定性屏障、256 轮并发早期 release、quiesce/restart 排空测试均覆盖。
- [x] R4-02 文档修正：明确区分句柄操作（校验 owner+lease+gen）与 descriptor 操作（push 校验 slot/gen/seq/payload_lease/len 并绑定 READY 生产者所有权，pop 校验 queued lease 并发放 high-bit 消费者 token，return 校验 token/owner/lease/gen/seq）；不再把 READY descriptor 校验误述为 owner/lease 检查。
- [x] R5-01 可信协作模型收敛：当前 QEMU/DPI/SV/协调者属同一可信协作域；保留 lease/token 仅用于生命周期/旧租约隔离/未改写 descriptor 误用防护，**不承担恶意调用者身份认证/权限隔离/防共享内存篡改**。明确禁止生产者自行构造/改写消费者 token，消费者读取完成后凭 pop 原样 descriptor/token 负责归还一次；Codex R5 本地副本改写 bit31 复现案例作为信任边界记录，不新增认证/加密/权限体系。
- [x] R5-02 长度校验描述修正：请求 `BridgeV4Txn.len` 在 BURST 时校验 2..256 且 `payload.beats >= len`（容量下限）；`BridgeV4Rsp` 无 `len` 字段，`rsp_push` 传入 len=0，不校验响应拍数或与原请求的一致性。按原请求核对响应拍数/实际数据长度由未来更高层事务/响应关联层负责，当前 ABI v4 未实现、无协议层短响应负测保证。
- [x] generation/restart（R2-04/R3-02/R3-05）：`control_lock`（复用 header 预留字段，布局不变）串行化 begin/ack/restart；`quiesce_begin` 进入独占 PREPARING 后重新校验 generation，失配时保留 live count 回退 ACTIVE 并返回 `ERR_STALE_GEN`；`quiesce_ack` 仅接受精确 `SIDE_QEMU`/`SIDE_SV`（拒绝 `SIDE_ALL`/组合），在锁内复核 current generation/quiesce_generation，延迟旧代 ack 返回 `ERR_STALE_GEN` 不污染新会话；双 ack 齐全后进入 FINALIZING 阻止新 drain 操作并复核资源再 CAS QUIESCED，失败重试可继续；`restart(h, expected_generation, &new_gen)` 显式期望代次并在锁内复核 QUIESCED/双 ack/资源，并发/延迟旧代 restart 仅当前代一次成功；generation/quiesce 字段统一原子读写；屏障覆盖旧 begin/ack/restart 跨完整重启周期及并发 ack/restart 压力。
- [x] 事件环：`event_push(h, expected_generation, ...)` 旧代延迟提交拒绝；发布 tail 前更新 IRQ 摘要，pop 看到一致 level/rise/change；IRQ_RISE/FALL/SYNC/FINISH/RESTART 顺序/满回绕；`barrier` 带期望 generation；内存序 `RELAXED/ACQUIRE_RELEASE/SEQ_CST`。
- [x] 当前边界：默认仍全事务路径（DDR/MMIO 经 QEMU AddressSpace），direct RAM 显式 opt-in；v4 接入 QEMU `axi-proxy`/DPI/`qemu_soc` 时的信用、BQL、reverse worker 与 IRQ 处理仍需后续集成并保持 v3 隔离。ABI v4 新增测试钩子仅在测试编译宏 `BRIDGE_V4_TEST_HOOK` 下启用。

### 7.6 测试与证据

- [ ] 新增/修改逻辑都有独立负向/边界/复位/fault case；不删除断言/不降低校验/不跳过失败测试。
- [ ] 记录命令、seed、超时、环境（Verilator/VCS）、证据目录 + SHA-256 Manifest；VCS 缺失时标 BLOCKED，不用 Verilator 冒充。
- [ ] 历史证据/旧 tag/TODO 不被无意修改；实例/临时目录/子进程唯一隔离，禁止 `pkill`/`killall`/清共享目录。

---

## 8. 复跑入口与当前证据

```bash
source env.sh
# Bridge/ABI v3 基础
make bridge-selftest
make abi-order-test
make check l0

# 正向/反向/时序回归
make reverse-transport
make reverse-async
make reverse-async-qemu
make reverse-async-negatives
make axi-sprint2-check        # interface/master/slave/backend/bidir/random

# qemu_soc/真实 QEMU/多 DUT
make axi-core-test
make axi-bidir-test
make axi-backend-test
make axi-soc-test
make axi-platform-multi-dut-test
make axi19-multi-irq-test     # 4-line + single/8/offset/loc signals + qemu-irq-race test

# ABI v4 独立协议与 AXI-12..17
make abi-v4-test              # ABI_V4_TEST: PASS checks=3758（R5 仅注释/文档收敛，测试未变）
make axi12-17-check           # AXI-13..17 burst/multi-outstanding/direct/diff/multi-port
```

当前外部证据：
- P0 R1：`../evidence/regression/hdvp-axi-p0-20261225-M2snRI/`（99 项 Manifest，11 行 10 PASS + 1 BLOCKED）。
- AXI-12..17 R1：`../evidence/regression/hdvp-axi-axi12-17-20261225-IUg4x6/`（94 项 Manifest，15 行 14 PASS + 1 BLOCKED）。
- P0 + AXI-12..17 R1 合并修复：`../evidence/regression/hdvp-axi-r1-20261226-JrfxOT/`（103 项 Manifest，10 行 9 PASS + 1 BLOCKED）。
- R2 修复（R2-01..04）：`../evidence/regression/hdvp-axi-r2-20261226-oKMTs7/`（36 项 Manifest，11 行 10 PASS + 1 BLOCKED）。
- R3 修复（R3-01..05）：`../evidence/regression/hdvp-axi-r3-20261226-sFiyNf/`（36 项 Manifest，11 行 10 PASS + 1 BLOCKED）。
- R4 修复（R4-01..02）：`../evidence/regression/hdvp-axi-r4-20261226-yKKaQ0/`（29 项 Manifest，11 行 10 PASS + 1 BLOCKED）。
- R5 收敛（R5-01..02）：`../evidence/regression/hdvp-axi-r5-20261226-RHQM1x/`（Manifest 见该目录；本机 VCS 仍 BLOCKED）。
- 本 guide 是 review 辅助文档，不改变既有证据 Manifest。

---

## 9. 一页总结

```text
Forward:
Guest CPU ──MMIO──► QEMU axi-proxy ──BridgeClient──► ABI v3 slot0 req_q
          ──► dpi_bridge.c ──► qemu_axi_master ──M_AXI──► DUT AXI Slave
          ◄── B/R ── qemu_axi_master ──rsp_q──► BridgeClient ◄── Guest CPU

Reverse:
DUT AXI Master ──S_AXI──► qemu_axi_slave ──► axi_qemu_backend
          ──非阻塞 DPI──► ABI v3 slot7 req_q ──► QEMU reverse_tick
          ──address_space_rw──► QEMU Guest RAM / 授权 MMIO
          ◄── BridgeRsp ◄── ABI v3 slot7 rsp_q ◄── DPI poll ◄── DUT R/B

同步三句话：
1. 共享内存用 SPSC ring + release/acquire + 64-bit seq，绝不复用旧 seq；
2. 两个世界默认异步：QEMU 在等待正向时释放 BQL，SV 在等待反向时继续走时钟且 DPI 不 sleep；
3. reset/fault/timeout 都是 sticky/fresh-shm 语义，异常后必须重新建立会话。
```

配套阅读：[`bidirectional-axi.md`](bidirectional-axi.md) · [`abi-v3.md`](abi-v3.md) · [`reverse-access.md`](reverse-access.md) · [`axi-backend.md`](axi-backend.md) · [`axi-master.md`](axi-master.md) · [`axi-slave.md`](axi-slave.md) · [`abi-v4.md`](abi-v4.md) · [`axi12-17-development.md`](axi12-17-development.md) · [`qemu-soc.md`](qemu-soc.md) · [`axi-instance-isolation.md`](axi-instance-isolation.md) · [`quantum-sync.md`](quantum-sync.md)。
