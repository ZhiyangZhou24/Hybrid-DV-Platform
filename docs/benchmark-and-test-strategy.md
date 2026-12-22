# vcore 平台测试与性能基准设计

日期：2026-12-17
目标：为 `uvm-qemu-cosim-full`（QEMU + 共享内存/DPI + VCS/UVM）建立科学的
**功能 case 体系**（每个关键 feature 有独立可回溯 case）和**可复现的性能 benchmark**，
避免只用“大而全 smoke”导致的随机性、不可定位、无法做性能回归。

## 0. 原则

1. **功能正确性与性能分离**：smoke/功能 case 看 PASS/FAIL 与断言；性能 benchmark 用固定工作量、
   自终止、独立统计，不用带 sleep/kill 的功能脚本测性能。
2. **确定性契约**：每轮 case 自报并校验工作量（事务数/拍数/模拟时间/seed/trace hash），
   不一致直接判该次样本无效；不允许依赖宿主 sleep/异步 kill 决定边界。
3. **分层（测试金字塔）**：能在 C/SV 单元层/协议层测的，不上 QEMU/VCS 全系统；
   全系统只留给真正的集成/软件场景和性能端到端。
4. **单变量与边界/负向**：每个 case 只验证一个 feature 或一个明确交互；包含正常、边界、
   错误注入、反压/并发、复位等情形。
5. **可回溯**：case 有唯一 ID、feature/需求映射、seed/config、期望/断言、失败时保存
   simv/QEMU 日志、UART、事务 trace、波形（可选）和环境信息。
6. **隔离**：每轮运行使用唯一 shm/临时文件名（或锁），支持并行回归且互不踩踏。
7. **分级运行**：fast（每次提交，秒级）/ medium（nightly）/ slow（周/大版本）；
   deterministic 回归与性能 benchmark 分开配置。

## 1. 分层测试体系

| 层 | 名称 | 运行环境 | 典型工具/方式 | 目标 | 耗时 |
|---|---|---|---|---|---|
| L0 | C/SV 单元 | 无 QEMU/无 RTL（C gcc；SV 最小 tb） | `bridge/test_bridge --selftest`、C/SV loopback、纯 SV agent 单测 | ABI、环形队列、DPI 函数、AXI master/slave、scoreboard 单元 | <1s |
| L1 | 接口/协议合规 | VCS + SV（可选 VIP/checker） | AXI/APB/BFM + SVA/协议 checker + 随机流量 | 协议合规、边界/错误/反压/乱序 | 秒级 |
| L2 | 模块集成 | VCS + RTL DUT（无 QEMU 或 QEMU stub） | `simv_ddr`, `dma-verilator`（快）/VCS `dma` tb、共享 RAM | DUT 与桥、内存、DMA、中断连接 | 秒级 |
| L3 | 全系统功能 | VCS + QEMU + bare-metal guest | `dma-smoke`/`guest-smoke`/`irq-smoke` 的确定性改造版 | vCPU/guest 真实指令触发 DUT，Linux/DTB/驱动 | 秒–分钟 |
| L4 | 性能 benchmark | VCS +（可选 QEMU）固定工作量 | `perf_bridge`, `perf_mmio`, `perf_dma`, `perf_rtl` | 周期/事务吞吐、延迟、DMA 带宽、回归对比 | 数秒–分钟 |
| L5 | 压力/长稳 | 全系统 + 随机/并发 | 随机 seed、长 DMA、多 IRQ、回绕、错误注入 | 稳定性、并发、资源泄漏 | 分钟–小时 |

## 2. 关键 Feature 的 Case 清单（第一版）

约定：每个 case 有 ID（如 `ABI-RING-01`）、层级、确定性标记（det/slow/stress/perf）、
明确断言、可独立运行。下表是建议目录（先覆盖 P0 功能，再扩展）。

### 2.1 Bridge ABI / DPI / 环形队列

