# OpenTitan DMA Linux 驱动第四轮复审（R4）· PI 修复报告

2026-12-21 · 修复人 PI Agent · 待 Codex 第五轮复审

## 0. 范围、版本与独立证据

- 工作区：`<legacy-handoff-root>`
  （`$HOME/uvm-cosim/pi` 指向目录）；未改 `original/`、`target/`。
- DMA provider 主路径本轮未改；`vcore_dma.c` SHA-256 保持
  `de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`。
- 本轮修改集中在测试模块与验收/取证工具：
  - `tests/vcore_dma_test.c`：R4-01 原子所有权交接/超时释放交错、R4-03 映射与
    描述符释放修复、mapping-failure 检查；
  - `init.c`：R4-02 `drain_and_poweroff()`（tcdrain/uart_drain/延迟/reboot）；
  - `check_linux_log.py`：UART 收尾协议、新子项、R4 错误日志、严格判定；
  - `tests/test_log_validator.sh` + `tests/fixtures/`：独立完整基准、41 个
    正/负样本；
  - `tests/run_dma_fix_acceptance.sh`：默认连续 10 次注入组复跑、fixtures
    复制、R4 文档复制；
- **本轮新独立证据目录**（前三轮原样保留）：
  `$HOME/uvm-cosim/logs/pi-fix-r4-2026-12-21/`
  - `SUMMARY.md`、`commands.log`、`RTL-EVIDENCE.md`（R4 依据）、
    `source/driver/`、`source/tests/`（含 `fixtures/`）、`build/`、
    `cases/<case>/{meta.txt,run.log,uart.log,sv.log}`、`FIX-REPORT.md`
  - `R4-02-UART-REPEAT-SUMMARY.log`（10 轮原始 UART 哈希与尾部）
  - `R4-03-SCRIPT-SAFETY.log`、`R4-03-EVIDENCE-ISOLATION.log`、
    `R4-BASELINE-HASHES.log`、`EVIDENCE-MANIFEST.sha256`
- 证据树哈希算法（与 R3 相同，已保存 `R4-BASELINE-HASHES.log`）：
  ```bash
  (cd "$DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')
  ```
  - 第一轮 `logs/pi-fix-2026-12-21`：
    `d6503d27dfd606770706542cc7563b4dc57ffdc4de90e5b14b697c73bac66f22`
  - 第二轮 `logs/pi-fix-r2-2026-12-21`：
    `bcecda6ef517c4ebd5a65a9eeab2fc9de4391fb2d434cd031b72a3f0b7fb0223`
  - 第三轮 `logs/pi-fix-r3-2026-12-21`：
    `b517b17acd0502b24e2ca3276fb9553df6deaaa8318ce5c1c8c708bd4140117a`
  - 上述三轮目录在 R4 操作前后重新计算哈希均不变。
- 源机 22/22 未改；KDMA-14/15（SMP/KASAN/lockdep/DMA API debug）仍未运行
  （defconfig 未启用相应 debug 配置，QEMU `-smp 1`）。

结论：**R4-01 至 R4-03 已修复**；R4 证据包含 14 组主验收用例 + 10 组
r2-01 注入组连续复跑（共 24 组，全部 exit_code=0），验证器 41 个正/负样本
全部符合预期，脚本安全负测 3/3 PASS。

## 1. 按 R4 编号修复情况

### R4-01（高）超时/释放线程交接仍可能双重释放 —— 已修复

**修改位置**：`tests/vcore_dma_test.c` `conc_ctx`、`conc_remove_thread()`、
`conc_release_thread()`、`test_concurrent_case()`。

修复要点：

1. **原子所有权 claim**：`conc_ctx` 增加 `remove_claimed`、`release_claimed`。
   释放线程在动作前通过 `atomic_cmpxchg(&release_claimed, 0, 1)` 声明通道
   释放所有权，只有成功者调用 `dma_release_channel()`；remove 线程同理使用
   `remove_claimed`。
2. **先停线程，再依据最终动作决定所有权**：所有返回路径在 `cleanup` 中先
   `kthread_stop()` 两个已创建线程，线程完全退出后才读取
   `atomic_read(&ctx.release_claimed)`：
   - 若最终 `release_claimed != 0`：主线程立即将 `chan_owned=false`，绝不
     再对原 `chan` 调用 `dmaengine_terminate_sync()` /
     `dma_release_channel()`，只做 um/buffer/page 释放；
   - 若最终 `release_claimed == 0` 且 `chan_owned == true`：主线程才执行
     terminate_sync + release_channel；
   - 正常路径停止线程后也断言 `release_claimed == 1`，否则失败。
