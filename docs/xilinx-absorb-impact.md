# 吸收 Xilinx remote-port / libsystemctlm-soc 成果后，对当前方案的提升评估

日期：2026-12-17
基线：`uvm-qemu-cosim-full`（QEMU v10.2.4 + 自研 shm/DPI + VCS/UVM）已跑通 M0–M5
（含 OpenTitan DMA + VCS `make dma-smoke` PASS）；目标产品是 VCS 内的 vcore（AXI/AMBA
master+slave、bit 级信号 IO、内置 DDR/memory）。
参照：`docs/xilinx-cosim-demo-review.md` / `docs/xilinx-absorb-impact.md`。

> 说明：以下“提升幅度/就绪度”是基于当前代码状态、目标产品差距和工程经验的**估计**，
> 不是实测数据；建议落地后用 §4 的 KPI 做前后对比验证。

## 0. 总结

- 如果**只是维持现有功能**（bare-metal 跑 DMA/中断），吸收这些成果的收益有限：功能已经过，
  主要收益在健壮性/性能/验证。
- 如果**面向目标 vcore 产品**（双向通用 AMBA 端口 + 通用信号 + 可回归/可交付），
  吸收 remote-port 协议语义、wire 信号框架、AXI 桥实现规范、协议检查器、时间同步，
  可把产品就绪度从当前约 **30–40%** 提升到约 **70–80%**；同时显著降低协议类缺陷风险，
  并预计节省 **20–30%** 的开发/调试工作量（避免重造协议、桥和 checker）。
- **不建议整体照搬**：Xilinx QEMU fork 底座、SystemC 为中心的实现、VCS `-sysc` 主线化，
  这三项对我们“VCS 原生 SV/UVM vcore”的收益/风险比不佳（见 §3）。

## 1. 各项吸收内容的影响评估

评分：★★★ = 高 / ★★ = 中 / ★ = 低；“提升幅度”指对目标产品（不是仅原型）的相对贡献。

