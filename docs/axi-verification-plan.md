# HDVP-AXI Sprint 2 验证计划与回归矩阵（AXI2-xxx）

日期：2026-12-24 · 工具：Verilator 5.038（Sprint 2 默认）、真实 VCS O-2018.09-SP2 + UVM（CORE-04 真实验收，2026-12-24），真实 QEMU v10.2.4（含更新后的 `patches/qemu.patch`），Python 3.10，AArch64 clang/ld.lld。所有测试使用唯一临时 shm/RAM/日志，只清理自身子进程；不得全局 pkill/killall/清共享内存。

## A. Interface / Elaboration

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| AXI2-IF-001 | 默认参数 32/64/4、32-bit/64-bit 地址、8-bit ID | `make axi-interface-check` / `axi_interface_tb.sv` | PASS |
| AXI2-IF-002 | 非法 ADDR_WIDTH=24 / DATA_WIDTH=32 / ID_WIDTH=9 明确 `$fatal` 拒绝 | 同上 | PASS |
| AXI2-IF-003 | 旧非 UVM Verilator DMA harness 在参数化默认 `axi_if` 下编译兼容 | 同上 + `dma-guard-verilator-qemu` | PASS |
| AXI2-IF-004 | 旧 UVM Agent 编译兼容性 | VCS/UVM 环境（`HDVP-VCS-REGRESSION-GUIDE.md`） | 未纳入本次 CORE-04 验收（VCS 环境已可用；本次仅完成 CORE-04 VCS-01..09） |

## B. AXI Master（AXI-04）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| AXI2-MST-001 | single 8B write/read | `make axi-master-test`（`axi2_master_tb.sv`） | PASS |
| AXI2-MST-002 | 1/2/4/8 narrow 所有 byte lane 数据/WSTRB/读回右对齐 | 同上 | PASS |
| AXI2-MST-003 | AWREADY/WREADY/BVALID/ARREADY/RVALID 独立延迟与 VALID payload 稳定 | 同上 | PASS |
| AXI2-MST-004 | SLVERR/DECERR 透传；BID/RLAST mismatch → SLVERR + protocol_error | 同上 | PASS |
| AXI2-MST-005 | 32-bit 高地址拒绝无 AXI 握手；64-bit 4GiB 上下边界与 addr+size 溢出 | 同上 | PASS |
| AXI2-MST-006 | reset in flight 清 VALID/READY，后续事务恢复 | 同上 | PASS |
| AXI2-MST-007 | 桥接 DPI forward 读写、lane4、桥接 SLVERR、高地址 DECERR、debug finish、offset/base 地址模式 | `sim/run_axi_master_bridge_verilator.sh` + `axi_master_peer.c` | PASS |
| AXI2-MST-008 | Bridge wrapper reset 基础 8 场景：出队未发出 cancel(DECERR)、仅 AW/仅 W/AW+W 等 B/AR 等 R abort(SLVERR+fault)、Q_REPLY 响应已完成未回传 completed(实际响应)、迟到响应 idle 丢弃、新会话恢复无重放/重复/超时 | `sim/run_axi_master_reset_verilator.sh` + `axi_master_reset_peer.c`/`axi_master_reset_tb.sv` | PASS |
| AXI2-MST-009 | **S2-R2-01**：R/B 握手同 posedge 捕获真实响应，握手后第一个下降沿复位仍恰好返回一次实际响应（读数据 `0x55667788` 正确、写 OKAY、`reset_complete_count=1`、无 cancel/fault）；保留 Q_REPLY 场景 6 | 同上场景 6/9/10 | PASS |
| AXI2-MST-010 | **S2-R2-02**：同 `master_id` 连续两读/两写跨复位，旧 R/B 延迟到第二笔等待响应时到达；stale-set 旧响应被 active 丢弃，新请求探测空闲 ID，第二笔 seq 仅收到自己的数据/OKAY，无重复/额外响应；`master_id` sideband 保持相同 | 同上场景 11/12 | PASS |
| AXI2-MST-011 | **S2-R3-01**：跨 `master_id` 连续两读/两写（旧 master_id=5/旧 ID=5 stale，新 master_id=4 使用 ID=4 而不发生 XOR 碰撞），旧 R/B 延迟到新请求等待响应时到达并被丢弃，第二笔 seq 仅收到自己的结果 | 同上场景 13/14 | PASS |
| AXI2-MST-012 | **S2-R3-01**：连续 abort 累积 stale ID（场景 15：ID 5/6 -> 新请求探测 7，两旧 R 排空）；`ID_WIDTH=1` 读/写 ID 耗尽（场景 16/17）：全部 ID busy 时本地 SLVERR、无 AXI 握手、不重用 stale ID，排空旧 R/B 后释放/回绕复用 ID 并恢复 | 同上场景 15/16/17（16/17 使用 `-GIDW=1` 构建） | PASS |

