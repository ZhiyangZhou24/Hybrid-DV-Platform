# OpenTitan DMA Linux 驱动第三轮复审（R3）· PI 修复报告

2026-12-21 · 修复人 PI Agent · 待 Codex 第四轮复审

## 0. 交付范围、版本与独立证据

- 工作区：`<legacy-handoff-root>`
  （`$HOME/uvm-cosim/pi` 指向目录）；未改 `original/`、`target/`。
- 驱动源码 `linux-driver/vcore_dma.c`
  - SHA-256：`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`
- 本轮修改文件：
  - `vcore_dma.c`：`nonterminal_irq_count` 统计、锁竞争日志提前到阻塞前
  - `check_linux_log.py`：R3-02 精确子项计数、R2-01 注入阶段/次数/IRQ 计数、
    scenario 3 精确屏障/竞争顺序校验
  - `run_linux_dma_test.sh`：透传 `EXPECT_INJECTION`
  - `tests/vcore_dma_test.c`：R3-01 并发测试异常退出清理、scenario 3/4 拆分
  - `tests/vcore_irq_inject.c`：迁移 `system_percpu_wq`
  - `tests/test_log_validator.sh`：扩展到 37 个正/负样本
  - `tests/run_dma_fix_acceptance.sh`：R3-03 路径安全、私有 WORK、隔离构建副本
  - `tests/test_script_safety.sh`：R3-03 受控负测脚本
- **本轮新独立证据目录**（保留前两轮原样）：
  `$HOME/uvm-cosim/logs/pi-fix-r3-2026-12-21/`
  - `SUMMARY.md`、`commands.log`、`RTL-EVIDENCE.md`（R3 依据）、
    `source/driver/`、`source/tests/`、`build/`（ko/init/config/SHA256SUMS）、
    `cases/<case>/{meta.txt,run.log,uart.log,sv.log}`、`FIX-REPORT.md`
  - `R3-03-SCRIPT-SAFETY.log`、`R3-03-EVIDENCE-ISOLATION.log`、
    `EVIDENCE-MANIFEST.sha256`、`R3-BASELINE-HASHES.log`
- 证据树哈希算法（已写入基线文件与本报告）：
  ```bash
  (cd "$DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')
  ```
  - 第一轮 `logs/pi-fix-2026-12-21`：
    `d6503d27dfd606770706542cc7563b4dc57ffdc4de90e5b14b697c73bac66f22`
  - 第二轮 `logs/pi-fix-r2-2026-12-21`：
    `bcecda6ef517c4ebd5a65a9eeab2fc9de4391fb2d434cd031b72a3f0b7fb0223`
  - 两目录在本轮操作前后哈希均保持不变。
- 源机 22/22 记录未改；KDMA-14/15 未运行（同前：defconfig 无 KASAN/
  lockdep/DMA_API_DEBUG，QEMU `-smp 1`）。

结论：**R3-01 至 R3-03 均已修复**；新证据目录 14 组验收用例全部 exit_code=0，
日志验证器 37 个正/负样本全部符合预期，脚本安全负测 3 项全部 PASS。

## 1. 按 R3 编号修复情况

### R3-01（高）并发测试失败时工作线程可能引用已释放资源 —— 已修复

**修改位置**：`tests/vcore_dma_test.c` `test_concurrent_case()`、
`conc_wait_for_start()`、`conc_remove_thread()`、`conc_release_thread()`。

修复要点：

1. **明确通道所有权**：`chan_owned` 标记主线程是否仍持有通道释放责任；正常
   并发路径由 release 线程调用 `dma_release_channel()` 后主线程清
   `chan_owned=false`；失败/超时路径由主线程先停线程，再执行
   `dmaengine_terminate_sync()` + `dma_release_channel()`，避免重复释放。
2. **初始化线程句柄**：`t_remove/t_release` 初始 NULL；所有 goto cleanup 路径
   在释放栈上 `ctx`、coherent buffers、page、um、device 引用之前，对已创建
   线程调用 `kthread_stop()`；`tx` 在 `tx_submit()` 后即置 NULL（驱动已接管
   或在拒绝路径释放），避免 cleanup 二次访问/释放。
3. **可取消的启动等待**：`conc_wait_for_start()` 以 5 ms 分片
   `wait_for_completion_interruptible_timeout()` 并检查 `kthread_should_stop()`；
   延迟动作阶段也按 1 ms 分片检查 stop，模块卸载/取消可及时退出。
4. **独立耗时字段**：`elapsed_remove_ns`/`elapsed_release_ns` 分开，不再共享
   同一字段。
