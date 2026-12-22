# P0-A 时间观测

> 本页记录 P0-A 的实测与历史升级路径。当前代码的 28 项 DPI 构建步骤和增量补丁顺序见 [P0-B 指南](quantum-sync.md)。

默认模式为 `off`。选择 `observe` 后，QEMU 和 SV 仍独立推进，双方都不等待对方的时钟。没有开启 `-icount`，没有设置 quantum，也没有修改 QEMU 的 TCG、CPU 或定时器框架。适合定位驱动超时、轮询次数变化和不同仿真器的时间偏差。

## 构建

本机主工作区已更新 QEMU 设备源码。迁移到其他工作区时，从下面两条路径中选择一条，先在 QEMU 源码目录用 `git apply --check` 检查，再用 `git apply` 应用。

- 干净 QEMU v10.2.4 使用[全量补丁](../qemu/qemu-uvm-proxy-v10.2.4.patch)。
- 已经应用 2026-12-20 精简交接包 QEMU 补丁时使用[增量补丁](../qemu/p0a-from-20261220.patch)。此补丁仅包含 QEMU 侧，另需同步本次工程的 shared、sim 和测试脚本。

从当前工程根目录执行。QEMU 符号链接引用同级 `../shared`，如目标有独立修改，先合并差异。DPI 声明由 24 项增加到 25 项，第一次运行须重编两端。

```bash
mkdir -p ../shared
cp shared/bridge_abi.h shared/bridge_client.{c,h} ../shared/
ninja -C ../qemu/build qemu-system-aarch64
```

## 复测

```bash
# VCS/UVM，先加载本机 VCS 环境
python3 sim/tests/run_tests.py --observe --json /tmp/vcs-observe.json
# 只运行 IRQ，前提是上一步已成功构建
python3 sim/tests/run_tests.py --no-build --observe --case IRQ-SMOKE-01

# Verilator/UVM，使用绝对路径保存结果
bash sim/run_uvm_verilator.sh --observe --json /tmp/verilator-observe.json

# 独立 Verilator DMA 测试台
VCORE_OBSERVE=1 make -C sim dma-verilator-qemu dma-vplan-verilator-qemu

# 默认关闭观测，完整的 22 项功能回归
python3 sim/tests/run_tests.py --json /tmp/vcs-off.json
```

`--observe` 仅选择 GUEST-SMOKE-01、IRQ-SMOKE-01、DMA-SMOKE-01、DMA-VPLAN-01。直接调用三个 smoke 脚本时用 `VCORE_OBSERVE=1`。自定义启动命令只需在 QEMU 增加 `-global axi-proxy.sync-mode=observe`。SV 在运行时读取控制区标志，允许 SV 先启动。显式 `off` 或省略参数均不输出报告。其他模式会报错。

## 时间窗口和指标

[QEMU 设备](../../qemu/hw/misc/axi-proxy.c) 在原有 IRQ 定时器回调（目标间隔 10 µs 虚拟时间）和每笔 MMIO 响应后采样，原子发布 `qemu_time_ns`。实际采样间距取决于调度。两个 SV 测试台都在 aclk 上升沿调用 [DPI](../sim/bridge/dpi_bridge.c)，仅在观测开启时将 1 ns 时间单位的 `$time` 乘以 1000 发布为 `sv_time_ps`。关闭模式仍执行一次轻量 DPI 标志检查。共享头沿用 ABI v3 的 `sync_flags[0]`，无布局变化。时钟字段全局共享，当前只允许 dev-id 0 启用观测。

以首笔完成且具有有效 SV 时间的 MMIO 为起点，最后一笔完成的 MMIO 为截止点。这样排除两端启动差和 guest 完成后等待测试脚本清理的时间。QEMU 正常退出时向 stderr 写一条 `VCORE_TIME`，测试脚本将指标放入 JSON 的 `results[].time`。强制 SIGKILL 无法保证生成报告。

