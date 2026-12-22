# 自研 QEMU + DPI + UVM 方案 vs Synopsys Virtualizer 路线 —— 差距评估

日期：2026-12-17
范围：当前 `uvm-qemu-cosim-full` 平台（QEMU v10.2.4 + `axi-proxy` 补丁 + 共享内存
`/dev/shm/uvm_bridge|uvm_ram` + DPI-C + VCS O-2018.09-SP2 / UVM）与 Synopsys
Virtualizer 虚拟原型 + VCS(SystemC/TLM) 协同仿真路线的对比。

> 说明：本机没有安装 Virtualizer/VPM/transactor，也没有对应 license。下面对
> Virtualizer 的描述基于 Synopsys 公开资料和同类商用虚拟原型产品的通用能力，
> 不是在本机实测的结果；精确 feature/性能/版本兼容需要拿到 eval 包后验证。

## 0. 摘要与结论

两条路线**架构同类**：都是“虚拟 CPU 跑真实软件 → 总线事务 → RTL 仿真器跑 DUT”。
差别不在基本思路，而在**产品化程度、标准接口/模型生态、调试与验证基础设施**：

| 结论 | 说明 |
|---|---|
| 功能可行性 | 我们的方案已经闭环：bare-metal guest MMIO、GICv3 中断、共享 RAM DMA、OpenTitan DMA + UVM 全部在 VCS + QEMU 上 PASS |
| 最大差距 | 不在“能不能跑”，而在：(1) 标准 SystemC/TLM-2.0 接口与商用 transactor/VIP 生态；(2) 验证级 CPU 模型的精度/可配置性/调试；(3) 时间同步/确定性框架；(4) UVM 验证环境完善度（monitor/scoreboard/SVA/coverage）与跨软件/RTL 联合调试 |
| 性能差距 | 未量化。两者都以事务级协同仿真为基础，性能主要由 MMIO 往返次数、RTL 仿真量、同步粒度决定；需同一 benchmark 实测 |
| 成本差距 | Virtualizer 路线需要额外商业 license + 安装介质 + CPU 模型 + transactor/VIP，可能还要求升级 VCS；当前方案零新增 license 成本、完全可控 |
| 建议 | 当前项目（USB3/eMMC/SDIO 子系统功能验证）继续自研路线，优先补齐 Linux/DTB、UVM 检查与覆盖率、AXI 特性、确定性；仅当出现“需要验证级 CPU 模型/商用 VIP/ZeBu-HAPS 混合/公司已有 license”等明确诉求时，再申请 Virtualizer eval 做 POC 对比 |

## 1. 架构对照

```
我们的方案                                 Virtualizer 路线
┌──────────────────────────┐               ┌──────────────────────────┐
│ QEMU(T CG vCPU + 设备模型) │               │ Virtualizer VDK           │
│  guest Linux/bare-metal   │               │  VPM/CPU 模型 + 虚拟外设   │
└──────────┬───────────────┘               └──────────┬───────────────┘
           │ 自研 axi-proxy + 共享内存                  │ SystemC/TLM-2.0 socket
           │ (futex 阻塞，430B 控制槽)                  │ (loosely/timed TLM)
┌──────────▼───────────────┐               ┌──────────▼───────────────┐
│ 自研 /dev/shm 共享 RAM     │               │ TLM-to-AXI/AHB/APB        │
│ + 自研 DPI-C 桥           │               │ transactor（商用/标准）    │
└──────────┬───────────────┘               └──────────┬───────────────┘
           │ DPI-C import (SV→C)                       │ SystemC/TLM ↔ RTL 联合仿真
┌──────────▼───────────────┐               ┌──────────▼───────────────┐
│ VCS + UVM (DUT RTL)       │               │ VCS（VCS MX/SystemC） + RTL│
│ 自研 AXI master/tlul 桥   │               │ + 可选 DesignWare VIP      │
└──────────────────────────┘               └──────────────────────────┘
```

## 2. 分维度差距