| # | 吸收项 | 具体内容 | 解决我们什么问题 | 提升幅度 | 工作量/风险 | 优先级 |
|---|---|---|---|---|---|---|
| 1 | **ABI v2：remote-port 风格协议** | 多通道/多 dev、请求 ID、posted/response、64-bit addr/len、`width/stream_width`、byte enable、`master_id`、attributes、HELLO/capabilities、timestamp、显式 sync 包 | 当前 `bridge_abi.h` 单槽、单 outstanding、单笔阻塞、只有 1-bit irq；无法支撑并发/多设备/通用信号/产品集成 | ★★★ | 大（需改 QEMU 设备 + C bridge + SV DPI 层；可复用 MIT 的 `remote-port-proto.[ch]` 思路/编解码）；风险中 | **P0** |
| 2 | **多线 bit 信号 / wires 框架** | `remoteport_tlm_wires` 语义：多路 in/out、line/val + timestamp、posted updates、能力协商；`wire-splitter` 示例 | 当前只有单 `irq_level` + 10µs 采样；短脉冲会丢、无通用 GPIO/reset 等 | ★★★（接口通用性）、★★（功能） | 小-中（共享内存槽 + eventfd/事件计数扩成 N 路即可）；风险低 | **P0** |
| 3 | **时间同步/确定性** | QEMU `-icount` + `-sync-quantum` 概念、`tlm_quantumkeeper`、sync 包时间戳；回归确定性 | 当前 QEMU_CLOCK_VIRTUAL 按宿主时间走、无 `-icount`；无法做严格确定性回归/时间对齐 | ★★★（验证价值）；对纯功能 demo ★ | 中-大（QEMU 侧 icount/sync；VCS 侧时间推进/对齐；测试脚本改造）；风险中 | **P0** |
| 4 | **AXI 桥的实现规范：master 侧** | `tlm2axi_bridge`：INCR/FIXED/WRAP burst、对齐/窄传输、`tlm-aligner`、exclusive、AxUSER/QoS/region、backpressure、reset；AXI3/ACE 扩展 | 当前 `axi_master_agent` 只支持单拍（`len=0`），无 burst/多 outstanding/ID、对齐逻辑不完整；无法接复杂 interconnect | ★★★（产品接口必需） | 大（参考其状态机/行为用 SV 重写；若走 SystemC 可复用代码）；风险中-高 | **P0** |
| 5 | **AXI 桥的实现规范：slave 侧** | `axi2tlm_bridge`：引脚级 AXI burst 解析、master_id/burst_width 还原、exclusive、错误响应、与 TLM 对接 | 用户 `axi_slave_ddr` 已有 burst/outstanding/乱序基础，但缺多 region、协议合规、性能优化 | ★★（已有基础较好） | 中（复用现有 `axi_slave_ddr`，补 region/SVA/性能）；风险低 | **P1** |
| 6 | **协议 checker / 压力测试** | `checkers/checker-axi.h`/`axilite/ace/chi`、`signals-*.h`、`trace-axi.h`、`traffic-generators/`、`tlm-exmon.h` | 当前只有 smoke test，无协议断言/scoreboard/随机压力；协议 bug 只能在集成后期暴露 | ★★（质量/回归信心，缺陷早发现） | 中（参考其检查项写 SV SVA/UVM scoreboard + 流量生成；或 SystemC 下直接跑）；风险低 | **P0** |
| 7 | **地址映射/互联/内存模型** | `iconnect` memmap/relative-absolute、多 initiator/target、DMI；`memory.cc` 可配延迟内存；`tlm-aligner`/`tlm-splitter` | 当前固定 64KB 窗口、单 base/size 内存、无延迟/错误注入；多 region/多设备能力弱 | ★★（产品灵活性） | 中（QEMU MemoryRegion 多窗口 + SV 映射配置 + 内存模型参数）；风险低 | **P1** |
| 8 | **Debug/trace 基础设施** | `debugdev`（读时间/trace/putchar/STOP）+ `trace` 时间戳；`tlm-exmon` 等 | 当前调试依赖手工日志/QEMU UART/VCS 波形，缺软硬件统一时间戳与退出机制 | ★（易用性/调试效率） | 小（加一个 MMIO debug 设备 + trace 接口）；风险低 | **P1** |
| 9 | **配置生成（IP-XACT 思路）** | `pysimgen`/IP-XACT 自动生成 SoC top；wiki 用 hardware DTB 描述 co-sim 拓扑 | 当前地址映射/QEMU MemoryRegion/guest DTB 手工对齐，接新 DUT 易错 | ★（长期规模化） | 中（先定义 JSON/YAML config + 生成 SV top/UVM config/QEMU 参数/DTB 片段）；风险低 | **P2** |
| 10 | **SystemC/TLM + VCS `-sysc` 路线** | `Makefile.vcs`、`zynqmp_vcs_demo`、`vcs -sysc`/`syscan`/`vlogan -sysc` 流程；可直接复用 TLM 桥/checker | 若内部用 SystemC/TLM 可省去重写 C++ 桥的工作；但与我们纯 SV/UVM 产品定位/接口不一致，且本机 VCS 2018 是 SystemC 2.2 vs 示例 2.3.2 | ★（仅作可选试验；主线收益低） | 大（VCS SystemC 版本/许可/UVM 集成/调试复杂）；风险高 | **P2（先做小验证）** |
| 11 | **整体采用 Xilinx QEMU fork 底座** | `virt-cosim`/`arm-generic-fdt`/remote-port 设备/`-hw-dtb` | 直接用现成 RP QEMU 设备，省去 QEMU 侧改造 | 负收益/低（fork 维护、版本滞后、偏 Zynq/Versal、替换我们 350 行小补丁） | 大；风险高 | **不做** |

## 2. 组合效果（估计）

