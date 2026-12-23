# TODO / 优先级（2026-12-17）

## 当前目标（不变量）

1. **快速**：默认路径保持快速；性能 benchmark 默认不启用 `-icount` / 严格时间同步 /
   全量 checker/trace/coverage；性能基准用固定工作量 + 自终止 + 统计化。
2. **行为正确**：每个关键 feature 有独立可回溯 case；边界/负向/错误注入/复位覆盖；
   显式断言（数据/响应/计数/协议），不依赖日志关键字。
3. **顺序正确**：事务 FIFO/seq 匹配、AXI 通道顺序、响应顺序（含多 outstanding/乱序策略）
   作为明确验证项；不依赖时间同步保证顺序。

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

## 当前阶段待办（按优先级）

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
