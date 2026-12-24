# HDVP-AXI Sprint 2 验证计划与回归矩阵（AXI2-xxx）

日期：2026-12-24 · 工具：Verilator 5.038（默认；无 VCS/license），真实 QEMU v10.2.4（含更新后的 `patches/qemu.patch`），Python 3.10，AArch64 clang/ld.lld。所有测试使用唯一临时 shm/RAM/日志，只清理自身子进程；不得全局 pkill/killall/清共享内存。

## A. Interface / Elaboration

| ID | 覆盖 | 入口 | 结果 |
|---|---|---|---|
| AXI2-IF-001 | 默认参数 32/64/4、32-bit/64-bit 地址、8-bit ID | `make axi-interface-check` / `axi_interface_tb.sv` | PASS |
| AXI2-IF-002 | 非法 ADDR_WIDTH=24 / DATA_WIDTH=32 / ID_WIDTH=9 明确 `$fatal` 拒绝 | 同上 | PASS |
| AXI2-IF-003 | 旧非 UVM Verilator DMA harness 在参数化默认 `axi_if` 下编译兼容 | 同上 + `dma-guard-verilator-qemu` | PASS |
| AXI2-IF-004 | 旧 UVM Agent 编译兼容性 | VCS/UVM 环境（`HDVP-VCS-REGRESSION-GUIDE.md`） | BLOCKED（本机无 VCS/UVM/license） |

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

VCS/UVM：本机无 VCS/license/UVM 源码，`A` 组旧 UVM Agent 编译、`UVM` 22 项、VCS 专属协议检查等标 BLOCKED；非 UVM Verilator 全部通过不冒充 VCS 验收。VCS 环境可直接使用既有 `sim/tests/run_tests.py`、`sim/Makefile` 入口和 `HDVP-VCS-REGRESSION-GUIDE.md`，新增 BFM 模块为可综合风格 SV，扁平端口便于在 VCS TB 中实例化。