## C. AXI Slave（AXI-05）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| AXI2-SLV-001 | AW before W / W before AW / AW+W same cycle | `make axi-slave-test`（`axi_slave_tb.sv`） | PASS |
| AXI2-SLV-002 | BREADY 延迟、RREADY 延迟下 B/R payload 稳定 | 同上 | PASS |
| AXI2-SLV-003 | 读写同时请求 / AW+W+AR 同拍多 VALID；轮询仲裁；两请求均完成 | 同上 | PASS |
| AXI2-SLV-004 | Narrow read/write、合法 full WSTRB、零 WSTRB 无副作用、稀疏/越位 WSTRB SLVERR 无副作用 | 同上 | PASS |
| AXI2-SLV-005 | 不支持写 Burst 吸收全部 W 拍后单 B SLVERR；不支持读 Burst 返回 len+1 拍 RLAST SLVERR | 同上 | PASS |
| AXI2-SLV-006 | WLAST 错误、非法 AxSIZE、非对齐、4K 边界、RAM 越界、backend SLVERR/FAULT、reset in-flight、错误恢复 | 同上 | PASS |
| AXI2-SLV-007 | 读写 AxBURST/AxLEN 组合矩阵：单拍 FIXED/INCR 合法；单拍 WRAP(10)/reserved(11) 返回 SLVERR 无 backend/无副作用；多拍各 burst 有界排空/错误拍+RLAST；背压与非法后恢复 | 同上 | PASS |

## D. QEMU Transaction Backend（AXI-07 / AXI-08）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| AXI2-BE-001 | 真实 QEMU paused RAM read/write、lane4、8B 边界、越界/proxy/GIC/PCIe 拒绝与恢复 | `make axi-backend-test`（`axi_backend_qemu_tb.sv`） | PASS |
| AXI2-BE-002 | MMIO 默认关闭；SV opt-in 但 QEMU `reverse-mmio=off` 被 QEMU 拒绝；QEMU+SV opt-in UARTIBRD 读写；非白名单/错宽度/其他 PL011 DECERR | 同上（3 种启动组合） | PASS |
| AXI2-BE-003 | wrong-seq → DPI fault → backend/slave sticky fault，无正常 B/R | `sim/run_axi_backend_fault_verilator.sh` + `axi_backend_peer.c` | PASS |
| AXI2-BE-004 | timeout/abort：无响应 + `timeout_cycles` → `abort(seq)` + fault | 同上 | PASS |
| AXI2-BE-005 | Busy/Pending、late response、session fault、wrong-seq 基础 DPI 契约 | `make reverse-transport`、`make reverse-async`、`test_reverse_async.c`、`test_reverse_transport.c` | PASS |
| AXI2-BE-006 | Python/C/SV/QEMU 策略向量一致（72 RAM + 15 MMIO） | `make policy-consistency`、`make platform-check` | PASS |

## E. 双向并发 AXI2-BIDIR-001

入口：`make axi-bidir-test`（`sim/run_axi_bidir_verilator.sh`，真实 QEMU 裸机 guest `sim/guest/axi_bidir.c` + test-only DUT `axi_bidir_dut.sv` + `qemu_axi_master`/`qemu_axi_slave`/`axi_qemu_backend`）。

证明链（均为真实五通道 AXI 握手，非直接 DPI poll 代替 DUT AXI Master）：

