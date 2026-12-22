# Xilinx systemctlm-cosim-demo / QEMU remote-port 路线 Review

日期：2026-12-17
对象：`https://xilinx-wiki.atlassian.net/wiki/spaces/A/pages/862421112/Co-simulation`
及本地仓库 `/home/joey/workspace/uvm/systemctlm-cosim-demo`（含
`libsystemctlm-soc` submodule）。目标：review 其实现，提炼可借鉴点，并作为第三条路线
纳入我们 vcore 产品的评估列表。

## 0. 结论

**这条路线非常有参考价值，尤其适合借鉴“协议/桥/检查器/时间同步框架”，但不建议整体照搬。**

- 它的核心思想和我们一致：**QEMU 独立进程跑虚拟 CPU，外部仿真器跑 IP/DUT，中间跨进程通信**。
- 它比我们当前原型产品化得多的地方：通用的 **remote-port 事务协议**、多线路 **wire/中断**、
  **双向** memory master/slave 通道、标准 **SystemC/TLM-2.0** 接口、成熟的
  **TLM→AXI/AXI→TLM 等协议桥**、协议 checker、traffic generator、时间同步
  （`-sync-quantum`/`-icount`/quantumkeeper）、IP-XACT 配置生成等。
- 它的短板：依赖 **AMD/Xilinx QEMU fork**（`virt-cosim`/`arm-generic-fdt` + `-machine-path`
  + `-hw-dtb`）、以 **SystemC/TLM** 为中心（不是 VCS 原生 SV/UVM 接口）、CPU 仍是 QEMU TCG
  无验证级缓存/时序模型、socket 传输大数据不如我们的 `/dev/shm` 零拷贝。
- 对本机：`.deps` 里已有 Xilinx QEMU（`virt-cosim` RISC-V）和 SystemC 2.3.4，本地 demo
  `build/riscv-cosim` 的日志显示已跑通（guest `ALL TESTS PASSED` + SystemC `DMA copy PASS`）。
  另外仓库自带 `Makefile.vcs` / `zynqmp_vcs_demo.cc` 展示了 **VCS + SystemC + Verilog**
  的协同仿真流程（`syscan`、`vlogan -sysc`、`vcs -sysc`），但本机 VCS 2018 带的是
  SystemC 2.2 头/库（`include/systemc22`、`etc/systemc`），与示例期望的 `systemc232`
  有版本差异，需适配/验证。

## 1. 它的架构（代码级）

```
QEMU (AMD/Xilinx fork, 独立进程)                 SystemC/TLM-2.0 仿真器 (或 VCS -sysc)
  machine: virt-cosim / arm-generic-fdt           remoteport_tlm (libremote-port, MIT)
  设备: remote-port memory master/slave  ◄────────►  remoteport_tlm_memory_master/slave
  参数: -machine-path / -sync-quantum / -icount     remoteport_tlm_wires (bit/irq)
                                                    iconnect (地址映射/多主多从)
                                                      ├─ debugdev (time/trace/stop)
                                                      ├─ memory (TLM 可配延迟内存)
                                                      ├─ demodma / xilinx-axidma (总线 master)
                                                      ├─ tlm2axi_bridge ─► 引脚级 AXI ─► RTL
                                                      └─ axi2tlm_bridge ◄─ 引脚级 AXI ◄─ RTL
```

关键文件：

