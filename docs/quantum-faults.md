# P0-C 单核量子同步的故障处理

## 使用方法

按[构建说明](quantum-sync.md)更新 QEMU、共享客户端和模拟器。P0-B 用户需要 [QEMU 增量补丁](../qemu/p0c-from-p0b.patch) 及当前版本的 `shared/`、`sim/`。QEMU 仓库内只改了 axi-proxy 的源文件和头文件。共享客户端由仓库外的符号链接引入。

从工程根目录运行以下命令。测试只会向自己启动的子进程发送信号。每项集成测试使用独立的临时共享文件。

```bash
make -C sim quantum-faults

# 已构建 Verilator/UVM 时可直接复用其测试台
cd sim
export VCORE_SIMV=$HOME/.cache/qemu-sv-vcore/uvm/bin/simv
python3 tests/test_quantum_faults.py -v
VCORE_IRQ_EDGE=1 VCORE_QUANTUM_NS=1000 python3 irq_smoke.py
```

## 超时与恢复

同步 MMIO 会阻塞单核 vCPU。此时 icount 可以停止推进，虚拟时钟定时器无法保证发现 SV 退出。修改前，停止 SV 响应 11 秒后，首个请求仍在队列中，QEMU 仍在等待。

| 等待位置 | 计时方法 | 默认行为 |
|---|---|---|
| QEMU 等待 SV 到达同步边界 | QEMU 宿主机时钟 | 10 秒后请求退出，返回码 1 |
| QEMU 等待已入队的 MMIO 响应 | CLOCK_MONOTONIC 绝对期限 | 10 秒后取消该槽所有等待，返回码 1 |
| SV 到达领先上限等待 CPU | CLOCK_MONOTONIC | 等待 10 秒后报告 CPU progress timeout |
| SV 正在执行 AXI 请求 | 相对虚拟时间 | SV 领先超过 Q 即报错，避免在途请求互等 |

`-global axi-proxy.sync-timeout-ms=1000` 将前两项改成 1 秒，可选范围为 100 至 60000 毫秒。每次入队独立计时，无关响应不会延长截止时间。该选项只影响 quantum。SV 侧的 10 秒保护独立，测试脚本等待 UART 的时间也独立。默认 off 与 observe 仍沿用原有等待行为。

QEMU 系统复位、桥就绪后的 DUT 复位及同步错误会使当前会话失效。正常启动的首次复位允许通过。故障路径设置 FAILED 和 `rsp_fault`，唤醒等待者。QEMU 仍存活时，客户端发布 `cancel_through`，丢弃迟到响应。若进程被强制杀死，不能依赖它执行清理。两端均停止后，使用新的共享文件重新启动 SV，等到 bridge ready 后再启动 QEMU。已执行的写操作无法回滚，因此没有实现原地热复位或自动重放。

## 4 ns 中断脉冲

默认按电平驱动 GIC。单核 quantum 下，可用 `-global axi-proxy.irq-edge=on` 读取共享区上升沿计数器，并由主循环向 GIC 输出脉冲。Guest 需将对应中断配置为边沿触发。示例固件 `guest/irq_edge.elf` 使用 INTID 80。

示例先测试 MMIO 触发中断，再让 CPU 进入 WFI。DUT 延迟 500000 个周期后只拉高 IRQ 一个 250 MHz 周期。QEMU 空闲时每 10 µs 采样一次。通过条件包括两次 Guest 中断、`irq_rises=2`、`irq_delivered=2`、`irq_recovered=1`。最后一项表示读取事件计数时发现上升沿，但采样时电平已低。多个未处理的上升沿可能合并为一次 pending 中断。该机制不能保证每个脉冲分别进入一次 ISR，也无法恢复 SV 自己没有采到的脉冲。

## 回归记录

- [VCS 完整故障测试](../sim/tests/results/p0c/combined.log) 包含共享客户端生命周期、4 项 QEMU 保护测试、7 项双端测试和 IRQ 脉冲。客户端测试覆盖一个已取走的读、一个排队读和第三个竞争信用额度的读，并检查迟到响应。
- [双端测试源码](../sim/tests/test_quantum_faults.py) 在请求入队后分别杀掉 QEMU 和 SV，另测同步边界杀掉 QEMU、监控器复位、读地址通道复位及两种背压。Q 为 1000 ns 时，80 拍背压通过且检查 MMIO 平均耗时，400 拍背压触发超窗保护。进程退出注入时先暂停 SV 以确定请求仍在队列中。
- [Verilator/UVM 故障测试](../sim/tests/results/p0c/verilator-faults.log) 使用同一组 7 项测试。[短脉冲日志](../sim/tests/results/p0c/verilator-pulse.log) 使用更长的 UART 等待时间。首次运行时 40 秒已到，DUT 尚未发出延迟中断，边沿用例现默认等待 100 秒。
- VCS 功能回归包括 [off](../sim/tests/results/p0c/vcs-off.json)、[observe](../sim/tests/results/p0c/vcs-observe.json) 及 [quantum 1000 ns](../sim/tests/results/p0c/vcs-q1000.json)。
- [Verilator/UVM 常规回归](../sim/tests/results/p0c/verilator-q1000.json) 通过 Guest、IRQ、DMA 三项，直接复用本轮构建的两个 UVM 测试台。[独立 Verilator DMA 测试台](../sim/tests/results/p0c/standalone.log) 通过 T1 至 T8 和 V1 至 V12。此次没有在 Verilator/UVM 下重复 VPLAN。
- [客户端生命周期测试](../sim/tests/results/p0c/lifecycle-sanitized.log) 另用 GCC 的 AddressSanitizer 和 UndefinedBehaviorSanitizer 编译运行并通过。