1. Guest CPU 写 8B descriptor `0x123456789abcdef0` 到 Guest RAM `0x40000000`。
2. CPU 经 M_AXI 写 DUT START（AW/W 握手；DUT 暂不产生 BVALID）。
3. DUT 自身 AXI Master 发 S_AXI AR 读 descriptor（`ARADDR=0x40000000`）。
4. `qemu_axi_slave` 缓存并提交 `axi_qemu_backend` → 非阻塞 Reverse DPI → QEMU RAM。
5. QEMU 返回数据，`qemu_axi_slave` 驱动 S_AXI R；DUT 接收 R 并捕获 descriptor。
6. DUT 计算 `result=desc[31:0]^desc[63:32]=0x88888888`，然后驱动原 START 的 M_AXI B。
7. Guest 读 DUT result CSR（第二笔 M_AXI AR/R）并校验 `0x88888888`，打印 `GUEST_AXI2_BIDIR_PASS`，写 debug finish。
8. TB 断言并打印：forward AW/W/B 各 1、reverse AR/R 各 1、result R 1；`r_ar_cycle > fwd_aw/w_cycle`、`r_r_cycle < fwd_b_cycle`、`fwd_ar_result > fwd_b`；reverse R 数据等于 descriptor；forward B/R resp OKAY；backend 请求数=1；IRQ monitor 观察到上升/下降沿（并调用 `dpi_bridge_set_irq`）；cycles 持续增长；无 fault、无重复/丢失。结果：`AXI2_BIDIR_001: PASS`。

## F. Random / Stress

入口：`make axi-random-test`（`sim/tests/axi_random_tb.sv`，默认 3 seeds：`1`, `305419896`, `123456789`，每 seed 250 事务 + 128×8B final sweep）。

每次随机化：地址、1/2/4/8 宽度、合法 WSTRB（full lane 或 zero）、AW/W 顺序（AW 先/W 先/同拍）、B/R backpressure 延迟、mock backend 响应延迟、随机 SLVERR 注入、随机事务边界复位插入。独立 byte-level 参考模型校验每次读与最终 1KiB sweep；日志输出 seed、实际 writes/reads、injected_errors、resets。结果：3/3 PASS（每次 resets=3、sweep=128）。

## G. 回归入口与 VCS 说明

```bash
source ./env.sh
make axi-interface-check
make axi-master-test
make axi-slave-test
make axi-backend-test
make axi-bidir-test
make axi-random-test
make axi-sprint2-check        # 以上 6 项
```

保留并回归：`make check`、`make platform-check`、`make policy-consistency`、`make incremental-deps-test`、`make l0`、`make reverse-transport`、`make reverse-async`、`make reverse-async-qemu`、`make reverse-async-negatives`、DDR-share、DMA Guard/T1–T8/V1–V12/route/SRAM、Linux 默认 dmatest、脚本安全/历史回归详见根交付 `HDVP-AXI-SPRINT2-REGRESSION-MATRIX.md`。

VCS/UVM：2026-12-24 已在真实 VCS O-2018.09-SP2_Full64 + UVM 环境完成 CORE-04（VCS-01..09）验收，见本文 §Q 与 `sim/vcs/VCS-AXI-CORE-PENDING.md`；`A` 组旧 UVM Agent 编译、`UVM` 22 项等本次 CORE-04 范围外的 VCS 专属项仍未纳入本次结论，非 UVM Verilator 结果不冒充 VCS 验收。