| 字段 | 解释 |
|---|---|
| q0_ns、sv0_ns、qemu_ns、sv_ns | 起点和截止点的两对原始时钟读数，单位 ns |
| skew_ns | (qemu_ns − q0_ns) − (sv_ns − sv0_ns)，正数表示 QEMU 推进更多 |
| samples、max_abs_ns、mean_abs_ns | 采样次数、最大与平均绝对偏差。均值按样本数计算，包含首个零偏差样本，未按时间加权 |
| mmio、mmio_qemu_mean_ns、mmio_qemu_max_ns | 收到响应的事务数，含调试页。QEMU 虚拟时间从进入桥调用前到返回并恢复 BQL 后的平均值与最大值 |
| sv_pairs、mmio_sv_mean_ns | 有效请求与响应时间戳对数及平均差。两者均取自 SV 已发布的时钟，包含队列等待，受时钟边沿和同拍调度影响，允许零耗时 |
| irq_rises、irq_delivered | QEMU 采到的 IRQ 上升沿次数和 BH 实际向 GIC 拉高次数，统计到退出。短脉冲可能漏采或合并 |
| irq_bh_mean_ns、irq_bh_max_ns | 从 QEMU 采到上升沿至 BH 即将向 GIC 拉高的虚拟时间差，未包含采样前等待和 guest ISR 延迟。无送达时两项为 0 |

默认 QEMU 虚拟时间受宿主机调度和 MMIO 阻塞影响。比较两次运行时应同时检查工作量和轮询次数。偏差不代表芯片性能，也无法由它直接推导合适的同步窗口。

## 回归证据

[测试判定](../sim/time_observe.py) 核对报告唯一性、SV finish 事务数、时间差公式及 IRQ 计数。L0 另测关闭模式、时间发布开关、负偏差和损坏报告。P0-B 再验证有界推进、WFI 和在途 MMIO 的协同处理。

### 2026-12-20 本机实测

以下为一次被动采样。QEMU 和 SV 两列均为观测窗口内推进量，单位为 ns。每轮的宿主机负载和 guest 轮询次数可能不同。

| 仿真器 | 用例 | QEMU 推进 | SV 推进 | 最终偏差 | MMIO 次数 | 送达 GIC 上升沿 |
|---|---|---:|---:|---:|---:|---:|
| VCS | GUEST-SMOKE-01 | 3,871,344 | 7,704 | 3,863,640 | 6 | 0 |
| VCS | IRQ-SMOKE-01 | 697,049,778 | 2,012,900 | 695,036,878 | 6 | 2 |
| VCS | DMA-VPLAN-01 | 2,051,594,697 | 374,332 | 2,051,220,365 | 5,514 | 1 |
| VCS | DMA-SMOKE-01 | 137,226,355 | 45,048 | 137,181,307 | 323 | 4 |
| Verilator/UVM | GUEST-SMOKE-01 | 7,328,414 | 200 | 7,328,214 | 6 | 0 |
| Verilator/UVM | IRQ-SMOKE-01 | 39,700,184,322 | 2,000,552 | 39,698,183,770 | 6 | 2 |
| Verilator/UVM | DMA-VPLAN-01 | 12,046,803,188 | 296,752 | 12,046,506,436 | 8,856 | 1 |
| Verilator/UVM | DMA-SMOKE-01 | 455,324,822 | 10,928 | 455,313,894 | 346 | 4 |

IRQ 用例把第二次中断设为 500,000 个 4 ns 时钟周期后触发，两套测试台都观察到约 2 ms 的 RTL 推进和两次送达。QEMU 虚拟时间相差很大，说明 P0-B 必须覆盖 WFI 等待期间的时间推进。Verilator/UVM 这次用例耗时 39.93 秒，接近原 40 秒的宿主机 UART 等待期限。使用 `--sim-bin-dir` 时默认给 UART 75 秒，可用 `VCORE_IRQ_UART_TIMEOUT` 覆盖。外层 120 秒超时和 RTL 触发周期均未改变。

原始记录见 [VCS 观测](../sim/tests/results/p0a/vcs-observe.json)、[Verilator/UVM 观测](../sim/tests/results/p0a/verilator-observe.json)、[独立 DMA T1–T8](../sim/tests/results/p0a/standalone.log) 和 [V1–V12](../sim/tests/results/p0a/standalone-vplan.log)。

同轮关闭观测后的完整回归均为 22/22 通过，见 [VCS 默认模式](../sim/tests/results/p0a/vcs-off.json) 和 [Verilator/UVM 默认模式](../sim/tests/results/p0a/verilator-off.json)。