| 维度 | 我们当前状态 | Virtualizer 路线 | 差距 / 影响 |
|---|---|---|---|
| **虚拟 CPU / 软件栈** | QEMU TCG，多架构支持广，Linux/bare-metal 都能跑；非周期精确，缓存/时序不可配 | VPM/VDK 验证级 CPU 模型，架构覆盖取决于授权（ARM/ARC/RISC-V 等）；可配缓存、异常、调试、追踪，偏验证用途 | 中-大（如果要做 CPU 侧时序/缓存/异常模型或复杂多核）。纯功能跑通软件差距不大 |
| **总线 / transactor** | 自研 `axi-proxy` + `axi2tlul_bridge` + `tlul_mem_shared`；AXI4 单拍/有限 burst；只支持当前 DUT 的 TL-UL/AXI 组合 | 标准 SystemC/TLM-2.0 socket + 商用 AXI/AHB/APB/ACE transactor，支持多种总线组合、内存映射、多 master | 大（生态/复用/协议覆盖）。每接一种新总线/外设都要自研桥，Virtualizer 有现成 IP |
| **DMA / 内存数据面** | `/dev/shm/uvm_ram` 零拷贝共享 RAM，QEMU memory-backend-file；DMA 数据不经过事务桥；支持 256MiB 实测 | TLM/DMI + 共享内存/内存模型；虚拟平台侧内存与 RTL 侧 DDR 通过 transactor/共享后端连接 | 小-中（功能对等；我们零拷贝设计本身是优点）。大容量、缓存一致性场景商用方案更成熟 |
| **中断 / 时间 / 确定性** | GICv3 SPI 48，同步 + WFI 异步中断已验证；尚未启用 `-icount`，未实现严格确定性/时间对齐；插中断靠事务采样 + 10µs 虚拟定时器 | 有标准的协同仿真时间同步/时间量子/时序标注机制；与 VCS/ZeBu 混合仿真配套；可做较规范的确定性回归 | 中-大。若需时序相关验证、确定性回归、低功耗/时钟门控、性能评估，差距明显 |
| **UVM/验证环境** | VCS `-ntb_opts uvm`，自研最小 env：driver + 日志；monitor/scoreboard/SVA/coverage 尚未完备；无 VIP | 与 VCS/UVM 集成；可配合 DesignWare VIP（AXI/USB3/eMMC/PCIe…）、协议检查、覆盖率、Verdi 联动 | 大（验证完备性/复用）。这部分与 Virtualizer 无关，是我们自身要补的课 |
| **调试/可观测性** | QEMU gdbstub、QEMU UART/日志、VCS UCLI/VPD、手工对时间戳；软硬件两侧调试是割裂的 | 虚拟平台软件调试器 + RTL 仿真器联合调试，CPU trace、OS awareness、事务追踪；与 Verdi 生态集成 | 大。定位“软件某条指令触发 DUT 某行为”时效率差距明显 |
| **系统模型/外设** | QEMU 自带 virt 平台设备（GIC、UART、PCIe、xhci、virtio 等）成熟；定制 SoC 外设要自己写 QEMU 设备或靠桥 | VDK 参考平台 + 虚拟外设模型库 + DesignWare IP 模型；定制外设也有 Framework/API | 中。QEMU 设备模型数量其实非常多且免费，这是我们的优势之一；但缺少 Synopsys IP 对应模型（USB3/eMMC VIP 等） |
| **多核/一致性/安全** | QEMU 支持多核 SMP、GICv3、TrustZone 等成熟特性，但通过我们这套桥接时未验证多核、cache coherency | 商用方案面向多核 SoC、ACE/CHI 一致性、TrustZone、虚拟化等更完整 | 中-大（如目标 SoC 是多核/缓存一致） |
| **性能** | QEMU TCG 快速；MMIO 走 shm+futex 阻塞，SV 每拍 poll；DMA 走共享内存零拷贝；实测 DMA smoke 2-3 秒仿真完成 | CPU 模型性能接近/高于 TCG 量级；TLM 支持 temporal decoupling/DMI 批量事务，减少同步次数；具体协同仿真吞吐需要实测 | 不确定（需同 benchmark 对比）。功能验证场景下，RTL 仿真本身常是瓶颈；我们共享内存 DMA 路径已避免数据拷贝 |
| **生态/支持/维护** | 自研约 350 行 QEMU patch + 若干 SV/C/Python；可自由改、可调试、无 license 依赖；风险是维护/人员依赖 | 商业文档、参考流程、技术支持、与 VCS/ZeBu/HAPS 产品线配套；风险是 license 成本、版本耦合、绑定厂商 | 各有利弊。自研可控但需要人；商用省心但贵且重 |
| **成本/许可** | 零新增成本（VCS 已有，QEMU/OpenTitan 开源） | Virtualizer + VPM + transactor/VIP 商业 license，通常还需升级 VCS 到兼容版本；部署周期长 | 大（预算/采购流程） |

## 3. 我们方案对当前项目的相对优势

