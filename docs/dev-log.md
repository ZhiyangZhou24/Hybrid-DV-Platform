# 开发日志（P0/P1）

记录每个里程碑的改动、验证/回归结果与遗留项。时间均为本机时间（2026-12-17）。

## DL-01：ABI v2 + 性能基准基础设施 + 自终止
- ABI v2 header：多 dev 环形事务队列、64-bit addr/len/wstrb/attr/master_id/timestamp、64 路 bit 信号矩阵、时间字段/caps；
- QEMU axi-proxy 改用环 + futex；SV/C API 兼容旧接口；
- 性能基准 runner `sim/perf/run_perf.py`（固定 workload、自终止、唯一 shm/log、rusage、median/IQR/CV/JSON）；
  P1–P4：`perf_bridge`、`perf_rtl`、`perf_mmio`、`perf_dma`，baseline 存 `sim/perf/baselines/`；
- SV debug/finish 页（0xF000）：guest 写 finish → UVM drop objection → simv 自然退出；
- 统一功能 runner `sim/tests/run_tests.py`，失败日志落盘；
- 回归：selftest、smoke/guest/irq/ddr/dma、perf 全部 PASS。

## DL-02：AXI Master burst 通用化 + L1 测试
- `axi_master_agent.sv` + `axi_item.sv`：
  - 单拍 + INCR/FIXED/WRAP burst，每拍数据/wstrb 队列；
  - AW/W/B/AR/R 握手、背压、wlast/rlast 校验、错误响应；
  - 保留原单拍 QEMU MMIO 路径兼容。
- 新增 `tests/axi_master_tb.sv`（带周期 ready 背压的简单 AXI4 slave memory）覆盖单拍/4B lane/INCR/FIXED/WRAP/窄写/越界单拍+跨 4K burst SLVERR；
- `tests/run_tests.py` 新增 `AXI-MASTER-01`；`ddr_tb` 支持 `+DPI_SHM/+DPI_RAM` 隔离；
- 回归：功能 9/9 PASS；perf baseline 重跑无回归。

## DL-03：ABI v2 SV 接入 + 批量信号 API
- `dpi_bridge.sv` 切换到 `dpi_bridge_poll_txn/rsp_txn`，透传 64-bit addr/wstrb/master_id/attr/timestamp；
- QEMU `axi-proxy.c` 计算单拍 AXI `wstrb`；
- C/DPI 新增 `dpi_bridge_set_signal_mask` / `get_signal_mask`；
- 新增 `sv/vcore_signal_if.sv`（64 路 `sv_to_qemu`/`qemu_to_sv`），`dpi_bridge` 支持可选 `signal_loop` 及
  `drive_signals/sample_signals/signal_events` 方法；
- 回归：功能 9/9 PASS；perf baseline 重跑与之前一致（perf_mmio 0.9% CV）。

## DL-04：信号端到端 SV/UVM case（`SIG-IF-01`）
- 新增 `tests/signal_tb.sv` + `tests/signal_mock.c` + `tests/run_signal_test.py`：
  - 绑定 `vcore_signal_if`，验证多路电平（bit 0/63）、1-cycle 短脉冲（bit 7）通过事件计数不丢；
  - 验证 QEMU→SV 方向电平位图与事件计数（bit 5/6/7）；
  - 验证 `sample_signals()` / `signal_events()` API；
- 功能 runner 新增 `SIG-IF-01`；回归结果：
  ```
  ABI-SELFTEST-01 PASS
  ABI-ORDER-01    PASS
  AXI-MASTER-01   PASS
  SIG-IF-01       PASS
  RTL-DDR-01      PASS
  M2-SMOKE-01     PASS
  GUEST-SMOKE-01  PASS
  IRQ-SMOKE-01    PASS
  DDR-SHARE-01    PASS
  DMA-SMOKE-01    PASS
  functional summary: 10/10 PASS
  ```
- 遗留：QEMU 多路 irq 接线/事件 latch 到 GIC 仍需后续；UVM monitor/scoreboard/SVA 未做。