3. **可控交错验证**：新增 `CONC_MODE_TIMEOUT_RELEASE_RACE`（scenario 4）：
   - 主线程先等待 5 ms 判定超时，确认 `action_remove/action_release` 均未置位；
   - 在超时判断之后、回收之前 `complete(&ctx.release_gate)`，释放线程这时才
     被允许 claim 并执行 `dma_release_channel()`（动作发生在超时采样之后、
     cleanup 之前）；
   - 主线程等待 `done_release`，再停止两个线程；cleanup 读取最终
     `release_claimed==1` 并跳过所有 chan 操作；
   - 日志标记 `VCORE_DMA_TEST: concurrent timeout-release handoff PASS`；
     um ref 2→1、回调 0、无二次释放/Oops。
4. **注入超时分支**：停止线程后再次检查 `action_remove/release_claimed`，若
   有动作发生即判错；cleanup 仍依据最终 claim 决定是否释放通道。
5. **不可恢复超时**：保持宿主超时兜底（输出
   `unresolved concurrent timeout; waiting for host fallback` 后保持阻塞，
   不释放仍被访问的资源）。

**证据**：

- `cases/r3-01-failure-cleanup/uart.log`（scenario 4）：
  - `concurrent pre-submit failure cleanup PASS`
  - `concurrent wait-timeout cancellation cleanup PASS`
  - `concurrent second-thread-create failure cleanup PASS`
  - `concurrent timeout-release handoff PASS`
  - `concurrent failure-cleanup suite PASS`
- `cases/r2-03-concurrent-drain/uart.log`（scenario 3 正常并发）保持单
  barrier/contention/重绑 copy PASS。

### R4-02（中）关机前 UART 证据偶发缺失 —— 已修复并连续复跑验证

**修改位置**：`init.c` 新增 `drain_and_poweroff()`；`run_linux_dma_test.sh`
沿用严格 validator；`check_linux_log.py` 增加收尾协议校验。

修复要点：

1. **输出 fd 排空**：
   - `fflush(stdout/stderr)` 后对 fd 1 调用 `tcdrain(STDOUT_FILENO)` 并记录
     `isatty`、返回值、errno；
   - 打开 `/dev/ttyAMA0`（`O_WRONLY|O_NOCTTY`），对 tty fd 再调用 `tcdrain()`
     并记录 fd/返回值/errno；
   - 打印统一收尾标记：
     `[VCORE_LINUX_INIT] uart_drain stdout_isatty=1 fd1_tcdrain=0 errno=0
     tty_fd=3 tty_tcdrain=0 errno=0`；
   - 再次 `tcdrain` 覆盖该诊断行本身，`fsync(ttyfd)`，`usleep(150000)` 等待
     PL011/TTY bottom half 与 QEMU chardev 排空，最后 `sync()` +
     `reboot(RB_POWER_OFF)`。
2. **严格校验**：`check_linux_log.py` 要求唯一 `uart_drain` 标记、
   `stdout_isatty=1`、fd1/ttyAMA0 至少一个 `tcdrain=0`，并继续要求 init PASS
   （dmatest/provider 还要求 `latency_stats:`）；UART 尾部缺失仍判失败。
3. **连续复跑注入组至少 10 次**：验收脚本 `R4_REPEAT_RUNS`（默认 10）循环执行
   `r2-01-selftest-irq-inject`（SV TL-UL 延迟 1000 cycles、3 次 INTR_TEST
   注入），逐轮保存原始 `uart.log`/`sv.log`/`run.log`/`meta.txt` 到
   `cases/r4-02-uart-repeat-01..10/`，并生成
   `R4-02-UART-REPEAT-SUMMARY.log`（每轮 rc、UART SHA-256、尾部
   latency_stats/PASS/uart_drain 三行）。10/10 均 PASS。
4. **验证器单元测试独立基准**：`tests/fixtures/` 固定保存 7 份完整 UART
   基准（default/two_threads/scenario0/scenario1/r2_01_injection/scenario3/
   scenario4）；`test_log_validator.sh` 默认使用 fixtures，不再依赖实际 case
   运行结果（UART 偶发截断会被主 case validator 严格拒绝，但不会连带破坏
   验证器自测）。fixtures 同时放入证据 `source/tests/fixtures/`。