## H. Sprint 3（AXI-09 / AXI-10 / AXI-11）验证矩阵

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| AXI3-SOC-001 | `qemu_soc` 统一 M_AXI/S_AXI/IRQ/clock/reset；真实 QEMU START -> reverse -> forward B；单 IRQ 同步上升/下降；无 fault/stale | `make axi-soc-test`（`run_axi_soc_verilator.sh`） | PASS |
| AXI3-DMA-001 | AXI-11 裸机 DMA：descriptor DDR -> local SRAM -> DDR，M_AXI 校验 local SRAM，CPU WFI 暂停期间反向推进 + IRQ，**立即完成 + 延迟完成两轮**（START 前屏蔽 IRQ） | `make axi-example-test` / `AXI_DMA_001` | PASS |
| AXI3-MMIO-001 | 独立 forward M_AXI CSR MMIO 读写；反向路径/backend 完全空闲 | 同上 / `AXI_MMIO_001` | PASS |
| AXI3-DMA-002 | Forward slave WSTRB：零掩码无副作用；部分高/低半字按字节更新（CSR/SRAM）；非法 lane/出界掩码 SLVERR；CTRL START 与 IRQ_CLEAR mask 语义 | `axi_dma_forward_tb.sv`（`make axi-example-test` 自动运行） | PASS |
| AXI3-DMA-003 | Forward slave 单拍 WLAST=0、单拍 WRAP/reserved、多拍写收全后单 B SLVERR（缺/早 WLAST + protocol_error_count + BREADY 背压）、多拍读 LEN+1 SLVERR+RLAST（RREADY 背压）、错误后恢复 | 同上 | PASS |
| AXI3-CONC-001 | AXI-09 并发/超时/队列满/对端退出组合（CPU WFI、多核 SMP、full/wrap、paused QEMU、timeout/peer_exit fault、17 reset） | `make axi-concurrency-check` | PASS |
| AXI3-CONC-002 | **S3-R2-01**：peer_exit 同步 gate（TB WAIT_GATE/冻结时钟→peer 精确 marker seq=1 自然退出状态0→释放 gate→timeout abort/sticky fault/无正常 B/R）；负对照 `--no-response`/`--hold-request`/`--exit-fail`/`--exit-silent` 全部被拒绝 | `sim/run_axi_backend_fault_verilator.sh` + `sim/tests/test_axi_peer_exit_negative.sh` | PASS |
| AXI3-LINUX-001 | AXI-11 Linux 设备树/驱动/rootfs/用户态测试：DTB `/bidir_axi_dma@0e000000`，platform/misc driver，MMIO CSR，DMA 32B/256B DDR↔local SRAM 一致 + M_AXI 校验，IRQ rises/falls=6/6，reverse counts 72R/48W/backend 120 | `make axi-linux-test`（`examples/bidirectional_axi/linux/run_linux_axi11_test.sh`） | PASS |
| AXI3-LINUX-002 | AXI-11 Linux 错误处理与超时恢复：invalid descriptor → EIO + status error 后合法 DMA 恢复；IRQ_DELAY + timeout → ETIMEDOUT + bounded quiesce busy=0 + 清 IRQ 后合法 DMA 恢复 | 同上（`AXI11_LINUX_ERROR/TIMEOUT*_PASS`） | PASS |
| AXI3-LINUX-003 | **S3-R3-01**：信号打断（SIGALRM→EINTR，先 quiesce 旧 DMA/IRQ sync）、持续 BUSY（timeout busy_after=1 sticky fault、立即复用 -EBUSY、descriptor/buffer 不动、raw MMIO START/IRQ 控制拒绝）、迟到 IRQ（sync 后 recovered=1、新请求 irq_delta=1、数据一致） | `make axi-linux-test`（`axi11_linux_test.c`） | PASS |
| AXI3-LINUX-004 | **S3-R3-02**：持 fd 解绑（旧 fd 解绑/重绑后均 ENODEV、对象存活到最后 close、新 fd DMA 正常）、传输中解绑（unbind 等 DMA idle+IRQ sync ~209ms，子进程 ioctl ENODEV，重绑 DMA 正常） | 同上（`AXI11_LINUX_UNBIND*_PASS`） | PASS |
| AXI3-LINUX-005 | **S3-R3 条件验证**：release + KASAN + Lockdep/DMA-API debug 三内核配置真实 Linux 全测试 + 无 KASAN/lockdep/panic/BUG；SV TB 计数 128R/76W/backend204/IRQ13/13 | `make axi-linux-test` / `PROFILE=debug-kasan|debug-lockdep AXI11_DTB_DEBUG=1` | PASS |