| 吸收范围 | 产品就绪度（目标 vcore） | 主要收益 | 估计工作量（相对） |
|---|---|---|---|
| 不吸收（现状） | ~30–40% | M0–M5/DMA smoke 可跑；产品化接口/信号/时间同步缺失 | — |
| 仅 P0：ABI v2 + wires + AXI master 规范 + checker + 时间同步 | ~65–75% | 双向通用端口、信号通用化、协议可信、可做确定性回归；达到“可交付 alpha” | 中-大 |
| P0 + P1：+ slave 完善、多 region/内存参数、debugdev | ~75–80% | 接口与调试完备，接近可交付 vcore 产品；接新 DUT 成本明显下降 | 大 |
| 全部含 P2（配置生成/SystemC 试验） | ~80–85% | 规模化/配置自动化；SystemC 仅在有明确复用需求时 | 更大 |
| 直接换 Xilinx QEMU fork | 不推荐 | 节省少量 QEMU 设备工作，但增加长期维护/平台绑定风险 | 风险大 |

其他量化预期（粗略）：

- 新增 DUT/子系统的接入周期：**缩短约 30–50%**（通用 ABI/桥/checker/配置模板替代手写桥与手工 smmoke）。
- 协议类问题发现时间：**提前到模块级**（checker + 随机流量 + scoreboard），减少集成后期返工。
- 回归可靠性：从“依赖宿主时间、不可严格重复”提升到**支持确定性/时间戳对齐的回归**。
- 开发工作量节省：**约 20–30%**（通过复用协议思想/桥的行为规范/checker 用例/测试框架，避免从零踩坑）。

## 3. 不建议吸收/需谨慎的部分

1. **Xilinx QEMU fork 作为底座**：收益低、绑定强、维护成本高；保留我们 vanilla QEMU + 小补丁，
   只借鉴协议/设备设计。
2. **为了复用 C++ TLM 桥而把产品改成 SystemC 主体**：除非先证明 VCS 2018 `-sysc`/SystemC 2.2
   与 UVM 环境兼容且团队接受调试复杂度，否则不如把桥的设计/行为规范移植成 SV。
3. **大块数据走 socket 的 remote-port memory 路径**：我们已有的 `/dev/shm` 零拷贝应保留为
   数据面；remote-port 风格协议主要用在控制/事务/信号通道。
4. **直接复制 IP-XACT/pysimgen 复杂度**：先用轻量 JSON/YAML 配置即可，IP-XACT 留到多项目复用阶段。

## 4. 落地后如何量化和验证提升

建议按以下 KPI 做前后对比（作为验收/汇报依据）：

| KPI | 现状 | 吸收后期望 | 测法 |
|---|---|---|---|
| 协议合规 | 仅 smoke，无 checker | AXI/AXI-Lite checker 0 error；覆盖 burst/乱序/4K/反压/复位 | 接入 checker/SVA + 随机流量跑固定回归 |
| 事务能力 | master 单拍；slave 已有 burst | master burst/多 outstanding；slave 多 region + 协议检查 | 单测覆盖 + 互连压力测试 |
| 性能 | 未系统测；每拍 poll + 单槽 futex | MMIO RPS/往返延迟、DMA 带宽、最大 outstanding 有基线并提升/可回归 | `strace`/时间戳日志 + benchmark 脚本 |
| 确定性 | 依赖宿主时间 | 同测试重复 N 次仿真时间/事务序列一致（`-icount`+sync） | 重复跑 10 次对比 trace hash |
| 信号/中断 | 单 irq，10µs 采样可能漏脉冲 | N 路 level/edge/event；指定脉冲宽度不丢 | 短脉冲注入测试 |
| 接新 DUT 成本 | 手写桥/配置/脚本 | 改配置即可接标准 AXI/APB/信号 DUT | 记录人日与代码改动量 |
| 调试定位 | QEMU 日志 + VCS 波形人工对时间 | debugdev/trace 时间戳对齐，定位耗时下降 | 注入故障定位耗时对比 |

