# qemu_soc 统一组件（AXI-10）

实现：`sim/sv/qemu_soc.sv`；可复用 SV interface：`sim/sv/qemu_soc_if.sv`（含 `dut_side`/`qemu_side` modport 与 IRQ_LINES）。验证：`make axi-soc-test`（SoC 测试 DUT，真实 QEMU 裸机 guest）、`make axi-soc-mmio-test`（逆向 RAM/MMIO 白名单与拒绝，真实 paused QEMU）、`make axi-core-test`（qemu_soc 并发/复位/对端退出集成矩阵）、`make axi-platform-multi-dut-test`（同一标准入口 + qemu_soc_if 分别接 SoC 测试 DUT 与原生 DMA，覆盖默认/第二套平台配置）、`make axi19-multi-irq-test`（多路 IRQ 单元 + 真实 QEMU GICv3）。接线示例：`examples/qemu_soc/`。配置与自动生成见 `docs/platform-config.md`。

## 1. 组件边界

`qemu_soc` 仅做统一集成，不重复实现协议：

| 子模块 | 职责 |
|---|---|
| `qemu_axi_master` | QEMU 正向 `BridgeTxn` -> `M_AXI` 单拍读写、debug/finish、地址转换、reset/ID 隔离 |
| `qemu_axi_slave` + `axi_qemu_backend` | DUT 反向 `S_AXI` -> 非阻塞 reverse DPI -> QEMU RAM/授权 MMIO |
| IRQ 同步 | `irq` 两级同步 -> 变化检测 -> `dpi_bridge_set_irq(DEV_ID, level)`；复位拉低 |

端口：

- `aclk` / `aresetn`：异步低有效复位；
- `enable`：正向请求使能（DUT 或 TB 控制）；
- `m_*`：QEMU CPU -> DUT 的 M_AXI 全五通道 + sideband (`awmaster_id/awattr/armaster_id/arattr`)；
- `s_*`：DUT Master -> QEMU 的 S_AXI 全五通道 + sideband；
- `irq[IRQ_LINES-1:0]`（DUT IRQ 输入，默认 `IRQ_LINES=1` 保持与原单 IRQ 标量连接兼容）/ `irq_level[IRQ_LINES-1:0]`（逐路两级同步后的观测电平）；参数 `IRQ_SIGNAL_BASE` 指定桥接信号连续起始位（默认单路=56+DEV_ID，多路=连续位；AXI-19 配置使用 56..59）；
- 状态：`finished/finish_code/txn_count/error_count`、`master_session_fault`、`master_bridge_inflight`、`master_reply_pending`、`stale_response_count`、`slave_fault`、`write_done_count`、`read_done_count`、`backend_req_count`、`slave_protocol_error_count`。

参数默认值：`M_ADDR_WIDTH=32`（proxy offset）、`S_ADDR_WIDTH=64`（系统物理）、`DATA_WIDTH=64`、`ID_WIDTH=4`、`M_ADDR_MODE_SYSTEM_PHYSICAL=0`、`M_ADD_BASE_TO_BFM=0`、`M_DEBUG_HANDLE=1`、`M_DEBUG_BASE=0xF000`、`S_MMIO_ENABLE=0`、`S_TIMEOUT_CYCLES=0`、`DEV_ID=0`、`IRQ_LINES=1`、`IRQ_SIGNAL_BASE=-1`（默认 56+DEV_ID）。`qemu_soc` 启动时拒绝不支持的 ADDR_WIDTH（仅 32/64）、DATA_WIDTH（仅 64）、ID_WIDTH（1..8）、IRQ_LINES（1..8）或信号越界（>63），避免静默截断；生成配置 `sim/sv/hdvsoc_platform_config.svh` 提供 AXI/CPU/RAM/IRQ 参数与 `hdvsoc_irq_*` 查询函数。

### 3.1 固定契约与接入方式