| 文件 | 作用 |
|---|---|
| `libsystemctlm-soc/libremote-port/remote-port-proto.h` | remote-port 协议定义：HELLO/CFG/READ/WRITE/INTERRUPT/SYNC/ATS；packet header `cmd/len/id/flags/dev`；总线访问包带 `timestamp/attributes/addr/len/width/stream_width/master_id`、扩展头支持 byte enables；能力协商 `CAP_BUSACCESS_EXT_BYTE_EN`/`CAP_WIRE_POSTED_UPDATES`/`CAP_ATS` |
| `remote-port-sk.c` | Unix socket / TCP（`unix:`/`tcp:`/`tcpd:`）传输，客户端连不上可反向监听 |
| `remote-port-tlm.cc` | TLM 侧适配器 + 时间同步（untimed / loosely-timed，`tlm_quantumkeeper`，sync 命令 timestamp） |
| `remote-port-tlm-memory-master.cc` | QEMU 发起的读写 → TLM `b_transport`（带 genattr：posted/secure/IO_access/master_id/eop；返回 RP_RESP_OK/ADDR_ERROR/BUS_GENERIC_ERROR） |
| `remote-port-tlm-memory-slave.cc` | TLM initiator 读写 → 编码成 RP read/write 发给 QEMU（支持 posted、byte enable、streaming width、64-bit master_id） |
| `remote-port-tlm-wires.cc` | bit 信号/中断：多线路 in/out，`RP_CMD_interrupt`（line/val/timestamp），posted update + 能力协商 |
| `libsystemctlm-soc/soc/interconnect/iconnect.h` | 轻量 TLM 互联：`memmap(addr,size,ADDRMODE_RELATIVE/ABSOLUTE,sk)`、多 initiator/target、DMI 转发 |
| `tlm-bridges/tlm2axi-bridge.h` | TLM → 引脚级 AXI4/AXI3/ACE master 桥：burst、对齐器 `tlm-aligner`、exclusive、ACE snoop、AxUSER/QoS/region、reset/backpressure |
| `tlm-bridges/axi2tlm-bridge.h` | 引脚级 AXI slave → TLM 事务（burst 解析、`genattr` burst_width/master_id、exclusive、DMI 关闭等） |
| `tlm-bridges/tlm2apb-bridge.h`、`tlm2axilite-bridge.h`、`tlm2ace-bridge.h`、`tlm2chi-bridge-*.h`、`tlm2umi-bridge.h` 等 | 其它 AMBA/总线 TLM 桥 |
| `tlm-modules/` | `tlm-aligner.h`（窄/未对齐/跨边界拆分）、`tlm-splitter.h`、`tlm-wrap-expander.h`、`tlm-exmon.h`（exclusive monitor）、`cache-ace.h`、`iconnect-ace.h`、`wire-splitter.h` |
| `checkers/checker-axi.h` / `checker-axilite.h` / `checker-ace.h` / `checker-chi.h`、`tests/test-modules/signals-axi.h`、`trace-axi.h` | 协议 checker / 信号绑定 / AXI trace 辅助 |
| `traffic-generators/` | `tg-tlm.h`、`random-traffic.h`、`data-transfer.h`、配置解析器 |
| `debugdev.cc` / demo `demodma` / `xilinx-axidma.cc` | debug/trace/time/stop 设备、总线 master DMA 示例 |
| `tools/pysimgen`、`packages/ipxact` | 从 IP-XACT 自动生成 SoC top/连接（配置生成思路） |
| `Makefile.vcs`、`zynqmp_vcs_demo.cc`、`sysc_verilog_top.sv` | VCS + SystemC + Verilog 协同仿真示例：`vlogan -sysc -sc_model/-sc_portmap`、`syscan -cflags ...`、`vcs -sysc libsc_hier.so -sysc=show_sc_main -top sc_main ...`；SystemC 侧 `tlm2axi_bridge` 接 Verilog AXI RAM |
| `Makefile`、`versal_demo.cc`、`zynqmp_demo.cc`、`riscv_virt_cosim_demo.cc`、`run-riscv-cosim-demo.sh` | QEMU↔SystemC/Verilog 多种 demo；本地 RISC-V virt-cosim 测试脚本 |

Wiki 页面补充的关键用法：

- QEMU 启动加 `-machine-path <dir>`（socket 目录，必需）、`-sync-quantum <ns>`（TLM 同步量子，必需；
  越小越准越慢，需与对端一致）、可选 `-icount <N>[,sleep=off]`（虚拟指令计数，确定性）。
  推荐经验值：ZynqMP/Versal `sync-quantum=1000000`、`icount=1`；Zynq7000 `sync-quantum=100000`、`icount=7`。
- 使用 **hardware DTB**（`-hw-dtb`/`-dtb ...cosim.dtb`）告诉 QEMU 协同仿真拓扑（不是 Linux guest DTB）；
  对 Zynq/versal 有现成 cosim DTB；也可 PetaLinux 生成/启动。
- 强调 **QEMU 与 RTL/SystemC 仿真器运行在不同进程**，更少侵入、更灵活。

## 2. 可直接借鉴/复用的点（按价值排序）

### 2.1 事务协议/ABI 设计（最值得借鉴）

我们的 `bridge_abi.h` 目前是单槽、单笔阻塞、`req_seq/rsp_seq` + 1-bit `irq_level`，
仅够单 DUT 原型。Remote-port 的协议特性正好是产品 ABI v2 应该具备的：

1. **多设备/多通道复用**：header `dev` 字段把 memory master、memory slave、wire、debug 等
   逻辑通道复用在一条连接上（我们 `BridgeDev dev[8]` 已有雏形但未用起来）。
2. **请求 ID + posted/response 标志**：支持 outstanding、并发、posted write、异步响应。
3. **64-bit 地址/长度 + width/stream_width + master_id + attributes（secure/IO/EOP）**：
   足够承载 AXI/TL-UL/APB 访问属性与窄传输/流式传输。
4. **byte enables**（扩展能力协商）：对应 AXI `wstrb`，我们的 wstrb 支持目前只在 SV DUT 层。
5. **HELLO + capabilities 协商**：版本兼容、可选扩展（byte enable、wire posted、ATS）避免
   ABI 锁死。
6. **UNIX/TCP socket 传输**（或我们可以保留共享内存队列做数据面，见下）：连接建立、断连、
   超时、错误处理都有现成实现。
7. **timestamp + sync 包**：每笔总线访问携带时间戳；显式 sync 包对齐双方时钟；配合
   quantumkeeper 做同步量子。这比我们当前“宿主时间 QEMU_CLOCK_VIRTUAL + 10µs 轮询”严谨得多。

