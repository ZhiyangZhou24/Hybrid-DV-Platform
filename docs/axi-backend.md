# AXI RAM / MMIO Transaction Backend（AXI-07）

实现：
- 统一传输契约：`qemu_axi_slave` 的 `be_req_*` / `be_rsp_*` 扁平端口。
- `MOCK_BACKEND`：`sim/sv/axi_mock_backend.sv`（纯 SV byte-addressed memory，协议/随机/离线测试）。
- `QEMU_TRANSACTION_BACKEND`：`sim/sv/axi_qemu_backend.sv`（仅使用 Sprint 1 非阻塞 Reverse DPI）。
- `DIRECT_RAM_BACKEND`：本阶段保留为后续 AXI-15 接口方向，不实现直访旁路；默认 RAM 通过 QEMU_TRANSACTION 闭环。

## 1. 统一 Backend 契约

| 信号 | 方向（slave→backend） | 语义 |
|---|---|---|
| `be_req_valid/ready` | req/ack | 单笔请求握手；backend 忙时不 ready；握手视为唯一一次提交 |
| `be_req_write` | out | 1=写，0=读 |
| `be_req_addr` | out | 64-bit 系统物理地址（32-bit slave 零扩展） |
| `be_req_size` | out | 字节数 1/2/4/8（已验证） |
| `be_req_wdata` | out | 写数据右对齐（低 size 字节有效） |
| `be_req_wstrb` | out | 右对齐低 size 位全掩码（写），读为 0 |
| `be_rsp_valid/ready` | rsp | 响应握手；rsp 在 ready 前保持稳定 |
| `be_rsp_rdata` | in | 读数据右对齐（低 size 字节） |
| `be_rsp_resp` | in | 普通 AXI 响应 `OKAY/SLVERR/DECERR` |
| `be_rsp_fault` | in | 传输/协议/会话故障，**独立于**普通总线错误；置位后 slave 进入 sticky FAULT |

- 单笔 outstanding；backend 在响应被消费前不接收下一请求；不允许隐式拆分、合并、重试。
- `be_req_wstrb` 只接受完整宽度（slave 上游已拒绝稀疏/部分掩码；零掩码不提交）。

## 2. MOCK_BACKEND

`axi_mock_backend #(MEM_BYTES=65536, BASE_ADDR=0x40000000)`：
- 内部 byte 数组；按地址/size 小端 read/write；范围外/未对齐/非法 size → DECERR；非法宽度掩码 → SLVERR。
- 测试控制输入：`force_slverr`（返回 SLVERR 不写）、`force_fault`（返回 `rsp_fault=1` 且不产生内存副作用）、`resp_delay`（0..255 cycle 响应延迟）。
- 复位清除 pending/响应/fault，不清空内存（用于复位后内容保持检查）。
- 用于 `axi-slave-test`、`axi-random-test`、mock 后端协议专项；不依赖 QEMU/DPI。

## 3. QEMU_TRANSACTION_BACKEND

`axi_qemu_backend #(DEV_ID=0)` 端口：统一 backend 契约 + `input logic mmio_enable` + `input logic [31:0] timeout_cycles`（0=无 SV 侧超时）。

- **只使用非阻塞 Reverse DPI**：`dpi_bridge_reverse_try_submit()`、`poll_response()`、`abort()`、`status()`，以及显式 MMIO 配置 `dpi_bridge_reverse_set_mmio()`；**禁止调用阻塞式 `dpi_bridge_reverse()`**。
- 状态：`B_IDLE → (try_submit 0) B_WAIT → (poll 1) B_RESP → B_IDLE`。
  - `try_submit` 返回 `DPI_REVERSE_BUSY(1)`：不重试、不重复提交，返回 `SLVERR`（会话保持健康）；
  - `AXI_RESP_DECERR(3)`：返回 DECERR，会话健康；
  - `<0`（fault/arg）：`rsp_fault=1`；
  - `poll_response` 返回 0：继续推进 SV 时钟/IRQ/正向事务；返回 1：透传 `OKAY/SLVERR/DECERR`；返回负值：`rsp_fault=1`，不重试；
  - `timeout_cycles` 到期：调用 `dpi_bridge_reverse_abort(seq)` 后返回 `rsp_fault=1`；
  - 复位时若仍有已提交 seq，则 abort 以防迟到响应污染复位后事务；复位后本地状态清空。
- **本地策略校验**（先于 DPI 提交）：调用生成头 `hdvsoc_address_map.h` 的 `hdvsoc_reverse_async_policy_allowed`（guest RAM `0x40000000..0x4fffffff`）与 `hdvsoc_reverse_mmio_policy_allowed`（启用 MMIO 时仅 PL011 UARTIBRD `0x09000024/4B`，读/写，full width）；未授权/未映射/proxy 回访/GIC/secure/PCIe/非白名单 MMIO 本地返回 DECERR，不发布反请求。
- **QEMU 侧独立权限边界**（`patches/qemu.patch` 的 `axi-proxy`）：
  - `reverse_tick` 在 `address_space_rw()` 前调用同一生成头策略：RAM 固定 `0x40000000..0x4fffffff` 始终允许；PL011 UARTIBRD 仅当启动参数 `-global axi-proxy.reverse-mmio=on` 时允许；其他地址（包括 proxy 自身 `0x0e000000`、GIC、secure、PCIe、未授权 PL011 寄存器）返回 DECERR；请求形状（单拍/size/对齐/wstrb/flags/attr）继续校验；
  - `reverse-mmio=on` 必须同时 `reverse=on`，否则 QEMU realize 拒绝；
  - 默认 QEMU 启动不带该属性，MMIO 默认关闭；SV 后端 opt-in 但 QEMU 未 opt-in 时由 QEMU 返回 DECERR（单独测试验证 QEMU 侧不是仅靠 SV 校验）。
- **MMIO 白名单（首版）**：`pl011_uartibrd` = 地址 `0x09000024`，size=4，可读可写，full-width WSTRB；无拆分、无读改写、无自动重试；默认关闭。地址表配置 `platform/address-map.json` 的 `axi.reverse.mmio_opt_in` 与生成的 C/SV 策略、Python `validate_axi_reverse_access` 共同维护；QEMU patch 引用同一生成头。

## 4. 测试入口与覆盖

```bash
make axi-backend-test
# sim/run_axi_backend_verilator.sh（真实 QEMU paused: RAM read/write、边界、proxy/GIC/PCIe 拒绝、MMIO 关闭/QEMU侧拒绝/opt-in UARTIBRD）
# sim/run_axi_backend_fault_verilator.sh（mock reverse peer: wrong seq -> fault、无响应 timeout -> abort/fault）
make policy-consistency   # 72 RAM + 15 MMIO 向量 Python=C=SV 动态一致
```

真实 QEMU 测试同时覆盖 QEMU 侧 `reverse-mmio=off/on` 两种配置；DPI 层 wrong-sequence/late/busy/session-fault 回归保留在 `make reverse-transport`、`make reverse-async` 与 `test_reverse_async.c`。
