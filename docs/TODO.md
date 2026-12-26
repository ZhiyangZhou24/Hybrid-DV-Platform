# TODO / 平台核心接口优先（2026-12-26）

## 当前进度 · P0 + AXI-12～17 已通过 R6 复审

`feature/bidirectional-axi` 已推送到 GitHub，开发基线为 [7057050](https://github.com/ZhiyangZhou24/Hybrid-DV-Platform/commit/7057050224bba194691af98936d1b36b3c58b0a5)。未合入 main，未新增标签。**下一步先测 ABI v3 基线，再用真实 QEMU、DPI 和 SV 验证 ABI v4 双向单拍闭环。** 以下排期优先于历史记录。

- [x] Sprint 3 已封存为 `hdvp-axi-sprint3`（51014a5）。CORE-04 历史真实 VCS/UVM 验收见 fc200f9。
- [x] 统一配置源、第二套配置、通用 qemu_soc 接口、多 DUT 接入和 AXI-19 多路 IRQ 已完成。复跑用 `make platform-check axi-platform-multi-dut-test axi19-multi-irq-test`。
- [x] **INT-01** 代码已提交并推送，未新增标签。AXI-12～17 首版组件通过复审，详见 [实现与验证范围](axi12-17-development.md)。默认仍为 ABI v3 全事务路径，ABI v4、Burst 和 Direct RAM 需显式启用。MMIO 始终走事务路径。
- [x] R6 复审记录在工作区 `../reviews/HDVP-AXI-R6.md`。证据目录 `../evidence/regression/hdvp-axi-r5-20261226-RHQM1x/`，Manifest 23 项，矩阵 6 PASS、1 BLOCKED。ABI v4 独立测试 3758 项通过。
- [ ] **当前版本真实 VCS/UVM 验收**。本轮环境缺工具或许可证，仍为 BLOCKED。用 `VCS_REQUIRE=1 make axi-vcs-test` 复跑，单列本轮新增组件覆盖范围。

### P0 · Sprint 4 真实双向数据通路

- [ ] **INT-02 / AXI-20 基线**。固定配置、工作量和种子，记录 v3 的 MMIO 延迟分位数、DMA 吞吐、SV 周期及宿主时间。
- [ ] **INT-03～06 传输接入**。贯通 QEMU axi-proxy、DPI Bridge 和 qemu_soc，默认 v3，显式选择 v4。版本、能力或端序不兼容时拒绝启动。
- [ ] **INT-07、INT-09～11 端到端验证**。先跑单拍 CSR、RAM、授权 MMIO 与 IRQ，再让正反向四队列并行。验证嵌套访问无死锁，复位、排空、重启后无旧响应串入。用同一工作量对比 v3/v4 的数据、响应和提交次数。
- [ ] **INT-08 响应关联**。由事务层保存原请求长度并拒绝短响应、超长响应及错误归属。当前 v4 响应无 len。按[可信协作契约](abi-v4.md)管理租约，消费者读完后归还一次，令牌不认证调用者。

### P0 · Sprint 5 扩展真实 AXI 通路

- [ ] 将 RAM INCR Burst、异步响应分发和多在途管理接入真实桥接。验证同 ID 保序、跨 ID 乱序、背压、队列耗尽和中途错误。
- [ ] 将多端口路由接入多 DUT，覆盖同 ID 跨端口归属、公平仲裁、慢目标隔离及并发 IRQ/复位。

### P1 · Sprint 6 性能与可靠性

- [ ] 在真实 QEMU AddressSpace 与授权 Direct RAM 间做同种子差分。核对数据、错误、IRQ、完成次序及 CPU/DMA 所有权交接。
- [ ] 按 AXI-20 基线对比 v3/v4、两种 RAM 后端和不同突发长度，结合队列水位及等待时间定位瓶颈。
- [ ] **AXI-18 / CORE-R8-01**。CORE-R6R7-01 原始 .bak 重建场景已通过。孤立 .bak.pin 缺乏归属证明时应保留并报告冲突。复测在线和离线清理，入口为 `PYTHONPATH=scripts python3 -B ../reviews/core-r8-pin.py`。
- [ ] 完善 UVM 组件封装、用户 DUT 接入模板、跨 QEMU/SV 事务追踪和持续回归。

### P2 · 示例驱动专项

- [ ] **S3-R4-01** 记录为 Linux 示例驱动已知问题。完成 IRQ 若在 quiesce 返回后、fault 置位前到达，后续请求可能持续返回 EBUSY。后续修复时覆盖超时和信号两条路径。驱动专项、KASAN、Lockdep 和极端生命周期压力按需执行，单独跟踪，不阻塞平台核心验收。

### 历史验收记录 · Sprint 3 与 CORE

| 任务 | 当前结论 | 复跑入口 |
|---|---|---|
| CORE-01 进程管理 | 24/24。进程组回收、整体截止时间和调度延迟负例通过。Guest 提前关机、并行实例及立即重跑通过 | `make axi-core-process-test axi-linux-early-exit-test` |
| CORE-02 / AXI-09 | 嵌套反向服务、队列满、背压、在途复位、旧响应隔离及新会话重启通过。旧响应永久丢失时对应 ID 仍会保留，耗尽后返回 SLVERR | `make axi-core-test axi-concurrency-check` |
| CORE-03 / AXI-10 | 单 IRQ 版 qemu_soc、扁平端口、SV interface 接线示例及 MMIO 白名单验证通过。SoC 测试 DUT 与原生 DMA 已复用组件 | `make axi-soc-test axi-soc-mmio-test axi-example-test` |
| CORE-04 | **PASS（2026-12-24）**。真实 VCS O-2018.09-SP2_Full64 + UVM 完成 VCS-01..09：编译/DPI、双向访问、IRQ/复位/退出、负向、配置重复运行与 time-zero 启动；seed 1/2/3 PASS。证据目录 `../evidence/regression/hdvp-core04-vcs-20261224-200925-4020/` | `VCS_REQUIRE=1 make axi-vcs-test`、`make axi-vcs-negatives` |
| AXI-11 | 裸机和 Linux 已跑通 MMIO、DDR → 本地 SRAM → DDR、数据及 IRQ 校验。作为 P1 兼容回归保留 | `make axi-example-test axi-linux-test` |
| AXI-18 / CORE-R5-01 | 真实双实例 17/17。双方 AW/W 已握手且 B 未返回，终止 A 并确认回收后才放行 B。B 新增反向 AR/R、正向 B/AR/R 和 IRQ 起落，结果为 `0xCCCCCCCC`，A 重启通过 | `make axi18-real-multi-test` |
| AXI-18 / CORE-R5-02 | 隔离测试 60/60。常规文件会话 xattr 和 socket 硬链接保护通过，原始同 inode 重建探针在线、离线均返回 CONFLICT。备份文件另见 P1 | `make axi-instance-isolation-test` |

核心入口 `make axi-core-check` 可独立于 Linux 内核资产运行。综合回归用 `make axi-sprint3-check`。CORE R6+R7 历史矩阵 **16 PASS + 1 BLOCKED**，VCS/UVM 单列。独立复审复跑了真实双实例、实例隔离和同 inode 探针。

工作区相对仓库根的复审记录为 `../reviews/HDVP-AXI-CORE-R6R7.md`，证据目录为 `../evidence/regression/hdvp-axi-core-r6r7-20261224-nnXoBg/`。合并 Manifest 共 405 项，SHA-256 为 `b3e37ddf8ba0816b142c1456f73ee302ca2524fd18d404bd90fc7f3af0eb10dd`。

## 当前目标（不变量）

1. **快速**：默认路径保持快速；性能 benchmark 默认不启用 `-icount` / 严格时间同步 /
   全量 checker/trace/coverage；性能基准用固定工作量 + 自终止 + 统计化。
2. **行为正确**：每个关键 feature 有独立可回溯 case；边界/负向/错误注入/复位覆盖；
   显式断言（数据/响应/计数/协议），不依赖日志关键字。
3. **顺序正确**：事务 FIFO/seq 匹配、AXI 通道顺序、响应顺序（含多 outstanding/乱序策略）
   作为明确验证项；不依赖时间同步保证顺序。

## 2026-12-23 · HDVP-AXI 双向 AXI 接口路线图

状态：**Sprint 1（AXI-01、AXI-02、AXI-06）已于 2026-12-24 按独立复审 R3 验收并封存为 `hdvp-axi-sprint1`**；**Sprint 2（AXI-03、AXI-04、AXI-05、AXI-07、AXI-08）已于 2026-12-24 按独立复审 R4 验收并封存为 `hdvp-axi-sprint2`**；Sprint 3（AXI-09、AXI-10、AXI-11）已完成 CORE R6+R7 合并复审，分项状态见顶部。首个交付目标是让一个原生 AXI DUT 同时接受 QEMU CPU 的寄存器访问，并主动访问 QEMU RAM 和获准的 MMIO。接入第二个 DUT 时只改地址配置和 SV 连线，复用同一套 QEMU 代理、DPI 和协议检查器。

### 接口边界与现有实现

端口方向以现有 `qemu_soc` 为准。QEMU 负责系统地址空间和事务语义，SV BFM 负责 AXI 信号与时钟。保留 vCPU 执行核心，建模精度从 SV 握手开始。普通 CPU 访存无法推断真实 CPU 的缓存、突发、乱序或逐周期时序。

```text
QEMU CPU → 代理窗口 → 正向队列 → M_AXI → SV 互连 → CSR / 本地 SRAM
QEMU RAM / MMIO ← AddressSpace ← 反向队列 ← S_AXI ← RTL DMA Master
QEMU GIC ← IRQ 桥 ← DUT 完成或错误中断
```

| 路径 | 已有基础 | 首版补齐 |
|---|---|---|
| M_AXI | [QEMU 补丁](../patches/qemu.patch) 中 axi_proxy_xfer 发送窗口偏移，[dpi_bridge.sv](../sim/sv/dpi_bridge.sv) 驱动单拍 | 明确偏移与系统地址转换，复用现有 Master Driver |
| S_AXI | [反向访问](reverse-access.md) 已能访问 RAM 和 PL011，DPI 调用会阻塞仿真线程 | 新增通用 AXI Slave BFM 和非阻塞提交、轮询接口 |
| 快速 RAM | [axi_slave_ddr](../sim/sv/axi_slave_ddr.sv) 和 [TL-UL 响应器](../sim/sv/tlul_mem_shared.sv) 已支持共享 RAM | 保留旧配置默认行为，新接口先用事务路径建立正确性基线 |
| 竞争验证 | [P0-H](hybrid-memory-todo.md) 让 CPU 和 DMA 竞争同一 SV 存储 | 共用地址表和检查器。双向端口连通本身不能证明双主端发生竞争 |

**先做 AXI-01、02、06。** 先冻结接口和地址契约，再验证 ABI v3 在单笔反向请求等待时仍能推进 SV 时钟及正向响应。并行复用 P0-H 的 H01–H04。保留现有 Register Bank、OpenTitan DMA + SRAM 和 TL-UL 路径作为回归对照。

### P0 · ABI v3 单拍双向闭环

- [x] **AXI-01 接口契约**（Sprint 1 首版已验收，tag `hdvp-axi-sprint1`；后续扩展仍开放）。编写 docs/bidirectional-axi.md，定义端口角色、读写时序、超时、复位、错误映射和能力协商。首版 1 个 M_AXI、1 个 S_AXI，各方向最多一笔在途，允许方向间重叠。沿用 [ABI v3](../shared/bridge_abi.h)，反向启用才占槽 7，双端能力不匹配须拒绝启动。AXI-03/04/05/07/08/09 的完整五通道 BFM、参数化与权限扩展仍按后续任务开放。
- [x] **AXI-02 地址表**（Sprint 1 首版已验收，tag `hdvp-axi-sprint1`；后续扩展仍开放）。以平台配置统一生成 C、SV、guest、DTSI 和可读地址表，校验实际 QEMU virt 布局。首版沿用代理区间 [0x0E000000, 0x0E010000)，默认向 SV 发送偏移，可选在 BFM 加回基址。反向使用系统物理地址。拒绝重叠、溢出、跨区和回访任意代理窗口。PL011 反向 MMIO 默认关闭，显式授权与完整权限边界留待 AXI-07/08；P0-H 子窗口仍属提案。
- [x] **AXI-03 总线参数**（Sprint 2 已验收，tag `hdvp-axi-sprint2`；VCS/UVM 编译/DUT 集成 BLOCKED/未纳入本次验收）。保留 [axi_if](../sim/sv/axi_if.sv) 的 32 位地址、64 位数据、4 位 ID 兼容配置，增加 64 位地址配置。贯通 item、virtual interface、driver、monitor、scoreboard。测试 4 GiB 上下边界，窄端口拒绝越界，禁止截断或镜像。
- [x] **AXI-04 正向 Master**（Sprint 2 已验收，tag `hdvp-axi-sprint2`；`qemu_axi_master` 独立 Verilator + 桥接 mock peer + 17 reset 场景通过；VCS/UVM 未验收）。封装 qemu_axi_master，复用现有驱动。ABI 的 len=1 对应 AxLEN=0，字节数转换为 AxSIZE。覆盖 1/2/4/8 字节对齐读写、非零 lane、读回右对齐、错误透传及背压。不得合并相邻 CPU 寄存器操作。
- [x] **AXI-05 反向 Slave**（Sprint 2 已验收，tag `hdvp-axi-sprint2`；`qemu_axi_slave` 协议矩阵、随机与真实 QEMU 五通道闭环通过）。封装 qemu_axi_slave。分别缓存 AW 和 W，支持 W 先到，仲裁 AR 与写请求，保留原 ID。B/R 遇背压保持稳定。仅接受对齐单拍，按地址与 AxSIZE 转换字节通道。对不支持的 burst 按协议收完写数据后回一次 B，读返回规定拍数及 RLAST，验证随后合法访问可继续。
- [x] **AXI-06 异步 DPI**（Sprint 1 首版已验收，tag `hdvp-axi-sprint1`）。将反向请求拆成 try_submit、poll_response 和状态查询。单一队列所有者管理 seq。忙时返回未接收，禁止重复发布，禁止在 DPI 内等待或休眠。保留阻塞 API 兼容旧用例，同槽禁止两种调用者并用。延迟响应时检查仿真时钟、IRQ 和正向事务继续推进。Sprint 2 通用 AXI Slave BFM 必须只使用非阻塞反向接口。
- [x] **AXI-07 事务后端**（Sprint 2 已验收，tag `hdvp-axi-sprint2`；MOCK/QEMU 后端通过；DIRECT_RAM 保留到 AXI-15）。复用 reverse_tick 和 address_space_rw。先验证小端 RAM，再验证允许的 PL011 寄存器。非零写掩码首版仅允许完整覆盖目标宽度，零掩码不产生写副作用。禁止对 MMIO 做隐式拆分、读改写、合并或超时重试。校验访问次数和实际宽度。
- [x] **AXI-08 权限与错误**（Sprint 2 已验收，tag `hdvp-axi-sprint2`；策略与 QEMU 侧独立校验通过；完整权限/多端口扩展仍开放）。QEMU 端按窗口校验整个访问范围、方向和宽度，反向 MMIO 默认关闭，显式放行。未映射或禁止访问返回 DECERR，设备失败或不支持的传输返回 SLVERR，保留旧接口错误码兼容表。传输超时或序号失配使会话失效，隔离迟到响应。
- [x] **AXI-09 并发与复位**（Sprint 3 R3 完善：peer_exit 同步 gate + 4 个负对照通过；`make axi-concurrency-check` 覆盖 nested/CPU WFI 立即+延迟/2-vCPU/paused QEMU/full+wrap/17 reset/timeout+abort/wrong-seq/peer exit；见 `docs/axi-concurrency.md`）。保留正向等待释放 BQL、主循环独立服务反向请求的机制。定向测试 CPU 写 START 后暂缓 B，DUT 先反向读取描述符，再完成 B。覆盖 CPU 暂停、多核竞争、队列满、慢响应、在途复位和对端退出。分别记录宿主超时和 SV 周期，检查无死锁、无重复提交、无跨会话响应。
- [x] **AXI-10 统一组件**（Sprint 3 R3：`qemu_soc.sv`、`make axi-soc-test`、`examples/qemu_soc/`、`docs/qemu-soc.md`；单 IRQ 版已通过复审，7057050 已扩展配置化多 IRQ）。新增 qemu_soc.sv，暴露 M_AXI、S_AXI、IRQ、时钟和复位。分离事务与 UVM 配置，提供独立 SV 和 UVM 接线示例。首版沿用单 IRQ，明确定义复位期间停止接收和在途事务处置规则。
### P1 · 参考 DUT

- [x] **AXI-11 第三个参考 DUT**（Sprint 3 R4：裸机 + Linux 端到端 + 可靠性修复：DMA/IRQ 状态机、信号/持续 BUSY/迟到 IRQ、MMIO start 约束、kref 持 fd/传输中解绑与重绑；release/KASAN/Lockdep 三配置通过 `make axi-linux-test`；`docs/axi-example.md`）。新增 examples/bidirectional_axi，使用最小原生 AXI DMA。先跑裸机，再接 Linux。CPU 写 DDR 描述符并配置 CSR，DMA 读 DDR 到本地 SRAM，CPU 经 M_AXI 校验，DMA 写回 DDR 后触发 IRQ，软件校验完成状态。另设独立 MMIO 读写测试，避免把 RAM 通过当作设备访问通过。

### 扩展与性能（优先级见顶部）

以下勾选表示组件级验收，真实链路集成按上方 Sprint 4～6 跟踪。复跑入口为 `make axi12-17-check`。

- [x] **AXI-12 ABI v4**。独立协议、四队列、信用、payload 租约、重启和事件。
- [x] **AXI-13 Burst**。SV 支持 RAM INCR，MMIO 保持单拍，拒绝 FIXED 和 WRAP。
- [x] **AXI-14 多在途**。独立管理器覆盖同 ID FIFO、跨 ID 乱序及迟到响应隔离。
- [x] **AXI-15 Direct RAM**。显式授权的 SV/DPI 后端，包含映射与所有权检查。
- [x] **AXI-16 差分验证**。Mock 与 Direct RAM 通过双种子和三项负向变异测试。
- [x] **AXI-17 多端口**。事务级双端口、双目标路由与仲裁。
- [~] **AXI-18 实例隔离**。双实例业务验收通过，孤立 .bak.pin 见 CORE-R8-01。独立 bridge、RAM、日志和 socket 路径。验证同名冲突拒绝、异常退出及另一实例数据不受影响。
- [x] **AXI-19 多路 IRQ**。可配置 SPI 和信号映射，支持电平和边沿语义。通用 GPIO 扩展另行评估。
- [ ] **AXI-20 时间和性能**。与 H04 共用工作量，记录吞吐、延迟分位数、队列水位、SV 周期和宿主 CPU 时间。分别比较异步前后、两种后端及同步模式。

### P2 · 独立评估

- [ ] **AXI-21** 设备 DMA AddressSpace、StreamID、IOMMU/SMMU 与权限故障。当前系统物理地址访问不提供这些能力。
- [ ] **AXI-22** 分别评估 Exclusive、Atomic 和缓存一致性所需的模型与验证边界。未实现能力显式拒绝。
- [ ] **AXI-23** 评估独立 AXI4-Stream 接口，定义流量控制、包边界和数据校验。

**Sprint 2 验收状态（2026-12-24）**：AXI-03/04/05/07/08 首版已按 Codex 独立复审 R4 通过并封存为 annotated tag `hdvp-axi-sprint2`；实现见 `docs/axi-interface.md`、`docs/axi-master.md`、`docs/axi-slave.md`、`docs/axi-backend.md`、`docs/axi-error-policy.md`、`docs/axi-verification-plan.md`，新增 `make axi-interface-check/axi-master-test/axi-slave-test/axi-backend-test/axi-bidir-test/axi-random-test/axi-sprint2-check`；真实 QEMU AXI2-BIDIR-001 五通道闭环、R4 新增跨 master_id/连续 abort/ID 耗尽回绕 17 场景通过；MMIO 默认关闭且 QEMU/SV 双侧 opt-in 仅允许白名单 PL011 UARTIBRD；R4 验收证据见 `/data/zhiyang/hybrid_dv_plat/evidence/regression/hdvp-axi-sprint2-r4-20261224-rwWKjf/`。VCS/UVM 与 AXI-09/10/11 未纳入本次验收，Sprint 3 继续推进 AXI-09/10/11。

### P0 平台核心签收条件

1. 记录配置、源码及子模块版本、命令、随机种子、超时和逐例结果。用独立字节级参考模型核对数据，以握手和提交计数证明无丢失、重复及意外旁路。
2. 正向 CSR/SRAM、反向 RAM/MMIO、嵌套访问、拒绝访问、背压和复位均有可复现用例。波形或事件序列须证明反向请求在正向响应前完成。
3. 关闭新功能后原有桥接、DMA、路由和 SRAM 核心回归保持通过。Linux 示例按 P1/P2 单列。分别记录 Verilator 与 VCS/UVM 结果，缺少工具或许可证时标记 BLOCKED。现有 make check 仅覆盖主机基础检查。
4. 更新系统导览、配置示例和接入指南。P0-H 双主端仲裁、ABI v4 和性能优化各自独立验收。

## 2026-12-22 访存模型优化提案

详见 [P0-H 混合访存模型 TODO](hybrid-memory-todo.md)。先验证实例隔离和 SRAM 竞争，再用现有代理窗口接入双主端 AXI。保留默认共享 DDR 和 P0-F 反向访问。

## 延后 / Backlog（不阻塞当前开发）

| 项 | 说明 | 状态 |
|---|---|---|
| 反向访问 | [P0-E](reverse-access.md) 已通过双端单笔读写测试。[P0-F 地址路由](dma-routing.md) 已通过三套测试台。下一步 P0-G Linux 驱动 | 单发起端已验证 |
| **时间同步** | 已有 [observe](time-observe.md)、[单核量子同步](quantum-sync.md) 和[故障保护](quantum-faults.md)。多核同步和确定性重放待评估 | 单核原型已验证 |
| 时间相关验证 | [P0-D](quantum-timing.md) 测量 1 µs 写间隔，验证驱动超时、看门狗、密集 IRQ。具体 IP 的时间约束仍需单独验收 | 单核双平台已验证 |
| SystemC/TLM 桥路线 | 已决定不引入；仅保留作为参考（Xilinx libsystemctlm-soc review） | 不采用 |
| Synopsys Virtualizer + VPM | 需要商业 media/license；仅作为对标方案 | 待定/不投入 |
| Linux + DTB + 驱动 | [P0-G 原型](p0g-linux-driver.md) 已在目标机跑通并抽象为 **dmaengine provider**：直接 selftest（copy + error path）与 kernel `dmatest` 全部通过（默认 8/8、polled 4/4、16 KiB 4/4、双线程 2×4/4）；SG/memset/xor、abort 在途安全、rmmod/rebind、完整 rootfs 待补 | dmaengine + dmatest 已验证（目标机） |
| USB3/eMMC/SDIO 真实 DUT + VIP/器件模型 | 产品目标 DUT 阶段 | 后续 |
| 多实例/多 vcore、配置生成（JSON/YAML） | 产品化阶段（进程级隔离/配置对象已具备；单 simv 多实例未支持） | 后续 |
| AXI master 多 outstanding/ID 并发、reset 中途事务 | 当前 QEMU vCPU MMIO 是单 outstanding；driver 已支持 burst/4K/背压/错误；更高级并发留后续 | Backlog |
| QEMU 多路 irq-line / 短脉冲 latch 到 GIC | ABI/SV 多路信号与事件计数已支持；QEMU virt 仅接 1 条 line | Backlog |
| Single-producer 快路径 / perf_mmio 优化 | 12-18 BridgeClient 多 producer + BQL release 后，本机 perf_mmio simv_cpu 1.69→1.97s (+17%)、qemu_cpu 0.63→1.45s；需评估单 vCPU/单 producer 快路径 | Backlog |

## 2026-12-18 增量

- [x] QEMU `axi-proxy` 多 producer（SMP vCPU / 外部 DMA 线程）并发支持：
  `shared/bridge_client.{h,c}`（锁内 seq+req_push、in-flight credit ≤16、按 seq waiter/dispatcher、
  双向背压；等待响应时释放 BQL；IRQ 用 atomic level + BH）；单元测试
  `AC-01..AC-07`（`make axi-proxy-mt-test`）与 QEMU 回归 `ddr-share`/`dma-verilator-qemu` PASS。
  用例见 `docs/axi-proxy-concurrency-tests.md`；剩余多 QEMU 进程/ABI v3、异步模型见 Backlog。
- [x] `requester_id` / `MemTxAttrs` 透传：QEMU `axi-proxy` 填 `BridgeTxn.master_id[15:0]`
  = `attrs.requester_id`、`attr` = `bridge_attr_pack(secure/space/user/memory/debug/pid/address_type/unspecified)`；
  SV `axi_item`/`axi_if` 增加 `master_id/attr/prot`（`awprot/arprot`、`awmaster_id/armaster_id`、
  `awattr/arattr`）；`dpi_bridge`/driver/monitor/checker 已接入；GDB 回归 PASS。
  后续 TZC400/IOMMU 建模可直接消费这些字段（见 `docs/abi-v2.md` §6）。
- [ ] TZC400 / IOMMU（SMMU/IOMMU）建模与地址翻译/权限检查（Backlog；先确定在 QEMU 侧还是 SV 侧）。
- [x] CPU-side DMA vplan Phase 1（memory-mode）：`sim/guest/dma_vplan_test.c`
  V1–V9（memory/generic smoke、short/longer transfer、SHA-256/384/512、config_lock、abort、
  illegal_range、memory_region_lock）；`make dma-vplan-verilator-qemu`（QEMU+Verilator）
  全部 PASS；映射见 `docs/dma-vplan-cpu-mapping.md`。
- [~] DMA vplan Phase 2：
  - [x] TL error/delay 注入（`tlul_mem_shared` 可编程错误区 `0x40a00000/4K`、延迟区
    `0x40b00000/4K`）；V10 `dma_memory_tl_error`、V11 `dma_abort_inflight_read`、
    V12 `dma_memory_stress` 已加入 guest + `DMA-VPLAN-01`（V1–V12 VCS 回归 PASS）；
  - [ ] handshake（lsio/ctn/sys 模型）、alert/CSR common、SV 侧 TL-UL 访问计数/checker、
    完整 stress/digest/seed 输出、`dma_mem_enabled`。

## 历史阶段待办（优先级以顶部排期为准）

### P0：性能基准与分层 case 基础设施
- [x] `sim/perf` runner（固定工作量、自终止、分别采集 simv/QEMU CPU、中位数/IQR、JSON 报告）
- [x] 每轮独立 shm/log 命名（消除并行互踩；perf runner 已使用唯一路径）
- [x] debug/finish MMIO 页（SV `dpi_bridge` 拦截 0xF000；`+0x04` finish；guest/m2 已能触发干净退出）
- [x] P1 `perf_bridge`（纯 ABI/DPI 固定 N 笔；`sim/perf/workloads/perf_bridge`）
- [x] P2 `perf_rtl`（`simv_ddr` 固定工作负载）
- [x] P3 `perf_mmio`（QEMU+guest 固定 N 笔 MMIO；`guest/perf_mmio.elf`）
- [x] P4 `perf_dma`（固定 4×4096B DMA 拷贝 + 数据校验；`guest/perf_dma.elf`）
- [ ] 将剩余 smoke 的 UART 断言逐步迁到更严格的显式计数/黄金数据断言
- [x] 统一功能回归 runner：`sim/tests/run_tests.py`（case ID/feature/layer/JSON/失败日志）
- [x] 补充 ABI 顺序/字段透传/多 device/信号矩阵用例：`sim/tests/test_abi_order.c`

### P0：关键 feature 正确性 case（L0/L1）
- [x] ABI v2 单元：环满/空/回绕、多 dev、字段透传、顺序性、信号矩阵、负向/边界、RAM backdoor load/dump 已覆盖（`ABI-SELFTEST-01`/`ABI-NEG-01`/`ABI-ORDER-01`）；posted 标志保留未启用，超时作为后续增强
- [x] bit 信号/中断：多路 level/edge event、1-cycle 短脉冲事件计数不丢、QEMU↔SV 双向（`SIG-IF-01`）；QEMU 多路 irq-line/GIC 接线暂留 backlog
- [x] AXI master：单拍/窄传输/对齐/burst INCR-FIXED-WRAP/4K 自动拆分/背压/错误/随机流量 已实现并 L1 测试（`AXI-MASTER-01`/`AXI-UVM-01`/`AXI-CHECKER-01`）；多 outstanding/ID 并发与 reset 中途事务作为后续 backlog
- [x] AXI slave/DDR：burst/wstrb/W-before-AW/乱序/4K-SLVERR/越界-DECERR/多 region/错误注入/只读区/延迟参数（`RTL-DDR-01`）
- [x] UVM：driver/monitor/scoreboard/SVA（正/负向注入）/基础 coverage（`AXI-UVM-01`/`AXI-CHECKER-01`）

### P1：功能与产品化
- [x] ABI v2 SV 侧接入 `dpi_bridge_poll_txn/rsp_txn`（`dpi_bridge.sv` 已切换；64-bit addr/wstrb/master_id/timestamp 透传，QEMU 侧计算单拍 wstrb）
- [~] 通用 `vcore_signal_if` + `dpi_bridge` 批量信号 API（set/get mask、可选 signal_loop）已加入；还缺专门 SV/UVM 信号端到端 case 与 QEMU 侧多路 irq 接线
- [ ] UVM component 产品化封装（`qemu_vcore` config/API/多实例/backdoor）
- [x] 顺序性专项：QEMU→SV FIFO/seq、多 dev 隔离、AXI slave 多 outstanding AR 按 ID 乱序（`ABI-ORDER-01`/`RTL-DDR-01`/`AXI-UVM-01`）
- [x] AXI协议 checker/随机流量/BFM 自测（`axi_protocol_checker.sv` SVA+4K/beat 检查、`AXI-CHECKER-01` 负向注入、200 次随机 burst 流量）
- [x] 配置对象/多实例隔离：`vcore_config` + `dpi_bridge` 注入接口、`ram_load/dump_file`、所有 smoke/perf 脚本唯一 shm/RAM/日志/动态端口
- [~] Linux/DTB/驱动：[P0-G 原型](p0g-linux-driver.md) 已在目标机完成 Linux 7.4.0-rc7 arm64 `Image`、自定义 DTB 节点、out-of-tree **dmaengine** driver，并跑通 kernel `dmatest`（`LINUX-DMA-01: PASS`，默认 IRQ 8/8、polled 4/4、16 KiB 4/4、双线程 2×4/4；直接 selftest copy/error-path 仍 PASS）；待补 SG/memset/xor、在途 abort 安全、`rmmod`/rebind、char/sysfs 和完整 Buildroot rootfs

## 约束/反模式（避免重犯）

- 不用 `time.sleep()` 轮询 + kill 决定测试边界；
- 不依赖宿主时钟做功能断言（时间同步延后期间只用功能计数/顺序）；
- 性能对比必须固定工作量、校验事务数/模拟时间一致、A/B 交替、报告中位数/IQR；
- 任何新增功能都必须带独立 case（feature↔case 映射），失败保存日志/trace/seed/环境。


## P0/P1 收尾状态（2026-12-17）

P0/P1 core 条目已全部完成并通过 13/13 功能回归 + 4 个性能基准；
未完成项均已归入上方 Backlog（AXI master 多 outstanding/reset、QEMU 多路 irq-line/latch、
时间同步、Linux/DTB/驱动、单 simv 多实例/配置生成、覆盖率门禁）。详见 `docs/dev-log.md` DL-09。

## 2026-12-21 增量（KDMA-14/15 已完成；R5 单核基线保持）

- [x] **KDMA-14 多 vCPU 并发（release）**：`VCPUS=1/2/4` + `-accel
  tcg,thread=multi -smp`；init before/after 快照；scenario 5（跨核 submit/IRQ、
  角色互换、cookie/回调/数据、`/proc/interrupts` 增量、affinity fallback）与
  scenario 6（跨核 terminate_sync + barrier/reuse）；scenario 3/4 CPU 绑定与
  `CONC_CPUS`；release 35/35 PASS（14-A..14-E；scenario 3/4 各 3 轮；
  跨核 submit/IRQ 与 terminate 各 10 轮/topology）。
- [x] **KDMA-15 调试内核（拆分）**：
  - 组合 KASAN+lockdep+DMA_API_DEBUG 在 256 MiB 下失败已定位（stackdepot
    低内存回退覆盖 kernel Image + KASAN 影子内存压力），保留失败现场；
  - `debug-kasan`（Generic KASAN+DEBUG_FS；debug DTB 禁用 PCIe/flash；
    cmdline `cma=0 loglevel=7 earlycon`）39/39 PASS；
  - `debug-lockdep`（PROVE_LOCKING/DEBUG_ATOMIC_SLEEP/DMA_API_DEBUG，无
    KASAN）39/39 PASS；检测器 before/after 快照均满足要求；
  - 15-C validator 57 样本、旧/新脚本安全 3+3 全 PASS；
  - 最终证据：`$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`。
- [ ] **KDMA-15 组合组合验证**：KASAN+lockdep+DMA_API_DEBUG 同内核组合未运行
  （按指南拆分覆盖；如需组合需扩大 RAM 并同步 DTB/backend/DPI_RAM/DMA 范围/
  路由边界测试）。
- [ ] 源机 VCS/UVM 22/22、`vcore-sync-test`、`dma-vplan-smoke`、`dma-route-test`、
  perf 基线待有 VCS/UVM 环境时补跑；目标机旧证据/源机记录未改。
- [ ] P1 backlog 保持：SG/memset/xor/pq/inline SHA 暴露、多 AXI ID/多窗口/
  IOMMU/SMMU、`dpi_bridge_observe_tick` maybe-uninitialized 警告等。

## 2026-12-22 独立复审修复（KDMA-14/15）

- [x] 生命周期修复：XCORE/XTERM 先停线程→`terminate_sync` 排空→读/释放；
  drain 失败保留资源并中止后续轮；scenario 7 四类定向故障（callback/
  terminate/reuse timeout、thread-create failure）全 PASS。
- [x] XTERM 迟到访问可辨识：独立新源/不同图案、reuse_len 4096、0xcc 哨兵与
  双侧 guard/尾段检查、最终同步后 old_cb_final 重读、cookie 记录、negative
  detector 自测；14-E/15-B 重验。
- [x] XCORE 交错证据：provider 加锁保护 trace ring/`test_trace` + 逐轮
  valid/empty/active IRQ 计数；validator 强制 trace active match、cb CPU 在线、
  total delta 等式与设备计数一致性。
- [x] DMA debug 快照：`init.c` 区分 empty/missing/非空、read 负值报错；lockdep
  profile 强制 `driver_filter=empty`；负样本扩至 70。
- [x] 现象：final5 20 个 XCORE 轮次均 delta=2/valid=2/empty=0/active=2，
  未复现 final4 round2 delta=3；计数已可归因。
- [x] 证据：`$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`
  （122/122 PASS；validator 70；脚本安全 3+3）。

## 2026-12-22 独立复审 R2 修复

- [x] R2-01：XCORE 分配失败安全释放（原始 -ENOMEM、无提交/issue），scenario 7
  注入四个 buffer 分配点并执行正常恢复 round。
- [x] R2-02：scenario 7 详细记录唯一且与 PASS 一致（>=1 timeout、thread_err=0、
  submit_err=0、drain_rc=0、cleanup=ok、alloc slot 1..4）；validator 负例扩至 82。
- [x] R2-03：active<=valid、普通双拷贝 valid=active=2、valid+empty==total；
  负例 78/79。
- [x] R2-04：完成前保存 cookie 再 complete，D trace 保留 cookie；测试/validator
  校验 S→Q→D 链；provider 新 SHA 0d25500d...。
- [x] final6：122/122 PASS，validator 82/82，release/KASAN/lockdep 重新回归；
  final4/final5 未改；OBS-01 保持历史未复现状态。

## 2026-12-22 独立复审 R3 修复（离线验证器）

- [x] R3-01：抽出共用 XCORE 单轮校验；scenario 7 恢复轮唯一/顺序/round=0
  与全部字段（双 cookie、S/Q/D、CPU、回调、数据、状态、IRQ 分项）校验。
- [x] 新增负例 81–86；验证器样本 88/88 PASS。
- [x] final6 封存 119 份 UART 重放 119/119 PASS；目录安全 3+3 PASS；
  final4/5/6 未改；未重跑 QEMU/Linux 仿真；OBS-01 保持历史未复现。


## 2026-12-23 Hybrid-DV-Platform 工作空间建立（HDVP-01..08）

- [x] 正式开发基线迁移到 GitHub 仓库 `ZhiyangZhou24/Hybrid-DV-Platform`
  （基线 `6dad23687b7fbce6429ae3d9c3bf665e6a66a39c`，分支 `migration/hdvp-workspace-bringup`）。
- [x] 新工作空间 `$HDVP_WORKSPACE_ROOT/`：仓库 `hybrid_dv_platform/`、
  外部 `deps/`（Linux 源码、Verilator 5.038）、`build/`（Linux release/KASAN/lockdep、
  工具链、initramfs、DTB、Verilator 缓存）、`evidence/`、`reviews/`、`archive/`。
- [x] 独立 `env.sh`、`scripts/check-env.sh`、`scripts/verify-workspace.sh`、
  `workspace-local.conf.example` 与 `.gitignore`；旧 UVM 环境变量拒绝混用，
  跨 HDVP 工作空间 provenance 切换与显式覆盖保留。
- [x] QEMU/OpenTitan 子模块固定基线；`make deps`、`make prepare-qemu`、`make qemu`；
  `patches/qemu.patch` 完整应用，bridge symlink 指向本仓库 `shared/` 单一权威。
- [x] 三套 Linux 内核在新源码路径独立重建（不复用旧 `.cmd` 绝对路径构建树）；
  当前 `init.c` 生成含 `snapshot` 与 `uart_drain` 标记的新版 initramfs/DTB。
- [x] PI 入口 `$HOME/uvm-cosim/{workspace,build,pi}` 通过
  `scripts/pi-switch.sh` 切换到新仓库/新构建；保留 `legacy-*` 只读访问与
  `scripts/pi-rollback.sh` 所有权安全回滚；更新 `PROJECT.md`/`pi-context.env`。
- [x] 完整回归矩阵：C bridge/L0、Verilator DMA T1–T8/V1–V12/route/SRAM/guard、
  Linux dmatest/validator 88、KDMA-14/15 完整 acceptance matrix、隔离与 PI 测试。
- [ ] 性能基线：VCS/Verilator-UVM 性能与 22/22 功能回归待有 VCS/UVM/license 环境
  补跑（当前主机无 VCS/UVM 源码，标记 BLOCKED/UNVERIFIED）。
- [ ] KDMA-15 组合内核（KASAN+lockdep+DMA_API_DEBUG 同内核）仍需扩大 guest RAM 并同步
  DTB/backend/DPI_RAM/DMA 范围/路由边界测试；当前按拆分 profile 验证。
- [ ] 产品化 backlog 保持：SG/memset/xor/pq/inline SHA dmaengine 暴露、多 AXI ID/
  多窗口/IOMMU/SMMU、热复位/确定性重放、多 QEMU 共享 shm 等。