建议：**借鉴 remote-port 的协议字段/状态机，设计我们的 vcore ABI v2**；不一定整体引入
Xilinx QEMU fork。数据面（大块 DMA/共享 RAM）继续用 `/dev/shm` 零拷贝；控制面/事务通道可用
socket（直接复用 `remote-port-proto.[ch]`/`remote-port-sk.c`，MIT 许可）或共享内存环形队列。
这样同时拿到“协议完备性”和“共享内存性能”。

### 2.2 bit 信号 / 中断框架

- `remoteport_tlm_wires` 支持多路 wires in/out、`RP_CMD_interrupt` 带 line/val/timestamp、
  posted updates 能力协商、同步点；还有 `wire-splitter`、`wiredev`/`wire-loopback` 测试组件。
- 对应我们产品需要的 “bit 级信号 IO（中断、复位、GPIO、电平）”：可直接借鉴其
  多线、带时间戳、可 post/ack 的语义；解决当前单 `irq_level` + 采样可能漏短脉冲的问题。
- 还可参考 demo 中 `pl2ps_irq[]`/`ps2pl_irq[]` 的固定信号数组命名/绑定方式，用于我们的
  `signal_if` 接口和配置对象。

### 2.3 双向总线桥与协议 checker

- `tlm2axi_bridge.h`（master 方向）/`axi2tlm_bridge.h`（slave 方向）是成熟的 AXI4/AXI3/ACE
  引脚级↔TLM 实现，包含 burst、aligner、exclusive、AxUSER/QoS/region、backpressure、reset 等
  细节；正好覆盖我们 vcore 需要暴露的 AXI master/slave 两个方向。
- `tlm2apb`/`tlm2axilite`/`tlm2ace`/`tlm2chi`/`tlm2umi` 等给出 AMBA 其他协议扩展模板。
- `checkers/`（AXI/AXI-Lite/ACE/CHI/Wishbone）、`signals-*.h`、`trace-axi.h`、
  `traffic-generators/` 提供协议合规检查、随机压力流量和 trace 参考；这些可以：
  - 直接用于 SystemC/TLM 路线（license MIT）；
  - 或作为我们用 SV 重写 `axi_master_agent`/`axi_slave_ddr` 时的行为规范和测试基准。
- 注意：这些是 **SystemC C++ 类**，不是 SV/UVM 组件。若我们的 vcore 坚持纯 SV/UVM 接口，
  需要移植/重写为 SV bridge；若接受“内部 SystemC/TLM + 外层 SV wrapper”，可直接复用
  （但要评估 VCS SystemC 2018 兼容性与 UVM 集成方式）。

### 2.4 时间同步/确定性方案

- Wiki 明确 `-machine-path` + `-sync-quantum` 必需，`-icount` 可选提升确定性；
  SystemC 侧 `tlm_quantumkeeper` 设定全局 quantum，remote-port sync 包在事务/wire 更新时
  推动时间同步。
- 直接借鉴到我们的 vcore：给 QEMU 加 `-icount` + 同步设备，VCS 侧（DPI/UVM 或 SystemC 层）
  按 quantum 推进/对齐仿真时间；在事务和信号更新上携带虚拟时间戳；提供 deterministic 回归模式。
  这是当前方案相对 Virtualizer 的明显短板之一，且无需 Virtualizer 也能补上。

### 2.5 地址映射/内存/互联/配置生成

- `iconnect` 的 `memmap` + relative/absolute 地址模式、多 initiator/target、DMI 转发，
  可用来指导我们的 vcore 多 region 地址解码与 master/slave 路由；我们的 `BridgeDev dev[8]` +
  QEMU MemoryRegion 可以对齐这种模型。
- `tests/test-modules/memory.cc` 的可配置延迟 TLM memory 与 `tlm-aligner` 可用于行为级
  memory model / 延迟注入；但大规模数据仍建议我们的共享 RAM 零拷贝路径。
- `pysimgen`/IP-XACT（可选）：未来产品若有固定配置 schema（CPU、内存映射、端口、信号、
  中断号），可自动生成 SV top/UVM 配置、QEMU 设备树节点与 guest DTB，减少手写不一致。

### 2.6 Debug/trace 与测试构件

- `debugdev`（读 SystemC 时间、trace、putchar、STOP）+ `trace` 模块：一个极简“软件↔仿真器”
  debug 通道，适合做 smoke test 和回归判定；我们可以给 vcore 加类似的 debug MMIO 设备
  （时间同步/退出码/trace/控制台）。
- `Makefile.vcs` + `zynqmp_vcs_demo.cc` 展示的 VCS SystemC 协同仿真命令流程
  （`syscan`、`vlogan -sysc`、`vcs -sysc ... -top sc_main`）可作为我们评估“SystemC/TLM
  内部实现 + VCS RTL”方案的模板；但本机 VCS 2018 的 SystemC 2.2/TLI 与示例的 2.3.2
  有差异，需先做小规模兼容性验证。

## 3. 局限与风险（不能直接照搬的原因）