| ID | Case | 层 | 检查点 |
|---|---|---|---|
| ABI-INIT-01 | attach 初始化/版本/大小/魔数/caps | L0 | 新文件初始化、旧版本拒绝/重建、字段断言 |
| ABI-RING-01 | req/rsp 队列空/满/回绕/多 outstanding | L0 | 16 深满拒、顺序、索引回绕、`head/tail` 一致性 |
| ABI-RING-02 | 多 device 并发独立队列 | L0 | dev 0/1 互不干扰、seq 独立匹配 |
| ABI-XFER-01 | 单笔读写 / 1,2,4,8B / 地址偏移/字节 lane | L0+L3 | 数据/大小/响应正确 |
| ABI-XFER-02 | 错误响应 OKAY/SLVERR/DECERR、未知 seq/超时 | L0 | 错误传播、不卡死、日志正确 |
| ABI-XFER-03 | 64-bit addr/len/wstrb/attr/master_id/timestamp 透传 | L0 | 字段无损，响应时间戳正确 |
| ABI-POSTED-01 | posted 请求/响应语义（启用后） | L0 | posted 不入响应环/响应语义符合定义 |
| ABI-ISOL-01 | 并发运行独立 shm 路径/日志 | L0 | 无共享文件冲突 |

### 2.2 Bit 信号 / 中断

| ID | Case | 层 | 检查点 |
|---|---|---|---|
| SIG-LEVEL-01 | 单路电平置位/清除、SV→QEMU 可见 | L0+L3 | 位图/seq 更新、QEMU irq 变化 |
| SIG-EVENT-01 | 多路上升沿事件计数、重复电平不重复计数 | L0 | events 递增规则、回绕 |
| SIG-PULSE-01 | 短脉冲（短于采样间隔）不丢失 | L0+L2 | 事件计数/锁存捕获、GIC/中断路径按语义响应 |
| SIG-MULTI-01 | N 路（如 0..63）独立映射到不同中断/信号 | L1/L3 | 无串扰、顺序/并发 |
| SIG-DIR-01 | QEMU→SV 方向信号/事件（reset/gpio 等） | L0 | SV 读到正确电平/事件 |
| SIG-ORDER-01 | 信号变化与事务时间戳/顺序一致性 | L2 | 与事件/事务 trace 对齐 |

### 2.3 AXI Master 口（vcore → 子系统/DUT）

| ID | Case | 层 | 检查点 |
|---|---|---|---|
| M-AXI-01 | 单拍 1/2/4/8B 读写、对齐/非对齐、wstrb lane | L1 | 数据/字节使能/响应正确 |
| M-AXI-02 | INCR/FIXED/WRAP burst 长度 1..256（按支持上限） | L1 | 地址序列、每 beat size/last/数据 |
| M-AXI-03 | 4KB 边界拆分/禁止跨界规则 | L1 | 协议规则/错误响应 |
| M-AXI-04 | 多 outstanding/多 ID/乱序响应 | L1 | ID 匹配、顺序/乱序处理、无死锁 |
| M-AXI-05 | 背压（AW/W/B/AR/R ready 随机延迟） | L1 | 无丢拍/重复、吞吐符合预期 |
| M-AXI-06 | 错误传播（SLVERR/DECERR）、超时 | L1 | 错误返回 QEMU/guest abort，不阻塞后续 |
| M-AXI-07 | reset 中途事务、复位恢复 | L1 | 清队列、无残留响应、重新工作 |
| M-AXI-08 | exclusive/ACE/属性（按支持范围可选） | L1 | 标记/拒绝策略明确 |
| M-AXI-09 | QEMU vCPU 单拍 MMIO 端到端 | L2/L3 | 现有 regbank/guest smoke 覆盖 |

### 2.4 AXI Slave 口 / DDR / Memory