## DL-05：UVM 验证基础设施 + AXI 协议检查器（SVA）+ 4K 拆分
- 新增 `sv/axi_protocol_checker.sv`：
  - SVA：AW/W/AR/B/R valid 等待 ready 期间 payload 稳定性；
  - 过程检查：WLAST/RLAST 与 AxLEN 匹配、INCR/WRAP 不跨 4KB 边界；
  - 正/负向验证：`AXI-MASTER-01`/`AXI-UVM-01` 要求 0 error；`AXI-CHECKER-01` 注入 AW 地址
    在等待期间变化，确认 checker 报错并输出 `AXI_CHECKER_NEGATIVE: PASS`。
- 新增 `sv/axi_monitor.sv`（事务重建 + covergroup 覆盖 write/read、size、burst、len、resp）、
  `sv/axi_scoreboard.sv`（计数 + 错误响应检查）；`tests/axi_uvm_tb.sv` 连接
  driver→slave→monitor→scoreboard，`AXI_UVM-01` PASS（4 笔事务采样、UVM_ERROR=0）。
- `axi_master_driver.do_transfer` 增加 INCR burst 4KB 自动拆分（跨 4K 拆成多个合法 burst，
  合并响应/读数据）；跨 4K SLVERR 用例仍通过且 checker 不报协议违规。
- 抽取 `tests/simple_axi_slave.sv` 供 L1 测试复用。
- 回归（新增 3 个 L1 case）：
  ```
  AXI-MASTER-01 PASS  AXI-UVM-01 PASS  AXI-CHECKER-01 PASS
  + 既有 10 个功能 case 全部 PASS（functional summary: 12/12）
  ```
- 遗留：AXI master 多 outstanding/ID 并发与 reset 中途事务；UVM env 默认挂载 monitor/scoreboard
  仍需性能开关策略；coverage 仅基础采样，未做覆盖率门禁。

## DL-06：AXI Slave 多区域 / 错误注入 / RO 权限
- `axi_slave_ddr.sv` 新增 plusargs 配置：
  - `+DDR_ERR_BASE/SIZE/RESP`：错误注入区域（读写返回配置响应，默认 SLVERR，禁止写 RAM）；
  - `+DDR_RO_BASE/SIZE`：只读区域（写返回 SLVERR 且不修改 RAM，读正常从 RAM 返回）；
  - 保留原有 `DDR_RD_LATENCY/DDR_ID_LAT_STEP`；默认未配置时行为与原来一致（`sim_time` 仍为
    1162000 ps，`perf_rtl` 基线不变）。
- `ddr_tb.sv` 增加 `+DDR_MULTIREGION_TEST` 条件测试：验证错误区域读写响应/不落盘、RO 区域写拒绝/
  读正常；`RTL-DDR-01` 启用这些 plusargs，回归 PASS。
- 性能基线：`perf_rtl` 的固定 workload 与 sim_time 不变（1162000 ps）。
- 回归：`RTL-DDR-01 PASS`；其余功能 case 均在后续统一回归中复查。

## DL-07：ABI 负向/边界 case、配置对象、Backdoor 与全脚本隔离
- 新增 `tests/test_abi_negative.c`（`ABI-NEG-01` L0）：
  - 非法 dev/signal idx 安全拒绝；attach 非法参数；header 损坏后重新 attach 重建；
  - 共享 RAM 越界/未 map 访问安全；`ram_load_file/dump_file` backdoor 读写校验/越界失败；
  - 环满拒绝；header size 校验。
- C/DPI 新增 `dpi_bridge_ram_load_file/dump_file`；SV 侧提供 `load_ram_file/dump_ram_file`。
- 新增 `sv/vcore_config.sv` 配置对象（dev/shm/ram/debug/quiet），`dpi_bridge.sv` 支持通过
  `uvm_config_db` 注入 config（默认从 plusargs 加载），兼容现有测试。
- 所有 smoke/测试脚本独立化：`m2_smoke.py`/`guest_smoke.py`/`irq_smoke.py`/`dma_smoke.py`/
  `ddr_share_test.py` 使用唯一 `/dev/shm`、RAM 文件、临时日志目录，QEMU 通过
  `-global driver=axi-proxy,property=shm-path` 绑定唯一 shm；动态分配 gdb 端口。
  修复了并行/clean 后固定端口或残留 RAM 导致的不稳定。
- 回归：13/13 PASS
  （ABI-SELFTEST/NEG/ORDER、AXI-MASTER/UVM/CHECKER、SIG-IF、RTL-DDR、M2/GUEST/IRQ/
  DDR-SHARE/DMA）。

