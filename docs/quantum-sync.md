# P0-B 单核 Quantum Sync 原型

默认 `off` 和 [P0-A observe](time-observe.md) 都不限制时间推进。新模式 `quantum` 在 QEMU 单核 TCG 和 SV 测试台之间限制虚拟时间差，适用于驱动轮询、WFI 和 DMA 的功能验证。它不能模拟真实处理器 CPI、缓存和总线争用，也不保证两次运行具有相同的事务序列。

## 构建与运行

已更新的工作区直接构建。迁移到另一环境时，先从以下路径中选择一条，在对应 QEMU 仓库执行 `git apply --check` 后再应用补丁。

- 干净 QEMU v10.2.4 使用[当前全量补丁](../qemu/qemu-uvm-proxy-v10.2.4.patch)。
- 已有 P0-B 时应用 [P0-C 增量补丁](../qemu/p0c-from-p0b.patch)。
- 已有 P0-A 时先应用 [P0-B 增量补丁](../qemu/p0b-from-p0a.patch)，再应用 P0-C。
- 从 2026-12-20 精简交接包出发，若已应用包内的 QEMU 补丁，依次应用 [P0-A](../qemu/p0a-from-20261220.patch)、P0-B 和 P0-C 三份增量。

使用增量升级时，到达 P0-C 或 P0-D 后还需应用 [P0-E](../qemu/p0e-from-p0d.patch)。全量补丁已包含 P0-E。

这些补丁只包含 QEMU 改动。还需同步当前工程中的 shared、sim、测试与脚本。下列命令从工程根目录运行，假设同级 QEMU 已配置。复制前先确认目标 shared 没有独立修改。

```bash
mkdir -p ../shared
cp shared/bridge_abi.h shared/bridge_client.{c,h} ../shared/
ninja -C ../qemu/build qemu-system-aarch64

# VCS/UVM。首次构建时核对 28 个 DPI 声明
python3 sim/tests/run_tests.py --quantum-ns 1000 --json /tmp/q1000.json
python3 sim/tests/run_tests.py --no-build --quantum-ns 10000 --json /tmp/q10000.json
python3 sim/tests/run_tests.py --no-build --quantum-ns 1000 --case IRQ-SMOKE-01

# Verilator/UVM
bash sim/run_uvm_verilator.sh --quantum-ns 1000 --json /tmp/verilator-q1000.json

# 独立 Verilator DMA
VCORE_QUANTUM_NS=1000 VCORE_DMA_UART_TIMEOUT=140 make -C sim dma-verilator-qemu dma-vplan-verilator-qemu

# 无需 RTL 仿真器，检查配置拒绝和停滞保护
python3 sim/tests/test_quantum.py -v
```

`--quantum-ns` 与 `--observe` 互斥，选择相同的四个 guest 用例。窗口取值 1000 至 1000000 ns。多核并发测试保留在默认回归。手动启动 QEMU 时，在原命令上增加以下参数。

```text
-accel tcg,thread=single -smp 1 -icount shift=4,sleep=off
-global axi-proxy.sync-mode=quantum
-global axi-proxy.sync-quantum-ns=1000
```

启动器固定使用每条指令 16 ns 的模型。原型尝试每条指令 1 ns 时，密集 DMA 寄存器读写中 SV 完成一次传输所需的时间，超过了两次请求之间 CPU 推进的时间。由于同步 MMIO 会阻塞单核执行，SV 领先量累积，最终触发超窗保护。换用 16 ns 后本机回归通过。其他固件仍需核对报告，尤其是连续 MMIO 和长背压场景。

## 时间控制

```text
                 窗口 Q，正常步长 H = floor(Q / 2)
QEMU      0 ───────── H ───────── 2H ───────── 3H
                     │              │
             等 SV 到达 H    等 SV 到达 2H
                     │              │
SV        0 ───────── H ───────── 2H ───────── 3H
          ↑
          收到 QUANTUM 标志后的首个时钟沿作为 SV 时间原点
```

1. [SV 桥](../sim/sv/dpi_bridge.sv) 和[独立 DMA 顶层](../sim/sv/dma_qemu_tb.sv) 在 ready 前声明时钟能力。QEMU 在设备初始化时发布窗口，再发布模式标志。旧测试台未声明能力时启动被拒绝。每次运行须使用全新的控制文件。
2. [axi-proxy](../../qemu/hw/misc/axi-proxy.c) 将下个半窗口边界同时登记在默认和私有虚拟定时器列表。默认回调到期后发布 CPU 时间，私有期限继续约束 icount 指令预算和 WFI 空闲跳时。若 SV 落后，宿主机定时器约每 50 µs 重试，期间不在回调中阻塞等待。两侧都到达时才将期限移到下一步。指令取整允许边界落在下一条指令内。
3. [DPI-C](../sim/bridge/dpi_bridge.c) 在 aclk 上升沿发布相对 SV 时间。领先最近一次 CPU 发布时间达到 H 时暂停 SV 推进。若请求已排队或正在驱动 AXI，仍允许执行，以免 CPU 等响应且 SV 等 CPU。剩余半个窗口为这些事务预留。超过 Q 时报告失败并唤醒桥接等待者。
4. 结束寄存器收到响应后，SV 设置 DONE。QEMU 解除后续时间限制，guest 可继续打印 UART。超窗或边界等待超时会使测试失败。[P0-C](quantum-faults.md) 增加了独立的在途 MMIO 超时保护。两类等待默认各有 10 秒的宿主机时间预算。