## I. 平台核心（CORE-01..CORE-04，Sprint 3 R4 后）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-01A | 共享 QEMU/SV 有界退出与资源回收：正常 FINISH/排空、guest/peer 提前退出无 FINISH、SV 提前错误、双侧挂起、缺/禁止 marker、并行隔离、失败后立即重跑 | `make axi-core-process-test`（`sim/tests/test_sim_supervisor.py`） | PASS (10/10) |
| CORE-01B | 真实 Linux guest 提前 poweroff 无 FINISH 负例：有界失败 `sv_hang_after_qemu_exit`、qemu_rc=0、日志保留、PIDs 清理、并行正常实例+立即重跑成功 | `make axi-linux-early-exit-test`（`examples/bidirectional_axi/linux/test_linux_early_exit.sh`） | PASS |
| CORE-01C | `run_linux_axi11_test.sh`、`run_axi_soc/bidir/backend/mmio/reverse_async_qemu`、`run_axi_dma_example`、`linux-driver/run_linux_dma_test.sh` 接入共享 supervisor | `make axi-linux-test`、`make axi-core-check`、Linux 默认 dmatest | PASS |
| CORE-02A | qemu_soc 集成：正向等待期间反向服务、seq/方向/ID/握手计数各一次、IRQ | `make axi-core-test` scenario nested | PASS |
| CORE-02B | qemu_soc 集成：reverse 队列 busy 安全拒绝 SLVERR 无重复 seq，释放后恢复 | 同上 scenario queue_full | PASS |
| CORE-02C | qemu_soc 集成：reverse R/B backpressure 稳定且 forward 继续完成 | 同上 scenario backpressure | PASS |
| CORE-02D | qemu_soc 集成：forward 在途复位/ID 耗尽本地拒绝、旧 R 仅在下游给出时 drop/retire、恢复；reverse 在途复位 fault 隔离；peer exit timeout/abort + 重启 | 同上 scenario forward_reset/reverse_reset/peer_exit+nested | PASS |
| CORE-03A | qemu_soc 参数/方向/地址/ID/IRQ/clock/reset/错误契约校验；可复用 `qemu_soc_if` 示例 lint/elaboration | `make axi-core-test`（`AXI_SOC_IF_EXAMPLE: PASS`） | PASS |
| CORE-03B | qemu_soc 接 SoC DUT 与原生 DMA DUT；forward CSR/local SRAM、reverse RAM、IRQ | `make axi-soc-test`、`make axi-example-test` | PASS |
| CORE-03C | qemu_soc reverse RAM + PL011 UARTIBRD 白名单/拒绝矩阵（SV off、QEMU off、双侧 opt-in） | `make axi-soc-mmio-test` | PASS |
| CORE-04A | VCS/UVM 文件清单、DPI 链接、UVM 配置/启动入口、逐例结果记录 | `sim/vcs/axi_core_vcs.f`、`sim/vcs/axi_soc_uvm_tb.sv`、`sim/vcs/verify_vcs_axi_core.sh`、`make axi-vcs-test`、`make axi-vcs-negatives` | **PASS**（真实 VCS O-2018.09-SP2_Full64 + UVM-1.1d；VCS-01..09 全 PASS；seed 1/2/3 重复运行；3/3 负向拒绝；证据 `/home/joey/workspace/uvm/evidence/regression/hdvp-core04-vcs-20261224-200925-4020/`；详见 `sim/vcs/VCS-AXI-CORE-PENDING.md`） |

## J. CORE R2 修复（CORE-R1-01..03）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R2-01 | **CORE-R1-01**：保存 PGID；所有退出路径扫描 `/proc` 存活成员（忽略 zombie），leader 提前退出/孤儿 child 仍 TERM→有界→KILL→空校验；leader+child 忽略 SIGTERM 升级 SIGKILL；supervisor 自身收 SIGTERM 异常路径清扫；并行实例不受影响 | `make axi-core-process-test`（checks=19；`leader_exit_child_group_swept`/`ignore_term_group_sigkill_cleanup`/`parent_signal_sweeps_groups`/`leader_exit_parallel_sibling_unaffected`） | PASS |
| CORE-R2-02 | **CORE-R1-02**：READY/run/两条 exit-grace 方向/drain 均取自身与整体截止时间较早者；超时原因+`timeout_stage`、失败非零；QEMU 先退、SV 先退、READY 自身/整体超时、drain 上限负例 | 同上（checks=19：`deadline_qemu_first_capped_by_overall`/`deadline_sv_first_capped_by_overall`/`deadline_ready_capped_by_overall`/`ready_timeout_own_deadline`/`deadline_drain_capped`） | PASS |
| CORE-R2-03 | **CORE-R1-03**：`config_db::set`+`run_test` 在时间 0 无时序控制；独立延迟初始化进程驱动 enable/DPI ready/`ctrl.init_done`/`AXI_CORE_UVM_READY`；UVM run_phase 等 `init_done` 后释放复位；静态检查+3 变异负向；真实 VCS 编译/运行动态确认 | `python3 sim/vcs/check_uvm_startup_static.py --self-test`、`make axi-vcs-test` | 静态 PASS（3/3 变异拒绝）；真实 VCS **PASS**（日志：`RNTST @0`、`run_phase start t=0 init_done=0`、`AXI_CORE_UVM_READY t=14000`、`init_done observed t=18000`） |