## DL-08：随机流量/UVM 基础完善 + P0/P1 收尾
- `tests/axi_master_tb.sv` 增加 200 次确定性随机 burst 流量（INCR/FIXED/WRAP，8B 对齐，
  随机 addr/len/id/data/write/read），使用 shadow memory 逐 beat 校验读回与响应；
  `AXI-MASTER-01` 继续 PASS，checker 0 error。
- 全脚本隔离：`m2_smoke.py`/`guest_smoke.py`/`irq_smoke.py`/`dma_smoke.py`/`ddr_share_test.py`
  使用唯一 shm/RAM/日志目录、动态 gdb 端口、QEMU `-global` shm-path；修复固定端口占用
  与 clean 后残留 RAM 导致的失败。
- 配置/backdoor/负向 case（见 DL-07）全部合并进统一 runner：
  `ABI-SELFTEST-01, ABI-NEG-01, ABI-ORDER-01, AXI-MASTER-01, AXI-UVM-01,
   AXI-CHECKER-01, SIG-IF-01, RTL-DDR-01, M2-SMOKE-01, GUEST-SMOKE-01,
   IRQ-SMOKE-01, DDR-SHARE-01, DMA-SMOKE-01`（13/13 PASS）。
- 明确 Backlog（不阻塞 P0/P1 core）：AXI master 多 outstanding/ID 并发与 reset 中途事务、
  QEMU 多路 irq-line/GIC 短脉冲 latch、Linux/DTB/驱动（需内核/rootfs 构建）、单 simv 多实例。

## DL-09：P0/P1 收尾与最终回归/基线
- 修复 perf_rtl runner 隔离（每轮唯一 shm + 1MiB RAM 文件）；perf_dma 允许偶发中断竞态带来的
  1–4 笔额外 CSR 读（固定 DMA 字节数不变），其余固定 txns 校验不变。
- 最终功能回归（clean 重编后，13/13 PASS）：
  ```
  ABI-SELFTEST-01, ABI-NEG-01, ABI-ORDER-01, AXI-MASTER-01, AXI-UVM-01,
  AXI-CHECKER-01, SIG-IF-01, RTL-DDR-01, M2-SMOKE-01, GUEST-SMOKE-01,
  IRQ-SMOKE-01, DDR-SHARE-01, DMA-SMOKE-01  -> 13/13 PASS
  ```
- 最终性能基线（5 runs，已存 `sim/perf/baselines/baseline-2026-12-17-all.json`）：
  | Case | median simv_cpu | CV | 备注 |
  |---|---:|---:|---|
  | perf_bridge | 0.490 s (4.90 µs/txn) | 5.6% | 100k txns |
  | perf_rtl | 0.306 s | 2.2% | sim_time 恒 1162000 ps |
  | perf_mmio | 1.685 s (84.2 µs/txn) | 1.4% | 20001 txns |
  | perf_dma | 0.720 s | 1.8% | 16 KiB DMA |
- 相对上一版同机负载有轻微漂移（perf_bridge 0.44->0.49s、perf_mmio 1.58->1.68s），未发现与
  功能改动相关的异常；后续性能门禁应按同机 A/B 交替对比判断。

### P0/P1 完成状态与明确 Backlog
- P0：性能基准（P1–P4）、自终止、唯一隔离、ABI 单元/顺序/负向、信号多路+短脉冲事件、
  AXI master（burst/4K/背压/错误/随机）、AXI slave（burst/wstrb/ID 乱序/4K/DECERR/多 region/
  错误注入/只读区/延迟）、UVM monitor/scoreboard/基础 coverage、SVA 协议 checker
  正/负向用例 —— 全部完成并有回归。
- P1：ABI v2 SV `poll_txn/rsp_txn` 接入、vcore_signal_if + 批量信号 API、`vcore_config`+
  backdoor load/dump、进程级多实例隔离、AXI 协议 checker/随机流量、顺序性专项 —— 完成。