- **方向**：`m_*` 固定为 QEMU→DUT 正向 Master；`s_*` 固定为 DUT→QEMU 反向 Slave。
- **地址/单位**：M_AXI 默认 32-bit proxy 字节偏移（由 `axi-proxy` 窗口减法得到），可选 64-bit 系统物理；S_AXI 为 64-bit 系统物理字节地址；两者均为字节寻址单拍（AxLEN=0），支持 1/2/4/8B 窄传输。代理/MMIO 策略由 `platform/address-map.json` 生成并由 QEMU/SV 双侧校验。
- **时钟/复位**：单 `aclk`、异步低有效 `aresetn`、`enable` 门控正向请求；复位期间 `VALID/READY` 停止接收，IRQ 拉低。
- **IRQ（AXI-19 多路）**：`IRQ_LINES` 路逐线两级同步，每路映射到 QEMU 桥接信号 `IRQ_SIGNAL_BASE + i`（默认单路为 `56+DEV_ID`），经 DPI 送 QEMU axi-proxy/GIC；配置 `interrupts.lines[]` 定义从 line0 连续的 SPI/INTID、ABI 保留区 56..63 内连续 signal 与 level|edge；QEMU `uvm-proxy-num-irqs/uvm-proxy-irq-base/axi-proxy.irq-line/irq-edge-mask` 与 SV `IRQ_SIGNAL_BASE` 由同一配置派生并在两端一致；屏蔽/清除/重复/复位由 GIC/平台测试验证（`make axi19-multi-irq-test`）。
- **错误语义**：合法总线错误返回 AXI OKAY/SLVERR/DECERR 可恢复；传输/会话故障置 sticky `master_session_fault`/`slave_fault` 并隔离迟到响应。
- **切换 DUT（标准化入口）**：`sim/run_platform_multi_dut_verilator.sh <soc|dma> [config]` 用同一 qemu_soc/qemu_soc_if 接线和配置派生流程切换 DUT（仅替换 SV 接线/选择 DUT），核对地址/响应握手、IRQ、复位与 guest 业务结果；默认与第二套配置均验证：
  - SoC 测试 DUT：`sim/tests/axi_bidir_dut.sv`（`axi_soc_tb.sv`，`make axi-soc-test`）；
  - 原生 AXI DMA DUT：`examples/bidirectional_axi/rtl/bidir_axi_dma.sv`（`bidir_axi_example_tb.sv`，`make axi-example-test`）；
  - 标准 SV interface 接线：`sim/sv/qemu_soc_if.sv` + `examples/qemu_soc/standalone_sv/qemu_soc_if_example.sv`（`make axi-core-test` 内 Verilator lint/elaboration；UVM 版见 `sim/vcs/axi_soc_uvm_tb.sv`）。
- **MMIO 白名单**：默认关闭；只有 `S_MMIO_ENABLE=1` 且 QEMU `-global axi-proxy.reverse-mmio=on` 双侧 opt-in 时允许 PL011 UARTIBRD `0x09000024` 4B；其他地址/宽度/寄存器拒绝（DECERR）且不产生 QEMU 写副作用。

## 2. 复位期间与在途事务规则

- `aresetn=0`：三个子模块同时异步复位，`awready/wready/arready/bready/rready` 与所有 `VALID` 清零，不接受新请求；`irq_level` 清零并向 QEMU 拉低 IRQ。
- 正向已出队事务：按 Sprint 2 `qemu_axi_master` 语义给出**唯一终结 BridgeRsp**——未发生 AXI 握手为 cancel(DECERR)，已发生握手未完成响应为 abort(SLVERR + sticky `master_session_fault` 并记 stale ID)，B/R 已捕获（含握手后第一个下降沿）为 completed(真实 rdata/resp)；不重放。
- 反向在途请求：`axi_qemu_backend` 复位时对已提交 seq 调用 `dpi_bridge_reverse_abort`，stale 响应不会进入新会话；普通总线错误恢复，传输/会话 fault 保持 sticky。
- 跨会话：stale ID 集合与空闲 ID 分配器延续 Sprint 2 R4 行为；新会话不接收旧响应。

## 3. 事务层 / UVM 配置分离

- 事务层 = `qemu_soc` + 四个非 UVM 子模块；所有 DPI/BFM 协议与状态机在此，不依赖 UVM。
- UVM 配置层只通过 `uvm_config_db` 绑定 `axi_if`/`irq_if` vif 与 agent，不复制 BFM；示例见 `examples/qemu_soc/uvm_example/README.md`（本机无 VCS/UVM，BLOCKED）。
- 独立 SV 接线示例见 `examples/qemu_soc/standalone_sv/qemu_soc_sv_example.sv`；通用 interface（含 modports/IRQ_LINES）见 `sim/sv/qemu_soc_if.sv`；标准多 DUT 入口见 `sim/run_platform_multi_dut_verilator.sh`，可运行测试为 `make axi-soc-test`、`make axi-platform-multi-dut-test`。

## 4. 验证

- `make axi-soc-test`：真实 QEMU guest（`sim/guest/axi_bidir.c`）写 descriptor 到 RAM，经 `qemu_soc.m_*` 触发 DUT，DUT 通过 `qemu_soc.s_*` 反向读 RAM，然后返回 forward B 与结果 CSR；TB 检查 M_AXI/S_AXI 握手计数各 1、反向 backend=1/read=1、DUT result `0x88888888`、`irq_level` 上升/下降各 ≥1、无 fault/stale、SV cycles 推进。
- `make axi-soc-mmio-test`：真实 paused QEMU 3 组（SV MMIO off / SV on + QEMU reverse-mmio off / 双侧 on）验证 qemu_soc 反向 RAM 8B/窄 lane、UARTIBRD 白名单读写、UARTFBRD/错宽度/其他 PL011/GIC/proxy 回访/越界/非对齐拒绝与恢复、backend=13、无 fault/stale。
- `make axi-core-test`：qemu_soc + mock peer 集成矩阵（正向等待期间反向服务、reverse R/B 背压、reverse 队列 busy 拒绝与恢复、forward 在途复位/ID_EXHAUSTED/迟到 R 丢弃条件、reverse 在途复位 fault 隔离、对端退出 timeout abort 与重启）；同时 lint/elaborate `qemu_soc_if_example.sv`。
- `make axi-example-test`：同一 `qemu_soc` 接原生 DMA DUT，覆盖 forward CSR/local SRAM、反向 RAM、IRQ、独立 MMIO 测试。