## K. CORE R3 修复（CORE-R2-01）与 AXI-18 首版

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R3-01 | **CORE-R2-01**：退出等待/READY 绝对截止语义；截止后首次观察到退出只记录 rc（`post_deadline_exit`），保持 timeout FAIL；精确 0.095s 边界、SIGSTOP 受控调度延迟（退出+READY）、截止前正常退出两方向对照 | `make axi-core-process-test`（checks=24） | PASS |
| AXI-18-001 | **AXI-18/H01 实例隔离首版**：QEMU/SV 同源 bridge/RAM/log/socket 配置 + 地址映射校验；初始化前获取 name/path 独占 flock；同名/同路径冲突拒绝且不触碰活动实例；活动 cleanup 冲突；并行不同签名；SIGKILL 异常退出不影响他实例、manifest 清理仅自有；stale 重启重置；启动脚本盘点 | `make axi-instance-isolation-test`（17 checks）；`make axi-core-check` | PASS |

## L. CORE R4 修复（CORE-R3-01..03，AXI-18 隔离加固）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R4-01 | **CORE-R3-01**：全局 per-user 路径/名称/inode 锁命名空间；不同 root 复用 bridge/RAM/socket/log_dir/日志/manifest/临时路径全部拒绝，A 文件/存活不变，释放后可重试；同名跨 root 拒绝 | `make axi-instance-isolation-test`（31 checks） | PASS |
| CORE-R4-02 | **CORE-R3-02**：完整资源清单（bridge/RAM/socket/qemu/sv/uart 日志/manifest/stage/backup/base/log 目录）校验与锁定；自身 13 类冲突、symlink/`..`/hardlink 别名、活动 hardlink 别名、预存临时路径均在写入前拒绝 | 同上 | PASS |
| CORE-R4-03 | **CORE-R3-03**：stage 临时路径 + 既有文件备份/原子替换事务；32 阶段故障注入全部回滚预存 sentinel、清理本次创建项、释放锁并可重试；预存 bridge 目录+RAM sentinel preflight 保护与重试 | 同上 | PASS |

## M. CORE R5 修复（CORE-R4-01..02）与 AXI-18 真实多实例

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R5-01 | **CORE-R4-01**：不可逆提交点在销毁备份前声明；提交前 after_commit 故障仍完整回滚；提交后备份 unlink 失败不回滚、保留新资源与旧备份、`residual_backups` 报告并可由 cleanup/离线清理重试；逐角色+全角色注入失败，无新旧双失路径 | `make axi-instance-isolation-test`（42 checks） | PASS |
| CORE-R5-02 | **CORE-R4-02**：session_id + 资源 `(dev,ino,mode)` 身份记录与 manifest 持久化；在线/离线 cleanup 删除前核对身份；替换 bridge/manifest、持锁后 manifest 篡改、旧 manifest 重放均返回 CONFLICT 且保留所有文件；恢复/移除替换后可重试清理；CLI 冲突返回 3 | 同上 | PASS |
| AXI-18-REAL-001 | 真实双 QEMU+SV/Verilator 并行：独立 shm/RAM/MMIO(CSR)/IRQ/日志/inode/guest 签名；并行 overlap、双方 PASS、supervisor 组清理、正常 cleanup；单实例 QEMU SIGKILL 异常退出时 supervisor FAIL/清理、另一实例持续到 PASS、失败实例离线 cleanup 仅清自身且成功实例文件不变、同名重启新签名/结果 PASS 后再清理 | `make axi18-real-multi-test`（9 checks） | PASS |