- Backlog（不阻塞 P0/P1 core，已在 TODO 记录）：
  1. AXI master 多 outstanding/ID 并发、reset 中途事务；
  2. QEMU 多路 irq-line / 短脉冲 latch 到 GIC；
  3. 时间同步 `-icount`/sync-quantum/确定性回归（用户已明确延后）；
  4. Linux/DTB/驱动（需 sw/linux + buildroot 构建）；
  5. 单 simv 多实例（C 静态状态需重构）、配置生成 JSON/YAML/IP-XACT；
  6. UVM coverage 覆盖率门禁、默认挂载 monitor/scoreboard 的性能开关策略。

## DL-10：axi-proxy 多 producer 并发 / 外部 DMA 线程 / SMP 支持（2026-12-18）
- 新增 `shared/bridge_client.{h,c}`：QEMU 侧多 producer client：
  - 本地包列表 + `pthread_mutex` 串行化 `seq` 分配与 `req_push`（保持共享内存 ABI v2 SPSC 环不变）；
  - 有界 in-flight credit（≤16）；满时 producer 在 `credit_cond` 上等待（不再返回 `MEMTX_ERROR`）；
  - 每请求独立 waiter，响应由 dispatcher 线程按 `seq` 匹配并唤醒对应 waiter；
  - dispatcher 用 `rsp_wake` futex + 100ms 超时检查 stop，避免 stop 与 wake 竞争挂起；
  - 支持乱序响应（按 `seq`）、错误响应透传、start/stop/destroy 生命周期。
- QEMU `hw/misc/axi-proxy.c` 改造：
  - 使用 `BridgeClient` 替代原单 vCPU 同步等待逻辑；
  - 等待 SV 响应期间释放 BQL（`bql_unlock`/`bql_lock`），避免慢 SV/RTL 阻塞其他 vCPU/DMA/定时器/MMIO；
  - IRQ 采样改为原子 `irq_level` + `irq_bh`（`qemu_bh_schedule`，在 main-loop/BQL 调用 `qemu_set_irq`），避免多线程直接操作 GIC/irq_last 竞争；
  - 新增 symlink `hw/misc/bridge_abi.h`、`hw/misc/bridge_client.{c,h}`、`include/hw/misc/bridge_client.h`；
    `hw/misc/meson.build` 将 `bridge_client.c` 加入 `CONFIG_AXI_PROXY`。
- 单元测试（先定义 case，再实现）：`docs/axi-proxy-concurrency-tests.md`
  - `sim/tests/test_axi_proxy_mt.c`（链接真实 `shared/bridge_client.c` + `sim/bridge/dpi_bridge.c` mock SV）：
    AC-01 单 producer 基线 → PASS
    AC-02 8 producer × 200 并发（max_in_flight=8）→ PASS
    AC-03 mock SV 暂停 + 24 producer：in_flight=16、无 MEMTX_ERROR、恢复后全成功 → PASS
    AC-04 8 笔批量反序响应按 seq 分发 → PASS
    AC-05 字段/wstrb/size/SLVERR 透传 → PASS
    AC-06 运行中暂停/恢复（slow SV）不丢请求 → PASS
    AC-07 start/stop/destroy 生命周期（含空闲 stop 与重建）→ PASS
  - Makefile 新增 `axi-proxy-mt-test`；`tests/run_tests.py` 新增 `AXI-PROXY-MT-01` 并纳入构建列表。
- 回归：
  - `make axi-proxy-mt-test` → `AXI_PROXY_MT: PASS`（AC-01..AC-07）
  - `make bridge-selftest`、`abi-order-test`、`test_abi_negative` → PASS
  - QEMU 重编（含新 symlink/`bridge_client.c`）成功
  - `make ddr-share` → PASS；`make dma-verilator` → PASS；`make dma-verilator-qemu` → PASS（含 IRQ/BQL 路径）
- 已知边界（Phase 2 后续）：
  - 当前 QEMU 侧只用进程内 mutex 串行化 producer，ABI 仍是 v2 SPSC；
  - 多 QEMU 进程共享同一 shm 仍需 ABI v3（MPSC/req_space/rsp_space/owner）；
  - 外部 DMA 线程若自行调用 QEMU MMIO API，仍需遵守 QEMU 锁/BQL 约定；BQL 在 proxy 等待期已释放，但调用方持锁语义需按 QEMU 设备模型审查。

