# Bridge ABI v2（纯共享内存 + DPI-C / SV）

> 本文记录 v2 的布局与 IRQ 映射。当前工程请使用 [ABI v3](abi-v3.md)。

日期：2026-12-17
范围：P0-1 第一步 —— 在不引入 SystemC/TLM 的前提下，把 QEMU ↔ VCS/SV 的共享内存桥从
单槽阻塞 ABI v1 升级为 ABI v2：事务环形队列 + 多路 bit 信号矩阵 + 基础时间戳/同步元数据。
保持现有 DPI-C + SV 通信方式与快路径不变，所有既有测试继续通过。

## 1. 为什么改

ABI v1 的限制：

- 每个 dev 只有一个事务槽（`req_seq/rsp_seq`），无法排队/多 outstanding；
- 地址 32-bit、无 burst/属性/byte enable/master_id；
- 只有 1-bit `irq_level`，每 10µs 采样容易漏短脉冲，无法扩展 GPIO/reset 等信号；
- 无虚拟时间戳，难以做时间对齐/确定性回归。

ABI v2 借鉴 Xilinx remote-port 的语义（多通道/ID/posted/byte enable/属性/时间戳/多线 wire），
但保持纯 C 共享内存 + DPI import 实现，不引入 socket 拷贝和 SystemC/TLM。

## 2. 新布局（`shared/bridge_abi.h`）

`BRIDGE_MAGIC = 0x55564D42`，`BRIDGE_VERSION = 2`，静态断言核对大小：

| 结构 | 大小 | 内容 |
|---|---|---|
| `BridgeTxn` | 56 B | `seq, flags(write/posted), size, len, attr, master_id, addr64, wdata64, wstrb64, timestamp_ps` |
| `BridgeRsp` | 24 B | `seq, resp, rdata64, timestamp_ps` |
| `BridgeDev` | 1304 B | SPSC 环形队列：`req_q[16]`（QEMU→SV）、`rsp_q[16]`（SV→QEMU）、`req_head/tail`、`rsp_head/tail`、`rsp_wake`（futex 字） |
| `BridgeSignals` | 536 B | 64 路 `sv_to_qemu_level` / `qemu_to_sv_level` 位图；每路上升沿事件计数 `*_events[64]`；`*_seq` 变化序号 |
| `BridgeHeader` | 11040 B | 原有 magic/version/struct_size/n_dev/ready/ram_base/ram_size + `caps` + `sv_time_ps/qemu_time_ns/sync_quantum_ns/sync_flags` + `signals` + `dev[8]` |

SPSC 环用 free-running uint32 索引，槽位 `idx & mask`，free-running 差判断满/空；
`__atomic_*` acquire/release 保证跨进程顺序。QEMU 侧和 SV C 侧共用 header 里的 inline
helper（`bridge_dev_req_push/pop`、`bridge_dev_rsp_push/peek/pop`）。

## 3. C/DPI API 变化（`dpi_bridge.h`）

- 保留旧 API（SV 代码可不动）：
  `dpi_bridge_attach/ready/poll/rsp/set_irq`、`dpi_bridge_*ram*`。
  `poll/rsp` 现在内部走环形队列；`set_irq(dev)` 映射到全局信号线 `dev`。
- 新增 ABI v2 API：
  - `dpi_bridge_poll_txn(...)` / `dpi_bridge_rsp_txn(...)`：64-bit addr、len、wstrb、
    attr、master_id、timestamp；
  - `dpi_bridge_set_signal(idx, level)`（SV→QEMU，电平+上升沿计数）；
  - `dpi_bridge_get_signal(idx)` / `dpi_bridge_get_signal_events(idx)`（QEMU→SV）；
  - `dpi_bridge_set_sim_time(time_ps)`。
- `sim/sv/cosim_dpi.svh` 已加入对应 DPI import 声明。
- QEMU `axi-proxy`：
  - 使用 `BridgeTxn/BridgeRsp` 环，等待 `rsp_wake` futex + `rsp_peek/pop`；
  - IRQ 采样改读 `signals.sv_to_qemu_level` 的 `irq-line`（新增属性，默认 = `dev-id`）；
  - attach 校验 ABI v2 header，不再复位 SV 维护的环；
  - QEMU 已用 `ninja -C qemu/build qemu-system-aarch64` 重新编译通过。

## 4. 验证结果（2026-12-17）

- `bridge/test_bridge --selftest`：PASS
  - 覆盖环 push/pop 满/空/回绕、请求/响应路径、header/caps、
    SV→QEMU signal/event、QEMU→SV signal/event、`sv_time_ps` 发布。
- QEMU M2/M3/M4/M5 全量 VCS 回归（`make clean` 后重新编译）：
  - `make smoke` → M2 SMOKE: PASS
  - `make guest-smoke` → GUEST SMOKE: PASS
  - `make irq-smoke` → IRQ SMOKE: PASS（GICv3 SPI48/INTID80）
  - `make ddr-unit` → DDR TEST: PASS
  - `make ddr-share` → DDR SHARE TEST: PASS
  - `make dma-smoke` → DMA SMOKE: PASS（T1–T8 全部通过）
- 新增 DPI import 已确认进入 VCS 生成头（`csrc*/import_dpic.h`）。

### 性能对比（同 DUT：OpenTitan DMA smoke，326 笔 MMIO）

| 时间点 | wall | simv CPU | 说明 |
|---|---|---|---|
| ABI v1 基线（本会话早先实测） | 1.38 s | 0.79 s | 当时宿主机有其它负载 |
| ABI v2（3 次运行） | 0.79–0.82 s | 0.54–0.55 s | 无回归；sim 虚拟时间仍有宿主时间波动（127–150 µs） |