1. **依赖 Xilinx QEMU fork**：`virt-cosim`/`arm-generic-fdt`/remote-port 设备/`-hw-dtb` 等
   不在上游 QEMU 中（本机 `../.deps/qemu-install/qemu-system-riscv64` 是 Xilinx 版本；
   我们的主 QEMU 是 vanilla v10.2.4 + 自研 350 行补丁）。整体切到 Xilinx QEMU 会引入更大的
   fork 维护成本与版本滞后；只借协议/设计、在 vanilla QEMU 上实现兼容设备更可控。
2. **以 SystemC/TLM 为中心**：不是 VCS 原生 SV/UVM 接口；如果产品坚持“VCS 里直接例化 UVM
   component + SV virtual interface”，则需要重写/移植桥到 SV，或者做 SystemC↔SV 封装层。
   VCS 2018（SystemC 2.2）与示例 VCS 流程（SystemC 2.3.2）存在兼容性待验证。
3. **大数据传输**：remote-port 走 socket，逐包传输；DMA/大块内存读写不如我们 `/dev/shm/uvm_ram`
   零拷贝高效（建议混合：控制面 RP 风格，数据面共享内存）。
4. **CPU 模型仍是 QEMU TCG**：同样没有 Virtualizer VPM 那种验证级 cache/时序/多核一致性模型；
   对 CPU 精度有要求的场景不解决根本问题。
5. **平台/设备模型倾向 Zynq/Versal**：其 `xilinx-zynqmp.cc` 等为 Xilinx SoC 定制；
   我们目标（OpenTitan DMA / 后续 USB3）需要自己接；不过 TLM 桥/checker 本身是通用的。
6. **License**：`libsystemctlm-soc` 与 demo 文件是 **MIT**（可商用/修改需保留声明）；
   QEMU 仍是 GPLv2，Xilinx QEMU fork 同样有 GPL 合规问题。
7. **Wiki 本身说明**：面向有 SystemC/TLM + RTL 经验的开发者，“provided as-is” 开源参考，
   不是商业支持产品；稳定性/维护需自担。

## 4. 三条路线评估更新

| 维度 | A. 我们当前：QEMU + 自研 shm/DPI + SV/UVM | B. Xilinx：QEMU remote-port + SystemC/TLM + libsystemctlm-soc（+ VCS -sysc 可选） | C. Synopsys Virtualizer + VPM + VCS SystemC/TLM |
|---|---|---|---|
| 进程/连接 | 独立 QEMU + `/dev/shm` 单槽阻塞 + 轮询 | 独立 QEMU + remote-port socket（多通道、ID、posted） | 独立/集成虚拟平台 + TLM/协同仿真框架 |
| 接口层级 | 自研 SV 端口（当前 master 单拍、slave memory 雏形） | SystemC/TLM-2.0 socket；已有 TLM↔AXI/AXI-Lite/APB/ACE/CHI 引脚级桥 | TLM-2.0 + 商业 transactor / VIP |
| 双向总线 | master 需自研通用化；slave 已有 `axi_slave_ddr` 基础 | 两个方向都有现成桥/示例（MIT 可参考/复用） | 商用现成 transactor + VIP 生态 |
| bit IO/中断 | 单 `irq_level` + 10µs 采样 | `remote-port wires` 多线、带时间戳/posted | 商用虚拟平台 wire/interrupt 框架 |
| 时间同步/确定性 | 未实现（宿主时钟、无 icount） | `-sync-quantum`/`-icount`/quantumkeeper/sync 包，成熟方案 | 商业协同仿真时间同步、混合 ZeBu/HAPS |
| 内存/DMA | `/dev/shm` 零拷贝（优势） | TLM memory + RP memory slave（socket，大块较慢） | TLM/DMI + 商用内存/DDR VIP |
| 协议检查/压力测试 | 无（仅 smoke） | AXI/ACE/CHI checker、traffic generator、exmon、aligner | 商用 VIP、checker、coverage、调试 |
| CPU/软件 | QEMU TCG，Linux/bare-metal 可跑 | QEMU TCG（Xilinx fork，RISC-V virt-cosim 等） | VPM/VDK 验证级 CPU（授权） |
| VCS/UVM 集成 | 原生 SV/UVM（已跑通） | 可纯 SystemC（配 Verilator/Accellera）或用 `Makefile.vcs` 的 `-sysc` 接 VCS RTL；UVM 需额外封装 | VCS/UVM + Verdi + 商业调试联动 |
| 本机状态 | M0–M5 + DMA smoke PASS | `.deps` 有 Xilinx QEMU + SystemC；`build/riscv-cosim` demo 日志 PASS；VCS SystemC 2018 版本差异待验证 | 未安装、无 license |
| 成本/许可 | 零新增 license，全可控 | MIT（工具库）+ GPL QEMU；零 license 成本，需自己集成/维护 | 高额商业 license + 可能升级 VCS |
| 最适角色 | 当前主线（自主可控、性能可优化） | **最佳参考/组件库**：借协议、桥、checker、时间同步；或作为 SystemC 内部实现/快速补齐验证基础设施 | 需要验证级 CPU/VIP/商用支持时的对标方案 |

## 5. 建议的融合路线（可落地）