## DL-11：requester_id / MemTxAttrs 透传与 AXI sideband（2026-12-18）
- `shared/bridge_abi.h`：ABI v2 布局不变，定义 `BRIDGE_ATTR_*` 位域与 `bridge_attr_pack()`；
  新增 `BRIDGE_CAP_MASTER_ATTRS`；`master_id[15:0]=requester_id`，`attr` 打包 secure/space/
  user/memory/debug/pid/address_type/unspecified；`dpi_bridge.c` 广告该 capability。
- QEMU `hw/misc/axi-proxy.c`：`axi_proxy_read/write` 把 `MemTxAttrs` 传入 `axi_proxy_xfer()`，
  填 `BridgeTxn.master_id` 与 `BridgeTxn.attr`。
- SV 侧：
  - `axi_item` 增加 `master_id[31:0]`/`attr[31:0]`/`prot[2:0]`；
  - `dpi_bridge.sv` 透传 master_id/attr，并按 `{instr=0, ~secure, ~user}` 生成 AXI `AxPROT`；
  - `axi_if` 增加 `awprot/arprot`、`awmaster_id/armaster_id`、`awattr/arattr` sideband；
  - `axi_master_agent` 驱动 sideband（burst 拆分子事务继承），`axi_monitor` 捕获；
  - `axi_protocol_checker` 背压稳定性检查扩展到新 sideband。
- 测试：`make axi-proxy-mt-test` AC-05 增加 `bridge_attr_pack()` 校验与
  master_id/attr 经 BridgeClient/SV mock 回环校验；全部 AC-01..AC-07 PASS。
  QEMU 重编成功；`bridge-selftest`/`abi-order`/`abi-negative`/`ddr-share`/
  `dma-verilator`/`dma-verilator-qemu`（清缓存重编 Verilator harness）均 PASS。
- 后续：TZC400/IOMMU 可在 SV 侧使用 master_id + attr/AxPROT；QEMU 外部 DMA 模型需用
  `pci_dma_rw`/`dma_memory_rw`/`address_space_rw` 带 `MemTxAttrs` 显式填写 requester_id。

## DL-12：SV 侧 vcore pattern sync monitor（公司 VCS 同步机制对应实现，2026-12-18）
- 新增 `sim/sv/vcore_sync_monitor.sv`：
  - `vcore_sync_monitor extends uvm_component`，通过 `uvm_analysis_imp #(axi_item,...)`
    接收事务；支持 pattern 队列（`is_write`、`addr_mask/val`、`data_mask/val`、
    `strb_mask/val`、`master_mask/val`、`attr_mask/val`）；
  - 匹配命中后：记录 `match_count`/`matched`、打印 `VCORE_SYNC`、触发 named
    `uvm_event`（`events[name].trigger()`），并调用 `on_match()` 虚函数钩子；
  - API：`add_pattern()`、`get_event()`、`get_match_count()`、`wait_pattern()`、
    `clear_matches()`。
- `sim/sv/dpi_bridge.sv`：新增 `uvm_analysis_port #(axi_item) txn_ap`，在构造 `axi_item`
  之后、`drv.do_transfer()` 之前发布（pre-driver；早于 DUT/总线响应，能看到 requester_id/attr）。
- `sim/sv/uvm_env.sv`：例化 `vcore_sync_monitor sync_mon` 并连接
  `bridge.txn_ap -> sync_mon.txn_imp`，即所有经 QEMU→SV bridge 的事务可被 pattern 匹配；
- `sim/sv/axi_monitor.sv`：单拍写时也填充 `cur_wr.wdata`（便于接 post-bus monitor 的场景）；
- 新增 `sim/tests/vcore_sync_tb.sv` + Makefile 目标 `vcore-sync-test` / `vcore_sync_simv`：
  匹配 write 触发 `uvm_event`、payload 不匹配不触发、同地址 read 不触发；新增 L1 case
  `VCORE-SYNC-01` 到 `tests/run_tests.py`。
- 说明：当前环境无 VCS，UVM 目标未在此环境编译；C/Verilator 回归保持通过，需在有 VCS 环境执行
  `make vcore-sync-test` 和 `python3 tests/run_tests.py` 验证 UVM 语法/行为。

## DL-13：CPU-side vplan-aligned DMA Phase 1（2026-12-18）
- 新增 `docs/dma-vplan-cpu-mapping.md`：官方 `dma_testplan.hjson`/DV test/vseq ↔ CPU guest
  case 映射与 Phase 2 缺口。