**证据**：

- `R4-02-UART-REPEAT-SUMMARY.log`：10 轮均 `rc=0`，每轮 uart SHA-256 与尾部
  `latency_stats`/`PASS`/`uart_drain` 三行齐全；
- `cases/r4-02-uart-repeat-01..10/uart.log` 保留原始 UART（含三次
  `VCORE_IRQ_INJECT: write`、`nonterminal_irq_count=3`、selftest PASS、
  dmatest 2/2、latency_stats、PASS、uart_drain）。
- 验证器 41 个样本包含 `36_missing_uart_tail`、`37_r2_01_missing_tail`
  （删除 latency_stats/PASS/uart_drain 均失败）。

### R4-03（中）测试模块另有两类失败清理错误 —— 已修复

**修改位置**：`tests/vcore_dma_test.c`。

修复要点：

1. **to_cnt 仅统计成功映射**：全部 5 处 `dma_map_page()` 站点改为先映射、
   检查 `dma_mapping_error()`，仅在成功后设置 `to_cnt=1`；映射失败时
   `to_cnt` 保持 0，`dmaengine_unmap_put()` 不会对失败地址调用
   `dma_unmap_page()`（避免无效 unmap）。
2. **映射失败清理检查**：`test_unmap_lifecycle()` 新增场景：
   `um->to_cnt=0; um->addr[0]=DMA_MAPPING_ERROR; dmaengine_unmap_put(um);`
   释放成功且无无效 unmap；日志
   `VCORE_DMA_TEST: mapping failure to_cnt cleanup PASS`；原有成功路径
   completed/unsubmitted/canceled 的 refcount 平衡检查保留。
3. **零长度 prep 意外成功的单一释放点**：若 `dmaengine_prep_dma_memcpy()` 对
   len=0 意外返回描述符，立即 `tx->desc_free(tx); tx=NULL;`，随后仅报告断言
   失败；cleanup 统一只有一处 `if (tx) { tx->desc_free(tx); tx=NULL; }`，
   不再提前 `dma_descriptor_unmap(tx)` 或读取已释放描述符。

**证据**：

- `cases/kdma-02-07-09-10-11-16-provider-core/uart.log`（scenario 0）：
  `mapping failure to_cnt cleanup PASS` 且原有 `unmap completed/unsubmitted/
  canceled descriptor PASS`、`rejected submit cleanup + unmap PASS` 全部保留。
- `cases/r3-01-failure-cleanup/uart.log`（scenario 4）：pre-submit 失败分支
  正常清理；validator scenario0 必需子项计数包含 mapping-failure 标记，
  负例 `38_scenario0_missing_mapping_marker` 被拒绝。

## 2. 本轮用例与证据清单

R4 证据根（相对路径，manifest 见 `EVIDENCE-MANIFEST.sha256`）：

- 主验收 14 组（全部 exit_code=0）：
  - 基线 4 组：`kdma-01-{default-dmatest,polled,16k,2threads}`
  - 注入/功能：`r2-01-selftest-irq-inject`、
    `kdma-02-07-09-10-11-16-provider-core`、
    `kdma-04-05-11-12-lifecycle`、`r2-02-pending-irq-unbind`、
    `r2-03-concurrent-drain`、`r3-01-failure-cleanup`、
    `kdma-08-selftest-{lostirq,hwdelay}`、`kdma-09-invalid-window`
  - 验证器：`kdma-13-negative-log-validator`（41 cases PASS）
- R4-02 UART 复跑 10 组：`r4-02-uart-repeat-01..10`（全部 exit_code=0，
  原始 UART/SV 日志保留；汇总 `R4-02-UART-REPEAT-SUMMARY.log`）

## 3. 未覆盖条件与边界

- KDMA-14/15（SMP/KASAN/lockdep/DMA API debug）仍未运行（配置同前）。
- 永久无响应 barrier 继续等待、需平台复位恢复；结果历史仍保留最近 32 条
  完成记录；未实现 SG/memset/xor/pq/inline SHA 暴露（provider 主路径本轮
  未改）。
- UART 排空依赖目标内核/PL011 tty 的 `tcdrain` 支持；日志已记录实际
  `isatty`/tcdrain 返回值（当前环境 fd1 与 `/dev/ttyAMA0` 均返回 0），若目标
  环境 tcdrain 不支持，仍有 150 ms 延迟与实际返回值可诊断；验证器要求至少
  一个 fd tcdrain=0 且尾部标记完整。
