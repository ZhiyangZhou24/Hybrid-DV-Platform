# HDVP AXI Interface 参数化（AXI-03）

日期：2026-12-24 · Sprint 2
相关：[双向 AXI 架构](bidirectional-axi.md) · [AXI Master](axi-master.md) · [AXI Slave](axi-slave.md) · [错误策略](axi-error-policy.md)

## 1. 总体架构与分层

以 QEMU Virtual SoC 为参考方向：**M_AXI 由 QEMU 发起、SV DUT 响应；S_AXI 由 SV DUT 发起、QEMU 响应**。

```text
                 QEMU Virtual SoC
        +-------------------------------+
        | ARM CPU     RAM     MMIO  GIC |
        +--------+------------^---------+
                 |            |
              Forward      Reverse
                 |            |
        +--------v------------+---------+
        |         Bridge ABI v3         |
        |      Shared Memory / DPI      |
        +--------+------------^---------+
                 |            |
        +--------v------------+---------+
        |      SystemVerilog BFM        |
        | qemu_axi_master  qemu_axi_slave|
        +--------+------------^---------+
                 |            |
               M_AXI        S_AXI
                 |            |
        +--------v------------+---------+
        |          User RTL DUT         |
        | AXI Slave CSR  AXI Master DMA |
        +-------------------------------+
```

- Interface / pin layer：`sim/sv/axi_if.sv`（参数化五通道 AXI4 子集）及新 BFM 的扁平参数化端口，便于 Verilator 非 UVM 和 VCS/UVM 共用协议实现。
- Transport：`qemu_axi_master.sv`（M_AXI）与 `qemu_axi_slave.sv`（S_AXI）；只通过 ABI v3 共享内存/DPI 与 QEMU 交互。
- Backend：`axi_mock_backend.sv`（MOCK，纯 SV）与 `axi_qemu_backend.sv`（QEMU_TRANSACTION，非阻塞 Reverse DPI）；`DIRECT_RAM_BACKEND` 仅保留契约位置，留待 AXI-15。
- 事务级 QEMU 与信号级 AXI BFM 的边界不变；不宣称模拟真实 CPU 的周期精确总线行为。

## 2. `axi_if` 参数与端口

```systemverilog
interface axi_if #(
    parameter int ADDR_WIDTH = 32,
    parameter int DATA_WIDTH = 64,
    parameter int ID_WIDTH   = 4
) (
    input logic aclk,
    input logic aresetn
);
```

| 参数 | 支持值 | 默认 | 约束 / 拒绝方式 |
|---|---|---|---|
| `ADDR_WIDTH` | 32, 64 | 32（兼容旧测试台/旧 UVM） | 其他值在 interface `initial` 以 `$fatal` 明确拒绝 |
| `DATA_WIDTH` | 64 | 64 | 其他值（含 32/128）明确拒绝；本阶段未实现其他数据位宽组合 |
| `ID_WIDTH` | 1..8 | 4 | 0 或 >8 明确拒绝（`axi_if`、master/slave BFM 均检查） |
| `STRB_WIDTH` | 派生 `DATA_WIDTH/8` | 8 | 不独立配置 |

完整五通道信号：

- AW：`awid/awaddr/awlen/awsize/awburst/awprot/awvalid/awready`，QEMU 调试 sideband `awmaster_id/awattr`。
- W：`wdata/wstrb/wlast/wvalid/wready`。
- B：`bid/bresp/bvalid/bready`。
- AR：`arid/araddr/arlen/arsize/arburst/arprot/arvalid/arready`，sideband `armaster_id/arattr`。
- R：`rid/rdata/rresp/rlast/rvalid/rready`。

modport：`master`（输出 AW/W/AR 与 BREADY/RREADY）、`slave`（输出 AWREADY/WREADY/B/ARREADY/R）、`monitor`（全部输入）。`awmaster_id/awattr/armaster_id/arattr` 是 QEMU `MemTxAttrs`/`requester_id` 调试 sideband，不是标准 AXI 信号；标准 AXI 兼容 DUT 可忽略它们。

## 3. 32/64-bit 地址与无截断规则