## 如何看结果

沿用 ABI v3 的 13280 字节布局。新增能力位 `BRIDGE_CAP_QUANTUM`，使用 `sync_quantum_ns`、`sync_flags` 和原偏移 68 的预留字段 `sv_lead_ns`。只支持 dev-id 0、单核、单时钟域。DPI 的 tick 接口增加失败返回值，两端必须重新编译。

- `sync_flags=6` 表示 QUANTUM 和 DONE，FAILED 位为 0。成功报告还需满足事务数与 SV 一致、时钟有效、最大偏差与 SV 领先量均不超过窗口。
- `grants` 是已放行的半窗口数。QEMU 从启动的 0 ns 开始，SV 从首次看到 QUANTUM 的时钟沿开始。两者的起点与 P0-A 首笔完成的 MMIO 不同。
- `max_abs_ns` 是截至最后一笔 MMIO 的 QEMU 采样最大绝对偏差。`sv_lead_ns` 是 SV 逐拍相对最近已发布 CPU 时间的最大领先量，可能高估实际领先量。这两项不构成连续时间或周期精度证明。
- `mmio_qemu_mean_ns` 可以为 0。单核等待响应期间未执行 guest 指令，icount 不会按宿主机等待时间增加。SV 侧服务耗时看 `mmio_sv_mean_ns`。
- 时间受控时 CPU 填充内存也会推进 RTL，长程序的宿主机耗时可能显著增加。测试脚本给 Quantum DMA 的 UART 等待预留 140 秒。Verilator/UVM 的 DMA-VPLAN-01 为 680 秒，外层 720 秒。未修改 guest 延时、RTL 周期数或功能检查条件。

## 后续边界

本次没有改动 QEMU 核心、TCG 或 icount 实现。当前原型使用独立定时器列表，依赖 QEMU 10.2.4 的 icount 和空闲跳时检查全部虚拟定时器期限的行为。等待期间可能占用较多宿主机 CPU。暂不支持多核并行、迁移、快照恢复、长时间调试暂停或重连复用。对端退出、复位和短脉冲的验证范围见 [P0-C](quantum-faults.md)。不同固件仍需单独评估时间预算。

## 2026-12-20 本机验证

| 环境及窗口 | 功能用例 | QEMU 采样最大绝对偏差 | SV 最大领先量 | IRQ 用例放行次数 |
|---|---:|---:|---:|---:|
| [VCS，1 µs](../sim/tests/results/p0b/vcs-q1000.json) | 4/4 | 612 ns | 612 ns | 4098 |
| [VCS，10 µs](../sim/tests/results/p0b/vcs-q10000.json) | 4/4 | 5008 ns | 5000 ns | 409 |
| [Verilator/UVM，1 µs](../sim/tests/results/p0b/verilator-q1000.json) 及[单独运行的 VPLAN](../sim/tests/results/p0b/verilator-vplan.json) | 3/3 + 1/1 | 512 ns | 500 ns | 4078 |

VCS 的 1 µs IRQ 测试中，QEMU 推进 2,049,152 ns，SV 推进 2,049,196 ns。结束偏差为 −44 ns，测试期间最大采样绝对偏差为 508 ns。改为 10 µs 时放行次数约为原来的十分之一，最大采样偏差相应增大。窗口大小可根据允许的偏差选择。

三轮 VCS 复测的 guest、IRQ、DMA 共 9 项通过，仍可见轮询和时间差异，见[第 1 轮](../sim/tests/results/p0b/repeat-1.json)、[第 2 轮](../sim/tests/results/p0b/repeat-2.json)、[第 3 轮](../sim/tests/results/p0b/repeat-3.json)。独立 Verilator 测试台也通过了 [T1–T8 和 V1–V12](../sim/tests/results/p0b/standalone.log)。Verilator/UVM 的 VPLAN 单次耗时约 373 秒，显著高于默认异步模式。

[保护测试](../sim/tests/results/p0b/guards.log) 覆盖缺少 icount、双核配置、非法窗口、旧测试台和停滞对端。早期原型中，私有定时器列表的默认通知会在 vCPU 线程通过 BH 再次通知 icount，引起递归。最终实现为私有列表指定空通知回调，由默认列表上的边界定时器负责唤醒。

兼容性记录包括 [VCS 默认模式](../sim/tests/results/p0b/vcs-off.json)、[Verilator/UVM 默认模式](../sim/tests/results/p0b/verilator-off.json)和 [VCS observe](../sim/tests/results/p0b/vcs-observe.json)。