1. **已跑通、可演进**：M0–M5 全部有自动化测试（`make smoke / guest-smoke / irq-smoke / ddr-unit / dma-smoke` 均 PASS），
   且 DMA 的 UVM 路径在 VCS 上刚验证通过。
2. **没有授权瓶颈**：代码全部可控，QEMU 侧只有 ~350 行补丁，容易适配新 DUT/新窗口/新中断。
3. **架构与业界公开方案一致**：LiteX QEMU co-sim、Stony Brook VM-HDL co-sim 等都采用
   “QEMU + 共享内存 + 单拍阻塞桥”的同类结构，方向没错。
4. **QEMU 设备模型库丰富**：virt 机、GICv3、PCIe、xHCI、virtio、eMMC/SD 等都有现成模型，
   bare-metal / Linux 过渡成本低。
5. **数据面设计好**：DMA 直接共享 `/dev/shm/uvm_ram`，不经过 DPI 事务桥，避免了大数据拷贝。

## 4. Virtualizer 路线真正值钱的地方

按优先级：

1. **标准 TLM-2.0 + 商用 transactor/VIP**：接不同总线/子系统时不用重复造桥；
   AXI/AHB/APB/ACE、USB3/eMMC/PCIe VIP 可以直接复用（如果买了对应 VIP）。
2. **验证级 CPU/平台模型**：可配置 cache/TCM/异常/trace、多核、OS awareness，
   更适合驱动验证和问题定位，而不是“只要能跑起软件”。
3. **统一的协同仿真时间/调度框架**：RTL 与虚拟平台之间的时间同步、确定性、
   混合 ZeBu/HAPS 扩展，是自研脚本/定时器方案难以短期补齐的。
4. **调试与验证生态**：软件调试器 + RTL 波形/事务追踪联动，配合 Verdi/VIP，
   减少“软硬件两侧对时间戳”的人力。
5. **厂商支持/流程规范**：适合团队规模化、多项目复用、签核级验证环境。

## 5. 建议的评估/POC 方法（如果真要走 Virtualizer）

不要只做“装起来跑个 hello”，用同一个当前项目做对比才有意义：

| 指标 | 测量方法 |
|---|---|
| 部署成本 | 安装+license 配置+跑通第一个 VDK 的人日 |
| 软硬件联调成本 | 把 OpenTitan DMA / `regbank_dut` 接到 Virtualizer + VCS，对比现有桥的改造工作量 |
| 性能 | 相同 guest DMA 测试：QEMU 侧/虚拟平台侧指令吞吐、MMIO 事务 RPS、DMA 拷贝时间、总 wall time |
| 确定性 | 同测试重复跑 N 次的仿真时间/事务时序是否一致 |
| 调试效率 | 故意注入 DUT 异常，定位到软件触发点的耗时/Verdi 联动体验 |
| 验证完备性 | 复用现有 UVM env 的难度，AXI/USB3 VIP 是否可直接用 |
| 成本 | license 报价（Virtualizer、VPM、transactor/VIP、VCS 升级）与人力节省估算 |

本机当前状态可支撑 POC 的 VCS 侧：VCS O-2018.09-SP2 带 `-sysc` 和 SystemC 2.2/2.3.1 库，
license server 有 `VCSMXRunTime_Net`/`VCSMXiRunTime_Net`/`COSIM-VCS` 等 feature；
但无 Virtualizer/VPM/transactor 安装介质和 license，本机装不了这套商业栈。
另外 Virtualizer 新版本可能要求更新 VCS，需先确认版本矩阵。

## 6. 建议

1. **主线继续现状**：优先补齐与 DUT 验证直接相关的短板（按收益排序）：
   Linux + DTB + 驱动 probe → UVM monitor/scoreboard/SVA/coverage →
   AXI burst/outstanding 支持与 `axi_slave_ddr` 接入真实 DUT M_AXI →
   `-icount`/时间对齐与确定性回归 → USB3/eMMC 器件侧模型或开源 VIP。
2. **触发切换/评估的条件**（任一满足再启动 Virtualizer POC）：
   - 需要验证 CPU 缓存/时序/异常/多核一致性，QEMU 模型不够；
   - 项目必须复用 Synopsys DesignWare VIP（USB3/eMMC/SDIO/PCIe）；
   - 公司已有 Virtualizer/VDK license 或要接 ZeBu/HAPS 混合平台；
   - 需要跨软件/RTL 的商用级联合调试，且团队人力不足以维护自研桥。
