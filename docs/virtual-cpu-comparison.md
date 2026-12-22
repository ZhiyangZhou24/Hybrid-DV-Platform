# Virtual CPU 协同仿真方案对比

2026-12-20 · qemu-sv vcore ABI v3、Synopsys Virtualizer + VCS、Xilinx systemctlm-cosim-demo

**建议继续以 qemu-sv vcore 作为 IP 和子系统验证主线。** 对于 USB3、eMMC、SDIO 等已有 UVM 环境、需要固件驱动 RTL 和大量 DMA 传输的项目，优先复用现有总线代理、检查器和共享 RAM。单核时间同步和 DMA 地址路由已有原型，下一步是验证 Linux 驱动。若项目需要交付完整虚拟 SoC、复用大量商业模型或统一软硬件调试，再评估 Virtualizer。

三条路线都让软件在虚拟 CPU 上执行，并把选定的设备访问交给外部模型或 RTL。主要差异在于**谁负责事务路由、时间推进和验证观测**。VCS 是 RTL 仿真器，可以参与三条路线。本文将 Synopsys 方案限定为 Virtualizer/VDK 与 VCS 联仿，具体 CPU 模型和集成选件需按产品版本确认。

## 1. 一笔 MMIO 写如何到达 RTL

以 guest 向 DMA 控制寄存器写入 `0x80000100` 为例。下图只比较事务路径，实际地址取决于各平台的地址映射。

```text
qemu-sv vcore
  QEMU → axi-proxy → 共享内存请求环 → DPI-C → UVM AXI driver → RTL
  UVM monitor 和 checker 观察 driver 与 RTL 之间的 AXI 握手

Synopsys Virtualizer + VCS（典型集成）
  虚拟 CPU → 虚拟互联 / TLM → 总线 transactor → VCS 中的 RTL

Xilinx ZynqMP VCS 示例
  QEMU → Remote-Port → Unix socket → SystemC/TLM 互联 → tlm2axi → RTL
```

在 vcore 中，`BridgeTxn` 携带请求序号、地址、数据和发起者属性。SV 桥将请求转换成 `axi_item`，由 driver 驱动 AXI。写响应或读数据通过 `BridgeRsp` 返回，客户端按 `seq` 唤醒对应的请求线程。调试页由桥直接处理，不进入 DUT。详见 [ABI v3](abi-v3.md)、[BridgeClient](../shared/bridge_client.c) 和 [SV 桥](../sim/sv/dpi_bridge.sv)。

## 2. 架构与适用范围

| 维度 | qemu-sv vcore | Synopsys Virtualizer + VCS | Xilinx SystemC/TLM |
|---|---|---|---|
| 主要用途 | 软件驱动 RTL/UVM 验证 | 创建和交付虚拟原型，联合调试软件与硬件 | 连接 QEMU、SystemC 设备和 RTL |
| CPU 与软件 | QEMU TCG，已验证 AArch64 裸机 | 处理器模型及软件栈依 VDK 配置 | QEMU TCG，本地有 RISC-V、ZynqMP 等示例 |
| 事务接口 | 自研 ABI v3、共享内存、futex、DPI-C | 支持 SystemC/TLM-2.0，具体连接方式依集成配置 | Remote-Port、socket、TLM-2.0 |
| RTL 接入 | 直接复用 SV/UVM AXI driver、monitor 和 checker | VCS 侧可配 transactor 和 VIP | TLM 总线桥，复用 UVM 环境需要适配 |
| DMA 访存 | TL-UL 直接访问共享 RAM，另有 SV 单笔反向接口 | 取决于虚拟平台的内存和互联模型 | 本地示例的 SystemC DMA 经 Remote-Port 回访 QEMU |
| 中断 | 信号位图、QEMU 采样、BH、GICv3 | 依虚拟中断控制器及模型连线 | Remote-Port wires，具体连线依示例 |
| 时间关系 | 默认异步，可选单核 quantum 限制两侧时间差 | 依模型精度和联合调度配置 | 有同步协议和 quantum 机制，需确认实际启用情况 |
| 调试 | GDB、事务日志、UVM、波形，跨层关联仍需人工处理 | VDK 软件调试与系统级分析工具 | GDB、SystemC 跟踪、RTL 波形 |
| 选型条件 | 已有 UVM 验证资产，希望自主维护 | 需要商业模型、虚拟平台交付和工具支持 | 已有 SystemC/TLM 模型或需要通用双向互联 |

