# QEMU-SV vcore 产品接口评估

日期：2026-12-17
评估对象（目标产品形态）：

- QEMU-SV 本质上是 **VCS 里的一个 vcore**（虚拟 CPU / 虚拟平台验证组件）；
- 对外暴露 **AMBA 协议总线接口（如 AXI）双向：master 口 + slave 口**；
- 另有 **bit 级信号 IO**，用于中断/电平类信号的输入输出；
- **内部集成 DDR/memory model**；子系统里的 AXI master 通过 vcore 的 slave 口访问该 memory。

## 0. 结论

**方向正确、定位清晰，和商用 Virtualizer/VPM + transactor 解决的是同一类问题，但接口形态更贴近
VCS/UVM 的 RTL 验证用户。** 现有原型已经验证了最难的几件事（QEMU vCPU 阻塞式 MMIO、
共享内存零拷贝 DMA、GICv3 中断、OpenTitan DMA + VCS/UVM 闭环），但从“单点原型”到
“可交付的通用 vcore 产品”还有明显的工程化差距，主要在：

1. 双向 AMBA 接口要产品化：尤其是 master 侧的通用性、slave 侧的协议完备性与性能；
2. 中断/bit 信号的通用化与低延迟、不丢脉冲；
3. 时间同步/确定性（当前未启 `-icount`，无严格时间对齐）；
4. memory model 的边界要定义清楚（行为级共享内存 / 带时序 DDR 模型是两档工作量）；
5. 产品封装（UVM component API、配置、启动/复位/加载、可观测性、文档/用例）；
6. QEMU GPLv2 的发布合规。

当前代码基础：M0–M5 已跑通；`axi_slave_ddr.sv` 已支持 INCR/FIXED/WRAP burst、AW/W 独立、
wstrb、多 outstanding 乱序完成、4K 越界/越界 DECERR，是 slave 口很好的起点；
`axi_master_agent.sv` 目前只支持单拍（寄存器口），是 master 口需要补的最大短板。

## 1. 目标产品架构建议

```
                     ┌────────────────────────────── VCS simv ─────────────────────────────┐
                     │                                                                        │
  software (guest)   │   ┌──────────────────────┐        ┌───────────────────────────────┐  │
  ELF / Linux / DTB ─┼──►│  QEMU (独立进程)      │        │  qemu_vcore (UVM component)    │  │
  GDB / console      │   │  TCG vCPU + QEMU 设备 │        │  ┌─────────────────────────┐   │  │
                     │   │  + vcore 侧内存映射   │        │  │ AXI4 Master 口 (SV vif) │───┼──┼─► 子系统/DUT
                     │   └──────────┬───────────┘        │  ├─────────────────────────┤   │  │
                     │              │ shm + eventfd       │  │ AXI4 Slave 口  (SV vif) │◄──┼──┼─ 子系统 AXI master
                     │              │ (控制/数据/信号)     │  ├─────────────────────────┤   │  │
                     │   ┌──────────▼───────────┐        │  │ DDR/memory model        │   │  │
                     │   │ 共享内存:             │◄──────►│  │ (共享 /dev/shm RAM)     │   │  │
                     │   │ /dev/shm/uvm_ram     │        │  ├─────────────────────────┤   │  │
                     │   │ /dev/shm/uvm_bridge  │        │  │ bit 信号/中断 IO (vif)  │◄──┼──┼─ IRQ/reset/gpio
                     │   └──────────────────────┘        │  └─────────────────────────┘   │  │
                     │                                   │  UVM analysis port / trace     │  │
                     │                                   └───────────────────────────────┘  │
                     └────────────────────────────────────────────────────────────────────────┘
```

- **推荐仍保持 QEMU 独立进程**，由 vcore 的 C/DPI 层负责拉起/停止/健康检查；不要把
  QEMU 编进 simv。原因：VCS 内核线程/信号安全、QEMU 主循环与仿真调度解耦、崩溃隔离、
  GPL 边界清晰。对用户暴露为“VCS 中的一个 vcore component”即可，不必暴露进程细节。
- **数据面**继续用共享内存文件零拷贝；控制面/信号面改用多通道共享内存队列 + eventfd/futex
  通知，替代当前单槽阻塞轮询。

## 2. 接口逐项评估

### 2.1 Master 口（vcore → 子系统，AXI/AMBA）

语义：QEMU 侧（vCPU 或 QEMU 内部设备/DMA）访问不在 vcore 内部 RAM 的地址范围，
路由到 vcore 的 AXI master 口，驱动子系统/DUT。

现状与差距：

