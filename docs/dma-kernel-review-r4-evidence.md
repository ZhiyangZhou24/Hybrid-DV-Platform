# R4 复审修复的验证依据与 UART 收尾协议

驱动 provider 主路径本轮未改动（`vcore_dma.c` SHA-256 仍为
`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`）。
修改集中在 `tests/vcore_dma_test.c`、`init.c`、`check_linux_log.py`、
`tests/test_log_validator.sh`、`tests/fixtures/`、
`tests/run_dma_fix_acceptance.sh`。

## R4-01 超时/释放线程交接

- `conc_ctx` 增加原子 `remove_claimed` / `release_claimed`；
  `conc_remove_thread()` 在动作前 `atomic_cmpxchg(remove_claimed,0,1)`；
  `conc_release_thread()` 在调用 `dma_release_channel()` 前
  `atomic_cmpxchg(release_claimed,0,1)`，确保每轮只有一个线程接管通道释放。
- 所有退出路径在 `cleanup` 中先 `kthread_stop()` 已创建线程，线程完全退出后
  再读取最终 `release_claimed`：
  - 若 release 线程已 claim，主线程将 `chan_owned=false` 且绝不再调用
    `dmaengine_terminate_sync(chan)` / `dma_release_channel(chan)`；
  - 仅当最终 `release_claimed==0` 且 `chan_owned` 时主线程才执行
    terminate_sync + release_channel；
  - 主线程仍持有 `chan` 引用期间，线程无法“抢先释放”导致双重释放；已移交后
    主线程不再访问已移交通道。
- 新增可控交错模式 `CONC_MODE_TIMEOUT_RELEASE_RACE`（scenario 4）：
  1. main 等待 5 ms 模拟超时，确认 `action_remove/action_release` 未置位；
  2. 在超时判断之后、回收之前 `complete(&ctx.release_gate)`，释放线程
     才 claim 并执行 `dma_release_channel()`；
  3. main 等 `done_release`，再 `kthread_stop` 两个线程；
  4. cleanup 读取最终 `release_claimed==1`，跳过所有 chan 操作，仅释放
     um/buffers/page；日志标记
     `VCORE_DMA_TEST: concurrent timeout-release handoff PASS`。
- 不可恢复超时仍保持宿主超时兜底（打印 `unresolved concurrent timeout;
  waiting for host fallback` 后保持阻塞，不释放仍被访问资源）。

## R4-02 UART 关机前排空

- `init.c` 新增 `drain_and_poweroff()`：
  - `fflush(stdout/stderr)`，记录 `isatty(STDOUT_FILENO)`；
  - 对 fd 1 调用 `tcdrain(STDOUT_FILENO)`；
  - 另打开 `/dev/ttyAMA0`（`O_WRONLY|O_NOCTTY`），fd>=0 时调用
    `tcdrain(ttyfd)`，记录 fd、返回值与 errno；
  - 打印统一收尾标记：
    `[VCORE_LINUX_INIT] uart_drain stdout_isatty=... fd1_tcdrain=... errno=...
    tty_fd=... tty_tcdrain=... errno=...`
  - 再次 `tcdrain`（覆盖诊断行本身），`fsync(ttyfd)`，`usleep(150000)` 让
    PL011/TTY bottom half 与 QEMU chardev 排空，再 `sync()` +
    `reboot(RB_POWER_OFF)`。
- 实测该环境下 stdout `/dev/console` 为 tty，fd1 与 `/dev/ttyAMA0` 的
  `tcdrain` 均返回 0（`isatty=1`, `fd1_tcdrain=0`, `tty_fd=3`,
  `tty_tcdrain=0`）；UART 尾部稳定包含 latency_stats、init PASS、
  uart_drain 与 `reboot: Power down`。
- `check_linux_log.py` 保持严格：必须唯一 `uart_drain` 收尾标记
  （stdout_isatty=1，且 fd1/tty 至少一个 tcdrain=0），同时必须存在 init PASS；
  dmatest/provider 模式还必须存在 `latency_stats:`。尾部缺失仍判失败。
- 注入组连续复跑（`R4_REPEAT_RUNS` 默认 10）的原始 UART 保存在
  `cases/r4-02-uart-repeat-01..10/uart.log`；汇总
  `R4-02-UART-REPEAT-SUMMARY.log` 列出每轮 rc、UART SHA-256 与尾部三行。

## R4-03 测试模块失败清理细节

- `vcore_dma_test.c` 所有 `dma_map_page()` 站点（5 处）改为先映射、检查
  `dma_mapping_error()`，仅在成功后 `to_cnt = 1`；失败时不把无效地址计入
  `to_cnt`，`dmaengine_unmap_put()` 不会对失败地址调用 `dma_unmap_page`。
- 新增映射失败清理检查（scenario 0）：`um->to_cnt=0`、
  `um->addr[0]=DMA_MAPPING_ERROR`，`dmaengine_unmap_put()` 释放后无无效 unmap；
  日志 `VCORE_DMA_TEST: mapping failure to_cnt cleanup PASS`，成功路径的
  refcount 2→1→0 检查保持。
- 零长度 prep 意外成功分支：`tx->desc_free(tx)` 后立即 `tx=NULL`；cleanup
  只保留单一 `if (tx) { tx->desc_free(tx); tx=NULL; }` 释放点，不再先
  `dma_descriptor_unmap(tx)` 再 desc_free 或读取已释放 tx。

## 验证器独立基准（R4 复审要求）

- `tests/fixtures/` 保存 7 份完整 UART 基准：
  `default.uart.log`, `two_threads.uart.log`, `scenario0.uart.log`,
  `scenario1.uart.log`, `r2_01_injection.uart.log`, `scenario3.uart.log`,
  `scenario4.uart.log`；它们来自完整 R4 预跑并固定交付。
- `test_log_validator.sh` 默认使用 `$HERE/fixtures/`，不再依赖实际 case
  运行结果；即使某个 case UART 偶发截断，验证器单元测试仍基于完整基准独立
  判定，而主 case 自身仍会因缺失结尾被严格判失败。
- 新增负例：`36_missing_uart_tail`、`37_r2_01_missing_tail`（删除
  latency_stats/PASS/uart_drain）、`38_scenario0_missing_mapping_marker`、
  `39_scenario4_missing_handoff_marker`；验证器自测共 41 个正/负样本。

## 基线哈希与算法

```bash
(cd "$DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')
```

- 第一轮 `logs/pi-fix-2026-12-21`：
  `d6503d27dfd606770706542cc7563b4dc57ffdc4de90e5b14b697c73bac66f22`
- 第二轮 `logs/pi-fix-r2-2026-12-21`：
  `bcecda6ef517c4ebd5a65a9eeab2fc9de4391fb2d434cd031b72a3f0b7fb0223`
- 第三轮 `logs/pi-fix-r3-2026-12-21`：
  `b517b17acd0502b24e2ca3276fb9553df6deaaa8318ce5c1c8c708bd4140117a`
- 保存在 `$HOME/uvm-cosim/R4-BASELINE-HASHES.log`；R4 操作前后
  重新计算需保持一致。R4 证据根另生成相对路径 `EVIDENCE-MANIFEST.sha256`。