Synopsys 栏依据[官方 Virtualizer 产品说明](https://www.synopsys.com/verification/virtual-prototyping/virtualizer.html)、[与 VCS 集成的公开说明](https://news.synopsys.com/home?item=123301)及 [VIP 和 transactor 产品资料](https://www.synopsys.com/verification/emulation-prototyping/hav-interface-solutions.html)。本机未实测该商业组合，不能据此承诺具体版本兼容性、授权范围、调度精度或性能。

## 3. 四个影响验证结果的差异

### DMA 数据通路与地址空间

vcore 的 [TL-UL 内存模型](../sim/sv/tlul_mem_shared.sv) 直接读写 QEMU 映射的同一份 guest RAM，省去逐笔跨进程传送数据的开销。Xilinx 的 [RISC-V 示例](../../systemctlm-cosim-demo/riscv_virt_cosim_demo.cc#L136) 将 DMA 发起端接到 Remote-Port，可把访存交回 QEMU 的地址空间处理。

这一区别决定了测试边界。共享 RAM 适合大块拷贝，但不会自动覆盖设备 MMIO、地址重映射或 SMMU 转换。[P0-F](dma-routing.md) 已在同一 TL-UL 端口验证共享 RAM、QEMU RAM、PL011 寄存器和 SV 本地 RAM 的按地址路由。需要地址转换或权限检查的访问应先经过相应模型。两条路径尚无同条件吞吐量对比。

### 时间同步与中断

默认模式下 QEMU 虚拟时间和 RTL 时钟独立推进。MMIO 响应建立了事务先后关系，却无法保证 guest 的 1 ms 对应 RTL 的 1 ms。驱动超时、看门狗和 RTOS tick 都可能受影响。QEMU 在事务后和每 10 µs 虚拟时间采样 IRQ，短脉冲可能在两次采样之间消失。可选的[单核量子同步](quantum-sync.md)限制时钟偏差，[边沿模式](quantum-faults.md)通过事件计数补获脉冲。密集事件可能合并，详见[时间专项验收](quantum-timing.md)。

Xilinx 的 [Remote-Port 同步实现](../../systemctlm-cosim-demo/libsystemctlm-soc/libremote-port/remote-port-tlm.cc#L55) 提供了可借鉴的时间推进机制。[ZynqMP VCS 示例](../../systemctlm-cosim-demo/zynqmp_vcs_demo.cc#L174) 显式设置全局 quantum。本地 RISC-V 示例虽解析了 quantum 参数，但其 Top 未用该值设置全局 quantum，[启动脚本](../../systemctlm-cosim-demo/run-riscv-cosim-demo.sh#L110) 也未显式启用 `-icount`。不能从参数打印或功能通过推断时间偏差已受控。

### SMP 并发与 AXI 在途事务

ABI v3 每个设备槽最多允许 16 笔未完成请求，支持多线程提交和按序号匹配逆序响应。但 [SV 桥的处理循环](../sim/sv/dpi_bridge.sv#L153) 仍逐笔执行 `poll → do_transfer → rsp`。双核并发测试通过只证明客户端和代理能处理重叠请求。要验证 AXI 多 ID 同时在途与乱序完成，还需改造 SV 调度和 driver，并用总线波形验证请求确实重叠。

### CPU 精度与调试

QEMU TCG 适合验证驱动逻辑、异常、中断和访存功能。当前回归无法据此推导真实 CPU 的流水线、缓存失效延迟、总线竞争或芯片性能。商业虚拟 CPU 的精度同样需要按具体模型确认。对 vcore，建议用 `seq` 关联 guest PC、CPU 编号、MMIO、UVM 事务、AXI ID 和波形时间，减少跨进程排障时的手工比对。

## 4. 已验证到什么程度

| 本地记录 | 结果 | 证据边界 |
|---|---|---|
| [VCS O-2018.09-SP2 Full64](../sim/tests/results/vcs-abi-v3-20261220-001632/functional.json) | 22/22 通过，0 超时 | 增量构建，ABI v3 功能回归 |
| [Verilator 5.052 + Accellera UVM](../sim/tests/results/abi-v3-recheck/functional.json) | 22/22 通过，0 超时 | 与 VCS 使用同一份用例清单 |
| [Xilinx RISC-V guest 日志](../../systemctlm-cosim-demo/build/riscv-cosim/run/qemu.log) | `ALL TESTS PASSED` | 使用 SystemC DMA，不能据此判定 ZynqMP VCS 的 RTL 路径已通过 |

vcore 的 22 项包括 L0 桥接与生命周期 7 项、L1 AXI/UVM 6 项、L2 内存 2 项、L3 联仿 7 项。两套仿真器重复验证同一清单。三方尚未使用相同的 CPU 配置、DUT、固件和同步策略做性能对测。

## 5. 建议的开发顺序

以下为开发建议及当前验收进度。

| 优先级 | 工作 | 验收依据 |
|---|---|---|
| P0 | 保留异步模式，增加可配置的时间同步与可靠 IRQ 事件传递 | [单核双平台已验证](quantum-timing.md)，密集边沿会合并 |
| P0 | 增加反向访存和地址路由，打通 Linux、DTB 与驱动 | [反向访存与路由已验证](dma-routing.md)。待 Linux 驱动完成探测、DMA 和中断处理 |
| P1 | 贯通 AXI 多在途事务，支持多窗口和跨层事务追踪 | 波形中可见多 ID 重叠和逆序响应，能从软件访问定位到 RTL 响应 |
| P2 | 按项目需要增加 TLM 适配、自动配置和回放 | 复用现成 TLM 模型，并保留现有 UVM 回归入口 |

若要决定是否引入商业平台，建议选同一份 DMA 固件和 RTL，分别测量 MMIO 往返延迟、DMA 吞吐量、IRQ 唤醒延迟、重复运行偏差和定位一次错误所需的时间，同时记录授权和集成成本。

相关历史分析见 [Virtualizer 对比](approach-vs-virtualizer.md)、[Xilinx 源码评审](xilinx-cosim-demo-review.md)和[引入 Xilinx 设计的影响](xilinx-absorb-impact.md)。旧文档涉及桥接布局和当前测试状态的描述，以 ABI v3 源码和本页链接的回归记录为准。
