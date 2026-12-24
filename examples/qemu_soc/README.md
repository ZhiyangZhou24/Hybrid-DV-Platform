# AXI-10 qemu_soc 统一组件接线示例

`qemu_soc`（`sim/sv/qemu_soc.sv`）封装 Sprint 2 已验收的正向 Master、反向 Slave/BFM backend 与单 IRQ -> QEMU GIC 路径，对外只暴露：

- `m_*`：QEMU CPU 正向 M_AXI（连 DUT 的 AXI Slave CSR/SRAM 端口）；
- `s_*`：DUT 反向 S_AXI（连 DUT 的 AXI Master DMA 端口，地址默认系统物理 64-bit）；
- `irq` / `irq_level`：单 IRQ 输入与两级同步后的观测电平（内部经 `dpi_bridge_set_irq` 送 QEMU）；
- `aclk` / `aresetn` / `enable`：时钟、异步低有效复位、正向请求使能；
- 状态：`finished/finish_code/txn_count/error_count`、`master_session_fault`、`slave_fault`、`backend_req_count` 等。

## 复位与事务边界

- `aresetn=0` 期间 master/slave/backend 同时复位，所有 AXI `VALID/READY` 停止接收；异步复位立即清空在途状态。
- 已从正向队列出队的 QEMU 事务按 Sprint 2 master 规则给出唯一终结响应（cancel=DECERR / abort=SLVERR / completed=真实响应）；
- DUT 反向在途请求由 backend `abort(seq)`，不进入复位后的新事务；传输/会话 fault 保持 sticky，普通总线错误可恢复。
- 首版只支持单 IRQ（SPI48/INTID80）；IRQ 输入经两级同步和变化检测写入 DPI，复位时主动拉低 QEMU IRQ。

## 事务层与 UVM 配置分离

- **事务层**：`qemu_soc` + `qemu_axi_master` + `qemu_axi_slave` + `axi_qemu_backend` 不依赖 UVM，负责 DPI/BFMS 和时序。
- **UVM 配置层**：UVM env 只通过 `uvm_config_db` 绑定 `axi_if`/`irq_if` virtual interface 与 agent 配置，不复制协议实现；示例见 `uvm_example/README.md`。

## 示例

- 可运行的独立 SV 集成测试：`sim/tests/axi_soc_tb.sv` + `make axi-soc-test`（真实 QEMU guest 经 `qemu_soc` 完成 START -> M_AXI -> DUT reverse S_AXI -> QEMU RAM -> forward B -> guest result，并检查 IRQ 上升/下降）。
- 独立 SV 接线参考：`standalone_sv/qemu_soc_sv_example.sv`（扁平端口连接 AXI-11 DMA 示例 DUT）。
- 可复用 SV interface 接线：`sim/sv/qemu_soc_if.sv` + `standalone_sv/qemu_soc_if_example.sv`（同一 `qemu_soc` 与 DMA DUT 通过 interface 连接；`make axi-core-test` 进行 Verilator lint/elaboration；切换 DUT 仅替换 DUT 实例/连线）。
- 真实反向 RAM/MMIO 白名单与拒绝矩阵：`sim/tests/axi_soc_mmio_tb.sv` + `make axi-soc-mmio-test`（3 组 QEMU/SV opt-in 组合）。
- qemu_soc 集成并发/复位/对端退出矩阵：`sim/tests/axi_soc_core_tb.sv` + `make axi-core-test`。
- UVM 接线示例：`uvm_example/README.md` 与 `sim/vcs/axi_soc_uvm_tb.sv`、`sim/vcs/verify_vcs_axi_core.sh`（本机无 VCS/UVM 源码，BLOCKED，见 `docs/vcs-uvm-core-entry.md`）。