| ID | Case | 层 | 检查点 |
|---|---|---|---|
| S-AXI-01 | 单拍/INCR/FIXED/WRAP 读写 | L1/L2 | 与 `axi_slave_ddr`/DDR TB 对齐 |
| S-AXI-02 | wstrb、窄传输、未对齐 | L1 | 字节正确、禁写字节不变 |
| S-AXI-03 | AW/W 独立/W 先于 AW、多 outstanding、按 ID 乱序完成 | L1 | 数据/响应 ID 正确 |
| S-AXI-04 | 4K 越界 SLVERR、越界 DECERR | L1 | 响应和边界规则 |
| S-AXI-05 | 多 region 地址映射/权限/ROM/RAM 属性 | L1 | 解码正确、重叠/越界报错 |
| S-AXI-06 | 读写延迟/错误注入/背压参数 | L1 | 参数生效且可复现 |
| MEM-01 | 共享 RAM 与 QEMU guest 一致性（读写/DMA） | L2/L3 | 现有 `ddr-share` + 新固定字节数测试 |
| MEM-02 | DMA 0/1/2/4/8B 宽度、跨边界、SHA/校验和 | L2 | OpenTitan DMA 现有 T1–T8 固化 |

### 2.5 QEMU / Guest / 中断 / 软件栈

| ID | Case | 层 | 检查点 |
|---|---|---|---|
| QEMU-BOOT-01 | bare-metal ELF 启动、MMIO 读写 | L3 | guest smoke |
| QEMU-IRQ-01 | GICv3 SPI48 同步中断 + WFI 异步唤醒 | L3 | irq smoke，INTID80 |
| QEMU-IRQ-02 | 多中断源/清除/重入/短脉冲 | L3 | 扩展 irq case |
| QEMU-DMA-01 | OpenTitan DMA 全功能（T1–T8） | L3 | dma smoke 固定化改造 |
| QEMU-ERR-01 | SLVERR/DECERR 导致 guest data abort 后可恢复 | L3 | guest 异常处理/不挂死 |
| QEMU-LINUX-01 | Linux + DTB + 驱动 probe（后续） | L3 | 启动时间（信息性）、设备 probe、中断号 |
| QEMU-GDB-01 | gdbstub 读写/断点/单步 | L3 | 调试路径可用 |
| TIME-01 | `sv_time_ps`/事务时间戳单调、与 `$time` 对应 | L2 | 时间字段断言（字段预留；当前只检查单调/格式） |
| TIME-02 | 确定性模式（`-icount`+sync-quantum）：重复 N 次 trace hash 一致 | L3 | **延后到 TODO**：当前不要求时间同步/严格确定性，只要求行为正确与顺序正确 |

### 2.6 产品封装 / UVM / 测试基础设施

| ID | Case | 层 | 检查点 |
|---|---|---|---|
| UVM-01 | UVM env build/connect/config_db、端口连接 | L1 | 组件构建、端口绑定 |
| UVM-02 | driver/monitor/scoreboard、analysis port 事务完整 | L1 | 每笔事务可观测、scoreboard 校验 |
| UVM-03 | SVA 协议断言（AXI/信号）正/负向注入 | L1 | 违例可检出并报错 |
| UVM-04 | coverage 采集/合入（功能点覆盖率） | L1 | 覆盖点命中 |
| CFG-01 | vcore 配置对象：内存映射/端口/信号/CPU/DTB 生成 | L0/L1 | 配置→生成的 SV/QEMU/DTB 一致 |
| PKG-01 | 多实例/多 vcore 隔离启动与退出 | L2/L3 | 独立 shm/实例 |

## 3. 如何“科学地”构造一个 Case

每个 case 必须包含（可放到 `sim/tests/<id>/` 或 YAML/JSON 描述）：

1. **元数据**：ID、feature/需求映射、layer、type（functional/perf/stress）、
   determinism（det/non-det）、runtime 估计、owner、依赖（QEMU/VCS/OT）。
2. **激励**：固定 seed/固定次数/固定数据模式；避免依赖宿主实时时序。
3. **检査**：显式断言（数据/协议/错误码/计数/模拟时间/事务数），不要只看日志关键字。
4. **结束条件**：自终止（`$finish`/UVM drop objection/guest finish MMIO/进程退出）；
   超时只作为 watchdog，不作为正常结束路径。
5. **副作用隔离**：唯一 shm/日志路径（含 run id），退出清理；支持并发。
6. **可回溯产物**：失败时保存 simv/QEMU/UART 日志、事务 trace、seed/config、
   版本（git/ABI/QEMU/VCS/host load），尽量保存波形。

