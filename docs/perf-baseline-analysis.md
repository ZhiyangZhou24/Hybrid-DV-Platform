# 当前 smoke 测试作为性能基线的适用性分析

日期：2026-12-17
对象：`sim/dma_smoke.py`（OpenTitan DMA + QEMU + VCS，当前被当作 ABI/性能基线）
结论：**它可以作为功能正确性 smoke，但不能作为细粒度性能基线**（随机性高、工作负载不固定、
包含大量启动/退出开销），只适合做“是否灾难性变慢”的粗筛。

## 1. 实测数据（同一台机器，按顺序运行，无并发干扰）

### 1.1 `python3 dma_smoke.py`（约 0.8 s/次，20+ 次）

| 指标 | 结果 |
|---|---|
| 12 次早期采样 | wall mean 0.862 s, sd 0.103, CV **11.9%**；simv CPU CV 5.4%；sim_time CV 12.9%；seq 322–328 |
| 20 次顺序采样 | wall median 0.815 s, Q1 0.780, Q3 0.840, min 0.720, max **3.820**（2 次 3.7–3.8 s 离群，teardown 卡顿）；trimmed mean 0.813 s；simv_cpu median 0.55 s |
| 同 20 次中的 sim_time | median 136 µs, CV **36.5%**，范围 0–175 µs |
| 同 20 次中的事务数 seq | 310–327（CV 1.2%，**工作负载本身不固定**） |
| 解释 | guest 打印 PASS 后仍继续运行，Python 每 50 ms 轮询日志后 kill QEMU/simv；尾部事务数、何时 kill、simv 收到 SIGTERM 是否及时退出都会随机变化 |

### 1.2 绑核（`taskset -c 0`，10 次）

- wall 1.42 ± 0.05 s（CV 3.7%），simv CPU 0.87 ± 0.02 s（CV 2.4%），sim_time 482 ± 22 µs（CV 4.6%），seq 288–296。
- 绑核降低了部分抖动，但把 QEMU/VCS 都挤在同一个核上，**改变了时序行为/事务数/绝对速度**，不等于原负载；且仍非固定工作量。若绑核需要把 simv 和 QEMU 绑到不同核。

### 1.3 对照：`./simv_ddr`（独立 SV DUT 单测，自终止）

10 次：sim 时间 **恒定 1,162,000 ps（CV 0%）**；simv CPU CV **2.9%**（0.273 ± 0.008 s）；wall CV 3.6%。
→ 固定工作量 + 自终止的测试才具备稳定基线特征。

### 1.4 `m2_smoke.py`（M2 smoke）

内含 `time.sleep(1.0)`、`time.sleep(0.2)`、`time.sleep(0.3)`，wall time 主要由固定 sleep 决定，
完全不适合衡量仿真速度，仅用于功能 smoke。

## 2. 为什么当前基线随机性高

1. **工作负载不固定**：guest 在 PASS 之后继续运行，脚本按 50 ms 轮询结果再 kill，导致尾部快照
   事务数 310–327 变化；sim_time 0–175 µs（CV 36.5%）。
2. **宿主时间驱动**：QEMU 未加 `-icount` / `sync-quantum`，虚拟时钟/定时器依赖宿主调度；
   QEMU 与 VCS 的相对进度每次不同（也会影响 IRQ 采样/guest 等待）。
3. **Python 轮询与 kill 粒度**：`wait_log` 每 50 ms 轮询；`simv.wait(timeout=3)` 偶尔超时后 kill
   造成 3.7–3.8 s 离群；启动/关闭进程开销占比高（总 wall ~0.8 s，simv CPU ~0.55 s）。
4. **测试间隔离差**：所有测试共用 `/dev/shm/uvm_bridge`、`/dev/shm/uvm_ram` 和固定 `/tmp/*.log`；
   并行运行会互相踩踏（实测并发跑两次时事务数/日志被覆盖、出现丢失/异常）。
5. **短测试 + 宿主机抖动**：WSL2 调度、CPU boost/频率、其它 VS Code/agent 进程影响 5–15%。

## 3. 适用性判断

| 用途 | 是否适合用当前 smoke |
|---|---|
| 功能正确性 smoke（PASS/FAIL） | ✅ 适合 |
| 粗筛“性能是否灾难性退化”（例如 >2×） | ⚠️ 勉强可以，需多跑取 median |
| 细粒度性能回归（5–10% 级别，如 ABI v2 vs v1） | ❌ **不适合**：CV 10%+、尾事务数变化、离群 3.8 s；之前单次 1.38 s vs 0.8 s 的对比不能作为结论 |
| 对比不同实现吞吐/延迟 | ❌ 需要专用固定工作量 benchmark |

## 4. 建议的正式性能基线设计

1. **功能 smoke 与性能 benchmark 分离**：
   - smoke：保持现在脚本，只看 PASS/FAIL；失败时保留日志；
   - perf：独立脚本，固定工作量、自终止、输出结构化结果。
2. **固定工作量 + 自终止**：
   - SV 侧微基准：固定 N 笔（如 10k/100k）bridge 事务或固定 RTL cycle 后 UVM `drop_objection`
     → simv 自己正常退出（不依赖外部 kill）；或增加 guest→host finish/debug MMIO 让双方有序退出；
   - QEMU↔SV 端到端：guest 执行固定 N 次 MMIO + 固定 DMA 字节数，完成后写 debug 完成寄存器并由
     SV 结束测试；**断言事务数/模拟时间一致**，否则判定本次样本无效。
3. **分层测量指标**：
   - `simv_cpu`（VCS/DPI 侧，最关键）；
   - `qemu_cpu`（QEMU 侧）；
   - `wall`（含启停，仅作参考）；
   - 事务数、sim_time、DMA 密吞吐；
   - 用 `resource.getrusage(RUSAGE_CHILDREN)` 或直接读 `/proc/<pid>/stat` 分别取各子进程 CPU。
4. **统计方法**：
   - 预热 1–2 次后跑 15–30 次；报告中位数、IQR、min、CV；丢弃明显 teardown 离群并记录；
   - 用**中位数**而不是均值；对比 A/B 时在同一会话内交替运行两版本（A/B/A/B），抵消负载漂移；
   - 需要细粒度比较时把单次工作量加长到 ≥2–5 s CPU，降低启动/关闭占比。
5. **可选确定性模式**：
   - 回归/调试可用 `-icount` + `-sync-quantum` 获得可重复虚拟时间（但会改变性能，性能基准不要默认开）；
   - 性能基准用“固定工作量+快速模式”，二者分开。
6. **隔离**：
   - 每次 use unique `/dev/shm`、`/tmp` 文件名（或加锁），避免并行互踩；
   - 必要时把 simv 和 QEMU 绑到不同 CPU 核，并记录机器负载/频率。

## 5. 当前可用的快速指标（临时）

在专门 benchmark 未建立前：用 `simv_ddr` 这类自终止测试跟踪 simv CPU（CV ~3%）；
`dma_smoke` 仅做功能回归，性能只记录中位数并保留原始日志，不作为小比例回归门槛。