注：两次测量不是严格同负载 A/B，但可确认 ABI v2 的事务环没有引入可观测退化；
后续应固定负载做正式基线门槛（如 ±5%）。

## 5. 当前限制 / 下一步

1. SV `dpi_bridge.sv` 目前仍使用旧单拍 `poll/rsp` 包装（行为等价），下一步可直接切到
   `dpi_bridge_poll_txn/rsp_txn`，并把 `dpi_bridge_set_sim_time($time...)` 接入以发布虚拟时间。
2. QEMU `axi-proxy` 仍一次只发一笔（vCPU 阻塞模型本身如此）；环形队列已支持未来多 producer/
   outstanding，但 QEMU 侧尚需把等待逻辑扩展为按 seq 匹配/多响应。
3. 信号事件计数已在 ABI/C API 中可用；SV 侧通用 `signal_if`/UVM 组件封装、QEMU 侧
   多路 irq-line 接线与短脉冲 latch/edge 语义待下一步接入。
4. **时间同步已明确延后到 TODO**（见 `docs/TODO.md`）：`sync_quantum_ns/qemu_time_ns/
   sync_flags` 字段与 `timestamp_ps` 保留作为接口/日志/顺序分析用；当前阶段默认快路径不变，
   不启用 `-icount`/sync-quantum，不把时间间隔作为功能断言，只保证行为正确与 FIFO/seq 顺序正确。

## 6. requester_id / MemTxAttrs 透传（2026-12-18，ABI v2 语义扩展）

ABI v2 布局不变（`BridgeTxn` 仍 56B，`BridgeHeader` 仍 11040B），但 `master_id`/`attr`
两个既有的 32-bit 字段启用如下语义（`BridgeHeader.caps` 增加 `BRIDGE_CAP_MASTER_ATTRS`）：

| 字段 | 位域 | 来源 / 含义 |
|---|---|---|
| `BridgeTxn.master_id` | `[15:0]` | `MemTxAttrs.requester_id`：PCI requester ID（bus/device/function）或平台 master ID；0 表示未指定 |
| | `[31:16]` | 保留，未来放更宽 StreamID / 平台 master ID |
| `BridgeTxn.attr` | `[0]` | `attrs.secure`（TrustZone Secure；AXI `AxPROT[1]` non-secure = `~secure`） |
| | `[1]` | `attrs.user`（1=非特权；AXI `AxPROT[0]` privileged = `~user`） |
| | `[2]` | `attrs.memory`（normal memory vs device） |
| | `[3]` | `attrs.debug` |
| | `[4]` | `attrs.address_type`（PCI ATS/已翻译地址） |
| | `[5]` | `attrs.unspecified` |
| | `[7:6]` | `attrs.space`（ArmSecuritySpace，2-bit） |
| | `[15:8]` | `attrs.pid`（PCI PASID，8-bit） |
| | `[31:16]` | 保留 |

QEMU `axi-proxy` 在 `axi_proxy_read/write` 接收 `MemTxAttrs attrs`，通过
`bridge_attr_pack()` 填充 `attr`，并把 `attrs.requester_id & 0xffff` 填入 `master_id`。
SV 侧：
- `dpi_bridge.sv` 将 `master_id`/`attr` 放入 `axi_item.master_id`/`axi_item.attr`；
  同时由 `secure/user` 计算 `axi_item.prot = {instr=0, ~secure, ~user}`；
- `attr.unspecified`（bit5）为 1 时，`attr_to_prot()` 明确使用默认值 `3'b011`
  （privileged / non-secure / data），保证缺失属性可预测；
- `axi_master_agent` 驱动 `axi_if.awprot/arprot`、`awmaster_id/armaster_id`、
  `awattr/arattr`；burst 拆分时子事务继承这些字段；
- `axi_monitor` 捕获上述 sideband 到 `axi_item`，供 scoreboard/未来 TZC400/IOMMU 模型使用；
- `axi_protocol_checker` 在 VALID/READY 背压期间检查这些 sideband 的稳定性。

后续 TZC400/IOMMU 建模建议：
- **TZC400**：直接使用 `master_id` + `attr.secure` + `attr.user` / `AxPROT` 做 region 过滤；
  若 TZC400 在 QEMU 侧，则应先经过 QEMU TZC/IOMMU 模型，再把结果/属性传给 proxy；
  若 TZC400 在 SV/RTL 侧，则在 `axi_master_agent` 与 DUT 之间插入 TZC/防火墙/互连模型。
- **IOMMU/SMMU**：`requester_id` 作为 StreamID；`attr.pid` 作为 PASID；`attr.address_type`
  表示地址是否已翻译；`attr.secure`/`space`/`user` 作为权限/安全属性。若 IOMMU 在 QEMU 侧，
  它位于 QEMU DMA AddressSpace 与 proxy 之间；若在 SV 侧，需在 SV 解码/查表并决定最终
  slave 地址/响应；ABI 字段已预留，不需再改布局。
- QEMU 侧注意：`pci_dma_read()/pci_dma_write()` 默认传 `MEMTXATTRS_UNSPECIFIED`
  （`requester_id=0`）；外部 DMA/PCI 模型需要显式通过 `pci_dma_rw(..., attrs)` /
  `dma_memory_rw(..., attrs)` / `address_space_rw(..., attrs)` 设置
  `attrs.requester_id`（以及 secure/user/pid 等）才能透传。