### 3.1 反模式（现有 smoke 的教训）

- 不用 `time.sleep(0.05)` 轮询 + kill 进程决定边界（dma_smoke 的随机性来源）；
- 不在测试脚本里硬编码 1.0s/0.2s sleep（m2_smoke 的 wall 由 sleep 主导）；
- 不共用固定 `/dev/shm/uvm_bridge`、`/tmp/*.log`（并行互踩）；
- 不用“单次跑完看 PASS”当性能结论；
- 不让测试依赖宿主时钟（QEMU 无 `-icount`/同步时尤其如此）。

## 4. 性能 Benchmark 设计

### 4.1 指标拆分

| 指标 | 含义 | 采集方式 |
|---|---|---|
| `simv_cpu` | VCS/DPI/SV 侧 CPU（核心指标） | `getrusage(RUSAGE_CHILDREN)`/`/proc/<pid>/stat` 单独记录 simv |
| `qemu_cpu` | QEMU TCG 侧 CPU | 同上单独记录 QEMU |
| `wall` | 端到端（含启动/退出/等待，仅作辅助） | `time.monotonic()` |
| `sim_time` / `cycles` | 模拟时间/时钟周期 | SV `$time`/日志；校验 workload 固定 |
| `txns` / `beats` | 实际完成事务/beat 数 | simv 日志/trace；必须等于期望值否则样本无效 |
| `MMIO_RTT` | 单笔 MMIO 往返延迟（模拟周期 & 宿主 CPU） | 固定 N 笔：`sim_time/N`, `simv_cpu/N` |
| `DMA_BW` | DMA 拷贝吞吐（bytes/s） | 固定字节数/多尺寸档位 |
| `IRQ_latency` | 信号→guest 响应延迟 | 注入脉冲→入 ISR 时间戳 |

### 4.2 推荐 workload（从轻到重）

- **P1 `perf_bridge`（纯 ABI/DPI，无 RTL/QEMU）**：
  C mock-QEMU 进程 + 最小 SV tb，固定 N=100k 笔单拍请求/响应，SV 处理完 N 笔后 `$finish`；
  校验 `txns==N`、sim_time；测量 `simv_cpu/N`、`wall`、每笔模拟周期；
  用于捕捉 ABI v2/环形队列/DPI 调用开销变化。
- **P2 `perf_rtl`（SV/RTL 固定工作量，无 QEMU）**：
  如 `simv_ddr` 扩展为固定 10k–100k 拍 burst 流量；自终止；`sim_time` 恒定，
  `simv_cpu` CV 已实测 ~3%。
- **P3 `perf_mmio`（QEMU↔SV 端到端固定事务）**：
  bare-metal guest 执行固定 N 次 MMIO 读写（不用 WFI/轮询），完成写 finish 寄存器
  （新增 debug/finish MMIO）→ QEMU 退出、SV drop objection/`$finish`；校验 `txns==N`、
  `sim_time` 固定；测量两端 CPU + 每笔延迟。
- **P4 `perf_dma`（端到端 DMA/共享内存带宽）**：
  guest 配置固定字节数/不同尺寸档（如 4KB/64KB/1MB × M 次）DMA 拷贝，完成后 finish；
  测量 `simv_cpu`、wall、bytes/s、每 beat 开销。
- **P5 `perf_irq` / 可选 boot**：固定次数中断往返（WFI/轮询），以及 Linux boot 时间（信息性，
  不作为强制回归门槛）。

### 4.3 运行协议（统计科学）

1. 预热 1–2 次（不记录），然后顺序跑 N≥20 次（关键对比可 30 次）；
2. 每轮记录原始 JSON：`run_id, timestamp, git/ABI/qemu/vcs versions, host load, cpu affinity,
   rusage simv/qemu, wall, sim_time, txns, PASS/FAIL, validity`；