| 项 | 现状 | 目标产品需要 |
|---|---|---|
| 事务形态 | `axi-proxy` 单槽、每笔阻塞、单拍（1/2/4/8B） | 通用 AXI4 master：至少支持单拍 + INCR/WRAP/FIXED burst、`wstrb`、`arsize/awsize`；
| 并发 | 每个 dev 单 outstanding，SV 每拍 `poll()` | 多 outstanding / 多 ID、读写并发、背压/反压、超时；队列化（共享内存环形队列）避免每拍轮询 |
| 地址范围 | 固定 64KB 窗口 0x0e000000，dev 0 | 多个可配置地址区间（MemoryRegion→AXI 口映射），区间属性（cacheable/device、支持宽度、错误响应） |
| 响应 | OKAY/SLVERR/DECERR 映射到 `MEMTX_ERROR` | 完整 RESP 传播、总线错误、4K 跨界检查、超时；对 QEMU 返回正确的 abort |
| 监控 | SV driver 打日志 | UVM analysis port 输出标准 AXI 事务、协议断言/覆盖率；可与 VIP 对接 |

建议：vCPU 的普通 load/store 仍以单拍为主，但 master 口必须按完整 AXI4 协议实现（burst
可以用于 QEMU 内部 DMA/设备或后续优化），否则接第三方 interconnect/VIP 时会被协议检查器挑出问题。
当前 `axi_master_agent.sv` 明确不支持 `len!=0`，是 master 口首要改造点。

### 2.2 Slave 口（子系统 AXI master → vcore memory）

语义：子系统中的 DUT/DMA/其它 master 通过 vcore 暴露的 slave 口读写 vcore 内部
DDR/memory model（与 QEMU guest 看到的是同一份内存）。

现状与差距：

- ✅ `axi_slave_ddr.sv` 已有很好的基础：INCR/FIXED/WRAP、AW/W 独立、`wstrb`、
  多 outstanding AR 乱序完成、4K 越界 SLVERR、地址越界 DECERR、64-bit 总线。
- 需要补齐/产品化：
  1. **地址映射**：支持多个 memory region（RAM/DDR 区、设备区、ROM 区）、region 属性、
     越界/权限错误；当前是单一 base/size。
  2. **协议完备性**：与标准 AXI4 协议检查器/第三方 VIP 对测，覆盖所有握手/乱序/
     写响应/ID 复用/`AxCACHE`/`AxPROT`/`AxLOCK`/exclusive 等（exclusive 可标注不支持）；
     目前只有内部 smoke test，没有 SVA/协议合规套件。
  3. **性能**：当前 SV responder 直接经 DPI 访问共享内存，每 beat 调用 C 函数；
     需要测吞吐/延迟，考虑批量读写、本地缓存、减少 DPI 调用；高带宽 DMA 是卖点，不能被桥拖慢。
  4. **一致性/可见性**：QEMU TCG 是平坦内存、无缓存模型，所以与子系统共享同一 mmap 文件
     天然基本一致；但产品要明确写可见性/内存序（AXI 写何时对 vCPU 可见、CPU store 何时对
     子系统可见），后续若引入 cache model 需要 flush/invalidate 机制。
  5. **多 master / 多端口**：如果子系统有多个 AXI master 需访问 vcore memory，需定义
     是否内部仲裁或暴露多个 slave port（建议先支持单 slave 口，由外部 interconnect 汇聚）。
  6. **复位/隔离**：DUT 复位、vcore 复位、memory 初始化/清零策略。

### 2.3 bit 级信号 IO（中断/电平类）

语义：vcore 对外暴露一组通用输入/输出 1-bit 信号；典型是 DUT→vcore 的中断，
也可能有 vcore→DUT 的 reset、clock enable、GPIO、状态指示等。

现状与差距：

- ✅ 已验证：DUT `irq` → 共享内存 `irq_level` → QEMU `qemu_set_irq` → GICv3 SPI48（INTID80），
  支持同步中断和 WFI 异步唤醒（事务返回时采样 + 10µs 虚拟定时器）。
- 差距：
  1. **数量/方向/命名可配置**：当前固定 1 个 `irq_level`，产品需要 N 路（如 32/64）
     输入+输出，按名字/索引映射，支持 vector。
  2. **语义**：电平/脉冲/上升沿/下降沿，是否 sticky/latch；DUT 产生的短脉冲如何保证不丢
     （当前 10µs 采样会漏掉短于采样间隔的脉冲！需要 event/count 或握手）。
  3. **延迟与同步**：中断从 SV 到 QEMU GIC 的延迟/抖动要定义并可测；异步信号跨进程
     需要原子更新 + eventfd 通知；仿真时间/宿主时间转换要一致。
  4. **时序/时钟域**：vcore 侧虚拟时钟与 VCS RTL 时钟域无关，应规定信号在哪个虚拟时刻
     采样、是否需要同步器模型。
  5. **可观测性**：信号变化记录到 vcore trace，和软件时间戳对齐。