- 新增 `sim/guest/dma_vplan_test.c` / `guest/dma_vplan_test.elf`：
  - V1 `dma_memory_smoke`：4B/1B/2B/单 chunk/多 chunk（chunk_done + go 重启）；
  - V2 `dma_generic_smoke`：memory-mode inc/inc、fixed-src、wrap 位；
  - V3 `dma_short_transfer`：1/2/4B 最小及 7/6/12B 传输；
  - V4 `dma_longer_transfer`：16KiB 4B copy + GICv3 IRQ/WFI；
  - V5 `dma_inline_sha2`：SHA-256/384/512 固定向量 + digest + copy 校验；
  - V6 `dma_config_lock`：`CFG_REGWEN` busy 0x9、配置写忽略、完成后 0x6；
  - V7 `dma_abort`：长传输中 `CONTROL.abort` → `STATUS.aborted`；
  - V8 `dma_illegal_range`：RANGE_VALID=0（bit6）/ base>limit（bit5）；
  - V9 `dma_memory_region_lock`：RANGE_REGWEN 0x6→0x9，range 寄存器写忽略（放最后）。
- `run_dma_verilator_qemu.sh` 支持 `GUEST=` 覆盖；新增 Makefile 目标
  `dma-vplan-verilator-qemu`、`dma-vplan-smoke`；`dma_smoke.py` 支持 `DMA_GUEST`/`DMA_SIMV`。
- 实测（无 VCS，真实 QEMU + Verilator harness `Vdma_qemu_tb`）：
  `make dma-verilator-qemu` → PASS；`make dma-vplan-verilator-qemu` → V1..V9 全部 PASS
  （`[guest] DMA PASS`、`DMA VERILATOR QEMU TEST: PASS`）。
- VCS 侧 `make dma-vplan-smoke` 待有 VCS 环境执行；Phase 2（handshake/ctn/sys、TL error/延迟、
  stress/随机、alert/CSR）见映射文档。

## DL-14：2026-12-18 交接包本地导入 + VCS 环境补跑（2026-12-18）
- 导入 2026-12-18 交接包：
  - 更新 `shared/bridge_abi.h`、新增 `shared/bridge_client.{h,c}`；
  - 更新 QEMU 补丁（多 producer/BQL release/IRQ BH/requester_id+MemTxAttrs），clean 重编
    `qemu-system-aarch64` 成功；
  - 覆盖同步 `uvm-qemu-cosim-full/`（DL-10~DL-13 代码/文档/session）；
  - 导入 session `session-2026-12-18.jsonl`（1366 条，id `01a279c6-...`，cwd 改为
    `/home/joey/workspace/uvm`，旧本地分支备份在 `export/session-backup/`）。
- 交接包中“待有 VCS 环境补跑”项全部验证 PASS：
  - `tests/run_tests.py`（clean 重编，含新增 case）→ **15/15 PASS**：
    新增 `AXI-PROXY-MT-01`（AC-01..AC-07）与 `VCORE-SYNC-01` 均通过；
  - `make dma-vplan-smoke`（VCS `simv_dma` + QEMU + `guest/dma_vplan_test.elf`）→
    V1–V9 全部 PASS；
  - `make axi-proxy-mt-test` → `AXI_PROXY_MT: PASS`；
  - QEMU 新补丁编译/回归通过（M2/GUEST/IRQ/DDR-SHARE/DMA-SMOKE 均 PASS）。
- 结论：DL-10~DL-13 的 SV/UVM sideband、`vcore_sync_monitor`、`BridgeClient`/BQL/IRQ BH、
  CPU-side DMA vplan Phase 1 在当前 VCS 环境均可编译且回归通过。

## DL-15：DMA vplan Phase 2 第一增量（TL error / delay / abort-inflight / stress）
- `tlul_mem_shared.sv` 新增可编程故障注入区域：
  - 错误注入区（默认 `0x40a0_0000/4K`，`+TLUL_MEM_ERR_BASE/SIZE`）：读写返回 `d_error=1`
    且不访问 RAM；
  - 延迟响应区（默认 `0x40b0_0000/4K`、20000 cycles，`+TLUL_MEM_DELAY_*`）：accept 请求后
    等待 N cycle 再给 `d_valid`（期间 `a_ready=0` 保持单请求；CSR 路径独立可 abort）；
  - 默认区域选在 guest RAM 高地址，不影响现有 V1–V9/perf DMA 测试。