3. 有效性门槛：`txns == expected` 且 `sim_time == expected`（确定性 workload）才纳入统计；
4. 统计：报告中位数、IQR、min、max、CV；不报“最好一次”；异常离群（如 teardown>2×）单独标记；
5. A/B 对比：同一台机器同一时段交替运行 A/B（A B A B ...），比较中位数变化百分比；
   建议门槛：快速模式 median 回归 >5% 才报警（需要更长 workload/足够 N 使噪声 <2–3%）；
6. 隔离：每轮唯一 shm/log 名；可选绑核（simv 与 QEMU 绑不同核）；记录负载/频率；
   性能 benchmark 默认关闭 `-icount`/严格同步（确定性回归用单独配置）。

### 4.4 Benchmark harness 结构建议

```
sim/perf/
  run_perf.py          # 统一 runner：发现 case、起停进程、rusage、校验、统计、JSON/CSV 报告
  workloads/
    perf_bridge/       # P1 C mock + SV tb
    perf_mmio/         # P3 guest + finish device
    perf_dma/          # P4 guest
  baselines/           # 每机/版本基线（JSON，记录环境指纹）
  results/<run_id>/    # 原始日志、trace、汇总
```

- `run_perf.py` 不依赖 `wait_log`+sleep：等待明确的完成信号/进程正常退出；
  对子进程分别采集 CPU；超时作为 watchdog 并标记 `timeout(无效)`。
- 版本指纹：vcore/ABI 版本、VCS 版本、QEMU commit/补丁、host kernel、CPU 型号/核数、
  编译选项；不同环境基线不混用。
- 基线更新策略：针对每个 release/merge 重新跑固定机基线；对比报告展示 A/B 中位数/IQR/变化率。

### 4.5 先补的支撑能力

1. **debug/finish MMIO 设备**（仿 `debugdev`）：guest 写时间/putchar/finish code，
   QEMU 收到 finish 退出，SV 侧收到 finish/计数后 `$finish`/drop objection；
   同时可用于时间对齐/回归判定。
2. **ABI v2 确定性校验**：每笔事务计数/模拟时间发布（`sv_time_ps` 已有，需 SV 接线）；
   可选 trace hash。
3. **独立 shm/log 命名**：支持每轮 `+DPI_SHM`/QEMU `shm-path`/`--log-dir` 或环境变量。
4. **UVM monitor/trace**：用于功能断言/scoreboard 和 perf 的事务计数校验。

## 5. 路线图（建议实施顺序）

| 阶段 | 内容 | 产出 |
|---|---|---|
| 0 | 建 `sim/tests`/`sim/perf` 目录、case 元数据规范、独立 shm/log、runner 雏形 | 可运行框架 |
| 1 | L0 单元：ABI/RING/SIGNAL/AXI BFM 单测（已有 bridge selftest 扩项） | 秒级回归 |
| 2 | debug/finish MMIO 设备 + 自终止 guest/SV 测试；改造 `dma-smoke` 为确定性功能 case | 可复现 L3 |
| 3 | `perf_bridge`(P1)、`perf_rtl`(P2)、`perf_mmio`(P3)、`perf_dma`(P4) + `run_perf.py` | 性能基线 |
| 4 | L1 协议 checker/随机流量、L2 DUT 集成 case、SVA/coverage | 正确性保障 |
| 5 | Linux/DTB/驱动、多实例/配置生成；性能基线与 CI 门禁 | 完整回归 |

## 6. 结论

- 现有 `dma-smoke` 适合作功能烟测，**不适合直接当性能基准**；`simv_ddr` 式的
  “固定工作量+自终止+断言计数”才是可复现基线的形态。
- 建议把每个关键 feature 拆成独立、可独立运行、可回溯的 L0–L3 case，并按上表矩阵维护
  feature↔case 映射；失败的 case 自动带齐日志/trace/seed/环境，便于回溯与评估。
- 性能 benchmark 采用 P1–P4 分层固定 workload、独立采集 simv/QEMU CPU、顺序多次取中位数/IQR、
  A/B 交替对比；先实现 debug/finish 和 P1/P2（不依赖 QEMU），再补 P3/P4 端到端。