### 2.4 DDR / memory model

先明确产品边界，存在两档完全不同的东西：

| 档位 | 内容 | 评估 |
|---|---|---|
| **A. 行为级 memory**（建议首期） | 与 QEMU guest 共享的平坦 RAM（`/dev/shm` mmap），AXI slave 口访问；可配置 base/size、读写延迟、错误注入、backdoor load/dump、多 region | 现有 `/dev/shm/uvm_ram` + `axi_slave_ddr` 已覆盖大半，工作量中等；满足软件/驱动/DMA 功能验证 |
| **B. 时序 DDR 模型** | JEDEC DDR 时序、DFI、refresh、ECC、bank/row/col、带宽/延迟建模、多端口 | 需要独立 DDR 控制器/DRAM VIP 或长期开发；QEMU 本身不提供；如果客户要性能/带宽验证，建议对接第三方 VIP 而不是自研 |

另外需明确：memory model 在物理上放在哪一侧？
- 现在 QEMU 侧 mmap `/dev/shm/uvm_ram`，SV 侧 DPI mmap 同一文件，slave 口 responder 在 SV 侧。
- 这其实是“memory model 在共享后端，两边各有一个访问代理”的结构，对产品有利：
  QEMU 侧访问零拷贝，AXI slave 侧访问也不经过 QEMU 进程；比把 memory 完全放进 vcore
  再经 transactor 往返更快。
- 若未来要封装成“vcore 内部集成 DDR 模型”，对外保持 AXI slave 口不变即可，内部可替换。

### 2.5 作为“VCS 里的 vcore”的产品封装

要达到用户“在 UVM 环境里例化一个 vcore”的体验，需要：

1. **UVM component / SV API**：
   - `qemu_vcore`（uvm_component），`config_db` 或 config object 配置：CPU 架构/数量、
     ELF/内核/DTB/initrd、内存布局、AXI master/slave 口参数、信号列表；
   - 端口为标准 `virtual interface`（AXI4、APB/AHB 可选、通用 signal vif），
     便于与用户 interconnect/VIP 连接；
   - UVM analysis port（master/slave 事务、信号变化）供 scoreboard/logger 使用；
   - 方法：`start/stop/pause/resume/reset`、`load_elf/load_bin`、`backdoor_read/write`、
     `wait_irq/wait_signal`、`set_signal`、`set_timeout` 等；
   - 多实例支持（多个 vcore 或一个 vcore 多个 CPU），共享内存文件/端口隔离。
2. **启动与生命周期管理**：自动生成 QEMU 命令行、创建/清理 `/dev/shm` 文件、等待
   `bridge ready`、捕获 QEMU stdout/stderr/UART、退出清理；异常时给出诊断日志。
3. **时间同步/确定性**：定义 VCS 仿真时间与 QEMU 虚拟时间的映射；支持 `-icount`、
   暂停/单步、确定性模式、超时控制、时间戳对齐日志（至少可用于回归）。
4. **可观测性与调试**：事务 trace（AXI/signal/中断）、软件 UART/GDB、QEMU 日志、
   VCS 波形联动；能回答“某条 guest 指令 → 哪个 AXI 事务 → DUT 哪个状态”。
5. **交付形态**：VCS 版本兼容（至少 O-2018.09-SP2 起）、安装脚本、示例工程、
   回归测试（现已有的 smoke 测试可作第一批）、用户手册；
   如果商业化，需要明确 license 模式与 GPLv2 合规（见 §4）。

## 3. 与 Virtualizer 路线对比（按此最终接口）

| 对比点 | 本方案 vcore | Virtualizer + VCS(SystemC/TLM) |
|---|---|---|
| 接口层级 | **引脚级 AMBA + bit IO 直接暴露在 VCS/UVM 内**，对 RTL 验证团队最自然 | 平台侧 TLM-2.0 socket，经 transactor 转引脚级 RTL |
| 集成复杂度 | 用户只需例化 SV component；但桥/协议栈自研 | 需要 Virtualizer/transactor/VIP 商业组件与 license |
| CPU 模型 | QEMU TCG，功能强、生态广，非周期精确 | VPM/VDK 验证级模型，可配 cache/异常/多核/调试 |
| 总线/VIP 生态 | 需自研/开源 AXI/APB/AHB 端口与合规检查；可对接标准 VIP | 商用 transactor/VIP 现成，协议覆盖广 |
| memory/DDR | 共享内存零拷贝 + 行为级 AXI memory；时序 DDR 需另做/第三方 | TLM/DMI + 内存模型，可接商用 DDR VIP |
| 时间/确定性 | 需要补 `-icount`/时间同步框架 | 商业协同仿真时间同步/混合 ZeBu/HAPS 成熟 |
| 调试 | QEMU/GDB + VCS 波形，需自己做关联 | 商用联合调试/OS awareness 成熟 |
| 成本/控制 | 无新增 license，完全自主，可定制 | license 昂贵，依赖厂商，版本耦合 |
| 主要风险 | 协议正确性、性能、时间同步、维护成本、GPL | 成本、部署周期、版本兼容、黑盒 |

