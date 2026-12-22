# DUT toggle-rate 采集与统计（CPU cosim）

日期：2026-12-18

## 概念

- **toggle coverage**：RTL 信号/bit 是否发生过 `0→1`/`1→0`（用于覆盖率）；
- **toggle rate**：单位时间/每时钟周期的翻转次数（用于动态活动/功耗分析输入）。
我们这里先实现的是 **DUT RTL 的 VCD 级 toggle rate**，不涉及 QEMU CPU（QEMU TCG
是功能级模型，没有 RTL 信号翻转）。

## 已实现

1. `sim/sv/tb_dma_top.sv`：支持可选 DUT-only VCD dump：
   ```text
   +DUMP_VCD [+VCD_FILE=/tmp/dma_dut.vcd]
   ```
   通过 `$dumpfile`/`$dumpvars(0, dut)` 只 dump `dma_dut_wrapper` 层级，避免整个
   testbench/DPI 软件栈信号进入 VCD。
2. `sim/dma_smoke.py`：支持 `DMA_SIMV_ARGS` 透传额外 simv 运行时参数：
   ```bash
   DMA_SIMV_ARGS="+DUMP_VCD +VCD_FILE=/tmp/dma_dut.vcd" python3 dma_smoke.py
   ```
3. `sim/toggle_rate.py`：流式解析 VCD，统计：
   - `clock_rising_edges`：`aclk` 上升沿数（等价仿真周期数）；
   - 每个信号 bit 的 `0↔1` 翻转次数；
   - `total_bit_toggles` / `data_bit_toggles`（排除时钟信号本身）；
   - `toggle_rate_bits_per_cycle = bit_toggles / clock_rising_edges`；
   - `average_data_toggle_rate_per_bit_per_cycle`：归一化到总 bit 数的平均每 bit
     每周转次数；
   - top-N 非时钟信号的 bit toggles 和 per-cycle rate；
   - `--json` 输出机器可读结果。
4. Makefile 目标：
   ```bash
   cd uvm-qemu-cosim-full/sim
   source ~/eda/env.sh
   make dma-toggle-rate
   ```
   实际执行：
   ```bash
   DMA_SIMV_ARGS="+DUMP_VCD +VCD_FILE=/tmp/dma_dut.vcd" python3 dma_smoke.py
   python3 toggle_rate.py /tmp/dma_dut.vcd --clock aclk --json /tmp/dma_toggle_rate.json
   ```

## 基线示例（VCS，`guest/dma_test.elf` T1–T8）

`make dma-toggle-rate` 本机实测（VCS O-2018.09，DMA 250MHz）：

```text
VCD: /tmp/dma_dut.vcd  (约 12 MB)
clock: aclk found=True rising_edges=22195 period_ticks=4000.0 timescale= 1ps
vars=2124 bits=38760 toggled_vars=1166
bit_toggles: total=1040740 data=811367 clock=44389
toggle_rate: total=46.891 bits/cycle  data=36.556 bits/cycle  avg_data_per_bit=0.00094/cycle
```

> 注：QEMU 与 SV 调度会使每次运行的仿真周期数（以及 per-cycle rate）略有波动，
> 但固定 guest case 的总 data bit toggles 基本稳定；做 A/B 对比时应固定环境和 case，
> 并同时看 `data_bit_toggles` 与 per-cycle rate。

top 非时钟信号（示例）：
- `u_dma.u_sha2...w_d` / `w_q`（SHA2 1024-bit 工作字，约 0.80/0.72 bits/cycle）；
- `u_dma...hash_q/hash_d`（512-bit，约 0.46 bits/cycle）；
- `dma_tl_h2d` / `u_dma.u_dma_reg...tl_i`（TL-UL 109-bit 结构，约 0.32 bits/cycle）；
- 脚本已把 `aclk`/`clk_i`/`clk_o` 等时钟端口排除出 data toggles 统计与 top 列表，
  避免时钟树别名污染数据通路活动率。

JSON 在 `/tmp/dma_toggle_rate.json`，包含 `clock_rising_edges`、`total_bit_toggles`、
`data_bit_toggles`、`toggle_rate_bits_per_cycle`、`top_signals` 等字段。

## 使用注意

- VCD dump 只针对 `dma_dut_wrapper` 层级（`tb_dma_top.dut`），包含 OpenTitan DMA +
  wrapper 内部信号，不包含 QEMU/DPI/UVM 软件状态；
- 测试 stimulus 不同（baseline T1–T8 vs vplan V1–V12），toggle rate 数字不可直接比较，
  需固定同一 guest case 做 A/B；
- 这是**动态 toggle rate**，与覆盖率中的 toggle coverage 不同；如需覆盖率百分比/代码
  覆盖率，还需要在 VCS 加 `-cm line+cond+fsm+tgl+branch+assert` 并用 `urg` 生成报告；
- Verilator 路径目前未自动加 `--trace`/VCD dump；以后可按同样方式用 `$dumpfile` +
  `--trace` 及同一 `toggle_rate.py` 解析。