## 4.5 弊端、代价与同 DUT 仿真性能影响（修正：不是全是提升）

吸收这些能力会带来**运行时性能、复杂度、维护成本**的代价；对同一 DUT、同一测试，
是否变慢取决于实现方式和默认开关。当前基线（2026-12-17 实测）：`make dma-smoke`
（QEMU + VCS/OpenTitan DMA，256B copy + 中断等）wall **1.38 s**，simv CPU **0.79 s**，
约 **326 笔** MMIO 事务，tb 时钟 250MHz；后续应以该基线做 A/B 对比。

### 性能影响（同 DUT）

| 吸收项 | 推荐实现 + 默认开关下的影响 | 若照搬/全开的负面影响 | 原因 |
|---|---|---|---|
| ABI v2（remote-port 风格） | 控制面继续用 `/dev/shm` 环形队列 + eventfd/futex；**中性到小幅变快**（可减少每拍 poll / 支持批处理），需实测 | 照搬 Xilinx 用 Unix/TCP socket 逐包传：**明显变慢**，每笔 MMIO 增加 syscall/拷贝/上下文切换；大块 DMA 走 socket 更严重 | 当前每笔 shm+futex 阻塞；socket 多两次拷贝和系统调用；多通道/ID/队列本身有少量元数据开销 |
| 多线 bit 信号/中断 | dirty-bit 位图 + 事务/定时批量采样：**基本无影响**（几十 bit 扫描可忽略） | 每路信号每次翻转都 eventfd/中断 / 每拍 DPI poll：可观开销与延迟抖动 | 事件驱动的 syscall/唤醒有成本；位图采样一次扫 N bit 几乎免费 |
| 时间同步/确定性（`-icount`+sync-quantum） | 做成可选模式；默认快速模式不变 → **同 DUT 默认速度不变**；确定性模式单独跑 | 默认开 `-icount`+严格 quantum 对齐：**可能明显变慢**（QEMU 指令计数变慢 + 双方在 quantum 边界互相等待；软件重的测试可能 1.x–数倍，RTL 主导的测试影响小些，需实测） | QEMU TCG icount 降速；同步屏障要求两端时间对齐，VCS 慢时 QEMU 等待；quantum 越小越慢 |
| AXI master 桥通用化（burst/aligner/exclusive 等） | 当前 DUT 的 CPU MMIO 仍是单拍，不走新分支：**基本不变**；未来 burst master 可提速/少事务 | 每笔事务加队列/状态机/对齐拆分逻辑，可能略慢；若额外生成事务或每拍执行复杂逻辑则变慢 | 单拍路径保持简单；burst 对当前测试（QEMU 寄存器口）无收益 |
| 协议 checker / traffic generator / UVM monitor/scoreboard | 分级别、`+define`/plusarg 开关；只在小回归开启：**正常快速回归几乎不变** | 全开 SVA checker + 全事务 monitor/trace + coverage：**常慢 10%–数倍**（覆盖率采集 1.5–3x 常见） | 每时钟/每事务断言与记录开销；日志/覆盖数据库 I/O |
| AXI slave 多 region/协议检查、内存延迟/错误注入 | 默认延迟 0、错误注入关闭、region decode 简单查表：**影响很小（<5% 量级）** | 每 beat 多 region 查找 + 逐 beat DPI + 注入钩子/断言：可累积变慢 | 现有 `axi_slave_ddr` 已有 burst/乱序；主要在 per-beat 路径，需保持简单/缓存 |
| debugdev/trace | 默认关闭 trace/dump：**无影响**（不访问就零成本） | 全事务/全信号 trace 常开：**显著变慢 + 巨大日志文件** | 每笔/每拍格式化输出和 I/O 远贵于仿真本身 |
| 配置生成（IP-XACT/JSON） | 只影响编译/生成时间，**运行时零影响** | 生成代码冗长复杂可能略增编译时间 | 运行时无差别 |
| SystemC/TLM + VCS `-sysc` 路线 | 不纳入主线则无影响 | 若整体改为 SystemC/TLM 内部实现：**通常慢于原生 SV/C DPI**（SystemC 调度、delta cycle、桥翻译、quantum 同步），编译/elaboration 也更慢、调试更复杂 | 多一层调度/类型转换/同步；VCS 2018 SystemC 2.2 与示例 2.3.2 不兼容还需适配 |
| Xilinx QEMU fork 底座 | 不采用则无影响 | socket/DTB/fork 开销与维护代价，性能未必优于当前 shm | 现有 shm 零拷贝更快、补丁仅 ~350 行 |

