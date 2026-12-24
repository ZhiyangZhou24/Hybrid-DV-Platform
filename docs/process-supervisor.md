# CORE-01：QEMU/SV 进程退出与资源回收（S3-R4-02）

共享实现：`scripts/sim_supervisor.py`（POSIX Python 标准库，无外部依赖）。
启动脚本通过同一入口管理 QEMU 与 SV 的启动就绪、正常完成、日志排空、异常超时与子进程组回收。

## 1. 行为契约

- **只管理本实例**：每个子进程 `start_new_session=True`，保存 `PGID == leader PID`（meta `pgids`）；**退出/清理以保存的 PGID 为所有权单位**。所有退出路径（包括 leader 已退出、正常 PASS、异常/信号）扫描 `/proc/<pid>/stat` 检查该 PGID 所有存活非 zombie 成员：无存活成员才结束；有成员发 `SIGTERM`→有界等待→`SIGKILL`→再次扫描验证为空；若仍有存活成员记录 `leaked_groups`/`cleanup_errors` 并使结果 `group_cleanup_failed`。禁止按进程名清理、禁止清理整 `/dev/shm`；并行实例 PGID 不同互不影响。
- **启动就绪**：SV 必须先输出 ready marker（`--sv-ready-marker`）且等待上限为 `min(ready_timeout, 整体截止时间)`；未就绪退出/超时立即失败并回收（超时原因区分 `overall_timeout` 与 `sv_ready_timeout`，meta 记录 `timeout_stage=ready`）。
- **正常完成**：
  - `--sv-exit-action terminate-qemu`：裸机/示例模式，SV 正常退出 0 后终止仍在运行的 QEMU（允许 QEMU 保持暂停/等待）。
  - `--sv-exit-action wait`：Linux 模式，QEMU 与 SV 都必须自然退出 0（QEMU guest poweroff + SV `VCORE_FINISH`）。
  - `--qemu-exit-action wait-sv`：QEMU 先退出（guest poweroff）后，只在 `min(exit_grace, 整体剩余时间)` 内等 SV 退出；由 exit_grace 到期则报 `sv_hang_after_qemu_exit`（S3-R4-02 guest 提前关机且无 FINISH 场景），由整体截止时间到期则报 `overall_timeout`（`timeout_stage=exit_wait_sv`）。
  - `--qemu-exit-action terminate-sv`：常驻 SV harness 模式（如既有 `dma_qemu_tb`），QEMU 正常退出 0 后回收 SV。
- **统一整体截止时间（CORE-R1-02 + CORE-R2-01）**：READY、运行、两个退出等待方向（`wait-sv`/`wait`）以及日志排空均取“自身时限”与“整体 `--overall-timeout` 剩余时间”的较早者；超时立即返回非零，只允许有界清理（`--terminate-grace`）。**绝对截止语义**：READY marker 与退出只在严格早于 effective deadline 的时刻被观察/接受；到期后即使再 poll 到 rc=0（包括 supervisor 被 SIGSTOP/调度延迟跨过截止时间、进程在最后休眠期间退出），也只在 meta 记录 `post_deadline_exit` rc，保持 `overall_timeout`（或当前阶段 timeout）失败，绝不触发 `both_exit_clean` PASS。`timeout_stage` 记录 `ready`/`run`/`exit_wait_sv`/`exit_wait_qemu`；失败/超时路径直接跳过非必要 drain。
- **异常限时非零**：任一侧非零退出、准备/总超时、单侧挂起、缺失必需 marker、禁止错误正则或 PGID 清理失败都返回非零；reason/`pre_cleanup_reason`/timeout_stage 写入 meta。
- **日志排空与元数据**：两侧 stdout/stderr 重定向到独立日志；正常完成路径在剩余整体预算内等待 `--drain-ms` 再校验 `--require-text LOG::TEXT`/`--forbid-text LOG::REGEX`；写 JSON meta（`status/reason/timeout_stage/elapsed_s/sv_rc/qemu_rc/pids/pgids/group_cleanup members_before/after/term_sent/sigkill_sent/cleanup_ok/commands/logs/markers/forbidden/cleanup_errors/leaked_groups`）。
- **信号转发**：supervisor 自身收到 SIGTERM/SIGINT 时清理自己的两个 PGID（含 leader 已退/子进程忽略 TERM 的情况）并返回 FAIL `supervisor_signal`（启动脚本 trap 将信号转发给 supervisor）。
- **失败后可立即重跑**：日志在启动时截断，shm/临时目录每实例唯一，状态不跨实例共享。

## 2. 接入的启动脚本

- `examples/bidirectional_axi/linux/run_linux_axi11_test.sh`（Linux `wait`/`wait-sv`；输出 `supervisor-meta.json`）
- `examples/bidirectional_axi/linux/test_linux_early_exit.sh`（真实 guest 提前 poweroff 负例，见 §3）
- `sim/run_axi_soc_verilator.sh`、`sim/run_axi_bidir_verilator.sh`、`examples/bidirectional_axi/run_axi_dma_example_verilator.sh`、`sim/run_reverse_async_qemu.sh`（`terminate-qemu`）
- `sim/run_axi_backend_verilator.sh`（真实 paused QEMU，`terminate-qemu`）
- `linux-driver/run_linux_dma_test.sh`（常驻 SV harness，`terminate-sv`）
- `sim/run_axi_soc_mmio_verilator.sh`（paused QEMU，`terminate-qemu`）