## N. CORE R6 修复（CORE-R5-01，真实在途事务隔离）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R6-01 | **CORE-R5-01**：`axi_soc_tb` 增加 `+INFLIGHT_GATE` 在途屏障（forward START AW/W 已握手但 B 未返回、reverse AR 待握手、`bridge_inflight=1`、无 PASS/FINISH/guest 结果）；真实双 QEMU+SV 实例先同达屏障再放行；异常场景确认 A supervisor+全部 PID 退出后才放行 B，要求 B 新增反向 AR/R、正向 B/AR/R、IRQ rise/fall、结果、`VCORE_FINISH` 与 guest PASS；记录 `EVENT`/`BARRIER_COUNTS`/`POST_RELEASE`；负向拒绝预先 PASS | `make axi18-real-multi-test`（17 checks） | PASS |

## O. CORE R7 修复（CORE-R5-02，持久化会话身份）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R7-01 | **CORE-R5-02**：受管常规文件写 xattr `user.hdvp_axi18_session=hdvp-axi18-v1:<session>:<role>`（正常 RAM/bridge/日志写入保持；unlink+同 inode 重建清空）；socket 用同 inode 硬链接 pin 锚定防止 inode 复用；在线/离线 cleanup 核对身份+xattr/pin，缺失/不匹配/替换返回 CONFLICT 并保留全部文件；恢复/移除替换后可重试；预存无关 pin 拒绝；正常/离线写入清理 CLEANED | `make axi-instance-isolation-test`（60 checks）、`PYTHONPATH=scripts python3 -B ../reviews/core-r5-recreate.py` | PASS |

## P. CORE R8 修复（CORE-R6R7-01，残留备份归属）

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| CORE-R8-01 | **CORE-R6R7-01**：仅备份 unlink 失败时创建同 inode 硬链接 pin（不修改预存文件内容/user xattr）；在线/离线 cleanup 要求 backup+pin 同时存在且身份匹配 `preexisting_identity`；正常提交后 `.bak` 重建无关文件（同 inode 复用）CONFLICT `backup_ownership_pin_missing` 并保留；真实残留被替换/ pin 缺失 CONFLICT 保留，残留未变在线/离线清理成功；提交前回滚不改预存 xattr | `make axi-instance-isolation-test`（73 checks）、`PYTHONPATH=scripts python3 -B ../reviews/core-r6r7-backup.py` | PASS |

## Q. CORE-04 真实 VCS/UVM 验收（VCS-01..VCS-09，2026-12-24）

环境：`VCS_HOME=/home/joey/eda/synopsys/vcs/O-2018.09-SP2`，`VCS O-2018.09-SP2_Full64`，
UVM 布局为 `$VCS_HOME/etc/uvm/uvm_pkg.sv`（扁平目录；脚本同时兼容 `<dir>/src/uvm_pkg.sv`），
本地站点 license 可用。证据目录（仓库外，未提交）：
`/home/joey/workspace/uvm/evidence/regression/hdvp-core04-vcs-20261224-200925-4020/`。

| ID | 验收项 | 结果 | 关键证据 |
|---|---|---|---|
| VCS-01 | 工具/命令/seed/license 环境记录 | PASS | `final-seed*/vcs-axi-core.log`（`COMMAND=`、`VERSION`、`SEED`）；`env-and-commands.log` |
| VCS-02 | `axi_core_vcs.f` + `uvm_pkg.sv` + `dpi_bridge.c` 编译与 DPI 链接 | PASS | `final-seed1/vcs-build.log`（VCS 编译 + `dpi_bridge.o` 链接）；初始 VCS 单驱动错误见 `run1/vcs-build.log` |
| VCS-03 | peer forward START → M_AXI CSR → DUT reverse S_AXI read → forward B → result → debug FINISH | PASS | `final-seed1/peer.log`（`forward=3 reverse=1 irq=1 finish=0`）；`simv.log`（`VCORE_FINISH code=0 txns=3`，结果 `0x88888888`） |
| VCS-04 | IRQ rise/fall >=1，GIC/控制路径无 X | PASS | `AXI_CORE_UVM_STATS irq_rises_pre=1 irq_falls_pre=1`；UVM `$isunknown` 检查通过 |
| VCS-05 | reset 释放后事务完成；最终 reset 清 finished/irq_level，无 X | PASS | `post_reset_irq_level=0 post_reset_finished=0 finish_code=0 stale=0`；无 X / 无 UVM_ERROR |
| VCS-06 | debug FINISH → finished/finish_code=0, objection drop, simv/peer 自然退出 0 | PASS | `AXI_CORE_UVM_TEST: PASS bidirectional=1 irq=1 reset=1 finish=1`；`UVM_ERROR : 0`、`UVM_FATAL : 0`；script 校验 rc=0 |
| VCS-07 | 缺 marker/错 seq/强制失败时脚本非零且保留 build/run 日志 | PASS | `make axi-vcs-negatives` → `VCS_AXI_CORE_NEGATIVES: PASS (3/3 rejected)`；`negatives/{missing_peer_marker,wrong_reverse_seq,forced_peer_exit}/` |
| VCS-08 | `uvm_config_db` ctrl_vif + `+UVM_TESTNAME=axi_core_uvm_test` 可重复运行 | PASS | seed 1/2/3 三次 `VCS_AXI_CORE: PASS`（`final-seed1..3/`、`make-axi-vcs-test-final-seed*.log`） |
| VCS-09 | run_test/config_db 在时间 0；独立延迟 init 置 init_done/READY；run_phase 等 init_done 后释放复位 | PASS | 真实 VCS 日志 `RNTST @ 0`、`run_phase start t=0 init_done=0`、`AXI_CORE_UVM_READY t=14000`、`init_done observed at t=18000`；静态 `3/3 mutations rejected` |