3. **保持可迁移性**：我们的 DUT 侧接口都是标准 AXI/TL-UL，验证环境是 VCS/UVM，
   未来若换 Virtualizer，只替换“CPU/虚拟平台 + 桥”一侧，DUT/UVM/guest 资产大部分可复用。
   因此现在不必为 Virtualizer 预埋复杂度。

## 7. 补充路线：AMD/Xilinx QEMU remote-port + SystemC/TLM（libsystemctlm-soc）

详见 `docs/xilinx-cosim-demo-review.md`（含代码级 review 和可复用点）。这里加入三路线评估表：

| 维度 | A. 我们当前：QEMU + 自研 shm/DPI + SV/UVM | B. Xilinx：QEMU remote-port + SystemC/TLM + libsystemctlm-soc | C. Virtualizer + VPM + VCS SystemC/TLM |
|---|---|---|---|
| 进程/连接 | 独立 QEMU + `/dev/shm` 单槽阻塞 + 轮询 | 独立 QEMU + remote-port socket（多通道/ID/posted/能力协商/时间戳/sync） | 虚拟平台 + 商用协同仿真框架 |
| 接口/桥 | 自研 SV 端口（master 单拍，slave memory 雏形） | SystemC/TLM-2.0；已有 TLM↔AXI/AXI-Lite/APB/ACE/CHI 引脚级桥（MIT） | TLM-2.0 + 商用 transactor / VIP |
| bit IO/中断 | 单 `irq_level` + 10µs 采样 | `remote-port wires` 多线、带时间戳、posted updates | 商用 wire/interrupt 框架 |
| 时间/确定性 | 未实现（宿主时钟、无 icount） | `-sync-quantum`/`-icount`/quantumkeeper/sync 包，方案成熟 | 商业时间同步、可接 ZeBu/HAPS |
| 内存/DMA | `/dev/shm` 零拷贝（优势） | TLM memory + RP memory slave（socket，大块较慢） | TLM/DMI + 商用 DDR VIP |
| 协议验证/压力 | 仅 smoke | AXI/ACE/CHI checker、traffic generator、exmon、aligner | 商用 VIP/checker/coverage |
| CPU/软件 | QEMU TCG | QEMU TCG（依赖 Xilinx QEMU fork，本机有 RISC-V virt-cosim） | VPM/VDK 验证级 CPU |
| VCS/UVM 集成 | 原生 SV/UVM（已跑通） | 以 SystemC 为中心；仓库有 `Makefile.vcs`/`zynqmp_vcs_demo` 的 VCS `-sysc` 示例（本机 VCS 2018 SystemC 2.2 兼容性待验证） | VCS/UVM + Verdi 商业联动 |
| 本机状态 | M0–M5 + `dma-smoke` PASS | `.deps` 已有 Xilinx QEMU + SystemC；`build/riscv-cosim` demo 日志 PASS | 未安装、无 license |
| 成本/许可 | 零新增成本，完全可控 | MIT（libsystemctlm-soc）+ GPL QEMU；零新增 license，需集成/维护 | 高额商业 license + 可能升级 VCS |
| 定位 | 产品主线 | **最佳借鉴/组件库**：协议/桥/checker/时间同步；(可选) SystemC 内部实现 | 需要验证级 CPU/VIP/商用支持时的对标 |

**建议**：保持当前 A 为主产品路线，把 B 的 remote-port 协议语义（多通道/ID/posted/byte enable/
timestamp/sync/capabilities）、多线 wire/中断框架、`tlm2axi`/`axi2tlm` 的行为细节、
AXI checker/traffic generator、debugdev 思路融合进我们的 vcore ABI v2；数据面继续用共享内存零拷贝。
不建议直接换成 Xilinx QEMU fork 底座（fork 维护和 SystemC/UVM 集成成本高）。

## 附：本机已核对的事实

- 已安装：`~/eda/synopsys/{scl,vcs,verdi}`，VCS `O-2018.09-SP2`，含 SystemC 2.2/2.3.1 库和 `vcs -sysc`。
- license server（27000）feature 列表有 `VCSMXRunTime_Net`、`VCSMXiRunTime_Net`、`COSIM-VCS` 等，
  没有 Virtualizer/VPM/VDK feature；`~/eda/synopsys` 下无 Virtualizer 安装目录。
- 当前平台测试：`make smoke`、`make guest-smoke`、`make irq-smoke`、`make ddr-unit`、
  `make ddr-share`、`make dma-smoke` 均有通过记录（2026-12-17 `make dma-smoke` 复测 PASS）。