5. **宿主超时兜底**：若正常并发动作已启动但等待超时（非注入、不可恢复），
   打印 `unresolved concurrent timeout; waiting for host fallback` 并保持阻塞，
   不释放仍可能被线程访问的资源；模块不会卸载，由宿主超时兜底。
6. **四条路径独立验证**：
   - scenario 4 `CONC_MODE_PRE_SUBMIT_FAIL`：zero-length prep 返回 NULL，
     提交前失败清理；
   - scenario 4 `CONC_MODE_WAIT_TIMEOUT`：worker 动作前延迟 100 ms，主等待
     5 ms 超时，确认 action 标志未置位，取消线程后主线程 stop DMA、释放通道/
     um/page/buffer（可恢复超时）；
   - scenario 4 `CONC_MODE_FAIL_SECOND_THREAD`：模拟第二个 kthread 创建返回
     `ERR_PTR(-EAGAIN)`，取消已创建的第一个等待线程，主线程清理；
   - scenario 3 `CONC_MODE_NORMAL`：并发 `device_release_driver()` 与
     `dma_release_channel()`，保持单 barrier、串行化日志、回调 0、um ref
     2→1、重绑 copy。

**证据**：

- `cases/r2-03-concurrent-drain/uart.log`（scenario 3 正常并发）：
  - `concurrent release/unbind drain PASS (elapsed_remove_ns=... elapsed_release_ns=...)`
  - `concurrent release/unbind lifecycle PASS`
  - 仅一条 barrier start/done、一条 `serialized behind active drain caller`，
    且时间戳顺序 `start < contention < done`，done status=`00000002`。
- `cases/r3-01-failure-cleanup/uart.log`（scenario 4 异常清理）：
  - `concurrent pre-submit failure cleanup PASS`
  - `concurrent wait-timeout cancellation cleanup PASS`
  - `concurrent second-thread-create failure cleanup PASS`
  - `concurrent failure-cleanup suite PASS`
- `check_linux_log.py` 对 scenario 3/4 的必需标记做唯一计数校验，缺项/重复
  均判失败。

### R3-02（中）验证器仍接受缺证据或重复子项 —— 已修复

**修改位置**：`$HOME/uvm-cosim/.../check_linux_log.py`（包内
`linux-driver/check_linux_log.py`）、
`tests/test_log_validator.sh`、`tests/vcore_irq_inject.c`、`vcore_dma.c`。

修复要点：

1. **核心子项精确计数**：provider 模式按 scenario 维护 `marker -> required
   count` 映射（scenario 0 `basic memcpy PASS` = 3，其余 scenario 0/1/2/3/4
   全部 = 1），按行计数；缺失或重复（含时间戳/耗时后缀行重复）均失败。
2. **R2-01 专用注入断言**（`--expect-injection N`）：
   - 唯一 `/pre.ko` 加载，params 含 `count=N` 且 ret=0；
   - 唯一 `VCORE_IRQ_INJECT: schedule ... count=N`；
   - `write #1..#N` 编号完整、mask 含非终态位；
   - 注入时间戳全部位于 `VCORE_DMA_SELFTEST: copy` 与 `VCORE_DMA_SELFTEST: PASS`
     时间戳之间（阶段校验）；
   - 驱动新增 `nonterminal_irq_count`（IRQ handler 非终态分支计数），经
     `latency_stats` 输出；要求 `nonterminal_irq_count >= N`。
3. **scenario 3 屏障/竞争精确断言**：
   - 唯一 `quiesce: barrier start count=1`；
   - 唯一 `quiesce: barrier done status=00000002`；
   - 唯一 `synchronize: serialized behind active drain caller`；
   - 时间戳满足 `start < contention < done`。
4. **负例自动回归**：`test_log_validator.sh` 现为 **37 个正/负样本**，包含
   R3 复审三个原负例（去注入记录、去屏障/竞争记录、重复 drain PASS），以及
   注入次数/阶段/nonterminal 计数/expect mismatch、barrier 非成功终态、
   barrier 顺序颠倒、重复核心子项、scenario4 缺项等。
5. **注入模块弃用修复**：`vcore_irq_inject.c` 的 `system_wq` 迁移为
   `system_percpu_wq`（目标内核提示迁移），模块构建无弃用告警。

**证据**：

- `cases/r2-01-selftest-irq-inject/run.log`：
  `INJECTION EVIDENCE: writes=3 nonterminal_irq_count=3 copy_ts=... pass_ts=...`；
  selector 校验 PASS；UART 中 3 次写入时间戳在 copy 与 PASS 之间。