1. **保持 A 作为产品主线**（QEMU 独立进程 + SV/UVM 原生端口 + 共享内存零拷贝），
   但把 B 的以下成果纳入：
   - **ABI v2**：采用 remote-port 风格的 packet/通道/ID/posted/byte-enable/attributes/
     timestamp/capabilities/sync/wire 语义（可直接复用 MIT 的 `remote-port-proto.[ch]`/
     `remote-port-sk.c` 编解码与 socket 层）；
   - **bit IO/中断**：按 `remote-port-tlm-wires` 语义实现多路信号 + 时间戳 + posted/event，
     替代单 `irq_level` 轮询；
   - **时间同步**：引入 `-icount` + sync-quantum 概念与时间戳；在 VCS 侧实现 quantum 对齐；
   - **协议桥/检查器**：参考/移植 `tlm2axi_bridge`/`axi2tlm_bridge` 的 burst/alignment/
     exclusive/backpressure 处理到我们的 SV AXI master/slave；借用其 checker/traffic generator
     设计完善我们的 SVA + UVM scoreboard/coverage；
   - **debug 设备与配置生成**：给 vcore 加 debugdev 风格的时间/trace/退出设备；
     定义 JSON/YAML 配置生成地址映射、UVM 配置与 guest DTB。
2. **可选的 B2 原型（评估用）**：若想快速验证 SystemC/TLM 生态，用已装好的 Xilinx QEMU
   `virt-cosim` + `libsystemctlm-soc`（本机 demo 已 PASS）把一个小 RTL 模组用
   `tlm2axi_bridge` + VCS `-sysc` 接起来，测试 VCS 2018 的 SystemC/TLI 兼容性；如果顺畅，
   可考虑“内部 SystemC/TLM 桥 + 外层 UVM wrapper”的分层实现。
3. **不建议**直接转向 Xilinx QEMU fork 作为产品底座（fork 维护/偏移/DTB 依赖大），
   也不建议仅为了 TLM 桥就整体迁移到 SystemC；优先抽取协议与桥的设计/测试资产到现有架构。

## 6. 下一步验证清单

- [ ] 在本机 VCS O-2018.09 上验证 `syscan/vlogan -sysc/vcs -sysc` 最小 SystemC+Verilog 流程
      （注意 systemc22 vs 示例 systemc232）。
- [ ] 用 remote-port-proto 思路设计 vcore ABI v2（先写 ABI 头 + C/SV loopback 自测）。
- [ ] 以 `tlm2axi_bridge`/`axi2tlm_bridge` + `checker-axi` 为行为基准，补全我们的
      SV AXI master（目前只支持单拍）与 slave（已有 burst 基础）协议检查。
- [ ] 做一次 `-icount`/sync-quantum 小实验：同一 guest 测试重复运行时间/事务序列是否一致。
- [ ] 给 vcore 增加 debugdev 风格 MMIO（读仿真时间、putchar、trace、stop/exit），
      统一回归脚本判定。

## 7. 补充：remote-port 的背压、流控与多 QEMU / QEMU-SystemC-TLM-RTL 机制（2026-12-18）

本节回答“QEMU 发请求快、SV/RTL 消费慢时请求会不会丢”这一类似问题，基于本地代码：
- QEMU 侧：`deps/qemu-xilinx/hw/core/remote-port.c`、`remote-port-memory-master.c`、
  `remote-port-memory-slave.c`
- SystemC 侧：`systemctlm-cosim-demo/libsystemctlm-soc/libremote-port/`
  （`remote-port-tlm.cc`、`remote-port-tlm-memory-master.cc`、
  `remote-port-tlm-memory-slave.cc`、`remote-port-tlm-wires.cc`、`remote-port-proto.h`）

### 7.1 分层总览

```text
QEMU (Xilinx fork)                         SystemC/TLM (或 VCS -sysc)
  remote-port device                         remoteport_tlm
    ├─ memory-master  ─┐                      ├─ memory-master
    ├─ memory-slave     │  Unix/TCP socket     ├─ memory-slave
    ├─ gpio/wires       │◄════════════════════►│ ├─ wires
    ├─ pci-device/...   │  RP packet stream    ├─ pci-ep
    └─ stream/net       ┘                      └─ iconnect / AXI bridges
                                                      │
                                              tlm2axi / axi2tlm
                                                      │
                                                  RTL (Verilator / VCS)
```

- 传输：可靠 Unix/TCP `SOCK_STREAM`，包格式 `rp_pkt_hdr { cmd, len, id, flags, dev }` + payload；
- 命令：`HELLO`/`CFG`、`read/write`、`interrupt`、`sync`、`ats_*`；
- 多设备复用：packet header 的 `dev` 字段；QEMU `REMOTE_PORT_MAX_DEVS=1024`，
  SystemC `RP_MAX_DEVS=512`；
- 多 outstanding：packet header 的 `id` + 每设备 response slot。

### 7.2 慢消费者/背压：普通请求不会静默丢，但会阻塞或触达硬上限

#### (1) 传输层：可靠字节流 + 阻塞写