### 非性能弊端

1. **复杂度/风险上升**：多通道、ID、乱序、posted、backpressure、时间同步会新增状态机/并发
   边界/失败模式；自研桥一旦出协议 bug 更难定位。
2. **测试矩阵膨胀**：协议/参数/总线宽度/ID/burst 组合测试数量大幅增加；需要更多 CI 时间。
3. **移植/维护成本**：SystemC 桥/checker 是 C++，不能直接塞进纯 SV/UVM；改写/适配成本高，
   且 Xilinx 代码偏 Zynq/Versal，和 vanilla QEMU v10.2.4 需要磨合。
4. **构建/环境依赖**：若走 `-sysc` 需要 VCS SystemC/TLI 版本匹配（本机 VCS 2018 为 SystemC 2.2），
   编译更慢且可能牵扯版本升级；纯 SV 路线则要自研更多逻辑。
5. **功能蔓延**：remote-port 的 ATS/PCIe EP/ACE/CHI 等我们暂不需要，照搬增加代码面与风险。
6. **引入外部代码的 provenance**：需保留 MIT/GPL 声明与修改记录，GPL QEMU 义务依旧。

### 如何保证同 DUT 不降速

- **快慢模式分离**：默认“快速功能模式” = 现有 shm 零拷贝 + 无 icount/严格同步 + checker/trace/coverage
  按需开启；确定性/完整检查走单独 regression 配置（夜间/模块级）。
- **热路径不引入拷贝/syscall**：数据面继续 `/dev/shm` mmap 零拷贝；控制面用共享内存环形队列
  + eventfd 唤醒，避免 socket/每路信号 syscall；信号用位图批量采样。
- **基线 A/B**：固定 `make dma-smoke` / `smoke` / `guest-smoke` / `irq-smoke`，记录 wall time、
  simv CPU、QEMU CPU、事务数、DMA 带宽；给定“快速模式不得比基线慢 >5%（同机同负载）”门槛。
- **可关闭的监控**：SVA/协议 checker 用 `ifdef`/plusarg 控制；默认不打印每事务 UVM_INFO；
  trace 用环形缓冲、默认关闭；coverage 仅在专用回归开启。
- **不要动已验证的快路径**：现有 M0–M5 `shm+futex+DPI` 路径保留为快速模式，新协议/桥作为可选路径
  逐步替换，先保证不回归再切换。

## 5. 建议执行顺序（按 ROI）

1. **P0-1**：冻结 vcore API + ABI v2（remote-port 风格多通道/ID/posted/timestamp/sync/caps）。
2. **P0-2**：多线 bit 信号/中断（wires 语义）+ event-driven 通知，先替掉单 `irq_level` 轮询。
3. **P0-3**：AXI master 口补齐 burst/多 outstanding/对齐；用 AXI checker + 随机流量做合规。
4. **P0-4**：引入 `-icount`/sync-quantum + VCS 时间对齐；建立确定性回归基线。
5. **P1**：slave 口多 region/协议检查/性能优化；debugdev/trace；内存延迟/错误注入。
6. **P2**：配置生成（轻量 JSON/YAML 先行）；VCS `-sysc` 小实验（可选，验证兼容性后再决定）。