- `cases/kdma-13-negative-log-validator/samples/summary.log`：
  `DMA08-LOG-VALIDATOR: PASS (37 cases)`，含：
  - `24_no_injection`, `25_wrong_injection_count`, `26_injection_bad_stage`,
    `27_nonterminal_count_zero`, `28_injection_expect_mismatch`;
  - `29_no_barrier`, `30_duplicate_drain_pass`, `31_barrier_bad_status`,
    `32_barrier_bad_order`, `33_duplicate_core_subitem`;
  - `34_scenario4_cleanup_positive`, `35_scenario4_missing_cleanup_marker`。

### R3-03（高）临时目录创建失败时脚本继续拼接绝对路径 —— 已修复

**修改位置**：`tests/run_dma_fix_acceptance.sh`、新增
`tests/test_script_safety.sh`。

修复要点：

1. `set -euo pipefail`；显式 `EVID` 在任何创建前校验路径安全（拒绝 `/`、`.`、
   `..`、非目录、非空目录，非空返回 2）。
2. **先创建私有 WORK**：`mktemp -d "$TMPDIR/dmafix-r3-work.XXXXXX"`，失败立即
   退出（在创建 EVID/EVID_BASE 之前），因此无效 TMPDIR 不会写入任何 EVID 路径；
   WORK 内写 `.dmafix-private` 标记，trap 只在路径匹配
   `"$TMPDIR"/dmafix-r3-work.*` 且标记存在时 `rm -rf --`；之后再创建 EVID
   （默认 `mktemp` 唯一目录，或 `mkdir -p` 显式空目录/不存在目录；失败立即退出）。
3. `make_base_dir()` 去掉预删除 `rm -rf`，仅允许 `"$WORK"/initramfs/*` 并
   `mkdir -p`，不再对 `/initramfs` 等外部路径做递归删除。
4. **并行构建隔离**：驱动/测试源码复制到 `$WORK/build/driver` 与
   `$WORK/build/driver/tests`，`make M=` 指向本轮私有副本，避免并行执行共享
   源码目录的模块构建产物；每个运行独立 WORK/EVID。
5. **受控负测** `tests/test_script_safety.sh`：
   - `TMPDIR=/nonexistent/...`：rc=1，`EVID_BASE` 未创建，无 `/initramfs`
     创建（`R3-03-SCRIPT-SAFETY.log`）；
   - `EVID_BASE=/proc/dmafix-nonexistent/evid`：rc=2，mkdir 失败即退出、无构建/
     无外部写入；
   - 已存在非空 EVID：rc=2，sentinel 哈希不变。
6. 证据根生成 `EVIDENCE-MANIFEST.sha256`（相对路径逐文件哈希）并保存
   `R3-BASELINE-HASHES.log`；连续两次默认执行生成不同目录且第一轮/R2 基线
   哈希不变（见 `R3-03-EVIDENCE-ISOLATION.log`）。

## 2. 本轮用例清单（R3 证据目录，全部 exit_code=0）

| 用例 | 覆盖 |
|---|---|
| kdma-01-default-dmatest / polled / 16k / 2threads | 基线回归（8/8, 4/4, 4/4, 2×4/4） |
| r2-01-selftest-irq-inject | R2-01 + R3-02 注入次数/阶段/nonterminal 计数（writes=3，nonterminal=3） |
| kdma-02-07-09-10-11-16-provider-core | scenario0 核心路径 + R2-04 + 精确子项 |
| kdma-04-05-11-12-lifecycle | scenario1 unbind/rebind |
| r2-02-pending-irq-unbind | scenario2 DONE/ERROR pending/BUSY injector 解绑 |
| r2-03-concurrent-drain | scenario3 正常并发 + R3-02 严格屏障/竞争顺序 |
| r3-01-failure-cleanup | scenario4 提交前失败、可恢复等待超时、第二线程创建失败清理 |
| kdma-08-selftest-lostirq / hwdelay | selftest 超时/reprobe 回归 |
| kdma-09-invalid-window | range probe 失败回归 |
| kdma-13-negative-log-validator | R3-02 + DMA-08，37 个正/负样本 |

## 3. 未覆盖条件与边界

- KDMA-14/15（SMP/KASAN/lockdep/DMA API debug）仍未运行：defconfig 未启用
  KASAN/PROVE_LOCKING/DEBUG_SPINLOCK/DMA_API_DEBUG，QEMU 仍 `-smp 1`。
- 并发测试的可恢复超时通过“动作前延迟 + 可取消等待”验证清理；正常路径中
  若 barrier 永久不返回，驱动/测试设计为不释放资源并由宿主超时兜底（RTL 无
  软件复位 CSR，恢复需平台复位）。
- 结果历史仍保留最近 32 条完成记录（`result_head` 已是 u64）；旧错误超出保留
  窗口后退化为 COMPLETE。
- 未实现 SG/memset/xor/pq/inline SHA dmaengine 暴露。