- QEMU `rp_write()` 使用 `qemu_chr_fe_write_all()`，并用 `write_mutex` 串行化；
- SystemC `remoteport_tlm::rp_write()` 使用 `rp_safe_write()`；
- 下游消费慢 → socket 发送缓冲区满 → `write()` 阻塞，不会静默丢包；
- 连接断开/写失败会 `rp_fatal_error()` 或打印错误退出，而不是假装成功。

#### (2) QEMU 内部接收队列：满时阻塞协议线程

`hw/core/remote-port.c`：

```c
#define RX_QUEUE_SIZE 1024
/* rx_queue.pkt[1024] / inuse[1024] / QemuSemaphore sem */
```

独立线程 `rp_protocol_thread()` 持续从 socket 读包；收到 read/write/interrupt 等请求后，
通过 `rp_pt_handover_pkt()` 交给 vCPU/IO 线程处理。队列满时：

```c
do {
    full = s->rx_queue.inuse[s->rx_queue.wpos];
    if (full) {
        if (qemu_sem_timedwait(&s->rx_queue.sem, 2 * 1000) != 0)
            qemu_log("Deadlock?\n");
    }
} while (full);
```

- 2 秒超时只打日志，然后继续等待；
- 不覆盖、不丢弃该包；
- reader 线程停止读 socket → socket 缓冲区填满 → 对端 SystemC `rp_write()` 阻塞 → 背压传回
  SystemC/TLM/RTL。

#### (3) 每设备 response slot 上限：超出直接 fatal/assert

QEMU `include/hw/remote-port.h`：

```c
#define RP_MAX_OUTSTANDING_TRANSACTIONS 32
struct {
    RemotePortRespSlot rsp_queue[32];
} dev_state[REMOTE_PORT_MAX_DEVS];
```

`rp_dev_wait_resp()` 找不到空槽时：

```c
error_report("Number of outstanding transactions exceeded! %d", 32);
rp_fatal_error(s, "Internal error");
```

SystemC `remote-port-tlm.h`：

```c
#define RP_MAX_OUTSTANDING_TRANSACTIONS 256
```

`remoteport_tlm_dev::response_wait()` 找不到空槽时打印
`"Outstanding transactions overrun!"` 并 `assert`。

因此：

- remote-port 协议支持按 `id` 的多 outstanding；QEMU 每设备 32 槽、SystemC 每设备 256 槽；
- 超限不是优雅背压，而是 **QEMU `rp_fatal_error` 退出 / SystemC `assert`**；
- 这是硬上限，不是 credit 流控。

但 QEMU memory-master 的普通访问路径是同步等待的：

```c
rp_write(rp, ...);
rsp_slot = rp_dev_wait_resp(rp, in.dev, in.id);
```

每次 CPU/DMA 访问发完请求就等响应，因此实际通常不会同时用满 32 个槽；只有多个并发
initiator/异步请求/外设（如 SERBS）才可能碰到。

#### (4) 请求/响应顺序

- 请求/响应靠 `id` 匹配；QEMU 按设备查 `rsp_queue`，SystemC 按 `id` 查 `resp[]`；
- QEMU memory-master 目前仍按序等待，代码有
  `/* We dont support out of order answers yet. */ assert(rsp->pkt->hdr.id == in.id);`；
- QEMU 在访问结束后调用 `rp_process(rp)` 排空待处理队列，避免 wire 中断更新与读响应乱序
  （尤其 read-to-clear 寄存器），代价是“大锤式”drain 队列。

#### (5) SystemC 侧：`b_transport()` 同步执行，天然阻塞

`remoteport_tlm::rp_process()` 收到 QEMU 的 read/write 包后调用
`dev->cmd_read()` / `dev->cmd_write()`：

- `remoteport_tlm_memory_master` 直接调用 TLM socket 的 `sk->b_transport(tr, delay)`；
- TLM target / `tlm2axi_bridge` 接慢 RTL 时，`b_transport()` 内部 `wait()` 等 AXI ready/valid，
  推进 SystemC 时间；
- 在此期间 `rp_process()` 这个 SC_THREAD 不读下一个 QEMU 包；QEMU 在等 response，或 socket
  被填满后写阻塞；
- 所以 RTL/TLM 慢会自然反压到 QEMU，不丢请求。

SystemC 作为 initiator 访问 QEMU memory-slave 时：
`remoteport_tlm_memory_slave::b_transport()` 先 `rp_write()` 发请求，再
`response_wait(in.id)`（内部 `wait(resp[ri].ev)`）等 QEMU 响应；多个 SystemC 线程可并发使用
256 个 response 槽，QEMU 慢时 socket 写同样会反压阻塞。

#### (6) posted 语义：显式允许不回复/丢响应

`remote-port-proto.h` 对 `RP_PKT_FLAGS_posted` 的说明：

> When set this means that the receiver is not required to respond to the message.
> Since it's just a hint, the sender must be prepared to drop responses.

代码行为：

- SystemC `cmd_write_null()`：posted 时不写响应；非 posted 才写 response；
- QEMU `rp_pt_process_pkt()`：收到 posted 响应打印 `"Drop response for posted packets"` 并丢弃；
- wire/interrupt 早期默认 posted，后来引入 `CAP_WIRE_POSTED_UPDATES` 能力协商修正语义。

