# HDVP-AXI Sprint 3 计划与进展（AXI-09 / AXI-10 / AXI-11）

起点：Sprint 2 封存 tag `hdvp-axi-sprint2`（commit `a367d8f9e60d1de12ed56e516a212b41bbba7c2e`）。

## 范围与验收目标

| 任务 | 目标 | 当前进展 |
|---|---|---|
| AXI-09 并发与复位 | 保留正向等待释放 BQL、主循环独立服务反向请求；覆盖 CPU 暂停/WFI、多核竞争、队列满/busy、慢响应/超时、在途复位、对端退出；记录宿主超时与 SV 周期，检查无死锁/重复提交/跨会话响应 | **Sprint 3 R3 已完善**：`make axi-concurrency-check` 增加同步 gate 的 `peer_exit`（先确认 TB 冻结、peer 收到 `seq=1` 自然退出状态 0，再释放 timeout 检查）与 4 个负对照（`--no-response`/`--hold-request`/`--exit-fail`/`--exit-silent` 均必须拒绝，`sim/tests/test_axi_peer_exit_negative.sh`）；覆盖 `axi-bidir-test`、`axi-soc-test`、`axi-master-test`（17 reset）、`axi-backend-test`（wrong-seq/timeout/peer_exit）、`reverse-transport`（timeout/wrong/full/wrap/paused QEMU）、`reverse-async`、`axi-example-test`（WFI 立即+延迟）、`qemu-smp-overlap-test`、`axi-linux-test`；详细矩阵见 `docs/axi-concurrency.md` |
| AXI-10 统一组件 | 新增 `qemu_soc.sv`，暴露 M_AXI/S_AXI/IRQ/时钟/复位；事务与 UVM 配置分离；独立 SV/UVM 接线示例；单 IRQ；明确复位期间停止接收与在途事务处置 | 已实现 `sim/sv/qemu_soc.sv`、`sim/tests/axi_soc_tb.sv`、`make axi-soc-test`、`examples/qemu_soc/`（standalone SV + UVM 接线示例）、`docs/qemu-soc.md`；真实 QEMU 集成测试 PASS |
| AXI-11 第三个参考 DUT | `examples/bidirectional_axi` 最小原生 AXI DMA；先裸机再 Linux；descriptor DDR -> local SRAM -> DDR，CPU M_AXI 校验，IRQ/status 校验；独立 MMIO 测试 | **Sprint 3 R4 完成可靠性修复**：驱动 DMA/IRQ 所有权状态机（信号/超时/quiesce/迟到 IRQ/sticky fault 拒绝复用/自动恢复）、MMIO raw-start 约束、kref 持 fd/removal/in-flight-unbind 与重绑；负向测试覆盖信号中断、持续 BUSY、迟到 IRQ、持 fd/传输中解绑；release + **KASAN** + **Lockdep/DMA-API debug** 三配置真实 Linux 全 PASS；详见 `docs/axi-example.md` |

## 首轮验证入口

```bash
source env.sh
make axi-soc-test        # AXI-10 qemu_soc real QEMU integration
make axi-example-test    # AXI-11 AXI_DMA_001 + AXI_MMIO_001 (real QEMU)
make axi-concurrency-check # AXI-09 combined directed concurrency/reset/IRQ checks
make axi-sprint3-check   # 上述 Sprint 3 首轮组合
```

未完成/后续：AXI-11 Linux 接入（驱动/设备树/rootfs）、AXI-09 专门独立的慢响应/队列满/对端退出扩展用例若需超出既有验证范围；VCS/UVM 仍受本机无工具/license 限制 BLOCKED。