## 3. 正负向验证

- `sim/tests/test_sim_supervisor.py`（`make axi-core-process-test`，无需 Linux/QEMU/Verilator 资产）：
  1. 正常 SV 退出 + QEMU 回收（`sv_exit_clean`）
  2. 正常双侧自然退出 + FINISH/日志排空（`both_exit_clean`）
  3. **Guest/对端提前退出且无 FINISH**：QEMU rc=0、SV 挂起 → 有界 FAIL `sv_hang_after_qemu_exit`，记录 qemu/sv rc、保留日志
  4. SV 提前非零退出 → QEMU 被回收，FAIL `sv_error`
  5. QEMU+SV 同时挂起 → `overall_timeout`，双方回收
  6. 缺失必需 marker → FAIL
  7. 禁止错误 marker（Kernel panic）→ FAIL
  8. 并行实例隔离：慢实例运行中，失败实例有界返回且不干扰兄弟实例
  9. 失败后立即重跑正常实例成功
  10. **CORE-R1-01 组长先退**：SV `/bin/sh` 打印 READY 后派生后台 `sleep` 子进程并以 rc=7 退出；supervisor 必须清扫同 PGID 的孤儿子进程并回收 QEMU；并行兄弟实例继续运行并 PASS
  11. **CORE-R1-01 忽略 SIGTERM**：SV leader 与子进程均忽略 SIGTERM；supervisor 有界等待后升级 SIGKILL，`sigkill_sent=true`、`members_after=[]`、leader/child 均不存活
  12. **CORE-R1-01 父进程信号**：对 supervisor 发 SIGTERM，异常路径清扫 leader+忽略 TERM 子进程+QEMU，返回 `supervisor_signal` 且无存活 PID
  13. **CORE-R1-02 QEMU 先退（wait-sv）**：SV sleep 0.6、QEMU 立即退出 0、`overall=0.2, grace=1.0` → 必须 `overall_timeout`/`exit_wait_sv`，不得等 SV 到 0.6 后 PASS
  14. **CORE-R1-02 SV 先退（wait）**：SV 立即退出 0、QEMU sleep 0.6、`overall=0.2, grace=1.0` → 必须 `overall_timeout`/`exit_wait_qemu`
  15. **CORE-R1-02 READY 整体超时**：SV ready 延迟 0.6、`overall=0.2, ready_timeout=2.0` → 必须 `overall_timeout`/`ready`，QEMU 不启动
  16. **CORE-R1-02 READY 自身超时**：`ready_timeout=0.25 < overall=5` → `sv_ready_timeout` 非零失败
  17. **CORE-R1-02 drain 上限**：正常完成但 drain 5s > overall 0.5s，drain 取剩余预算，总耗时有界
  18. **CORE-R2-01 精确 0.095s 负例**：SV sleep 0.098、QEMU 立即退出、`overall=0.095 grace=1.0` → 截止后退出仍 FAIL `overall_timeout/exit_wait_sv`
  19. **CORE-R2-01 受控调度延迟（退出）**：overall=0.4、SV sleep 0.6，约 0.2s 对 supervisor 发 SIGSTOP 0.6s 再 SIGCONT → 记录 `post_deadline_exit.sv.rc=0` 但保持 `overall_timeout/exit_wait_sv` FAIL
  20. **CORE-R2-01 受控调度延迟（READY）**：READY 在 overall 截止后打印且 supervisor 被暂停跨过截止 → 保持 `overall_timeout/ready` FAIL，不能接受晚到 READY
  21. **截止前正常退出对照（QEMU 先退）**：QEMU 0.02s、SV 0.08s、overall=0.5 → `both_exit_clean` PASS
  22. **截止前正常退出对照（SV 先退）**：SV 0.02s、QEMU 0.08s、overall=0.5 → `both_exit_clean` PASS
  实测：`SIM_SUPERVISOR_TEST: PASS checks=24 errors=0`。
- 真实 Linux 提前关机负例：`examples/bidirectional_axi/linux/test_linux_early_exit.sh`（`make axi-linux-early-exit-test`，需内核/initramfs 资产）：
  - 构造 `/init` 仅打印 `[AXI11_EARLY] poweroff_without_finish` 后 `reboot(RB_POWER_OFF)`，无 `VCORE_FINISH`；
  - 通过正式 `run_linux_axi11_test.sh` 运行，要求有界非零（实测 elapsed≈2.4s，reason=`sv_hang_after_qemu_exit`、`qemu_rc=0`、SV 被回收、日志无 FINISH、记录的 PIDs 全部消失）；
  - 随后并行正常 Linux 实例 + 立即重跑均 `both_exit_clean` PASS。

## 4. 复跑

```bash
source env.sh
make axi-core-process-test
make axi-linux-early-exit-test   # 需要 Linux 内核/initramfs 资产
```