这是协议明确选择的 fire-and-forget 语义，不是普通请求/响应路径的静默丢包。

#### (7) 超时

普通 QEMU memory-master 路径没有超时，`rp_dev_wait_resp()` 会一直等；Xilinx 某些设备
（如 SERBS）使用 `rp_dev_timed_wait_resp(..., timems)`，超时返回 `MEMTX_ERROR` 并记录超时
错误状态。这是特定外设容错，不是通用流控。

#### (8) 背压/丢失行为汇总

| 场景 | remote-port 行为 | 是否静默丢 |
|---|---|---|
| socket 写满 / 对端慢 | `write()` 阻塞，socket 缓冲反压；QEMU `rx_queue` 满则协议线程阻塞等待（2s 打日志后继续等） | 否 |
| QEMU 内部 `rx_queue` 满 | reader 线程阻塞，停止读 socket，反向阻塞对端写 | 否 |
| 每设备 outstanding 超 32/256 | QEMU `rp_fatal_error` / SystemC `assert` | 否，但进程失败 |
| posted 写/信号 | 接收方无需回复；发送方需准备丢弃 posted response | 按协议语义允许 |
| 连接断开/写失败 | `rp_fatal_error` 或错误退出 | 不静默，直接失败 |
| 普通 memory-master 慢响应 | QEMU `rp_dev_wait_resp` 阻塞，vCPU 等待 | 否 |
| 超时设备（SERBS timed wait） | 返回 `MEMTX_ERROR`，记录 timeout error | 不静默，错误返回 |

### 7.3 多 QEMU 进程协同

remote-port 本身是**点对点协议**：一个 `RemotePort` 实例/QEMU 进程通过一条 socket 连接
一个 SystemC `remoteport_tlm` 适配器。多 QEMU 不是“单 socket 多路复用”，而是：

1. **每个 QEMU 进程有独立 remote-port 连接**：
   - QEMU 未显式指定 chardev 时，由 `-machine-path <dir>` 自动生成
     `unix:<dir>/qemu-rport-<prefix>[,wait,server]`；
   - 例：ZynqMP demo 的 `SOCK=$RUN_DIR/qemu-rport-_amba@0_cosim@0`；
   - 一个 QEMU 进程内也可有多个 remote-port adaptor（多 socket），由
     `chardesc`/`chrdev-id`/machine-path 自动命名控制。
2. **SystemC 侧用多个 `remoteport_tlm` 适配器汇聚**：
   - 每个 adaptor 连接一个 QEMU socket（`xilinx_zynqmp`/`amd_versal2` 等都是
     `remoteport_tlm` 的子类）；
   - 各 adaptor 的 TLM socket 接入同一个 `iconnect<NR_MASTERS, NR_DEVICES>`/系统总线，
     由 SystemC 侧做地址译码、多 initiator 仲裁、memory/wire/irq 路由；
   - 因此多个 QEMU 进程可以视为多个独立 CPU/子系统 peer，在 SystemC 侧组成一个 SoC。
3. **单连接内多逻辑设备**：packet header 的 `dev` 字段复用；例如 ZynqMP 在一个连接内
   注册 `dev 0..20`+（AXI HPC/HP/LPD/ACP/ACE、wires、GPIO/EMIO、MIO、用户 master/slave 等），
   QEMU 侧通过 hardware DTB 的 `remote-ports` 属性映射到对应 device id。
4. **时间同步**：每个 QEMU↔SystemC adaptor 独立做 `HELLO`/`SYNC`；QEMU 用
   `-machine-path -sync-quantum <ns> [-icount N]`，SystemC 顶层用 `tlm_quantumkeeper` 控制
   全局 quantum；多个 QEMU 共享 SystemC 顶层时间基准，但没有跨连接的全局事务排序器/锁。
5. **约束**：多 QEMU 进程应使用独立 `-machine-path` 或独立 socket/chardev，避免同名 socket
   冲突；跨 QEMU 的访问顺序/一致性由 SystemC 互连与时间同步语义决定；每个连接仍有各自的
   `rx_queue`/response 槽上限和阻塞行为。

常见官方 demo 是单 QEMU + 多逻辑设备；同一套 `remoteport_tlm` + `iconnect` 架构可以扩展为
多 QEMU 适配器汇聚，只需为每个 QEMU 建立独立连接并接入互连。

### 7.4 QEMU ↔ SystemC/TLM ↔ RTL 协同仿真链路

```text
QEMU remote-port
      │ Unix/TCP socket + RP packet
      ▼
SystemC/TLM remoteport_tlm
      │ TLM-2.0 socket
      ▼
iconnect / tlm-modules（aligner/splitter/checker）
      ▼
tlm2axi_bridge / axi2tlm_bridge / tlm2apb / ...
      │ 引脚级 AXI/APB 信号
      ▼
RTL（Verilator / Accellera SystemC，或 VCS -sysc）
```

- **QEMU → RTL**：QEMU memory-master 请求 → SystemC `remoteport_tlm_memory_master` →
  `b_transport()` → `iconnect` → `tlm2axi_bridge` → 按引脚时序驱动 AXI AW/W/B/AR/R，
  `ready=0` 时等待 → 完成后写回 RP response → QEMU `rp_dev_wait_resp()` 唤醒；