- `guest/dma_vplan_test.c` 新增：
  - **V10 `dma_memory_tl_error`**：源/目的分别落入错误注入区，检查 `STATUS.error` + `ERR_BUS`；
  - **V11 `dma_abort_inflight_read`**：从延迟区读 → abort → 立即以新源数据重启，检查
    `STATUS.aborted`、重启完成且只有新数据落入目的；
  - **V12 `dma_memory_stress`**：确定性 LFSR 20 组随机 width/total/addr 拷贝 + 数据校验。
- 统一 runner 新增 **DMA-VPLAN-01**（`make dma-vplan-smoke` 纳入构建/回归）。
- 回归（VCS）：`make dma-vplan-smoke` → V1–V12 全部 PASS（`[guest] DMA PASS`，`DMA SMOKE: PASS`）；
  V4/V6/V7/V9 原有地址不受影响。
- 更新 `docs/dma-vplan-cpu-mapping.md`：V10/V11/V12 映射状态；Phase 2 剩余 handshake/ctn/sys/
  alert/RACL/完整 stress/digest/seed 输出等仍为待办。

## DL-16：本地最终回归 / 性能基线（2026-12-18 导入后）
- clean 重编后统一功能回归：**16/16 PASS**（新增 DMA-VPLAN-01；包含 AXI-PROXY-MT-01、
  VCORE-SYNC-01、DMA-VPLAN-01 V1–V12）。
- 性能基准（5 runs，已保存 `sim/perf/baselines/baseline-2026-12-18-all.json`）：
  | Case | median simv_cpu | CV | 对比 12-17 |
  |---|---:|---:|---|
  | perf_bridge | 0.432 s (4.32 µs/txn) | 3.2% | ~持平 |
  | perf_rtl | 0.291 s | 3.5% | ~持平 |
  | perf_mmio | **1.967 s** (98.3 µs/txn) | 2.0% | **+17%**（qemu_cpu 0.63→1.45s；sim_time +39%） |
  | perf_dma | 0.680 s | 2.0% | ~持平 |
- perf_mmio 退化归因于 12-18 引入的 `BridgeClient` 每笔事务 dispatcher/condvar/futex 路径 +
  BQL release/reacquire 开销（单 vCPU 单 producer 也走完整多 producer 路径）；不影响功能正确性，
  已记入 TODO Backlog（单 producer 快路径/性能优化）。其余 case 与功能回归正常。

## DL-16：DUT toggle-rate 采集（2026-12-18）
- `sim/sv/tb_dma_top.sv`：加 `+DUMP_VCD [+VCD_FILE=...]`，仅 dump `dut`
  （`dma_dut_wrapper`：OpenTitan DMA + axi2tlul + tlul_mem_shared）层级；
- `sim/dma_smoke.py`：支持 `DMA_SIMV_ARGS` 透传 simv 运行时参数；
- 新增 `sim/toggle_rate.py`：解析 VCD，统计每 bit 0↔1 翻转次数、`aclk` 上升沿周期数、
  总/data bit toggles、bits/cycle、平均每 bit 活动率、top-N 信号，输出 JSON；
- Makefile 新增 `dma-toggle-rate`（VCS + QEMU + guest/dma_test.elf）：
  `DMA_SIMV_ARGS=+DUMP_VCD ... python3 dma_smoke.py && python3 toggle_rate.py ...`；
- 实测（VCS O-2018.09，DMA 250MHz，dma_test T1–T8）：
  - VCD 约 12MB，`total_vars=2124`，`toggled_vars=1166`；
  - 示例运行：`clock_rising_edges=22195`，`total_bit_toggles=1040740`，
    `data_bit_toggles=811367`；`data_toggle_rate=36.56 bits/cycle`（per-cycle 随 QEMU/SV
    调度略有波动，固定 case 下 data bit toggles 较稳定）；
  - 文档：`docs/toggle-rate.md`。
