# UVM + QEMU 协同仿真平台（P0/P1 完成版）

更新时间：2026-12-20
基线：QEMU v10.2.4（`3e0bcba1ca7d6607ca49a988d165f052a3a53323`）+ `qemu-uvm-proxy-v10.2.4.patch`
仿真器：VCS O-2018.09-SP2 + UVM 1.1d（`-ntb_opts uvm`）；另保留无 VCS 的 Verilator DMA 流程
（`make dma-verilator` / `make dma-verilator-qemu`）。

## 关键文件与文档
- [第二个参考 DUT · DMA + SRAM](dma-sram.md)（`make dma-sram-verilator-qemu`）

- 开发日志（按里程碑改动/回归/基线）：`docs/dev-log.md`（DL-01 ~ DL-09）
- TODO / 已知 Backlog：`docs/TODO.md`
- [P0-F OpenTitan DMA 地址路由与跨窗口拷贝](dma-routing.md)
- [P0-E SV 反向读写 QEMU RAM 和设备](reverse-access.md)
- [P0-D 写间隔、驱动超时、看门狗与密集 IRQ 验收](quantum-timing.md)
- [P0-C 超时、复位、AXI 背压与单周期中断](quantum-faults.md)
- [P0-B 单核 Quantum Sync 原型、构建与回归](quantum-sync.md)
- [P0-A 时间观测、复测命令与指标说明](time-observe.md)
- [ABI v3 布局、升级步骤和回归命令](abi-v3.md)
- [ABI v2 历史设计](abi-v2.md)
- 测试/性能基准策略：`docs/benchmark-and-test-strategy.md`
- 性能基线分析：`docs/perf-baseline-analysis.md`
- Xilinx remote-port 方案 review / 吸收评估：`docs/xilinx-cosim-demo-review.md`、
  `docs/xilinx-absorb-impact.md`
- vcore 产品接口评估 / 路线对比：`docs/vcore-product-interface-eval.md`、
  `docs/approach-vs-virtualizer.md`
- 本 session 记录：`docs/session-2026-12-17-p0p1.{jsonl,md,-full.md}`
  （更早的 12-16/12-17 记录也在 `docs/`）

## 目录结构（源文件，不含编译产物）

```
shared/bridge_abi.h        ABI v3 canonical header（QEMU 侧 symlink 目标）
patches/qemu.patch
sim/
  Makefile
  bridge/                  dpi_bridge.{c,h}, test_bridge.c
  sv/                      cosim_dpi.svh, ram_dpi.svh, axi_if.sv, axi_item.sv,
                           axi_master_agent.sv, dpi_bridge.sv, vcore_config.sv,
                           vcore_signal_if.sv, axi_monitor.sv, axi_scoreboard.sv,
                           axi_protocol_checker.sv, regbank_dut.sv,
                           axi_slave_ddr.sv, ..., dma_* / OpenTitan wrapper
  guest/                   start.S, link.ld, vectors.S, main.c, irq_test.c,
                           dma_test.c, perf_mmio.c, perf_dma.c
  tests/                   run_tests.py, run_signal_test.py, test_abi_order.c,
                           test_abi_negative.c, test_abi_order, signal_mock.c,
                           signal_tb.sv, axi_master_tb.sv, axi_uvm_tb.sv,
                           axi_checker_tb.sv, simple_axi_slave.sv
  perf/                    run_perf.py, README.md, workloads/perf_bridge/*,
                           baselines/*.json
  proto/                   opentitan_dma 原型
docs/figures/              SVG 图
references/                PDF 参考资料
tools/export_session.py    session 导出脚本
```

## 快速回归（需要 VCS 环境 + license）

```bash
source ~/eda/env.sh                 # 本机 VCS/license 环境；其他环境按实际设置
cd uvm-qemu-cosim-full/sim
python3 tests/run_tests.py          # 构建并运行 22 个功能 case（L0-L3）
python3 perf/run_perf.py --case all --runs 5 --warmup 1 \
    --json perf/baselines/baseline-2026-12-17-all.json
```

单独运行：
```bash
make bridge-selftest        # ABI C 自测（无需 VCS）
make abi-order-test         # ABI 顺序/字段/多 dev/信号
make test-verilator-uvm     # Verilator + Accellera UVM 功能回归
make perf-run               # P1-P4 性能 benchmark
make dma-verilator          # 无 VCS 的 Verilator DMA 单测（需 Verilator 5.x）
make dma-verilator-qemu     # 无 VCS 的 Verilator + QEMU DMA 集成
```

## 构建依赖（新环境）

- QEMU v10.2.4：`git clone qemu; checkout 3e0bcba...; git apply .../qemu-uvm-proxy-v10.2.4.patch;`
  `./configure --target-list=aarch64-softmmu --disable-docs --disable-werror --python=/usr/bin/python3; ninja -C build`
- OpenTitan：commit `7433c2bb5a488beddffcacf15f821bd194cc60f0`（DMA RTL；`OT_DIR` 默认 `../../opentitan`）
- guest ELF：`clang --target=aarch64-none-elf` + `ld.lld`（Makefile 自动找 `ld.lld` 或 `../../.deps/bin/ld.lld`）
- Python3、gcc、make、ninja；`/dev/shm` 可写
- VCS 环境需支持 `-sverilog -ntb_opts uvm`、`vcs`/VCS license；本机为 `~/eda/env.sh`

## 历史基线

P0/P1 core 已完成：13/13 功能 case PASS；4 个性能基准 valid 5/5；baseline 见
`sim/perf/baselines/baseline-2026-12-17-all.json`。明确 Backlog 见 `docs/TODO.md`。
当前版本支持用 Verilator 构建原有 UVM 测试台，运行方式见上方快速回归。

## 2026-12-18 增量

- 多 producer/SMP/外部 DMA 线程：`shared/bridge_client.{h,c}`（锁内 seq+req_push、credit ≤16、
  waiter/dispatcher）、QEMU 等待释放 BQL、IRQ 用 atomic level + BH（DL-10）；
- `requester_id` / `MemTxAttrs` 透传：`master_id[15:0]`/`attr`；SV `axi_item`/`axi_if` sideband
  `awprot/arprot`、`awmaster_id/armaster_id`、`awattr/arattr`（DL-11）；
- SV `vcore_sync_monitor` pattern 同步触发、`dpi_bridge.txn_ap`、`uvm_env.sync_mon`（DL-12）；
- CPU-side DMA vplan Phase 1：`guest/dma_vplan_test.c` V1–V9、`docs/dma-vplan-cpu-mapping.md`、
  `make dma-vplan-verilator-qemu` / `make dma-vplan-smoke`（DL-13）；
- 导读 `docs/overview-guide.md`、执行流图 `docs/figures/execution_flow.svg` 已更新；
- 当前 session 导出：`docs/session-2026-12-18.{jsonl,md,-full.md}`。