- **RTL → QEMU/SystemC**：RTL AXI master → `axi2tlm_bridge` → TLM transaction →
  `remoteport_tlm_memory_slave::b_transport()` → `RP_CMD_read/write` → QEMU
  `remote-port-memory-slave` 访问 QEMU AddressSpace 并回响应 → SystemC `response_wait()`；
- **VCS `-sysc`**：`Makefile.vcs`/`zynqmp_vcs_demo.cc`/`sysc_verilog_top.sv` 展示
  `syscan` 编译 SystemC 模型、`vlogan -sysc`、`vcs -sysc` 绑定引脚级 AXI RTL；
  `tlm2axi_bridge` 的 ready/valid 等待与 `b_transport` 阻塞会把慢 RTL 背压传回 remote-port；
- **时间同步**：`RP_CMD_sync` 包 + QEMU `-sync-quantum`/`-icount` + SystemC `tlm_quantumkeeper`；
  `remoteport_tlm_sync_loosely_timed` 在 `pre/post_memory_master_cmd`、`pre_wire_cmd` 等节点
  做本地 sync，慢 RTL 会通过 quantum/sync 拖住 QEMU 时间推进（或降低整体吞吐）。

### 7.5 与当前 shm + DPI 实现的对比及改进建议

| 维度 | 我们当前实现（ABI v2 + DPI pull） | Xilinx remote-port |
|---|---|---|
| 传输 | `/dev/shm/uvm_bridge` 共享内存环 + futex | Unix/TCP 可靠流 + 阻塞写 |
| 请求队列满 | `bridge_dev_req_push` 返回 -1 → QEMU `MEMTX_ERROR`（guest external abort） | QEMU `rx_queue[1024]` 满 → reader 线程阻塞等待；socket 反压上游 |
| 响应队列满 | `dpi_bridge_rsp_txn` 打印错误并**丢弃响应**（当前单 outstanding 不会触发） | 每设备 response slot 32（QEMU）/256（SystemC），满则 fatal/assert，不静默丢 |
| 在途请求 | 当前 QEMU vCPU 同步阻塞，最多 1 笔 | 协议支持多 ID/outstanding；QEMU memory-master 实际按序等待；每设备槽位上限 |
| 慢 SV/RTL | QEMU vCPU 阻塞等响应；SV `poll_loop` 逐笔阻塞处理 | QEMU `rp_dev_wait_resp` 阻塞；SystemC `b_transport` 同步等待 + socket 反压 |
| posted | ABI 有 `posted` 标志但未启用 | `RP_PKT_FLAGS_posted` 显式 fire-and-forget，允许不回复/丢响应 |
| 多设备/多 QEMU | `BridgeDev dev[8]` 预留，单 QEMU | 单连接 `dev` 复用多逻辑设备；多 QEMU 多 socket/adaptor + SystemC `iconnect` 汇聚 |
| 时间同步 | 预留字段，默认不做 | `RP_CMD_sync` + `-sync-quantum` + `-icount` + quantumkeeper |
| 超时 | 无，SV 卡死则 guest 永久阻塞 | 普通路径无超时；SERBS 等特定设备 timed wait 返回 `MEMTX_ERROR` |
| 大数据/DMA | `/dev/shm/uvm_ram` 零拷贝 | RP memory 走 socket 逐包，大块效率不如共享内存 |
| RTL 接口 | SV/UVM 原生，DPI 直连 | SystemC/TLM + `tlm2axi`/`axi2tlm` 桥，支持 VCS `-sysc` |

对当前平台的具体启示：

1. **补齐双向背压**：`req_q` 满时增加 `req_space` futex 等待（或带超时），而不是直接
   `MEMTX_ERROR`；`rsp_q` 满时增加 `rsp_space`/credit 等待或 fatal，禁止静默丢响应。
2. **增加每设备 outstanding 上限/credit**：借鉴 32/256 槽语义，用显式 credit 保证
   `在途请求数 ≤ min(req_q/rsp_q 深度)`；超限时明确失败或阻塞，而不是覆盖/丢弃。
3. **明确 posted 语义**：如未来启用 `BRIDGE_TXN_F_POSTED`，必须在 ABI 能力位和上层文档中
   显式声明“不保证响应”；普通 MMIO 保持严格 request/response 配对。
4. **多 producer/多 QEMU 模型**：每个实例使用独立 shm/dev 槽或独立连接，中心侧用类似
   `iconnect` 的互连汇聚；不要把多个 producer 塞进同一个 SPSC 环。
5. **时间同步可参考 `RP_CMD_sync` + quantum**：虽然已延后，但设计 ABI/回归时可预留
   `sync` 包/断言语义，避免未来改数据结构。
6. **数据面继续用共享内存**：remote-port 的 socket 流背压语义值得借鉴，但 DMA 大数据仍应
   保持 `/dev/shm/uvm_ram` 零拷贝；控制面/信号面补上 remote-port 式的可靠流控和上限管理即可。
