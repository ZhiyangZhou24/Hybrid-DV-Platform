# AXI-09 并发、超时、队列满与对端异常退出验证

入口：`make axi-concurrency-check`（由 `axi-sprint3-check` 汇总）；平台核心回归入口 `make axi-core-check`（不依赖 Linux 内核资产）。CORE-02 新增 qemu_soc 集成矩阵 `make axi-core-test`；CORE-01 进程退出/资源回收见 `docs/process-supervisor.md`。

## 1. 覆盖矩阵

| 场景 | 定向用例 | 检查点 / 证据标记 |
|---|---|---|
| CPU 暂停（WFI）期间反向 DMA 推进 | `examples/bidirectional_axi` guest DMA rounds + `axi-example-test` | Round1 立即完成（IRQ 在 START 前屏蔽、STATUS 轮询窗口后 WFI 唤醒），Round2 延迟完成（START 后立即 WFI）；`GUEST_AXI_DMA_IMMEDIATE_PASS`/`DELAYED_PASS`；`AXI_DMA_EXAMPLE_TB: PASS ... irq_rises=2 irq_falls=2 rev_aw=5 rev_ar=13 backend=18` |
| 正向 B 暂缓、DUT 先反向读再 B | `axi-bidir-test` / `axi-soc-test` | `AXI2_BIDIR_001: PASS`（reverse R 早于 forward B）、`AXI_SOC_TEST: PASS`（qemu_soc M_AXI/S_AXI/IRQ） |
| 多核竞争 | `make -C sim qemu-smp-overlap-test` | 真实 2-vCPU PSCI 并发 proxy MMIO、反向顺序响应：`QEMU_SMP_OVERLAP: PASS` |
| 队列满/seq wrap | `sim/tests/test_reverse_transport` 的 `FULL`/`WRAP` 场景 | `REVERSE TRANSPORT: PASS (timeout, wrong response, full, wrap, paused QEMU + bad request)`；满环/seq 耗尽 fail-closed，无重复提交 |
| busy/延迟响应/no-sleep | `sim/tests/test_reverse_async` mock + paused QEMU 场景 | `REVERSE ASYNC: PASS (invalid/busy/delayed/pending/abort-late/wrong-seq/arg-vs-fault/sync-fault/busy-fault/owner-mix/paused QEMU)`，反压 busy 不改 seq/ring；SV 时钟推进 |
| 慢响应/宿主超时 vs SV 周期 | `sim/run_axi_backend_fault_verilator.sh` | `wrong_seq`（timeout_cycles=0）、`timeout`（peer no-response, `timeout_cycles=8`）、**peer_exit**（同步 gate：先确认 TB 已发布请求并冻结时钟（`AXI_BACKEND_FAULT_WAIT_GATE brq=1`），再确认 peer 收到 `seq=1`、自然退出状态 0，然后释放 gate 让 TB 推进 `timeout_cycles=4` 并 abort/fault）；均触发 `dpi_bridge_reverse_abort` + backend/slave sticky fault，无正常 B/R、无死锁 |
| 在途复位/跨会话隔离 | `axi-master-test` 17 reset 场景 + `axi-backend-fault` | `AXI_MASTER_RESET: PASS (17/17 ...)`（cancel/abort/complete、R/B 第一下降沿、同/跨 master_id、连续 abort stale set、ID 耗尽回绕）；backend 会话 fault 隔离迟到响应 |
| 对端异常退出 | `test_reverse_async` bad request 使 QEMU 自终止 exit code 1；`test_reverse_transport` paused QEMU child/PID 校验；`axi_backend_fault peer_exit` + `sim/tests/test_axi_peer_exit_negative.sh` | 同步 peer_exit 要求 `AXI_BACKEND_FAULT_WAIT_GATE brq=1`、peer 精确 marker `AXI_BACKEND_PEER exit_immediately seq=1`、自然退出状态 0，释放 gate 后 TB abort/fault PASS；负对照把 `--exit-immediately` 替换为 `--no-response`/`--hold-request`/`--exit-fail`/`--exit-silent` 均必须 FAIL（4/4 拒绝） |
| 复位/IRQ 语义 | `axi-soc-test`、`axi-example-test`、`axi-master-test` | `qemu_soc` 单 IRQ 同步/复位拉低；`irq_rises/irq_falls` 断言；reset 清 MASTER/SLAVE VALID/READY |
| **CORE-02 集成层：正向等待期间反向服务/seq 计数** | `make axi-core-test` scenario `nested` | 正向 START 暂缓 B，DUT/TB 反向读完成再 B；peer 校验 reverse R 早于 forward B；forward AW/W/B=1、AR/R=1、reverse AR/R=1、backend=1、IRQ 1/1、无 fault/stale/protocol error；peer marker 记录 forward=2/rev=1/IDs |
| **CORE-02 队列满/busy** | `make axi-core-test` scenario `queue_full` | 预先占用 DPI async slot；qemu_soc 第二笔 reverse 返回 SLVERR 且 peer 仅见 2 个请求（无重复 seq），释放后下一笔 OKAY/数据正确；backend=2/rd=2/no fault |
| **CORE-02 背压** | `make axi-core-test` scenario `backpressure` | reverse RREADY/BREADY 各保持 30000 周期不变，期间 forward read 完成（last_fwd_r_cyc < release_cyc）；R/B payload 稳定；reverse handshakes 各 1；backend=2/rd=1/wd=1 |
| **CORE-02 在途复位/ID 隔离/恢复条件** | `make axi-core-test` scenario `forward_reset`（IDW=1）与 `reverse_reset` | forward：2 次在途复位分别 abort+stale ID 0/1；同 master_id 第 3 笔本地 `QEMU_AXI_MASTER_ID_EXHAUSTED` SLVERR 且无 AXI AR；仅当下游分别给出旧 R 才 `STALE_DROP`/`STALE_RETIRE`（stale=2），随后新请求成功（ar_hs=3/r_hs=3）；reverse：在途复位 abort 置 DPI fault，迟到响应被隔离，新请求 sticky slave_fault 无 R/B（恢复需新 bridge session/重启实例） |
| **CORE-02 对端退出与重启** | `make axi-core-test` scenario `peer_exit` + 重跑 `nested` | 同步 gate：TB 发布请求后冻结 AXI 时钟，peer 收到 `seq=1` 后自然退出 0，再释放 gate 推进 `timeout_cycles=4` abort+fault，无正常 R/B；随后新 shm/peer 会话 `nested` 再次 PASS |
| **CORE-01 进程退出/资源回收** | `make axi-core-process-test`、`make axi-linux-early-exit-test` | 共享 supervisor：正常 FINISH+排空、guest/对端提前退出无 FINISH（SV 挂起有界失败）、SV 提前错误、双侧挂起、缺/禁止 marker、并行隔离、失败后立即重跑；真实 Linux 提前 poweroff 负例有界失败+并行/重跑正常。详见 `docs/process-supervisor.md` |

## 2. 宿主超时与 SV 周期记录

- SV 侧周期数由各 TB 计数器输出（`AXI_SOC_TEST cycles=`、`AXI2_BIDIR_001 cycles=`、`AXI_DMA_EXAMPLE_TB cycles=`、`AXI_BACKEND_FAULT cycles=`、`AXI_MASTER_RESET` 场景逐项计数）。
- 宿主/API 超时由 `test_reverse_transport`（`timeout_ms=2000/10` + `alarm(8)`）、`test_reverse_async`（paused QEMU 轮询/`alarm(10)`）、`axi_backend_fault`（SV `timeout_cycles=8/4` + host `timeout` wrapper）、示例脚本 `timeout` 保护分别覆盖；`axi_backend_fault` 同时给出宿主 watchdog 与 SV cycle 值。
- 所有测试使用唯一 shm/临时目录并只清理自身子进程，禁止全局 pkill/清 `/dev/shm`。

## 3. 复跑

```bash
source env.sh
make axi-concurrency-check
make axi-core-test
make axi-core-process-test
make axi-sprint3-check
```