回归确认：
- 静态：`python3 sim/vcs/check_uvm_startup_static.py --self-test` PASS；
  `make platform-check` PASS（10 tests，Verilator 可用时无跳过）。
- `make axi-instance-isolation-test`：`AXI18_INSTANCE_TEST: PASS checks=73 errors=0`。
- `make axi18-real-multi-test`：`AXI18_REAL_MULTI_TEST: PASS checks=17 errors=0`。

## R. P0 平台核心（统一配置源、通用 qemu_soc、多 DUT、AXI-19 多路 IRQ）

日期：2026-12-25；工具：Verilator 5.038、真实 QEMU v10.2.4（updated multi-IRQ patch）、Python 3.10、clang/ld.lld。

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| P0-CFG-01 | 统一配置 schema 2：CPU/RAM/AXI/IRQ/实例默认资源；8 个 C/SV/DTS/JSON/文档生成物；`platcfg` QEMU/SV 参数与 guard；默认配置兼容；第二 profile（2 vCPU/128MiB/ID8/4 IRQ level+edge）生成、编译、守卫与冲突/越界拒绝 | `python3 sim/tests/test_platform_address.py`、`python3 scripts/gen-address-map.py --check`、`make platform-check` | PASS |
| P0-DUT-01 | 通用 `qemu_soc_if`（IRQ_LINES、modports）与标准多 DUT 入口：同一 qemu_soc/launch 配置流程仅切换 DUT 接线（SoC 测试 DUT / 原生 DMA），默认配置与第二 profile 各 2 组；核对地址/正向+反向握手计数、结果、IRQ、复位清 VALID/READY/irq_level、guest 业务 PASS | `make axi-platform-multi-dut-test`（`sim/run_platform_multi_dut_verilator.sh soc|dma [config]`） | PASS |
| AXI19-01 | `qemu_soc` 多路 IRQ 单元（4 路）：独立/并发触发、逐路清除隔离、重复上升事件计数、异步复位清本实例线路且不触碰其他 generic 信号、复位后重触发 | `make axi19-multi-irq-test`（`sim/run_axi19_multi_irq_verilator.sh`） | PASS |
| AXI19-02 | 真实 QEMU GICv3 + SV/Verilator 4 路 IRQ（SPI48..51，level/edge 混合，alt profile）：独立 line0/2、并发 0+2、重复触发、GIC 屏蔽/解除、edge line1 重复、edge 1+3 并发、屏蔽 line2 时 line3 仍工作、GIC pending clear+disable/re-enable+re-arm；QEMU `uvm-proxy-num-irqs/irq-base/irq-edge-mask` 配置派生；两个并发真实 4-line IRQ 实例隔离（独立 shm/配置/结果计数） | `make axi19-multi-irq-test`（`sim/run_axi19_real_irq_verilator.sh` + `sim/tests/test_axi19_parallel_isolation.sh`） | PASS |