- 说明：这是 DUT RTL 的动态 toggle rate（不含 QEMU CPU 功能模型）；未启用 VCS
  `-cm tgl` 覆盖率百分比/urg 报告，Verilator 路径暂未加 trace dump。

## DL-17：2026-12-19 独立代码审查（vcore-review-20261219）P1/P2 修复
- QEMU：`axi-proxy.c` 对 `regs` MemoryRegion 启用 `memory_region_enable_lockless_io`
  （允许双 vCPU 并发 MMIO）；IRQ 线默认改到保留 signal 位 `BRIDGE_IRQ_BASE(56)+dev_id`；
  重新生成 `qemu/qemu-uvm-proxy-v10.2.4.patch`（561 行，含全部新增/符号链接文件）并重编 QEMU。
- 共享层：`bridge_client.c` init 用 `dev->req_tail` 初始化 `next_seq`，未知/迟旧/重复响应不扣
  credit，仅匹配 waiter 才归还 in-flight；`bridge_abi.h` 明确 `BRIDGE_GENERIC_SIGNAL_MASK`
  （0..55）与 `BRIDGE_IRQ_MASK`（56..63），`dpi_bridge.c` 的 `set_signal_mask` 用 CAS 合并并保留
  IRQ 位、`set_irq(dev)` 固定写 bit 56+dev、`set_signal` 拒绝写保留位；`ram_dpi.svh` 32-bit
  DPI 原型改为 `int unsigned`。
- SV：`axi_master_agent` AW/W 并行驱动、拆分继承 sideband；monitor/checker 支持 W-before-AW；
  `axi_item::attr_to_prot` 修正为 `{instr=0, ~secure, ~user}` 并定义 unspecified 默认值；
  `axi_slave_ddr` 按 burst 类型判断 4K 越界；`vcore_sync_monitor` 读匹配使用完成阶段
  `rdata_beats`；`axi2tlul_bridge` 增加 `ADDR_LIMIT=512` DECERR 保护；`dpi_bridge.sv` 统一调用
  `attr_to_prot`、signal_loop 仅发布低 56 位。
- 测试/脚本：
  - 四个 guest（main/irq/dma/vplan）先写 finish 再打印 PASS/FAIL；四个 smoke 脚本统一校验
    自然退出 rc=0、唯一 `VCORE_FINISH code=0`、UVM_ERROR/FATAL=0，超时判失败保留日志；
  - `run_tests.py` 修复 TimeoutExpired bytes/str 拼接，新增 `check_dpi_protos.py` 构建后检查
    VCS `vc_hdrs.h` 与 C 头原型一致；
  - 新增 `BRIDGE-RESTART-01`、`AXI-AW-W-01`（W-before-AW + early W）、`QEMU-SMP-OVERLAP-01`
    （真实 2-vCPU 并发/反序回包/双核校验）、`DMA-CSR-GUARD-01`；`RTL-DDR-01` 启用 burst 4K
    读写边界用例；`VCORE-SYNC-01` 增加非零 lane 与读命中；`ABI-SELFTEST-01` 增加 IRQ 合并
    1→3→1 序列检查。
- 验证：`python3 tests/run_tests.py` → **20/20 PASS**；`bridge-selftest` PASS；
  `make dpi-proto-check` PASS（24 declarations）；`review/ddr.sh` 输出符合预期；
  `review/reproduce.sh` 1/2 修复、3 失败、4 无 TypeError；QEMU reverse patch check 通过。
- 逐项映射见 `docs/review-2026-12-19-fixes.md`。未重跑 perf 基准（本次为并发/协议/验证修复，
  不改默认功能路径语义；perf_mmio 单 producer 快路径仍为 Backlog）。

## 2026-12-21 · 目标机第二个参考 DUT

- [DMA + SRAM](dma-sram.md) 首版复用 OpenTitan DMA、AXI 代理和共享 DDR，
  新增 CPU 与 DMA 可见的单端口 SRAM 和独立 guest 构建。
- QEMU + Verilator 5.038 实测 T1–T8、S1–S5 PASS。默认配置 T1–T8、
  DMA_CSR_GUARD、路由 4/4 PASS。日志在交接包 .build/sram-{smoke,baseline}.log。
- 两种配置均有 OpenTitan sha2_ready 的 UNOPTFLAT 告警。未跑 VCS/UVM。
