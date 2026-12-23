# R3 复审修复的测试/脚本证据与算法说明

驱动源码 SHA-256：`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`
（以证据 `build/SHA256SUMS` 为准）。OpenTitan 7433c2bb，Linux 7.4.0-rc7-gd74658b96e25。

## 证据目录树哈希算法与基线

为避免 Codex R3 复审指出的“未提供聚合算法”问题，本轮固定并保存以下算法
（保存在 `$HOME/uvm-cosim/R3-BASELINE-HASHES.log`，同时复制到 R3 证据根）：

```bash
(cd "$DIR" && find . -type f -print0 | sort -z | xargs -0 sha256sum | sha256sum | awk '{print $1}')
```

- 第一轮证据 `logs/pi-fix-2026-12-21`：
  `d6503d27dfd606770706542cc7563b4dc57ffdc4de90e5b14b697c73bac66f22`
- 第二轮证据 `logs/pi-fix-r2-2026-12-21`：
  `bcecda6ef517c4ebd5a65a9eeab2fc9de4391fb2d434cd031b72a3f0b7fb0223`
- 另在 R3 证据根生成 `EVIDENCE-MANIFEST.sha256`（相对路径 + 文件哈希），
  便于逐文件核对与复算。R3 运行前后重新计算上述基线哈希应不变。

## R3-01：并发测试异常退出清理

`tests/vcore_dma_test.c` 重写并发测试为 `test_concurrent_case(mode)`：

- 变量显式初始化（`chan=NULL`、`t_remove/t_release=NULL`、`um/page/src/dst=NULL`），
  用 `chan_owned` 明确通道所有权：正常并发路径由 release 线程调用
  `dma_release_channel()` 后主线程置 `chan_owned=false`；失败/超时路径由主线程
  停止线程后调用 `dmaengine_terminate_sync()` + `dma_release_channel()`，不会
  重复释放。
- 线程启动等待 `conc_wait_for_start()` 可取消：循环
  `wait_for_completion_interruptible_timeout(&go, 5ms)` 并检查
  `kthread_should_stop()`；延迟动作阶段按 1ms 分片检查 stop。
- 所有返回路径在释放栈上 `ctx`、coherent buffer、page、um、device ref 之前，
  先对已创建的 t_remove/t_release 调用 `kthread_stop()`；并检查/打印
  `chan_owned` 所有权的 DMA 停止与通道释放。
- 两个线程分别写 `elapsed_remove_ns` 与 `elapsed_release_ns`，不再共享
  `elapsed_ns`。
- 若正常并发动作已开始但等待超时（非注入、不可恢复），打印
  `unresolved concurrent timeout; waiting for host fallback` 并保持阻塞不释放
  仍被访问的资源，由宿主超时兜底；不会返回卸载模块或 UAF。
- 覆盖四条路径：
  1. `CONC_MODE_PRE_SUBMIT_FAIL`（scenario 4）：prep 零长度返回 NULL 的
     提交前失败，清理 um/page/buffer/channel；
  2. `CONC_MODE_WAIT_TIMEOUT`（scenario 4）：两个 worker 延迟 100ms，主线程
     等待 5ms 超时，确认 `action_remove/action_release` 均未置位后取消线程，
     主线程 terminate_sync + release_channel 清理（可恢复超时）；
  3. `CONC_MODE_FAIL_SECOND_THREAD`（scenario 4）：模拟第二个 kthread 创建
     返回 ERR_PTR，取消已创建的第一个等待线程，主线程清理通道/资源；
  4. `CONC_MODE_NORMAL`（scenario 3）：并发 `device_release_driver()` 与
     `dma_release_channel()`；单 barrier、串行化日志、回调 0、um ref 2→1、
     重绑 copy。
- 每个模式日志标记唯一；scenario 3/4 分开，scenario 3 仍只产生一对 barrier。

## R3-02：验证器严格子项、注入和屏障证据

`check_linux_log.py`：

- provider 模式按 `--expect-scenario N` 对每个必需核心子项做**精确出现次数**
  校验（scenario0 `basic memcpy PASS` 3 次，其余以及 scenario1/2/3/4 各 1 次）；
  缺失、重复（含时间戳/耗时后缀行重复）均失败。