## 4. 风险与注意事项

1. **QEMU GPLv2**：QEMU 以 GPLv2 发布。若产品分发 QEMU 二进制（包括我们的
   `axi-proxy` 补丁），需履行 GPL 义务（提供对应源码/修改等）；若只是内部使用风险小，
   对外商业销售需法务评估。保持独立进程、只通过共享内存/公开接口通信也不会自动免除
   QEMU 本身的 GPL 义务（可考虑用上游 QEMU + 客户自行安装等模式，但需具体评估）。
2. **AXI 协议合规**：自研 master/slave 口必须过 AXI4 协议检查器和第三方 VIP 互通测试，
   特别是乱序、4K 边界、窄传输、写响应提前/延后、复位中途事务等 corner case。
3. **中断丢脉冲**：当前 10µs 采样方案对短脉冲不可靠；产品需 level/edge 语义和事件计数/
   握手，至少支持中断保持到清除或上升沿事件队列。
4. **性能**：需建立 benchmark（MMIO 往返延迟/吞吐、DMA 带宽、中断延迟、Linux boot），
   避免“功能验证能跑但大规模回归慢到不可用”。
5. **时间/确定性**：验证回归必须可重复；宿主时间驱动的 QEMU 虚拟时钟不适合作为产品默认。
6. **版本维护**：QEMU 上游演进、VCS 版本、SV 端口与 DPI 兼容性需要 CI 回归。
7. **多核/缓存一致性**：若 vcore 要支撑 SMP 或带 cache 的子系统，QEMU TCG 无 cache 模型、
   共享内存平坦一致；未来需求变大时需要额外建模。

## 5. 建议的分阶段路线

| 阶段 | 内容 | 优先级 |
|---|---|---|
| **P0 接口冻结/ABI v2** | 定稿 vcore 对外 API 与 SV 端口（AXI4 master/slave vif、signal vif、UVM component config）；设计多通道共享内存队列 + eventfd 通知的 ABI v2 | 高 |
| **P1 双向总线与 memory** | 产品化 master 口（burst/多 outstanding/多 region/错误）；复用并扩展 `axi_slave_ddr` 为 slave 口（多 region/协议检查/性能优化）；backdoor load/dump、错误注入 | 高 |
| **P2 信号/中断与时间同步** | 通用 bit 信号矩阵、电平/边沿/事件计数、中断不丢；`-icount`/时间量子/确定性模式；时间对齐日志 | 高 |
| **P3 产品封装与验证** | `qemu_vcore` UVM 封装、生命周期管理、analysis port/trace、多实例、示例工程、回归套件、文档 | 中-高 |
| **P4 协议扩展与 DDR** | APB/AHB/AXI-Lite 端口、多 slave port/仲裁、可选时序 DDR 模型/第三方 VIP 对接、SMP/cache 模型 | 中（按客户需求） |
| **P5 合规与发布** | GPL 合规、安装包、版本兼容矩阵、license 模式、支持流程 | 发布前 |

## 6. 最终评价

- **产品方向成立**：把 QEMU 虚拟平台包装成“VCS 内的 vcore + 标准 AMBA master/slave +
  bit IO + 内置 memory”，正好补上纯 RTL 验证缺少真实软件/CPU 的空白，而且接口直接长在
  SV/UVM 里，比 Virtualizer 的 TLM+transactor 模式更贴近 RTL 验证工程师。
- **现有基础估值**：原型大约覆盖了目标产品的 30–40%（虚拟 CPU 跑通、共享内存、单口
  控制桥、单中断、slave memory responder 雏形、DMA 闭环）；离产品差在“通用化、协议
  完备性、信号系统、时间确定性、封装与验证”。
- **不需要推翻重来**：当前的 `axi_slave_ddr`、共享 `/dev/shm` 内存架构、DPI/SV 分层、
  UVM env 都可以继续演进；主要工作是 ABI 从“单槽控制寄存器窗口”升级为“通用事务/信号
  通道”，以及补全 master 口和产品封装。
- **最大技术风险**：AXI 协议合规与性能、跨进程时间同步/确定性、短脉冲中断；
  **最大非技术风险**：QEMU GPL 合规。