- 所有新 BFM（`axi_master_bfm`、`qemu_axi_master`、`qemu_axi_slave`）内部请求/响应地址使用 64-bit，再按 `ADDR_WIDTH` 显式检查/截取到 AXI 引脚。
- `ADDR_WIDTH=32` 遇到 `addr[63:32] != 0` 或加基址溢出时明确返回 `DECERR`（`qemu_axi_master`/`axi_master_bfm`）或拒绝（`qemu_axi_slave` 无高位引脚，地址天然 32-bit），不回绕/镜像/静默截断。
- `ADDR_WIDTH=64` 支持 4 GiB 上下边界（例如 `0x0000_0000_ffff_fffc`、`0x0000_0001_0000_0000`、`0xffff_ffff_ffff_fff8`），`addr+size-1` 溢出返回 `DECERR`。
- 旧 UVM `axi_master_driver` 保持默认 32-bit `virtual axi_if`；`axi_item.addr` 已扩为 64-bit，driver 在 `addr[63:32]!=0` 时 `uvm_fatal` 明确拒绝，不再静默截断；`axi_monitor`/`axi_protocol_checker` 的 beat/4K 计算使用 64-bit 中间量。`axi_slave_ddr` 是旧 32-bit 兼容模型，实例化到非 32-bit/非 64-data interface 时以 `$fatal` 明确拒绝；64-bit 新路径使用 `qemu_axi_slave`。

## 4. Byte lane、Narrow 与 WSTRB 示例

QEMU 小端字节通道规则：访问地址 `addr`，宽度 `size` 字节，lane = `addr & 7`；WSTRB 位 `lane..lane+size-1` 有效；WDATA 在该 lane 放置，RDATA 从 lane 取回并右对齐。

| 访问 | lane | AXI WSTRB | AXI WDATA 位置 | 读回提取 |
|---|---:|---:|---|---|
| `0x20` size=1, data `0x5a` | 0 | `0x01` | `0x000000000000005a` | `(rdata >> 0) & 0xff` |
| `0x21` size=1, data `0x5a` | 1 | `0x02` | `0x0000000000005a00` | `(rdata >> 8) & 0xff` |
| `0x22` size=2, data `0x1234` | 2 | `0x0c` | `0x0000000012340000` | `(rdata >> 16) & 0xffff` |
| `0x24` size=4, data `0x12345678` | 4 | `0xf0` | `0x1234567800000000` | `(rdata >> 32) & 0xffffffff` |
| `0x28` size=8, data `0x123456789abcdef0` | 0 | `0xff` | `0x123456789abcdef0` | 原值右对齐 |

- `qemu_axi_slave` 对写仅接受**零掩码**或**与地址/宽度完全匹配的 full-lane mask**；其他稀疏/部分掩码返回 `SLVERR`，不做 RMW，也不提交 backend。
- 零 WSTRB 写合法：返回 `OKAY` 且不产生实际写副作用/不发布 backend 请求。
- `qemu_axi_master` 接受落在合法 lane mask 内的 WSTRB（包含合法子集）并原样驱动；桥接 wrapper 使用 QEMU 已计算的 lane WSTRB。

## 5. 兼容性与使用

- 默认参数 `axi_if` 与既有 DMA/Verilator/UVM 测试台语法兼容；`make -C sim dma-guard-verilator-qemu` 在参数化 interface 下重新编译通过。
- 旧 UVM Agent 保持 `s_axi_vif` config_db 约定（默认 32-bit interface）；本机无 VCS/UVM 源码，VCS/UVM 编译标记 BLOCKED；提供 VCS 环境时按 `HDVP-VCS-REGRESSION-GUIDE.md` 重跑。
- 新 DUT 接入示例（测试/示例层，不含 DMA 地址硬编码）：

```systemverilog
axi_if #(.ADDR_WIDTH(32), .DATA_WIDTH(64), .ID_WIDTH(4)) m_axi(.aclk, .aresetn);
axi_if #(.ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(4)) s_axi(.aclk, .aresetn);

qemu_axi_master #(.ADDR_WIDTH(32)) u_m(
  .aclk, .aresetn, .enable, .finished, ...
  /* 连接扁平 M_AXI pins 到 m_axi / 用户 RTL slave */
);
qemu_axi_slave #(.ADDR_WIDTH(64)) u_s(
  .aclk, .aresetn,
  /* 连接用户 RTL master 到 S_AXI pins */
  .be_req_valid, .be_req_ready, ... /* 接 axi_qemu_backend */
);
```

完整可运行示例见 `sim/tests/axi_bidir_dut.sv` + `sim/tests/axi_bidir_tb.sv` 与 `make axi-bidir-test`。

## 6. 验证入口

```bash
source ./env.sh
make axi-interface-check   # default/32/64 + 非法参数拒绝 + legacy DMA Verilator 编译兼容
make axi-master-test       # 协议矩阵 + 桥接集成
make axi-slave-test        # S_AXI 五通道状态机
```