- R2-01 专用 `--expect-injection N`：
  - 唯一 `/pre.ko` 加载，`params` 含 `count=N`、`ret=0`；
  - 唯一 `VCORE_IRQ_INJECT: schedule ... count=N`；
  - `write #1..#N` 唯一编号、掩码包含非终态位；
  - 所有注入时间戳严格位于 `VCORE_DMA_SELFTEST: copy` 时间戳之后、
    `VCORE_DMA_SELFTEST: PASS` 时间戳之前（验证发生在 selftest BUSY 阶段）；
  - `latency_stats` 中新增的 `nonterminal_irq_count` 必须 >= N（驱动在 IRQ
    handler 非终态分支计数）。
- scenario 3 专用屏障/竞争断言：
  - 唯一 `quiesce: barrier start count=1`；
  - 唯一 `quiesce: barrier done status=00000002`（DMA_STATUS_DONE 成功终态）；
  - 唯一 `synchronize: serialized behind active drain caller`；
  - 时间戳必须满足 `barrier start < serialized contention < barrier done`。
- `tests/test_log_validator.sh` 扩展至 **37 个正/负样本**（基线 23 + R2-01
  注入/阶段/计数 6 + 屏障/重复/顺序 5 + scenario4 2 + duplicate core 1）：
  - R3 复审三例：去掉注入记录、去掉屏障和竞争记录、重复 drain PASS；
  - 另含注入次数错、注入阶段错、nonterminal 计数 0、expect mismatch、
    barrier done 非成功状态、barrier 顺序颠倒、重复核心子项、scenario4 缺项。
- 注入模块 `vcore_irq_inject.c` 使用 `system_percpu_wq`（替代已弃用
  `system_wq`），构建无弃用告警。

## R3-03：脚本目录安全与受控负测

`tests/run_dma_fix_acceptance.sh`：

- `set -euo pipefail`；显式 `EVID` 在任何创建前先校验路径安全与非空拒绝
  （退出码 2）；先创建私有 `WORK`（`mktemp -d "$TMPDIR/dmafix-r3-work.XXXXXX"`），
  验证非空/存在并写入 `.dmafix-private` 标记，trap 仅在路径匹配
  `"$TMP_BASE"/dmafix-r3-work.*` 且标记存在时清理；之后才创建 `EVID`/`EVID_BASE`
  （失败立即退出，不向根目录或错误路径写入）。
- `make_base_dir()` 不再 `rm -rf` 新目录，只允许 `"$WORK"/initramfs/*`
  路径并 `mkdir -p`；所有中间目录都在本轮私有 WORK 下。
- 驱动/测试模块每次构建前复制到 `$WORK/build/driver` 与
  `$WORK/build/driver/tests`，`make M=` 指向本轮私有副本，消除并行使用同一
  源码目录时的模块构建产物竞争。
- 证据分层为 `source/driver` 与 `source/tests`（两个 Kbuild 均保存），meta
  使用相对路径；同时复制 R3 报告与 RTL 依据。
- `tests/test_script_safety.sh` 受控负测：
  1. `TMPDIR=/nonexistent/...`：`mktemp WORK` 失败，rc=1，EVID_BASE 未创建，
     无根目录写入；
  2. `EVID_BASE=/proc/dmafix-nonexistent/evid`：`mkdir` 失败，rc=2，未构建、
     无外部写入；
  3. 已存在非空 EVID：rc=2，sentinel 哈希不变。
  证据：R3 证据根 `R3-03-SCRIPT-SAFETY.log`。
- 目录/连续运行自检：显式非空 EVID 拒绝；连续两次默认运行生成两个不同目录，
  第一轮/R2 基线哈希不变；证据根 `R3-03-EVIDENCE-ISOLATION.log`、
  `EVIDENCE-MANIFEST.sha256`。

## 其余边界

- KDMA-14/15（SMP/KASAN/lockdep/DMA API debug）仍未运行，原因同前（defconfig
  未启用 debug 配置，QEMU 单核）。
- 结果历史仍保留最近 32 条完成记录（`result_head` 已是 u64）；旧错误超出
  保留窗口后退化为 COMPLETE。
- 永久无响应时 barrier 告警后继续等待，不返回不安全状态；恢复需平台级复位。
- 未实现 SG/memset/xor/pq/inline SHA dmaengine 暴露。
