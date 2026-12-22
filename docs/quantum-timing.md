# P0-D 单核时间精度与驱动超时验收

**1 µs 的 quantum 不保证 DUT 上两次写入刚好间隔 1 µs。** 在本机 5 轮 VCS 测试中，CPU 侧固定间隔 1000 ns，DUT 侧记录到 168–1460 ns。建议把 1 µs 窗口作为本例的起点。若某个 IP 要求最小写间隔或严格脉宽，应在 RTL 接口处另设断言，并按 IP 规格判断能否接受。

## 如何复测

先按[单核同步指南](quantum-sync.md)准备 P0-C QEMU、共享客户端和仿真器。本阶段更新测试 DUT、DPI-C 日志、固件和测试脚本，未改 QEMU、ABI v3 布局或 DPI 函数签名。从工程根目录运行以下命令。

```bash
make -C sim quantum-timing

# 自定义轮次和结果目录，目录须为新路径
make -C sim quantum-timing TIMING_ARGS="--repeat 5 --output tests/results/local-$(date +%s)"

# Verilator/UVM，先更新缓存的测试台
bash sim/run_uvm_verilator.sh --case GUEST-SMOKE-01
cd sim
make guest/interval.elf guest/timing.elf
VCORE_SIMV=$HOME/.cache/qemu-sv-vcore/uvm/bin/simv python3 tests/run_timing.py --repeat 3
```

每轮运行 4 个间隔测试和 2 个驱动测试，奇偶轮逆序。默认在 `sim/tests/results/p0d/` 下创建独立目录。每次运行保留 `sv.log`、`cpu.log`、`uart`。全通过后写出 `timing.json`，包含每组原始间隔和汇总。宿主机超时仅防止进程卡死。

## 写间隔与开销

[固件](../sim/guest/timing.c) 每轮向 0x50 写 128 对递增编号，末尾回读并写结束寄存器，共 258 笔 MMIO。两条 STR 间有 124 条 NOP。专项测试固定单核 TCG 和 `-icount shift=3,sleep=off`，每条指令 8 ns，可准确表达 125 × 8 ns。普通 smoke 仍使用 shift=4。

- 量子模式下，QEMU 在入队前公布虚拟时间。单核同步 MMIO 等待响应时，DPI-C 在取走请求时读取该值。每一对都须相差 1000 ns。DUT 在 AXI W 通道握手时记录仿真时间。两侧分别作差，无需对齐绝对起点。
- [验收脚本](../sim/tests/run_timing.py) 校验顺序、笔数、读回、结束码、UVM 错误计数及时间报告。若两个端点各允许 Q 的偏差，则间隔误差的保守上界为 2Q。测试通过只说明没有超过这个上界。P95 使用全部样本的绝对误差按最近秩计算。
- off 对照组同样开启 icount 以隔离同步开销。它不公布 CPU 时间，因此只统计 DUT 间隔。与生产默认关闭 icount 的运行方式有区别。

| 仿真器 | Q (ns) | DUT 间隔中位数 (ns) | 最小–最大 (ns) | 绝对误差 P95 (ns) | 宿主耗时中位数 / IQR (ms) |
|---|---:|---:|---:|---:|---:|
| VCS | off | 208 | 20–1072 | — | 106.8 / 11.4 |
| VCS | 1000 | 822 | 168–1460 | 492 | 150.7 / 40.8 |
| VCS | 2000 | 808 | 32–1776 | 764 | 125.3 / 5.7 |
| VCS | 10000 | 232 | 20–4432 | 2284 | 110.8 / 13.3 |
| Verilator/UVM | off | 20 | 20–28 | — | 308.7 / 27.3 |
| Verilator/UVM | 1000 | 980 | 504–1176 | 28 | 3267.2 / 100.1 |
| Verilator/UVM | 2000 | 980 | 256–1328 | 28 | 3208.1 / 180.6 |
| Verilator/UVM | 10000 | 20 | 20–4864 | 3824 | 3252.3 / 109.6 |

[VCS 5 轮共 30 次](../sim/tests/results/p0d/vcs/timing.json)，每档 640 对写。[Verilator/UVM 3 轮共 18 次](../sim/tests/results/p0d/verilator/timing.json)，每档 384 对写。两组全部通过。耗时从启动 QEMU 到读到 UART 成功标志，包含进程启动、日志和轮询开销，排除模拟器启动。固定了指令和事务工作量，异步组实际推进的 RTL 周期数会变化。部分运行与其他编译或回归重叠，耗时仅供本机选型参考。

## 驱动超时、看门狗与 IRQ

在 1000 和 2000 ns 两档下验证下表。使用测试寄存器组 `+VCORE_TIMING` 和边沿中断 `axi-proxy.irq-edge=on`。DUT 时钟 250 MHz。日志开关 `VCORE_TIMING_TRACE` 仅供本测试使用。

| 寄存器 | 激励 | 验收 |
|---|---|---|
| 0x58 | 写入 1000 或 8000 拍，读 bit 0 查询就绪 | Guest 用 CNTVCT_EL0 和 CNTFRQ_EL0 判定 12 µs 截止时间。4 µs 响应由忙转就绪，32 µs 响应在截止前始终为忙 |
| 0x60 | 启动 32 µs 看门狗，约 20 µs 后再喂一次 | 原期限过去后未误触发。第二次写入后恰好 32000 ns 到期一次，WFI 唤醒并处理 INTID 80 |
| 0x68 | B 响应前发出 8 个高 4 ns、低 4 ns 的脉冲 | 检查 SV 电平变化和 Guest 中断数。含看门狗共 9 个上升沿、2 次投递、8 个补获事件 |

密集脉冲共享一个 GIC pending 位，8 个上升沿合并为一次投递。需要逐个处理事件的驱动应从设备计数器或 FIFO 读取事件数量。这里验证的是裸机驱动与示例中断型看门狗，未覆盖 Linux 调度或看门狗触发系统复位。

同轮 VCS 回归包括 [off 22/22](../sim/tests/results/p0d/off.json)、[observe 4/4](../sim/tests/results/p0d/observe.json)、[quantum 4/4](../sim/tests/results/p0d/q1000.json) 与 [P0-C 故障测试](../sim/tests/results/p0d/faults.log)。
