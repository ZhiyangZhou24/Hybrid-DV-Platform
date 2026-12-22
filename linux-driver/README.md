# vcore Linux DMA dmaengine driver（P0-G + dmatest）

位于 `uvm-qemu-cosim-full/linux-driver/`，配套文档见
`uvm-qemu-cosim-full/docs/p0g-linux-driver.md`。

## 架构

`vcore_dma.c` 现在是一个 **Linux dmaengine provider**（单通道 `dma0chan0`），
把 OpenTitan DMA 的 CSR copy 引擎暴露为 `DMA_MEMCPY`：

- `probe`：ioremap 0x0e000000（64 KiB）、`platform_get_irq()`、`devm_request_irq()`、
  `dma_set_mask_and_coherent(32-bit)`；先执行可选直接 selftest（`self_test=1` 默认），
  再注册 `struct dma_device`。
- `device_prep_dma_memcpy()`：分配软件描述符，按 `src/dst/len` 对齐选择 1/2/4 字节
  `TRANSFER_WIDTH`；`copy_align = DMAENGINE_ALIGN_1_BYTE`。
- `tx_submit`：分配 cookie，描述符进入 `submitted` 队列；`device_issue_pending()`
  移入 `issued` 并启动队首（硬件同一时间只执行一个描述符）。
- IRQ：读 `INTR_STATE/STATUS/ERROR_CODE`，写 `STATUS=0x2e` W1C，`dma_cookie_complete()`，
  调度 tasklet；tasklet 调用 dmaengine callback、释放描述符并启动下一个。
- `device_tx_status` 用 `dma_cookie_status`；`device_terminate_all`/`device_synchronize`
  支持 dmatest 的 polled/cleanup 路径。
- 多个 dmatest 线程可共享同一通道，软件队列串行化硬件执行。

## 文件

- `vcore_dma.c` / `Kbuild`：dmaengine driver + 兼容的 probe 直接 selftest
- `init.c`：静态 initramfs `/init`；加载 `/vcore_dma.ko`，若存在 `/dmatest.ko`
  则加载并按 `/dmatest.params`（可选）运行 dmatest，等待 `/sys/module/dmatest/parameters/run`
  变为 idle 后 poweroff
- `run_linux_dma_test.sh`：启动 Verilator DMA harness + QEMU `virt`，检查
  selftest、`registered dmaengine device dma0`、dmatest `summary ... 0 failures` 和 init PASS

## 构建 dmatest 模块

目标机内核 `.config` 已启用：

```bash
$UVM_ROOT/sw/linux/scripts/config --file .build/linux-build/.config -m DMATEST
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  olddefconfig
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  drivers/dma/dmatest.ko
```

> 不要用 `M=drivers/dma modules`：该目录下其他厂商 DMA 模块（如 ti/k3-udma）
> 会因未构建依赖符号导致 modpost 失败；单目标 `drivers/dma/dmatest.ko` 可正常生成。
> 产物：`.build/linux-build/drivers/dma/dmatest.ko`。

## 运行

```bash
cd $UVM_ROOT/uvm-qemu-cosim-handoff-2026-12-20
./uvm-qemu-cosim-full/linux-driver/run_linux_dma_test.sh
# 期望：LINUX-DMA-01: PASS (qemu_rc=0)
```

默认 initramfs（`.build/linux-test/initramfs-linux.cpio.gz`）内已包含
`vcore_dma.ko` 与 `dmatest.ko`；`init.c` 默认用参数：

```
iterations=8 test_buf_size=4096 timeout=5000 verbose=1 run=1
```

覆盖测试（在 initramfs 目录放 `/dmatest.params` 后重打 cpio）：

- polled 模式：`iterations=4 test_buf_size=4096 timeout=5000 verbose=1 polled=1 run=1`
- 默认 16 KiB buffer：`iterations=4 test_buf_size=16384 timeout=5000 verbose=1 run=1`
- 双线程共享通道：`iterations=4 test_buf_size=4096 timeout=5000 verbose=1 threads_per_chan=2 run=1`

注意 `run=1` 放在参数串末尾：dmatest 的 `run` 是 `module_param_cb`，解析到它时
会立即创建通道线程，放在末尾可确保 `threads_per_chan` 等参数先生效。

## 实测结果（目标机 2026-12-21）

| 模式 | 结果 | 日志 |
|---|---|---|
| 默认 IRQ 回调，8 次随机 offset/len（4 KiB） | `summary 8 tests, 0 failures` | `.build/target-2026-12-21/linux-dmatest-run.log` |
| polled=1，4 次 | `summary 4 tests, 0 failures` | `.build/target-2026-12-21/linux-dmatest-polled.log` |
| 16 KiB buffer，4 次随机 offset/len | `summary 4 tests, 0 failures` | `.build/target-2026-12-21/linux-dmatest-16k.log` |
| threads_per_chan=2，每线程 4 次 | copy0 4/4、copy1 4/4（0 failures） | `.build/target-2026-12-21/linux-dmatest-2threads.log` |
| probe 直接 selftest（copy + error-path） | PASS | 各 UART 日志 |

## 限制 / 待补

- 仅 `DMA_MEMCPY` 单次传输；未实现 `device_prep_dma_sg` / memset / xor / pq；
  OpenTitan inline SHA 尚未通过 dmaengine 暴露。
- `device_terminate_all` 对正在执行的描述符写 CONTROL.abort 后立即释放描述符；
  产品化需等待 aborted 完成/IRQ 再释放 DMA buffer。
- 未做 runtime PM/clock/reset；当前 out-of-tree 模块会 taint kernel。
- 使用内核私有 `drivers/dma/dmaengine.h` 的 cookie/callback inline helper（Kbuild
  通过 `-I$(srctree)/drivers/dma` 引入），后续进 `drivers/misc` 时需改为树内路径。


## 第一轮 Codex 审查修复（2026-12-21）

已完成 `DMA-01`..`DMA-12` 修复，详见
`../docs/dma-kernel-review-fixes.md`（与
`$HOME/uvm-cosim/DMA-FIX-REPORT-2026-12-21.md` 相同）：

- `DMA-01/03/05/09`：abort + RTL drain barrier 的同步终止、selftest 失败传播、
  IRQ 采样/active 归属统一锁协议、仅终态完成与 `INTR_TEST` 清理；
- `DMA-02/06/11`：per-cookie 结果环、完整闭区间地址检查、按 RTL 能力分类错误并
  记录原始 STATUS/ERROR_CODE/cookie/地址；
- `DMA-04/07`：dmaengine device_release 生命周期、unbind/rebind、unmap 时机、
  `DMA_CTRL_ACK` 保留与 `dma_run_dependencies`；
- `DMA-08/10/12`：严格 UART 日志 validator + 负例自测、latency_stats sysfs、
  probe-time 只读参数与共享 CSR 配置 helper。

新增验收文件：

- `check_linux_log.py`：严格日志校验器
- `tests/vcore_dma_test.c` / `tests/Kbuild`：provider/lifecycle 验收模块
- `tests/test_log_validator.sh`：validator 负例自测
- `tests/run_dma_fix_acceptance.sh`：一键构建并保存独立证据到
  `$HOME/uvm-cosim/logs/pi-fix-2026-12-21/`

最终证据目录含 10 组用例（默认 dmatest 8/8、polled 4/4、16 KiB 4/4、双线程
2×4/4、provider core、idle/held/inflight unbind lifecycle、selftest lost-IRQ/
hardware-delay reprobe、invalid range、validator 12 个正/负样本），全部 PASS。


## 第二轮 Codex 复审（R2-01..R2-06）修复

见 `../docs/dma-kernel-review-r2-fixes.md` 与
`$HOME/uvm-cosim/DMA-FIX-REPORT-R2-2026-12-21.md`；R2 独立证据：
`$HOME/uvm-cosim/logs/pi-fix-r2-2026-12-21/`（13 组用例全部 PASS）。

- R2-01：selftest 只接受终态 IRQ；屏蔽/清旧源、同锁发布+GO、失败先 quiesce。
- R2-02：remove/terminate 在锁内先屏蔽 `INTR_ENABLE`，锁外 `synchronize_irq`；
  DONE/ERROR pending、BUSY+injector 解绑回归通过。
- R2-03：`sync_lock` mutex 串行化 sleeping synchronize；并发 release+unbind
  仅 1 次 barrier、回调 0、unmap 一次。
- R2-04：拒绝 tx_submit 时释放 descriptor 与 unmap 引用。
- R2-05：`check_linux_log.py --mode provider --expect-scenario N` 严格校验
  start/PASS/加载参数/核心子项；负例 23 个 PASS。
- R2-06：`run_dma_fix_acceptance.sh` 默认唯一 EVID、拒绝覆盖非空目录、唯一
  WORK、分层 source、相对路径 meta；连续两次运行原证据哈希不变。


## 第三轮 Codex 复审（R3-01..R3-03）修复

报告：`../docs/dma-kernel-review-r3-fixes.md` 与
`$HOME/uvm-cosim/DMA-FIX-REPORT-R3-2026-12-21.md`；独立证据：
`$HOME/uvm-cosim/logs/pi-fix-r3-2026-12-21/`（14 组用例 PASS）。

- R3-01：并发测试异常退出清理（所有权、线程先停后释放、可取消等待、宿主超时
  兜底）；scenario 4 覆盖 pre-submit / wait-timeout / second-thread-create
  三类失败清理。
- R3-02：验证器精确子项计数、R2-01 注入次数/阶段/nonterminal IRQ 计数、
  scenario 3 精确 barrier/contention 顺序；负例 37 个 PASS；injector 改用
  `system_percpu_wq`。
- R3-03：验收脚本 `set -euo pipefail`、私有 WORK 先创建、EVID 安全校验、
  无预删除、私有副本构建；`tests/test_script_safety.sh` 三项负测 PASS。


## 第四轮 Codex 复审（R4-01..R4-03）修复

报告：`../docs/dma-kernel-review-r4-fixes.md`；独立证据：
`$HOME/uvm-cosim/logs/pi-fix-r4-2026-12-21/`（14 主用例 + 10 次 UART
复跑全部 PASS，validator 41 cases）。

- R4-01：并发测试原子所有权 claim + 线程先停后判定；新增超时后/清理前释放
  交错的 controlled interleave 测试。
- R4-02：init 关机前 `tcdrain` fd1 与 `/dev/ttyAMA0`、输出 `uart_drain`、
  fsync + 150ms 延迟；连续 10 次注入组原始 UART 完整；验证器使用 fixtures
  独立基准并检查尾部协议。
- R4-03：`to_cnt` 仅统计成功映射；新增 mapping-failure 检查；零长度 prep
  意外成功 `tx` 单一释放点。


## KDMA-14/15（多 vCPU 并发与拆分调试内核，2026-12-21）

完整报告见 `../docs/kdma14-15-report.md`，证据说明见
`../docs/kdma14-15-evidence.md`；最终独立证据目录：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final3/`（116 组用例）。
provider 主路径未改，`vcore_dma.c` SHA-256 保持
`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`。

新增/更新入口：

- `run_linux_dma_test.sh`：`VCPUS=1|2|4` 使用 `-accel tcg,thread=multi -smp N`；
  `PROFILE=release|debug-kasan|debug-lockdep` 决定 debug cmdline（debug 增加
  `loglevel=7 earlycon=pl011,0x09000000`，KASAN profile 额外 `cma=0`）；
  传递 `--require-snapshots` 给 validator，记录 `qemu.argv.txt`/`run-meta.txt`。
- `tests/vcore_dma_test.c`：新增 scenario 5（跨核 submit/IRQ 角色互换，
  cookie/callback/data 与 `/proc/interrupts` 增量，`irq_force_affinity` 回退并
  校验 `effective_affinity_list`）和 scenario 6（跨核 terminate_sync +
  barrier/reuse）；scenario 3/4 记录 `CONC_CPUS` 并绑定 CPU0/1。
- `init.c`：挂载 debugfs，输出 before/after 机器可读快照（uname、CPU online、
  KASAN symbols、lockdep_stats/debug_locks、DMA-API debug 状态/计数、IRQ）。
- `check_linux_log.py`：支持 `release/debug/debug-kasan/debug-lockdep`、
  `--expect-cpus`/`--expect-xcore-rounds`/`--require-snapshots`；校验 SMP 启动
  行、CPU/IRQ/调试快照、scenario 5/6 每轮角色与 cookie/IRQ 增量；scenario 3
  单核保持 1 条 contention 严格顺序，多核允许 1..2 条且须紧邻唯一 barrier 窗口。
- `tests/run_kdma14_15_acceptance.sh`：KDMA-14/15 全矩阵（release 35 例；
  debug-kasan/debug-lockdep 各 39 例；15-C validator/safety 3 例），独立 WORK、
  每轮独立源码副本构建模块、逐例哈希实际运行文件、拒绝非空显式 EVID。
- `tests/test_kdma_script_safety.sh`：新验收脚本三项路径安全负测；
  `tests/test_log_validator.sh` 扩至 56 个正/负样本（fixtures 共 11 份）。

验收复跑（已有 O_KASAN/O_LOCK 构建树时）：

```bash
source /tmp/pi-kdma14-15-paths.sh
H=$UVM_ROOT/uvm-qemu-cosim-handoff-2026-12-20
PREP_RUN=$RUN \
DEBUG_KASAN_O=$O_KASAN KASAN_IMAGE=$O_KASAN/arch/arm64/boot/Image \
DEBUG_LOCK_O=$O_LOCK LOCK_IMAGE=$O_LOCK/arch/arm64/boot/Image \
  "$H/uvm-qemu-cosim-full/linux-driver/tests/run_kdma14_15_acceptance.sh" \
  --group all --profile all --release-repeat 3 --release-xcore 10 \
  --debug-xcore 2 --uart-repeat 10
```


## 2026-12-22 独立复审修复（KDMA-14/15 review）

完整报告：`../docs/kdma14-15-review-fix-report.md`；证据说明：
`../docs/kdma14-15-review-fix-evidence.md`；最终证据：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`
（122/122 用例 PASS，validator 70/70；final4 基线未改）。

- **生命周期**：XCORE/XTERM 上下文改堆分配；每轮先停线程、再
  `dmaengine_terminate_sync()` 排空，成功后才读数据/重读回调/释放；drain 失败
  保留上下文与缓存并 quarantine、中止后续轮次、跳过通道释放。scenario 7
  覆盖 callback-timeout、terminate-timeout、reuse-timeout、thread-create-failure。
- **XTERM 迟到访问**：独立新源 + 不同图案；复用长度 4096（旧 16384）并保留
  0xcc 哨兵；校验左右 guard、未覆盖尾段、图案、新源 guard；最终同步后重读
  old_cb_final；记录 old/reuse cookie；新增 delayed-old-callback/late-write
  负例自测与 validator 负样本。
- **XCORE trace**：驱动增加测试专用 `test_trace`（锁保护 trace ring 记录
  submit 时 active cookie 和 IRQ 有效/空/active 计数）；测试/validator 要求
  `trace_second_active_cookie == cookie0` 与 `second_submit_active_match=1`。
- **DMA debug 快照**：`init.c` 区分成功空读(`empty`)、读取失败(`missing`)与
  非空值；lockdep profile 强制全部字段可读且 `driver_filter=empty`。
- **validator**：新增 RCU stall fatal、cb CPU 在线、IRQ total 等式、逐轮设备
  IRQ 计数一致性；负样本扩至 70。
- provider 新增仅观测代码（trace ring/counters），DMA 主路径未改；新 SHA：
  `b9ae204a925998cd6c0a19ffadced5e5706015d48d484daed01501eea32cbf2d`。


## 2026-12-22 独立复审 R2 修复

报告：`../docs/kdma14-15-review-r2-fix-report.md`；证据说明：
`../docs/kdma14-15-review-r2-fix-evidence.md`；最终证据：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final6/`
（122/122 PASS，validator 82/82；final4/final5 未改）。

- **R2-01**：XCORE 四 buffer 分配失败在启动线程前走空指针安全释放分支，返回原始
  `-ENOMEM`、无提交/issue；scenario 7 注入 slot 1..4 并追加恢复 round。
- **R2-02**：scenario 7 详细记录唯一性/一致性校验（>=1 timeout、thread_err=0、
  submit_err=0、drain_rc=0、cleanup=ok、alloc slot 1..4 等）；测试模块拒绝
  submit_err；新增负例 69–77。
- **R2-03**：validator 强制 `active<=valid`、普通双拷贝 `valid=active=2`、
  `valid+empty==total`；负例 78/79。
- **R2-04**：`vcore_dma_complete_desc()` 先保存 cookie 再 `dma_cookie_complete()`，
  D trace 使用保存值；测试/validator 校验 S→Q→D cookie 链（`trace_sqd0/1`）；
  负例 80。provider 新 SHA：
  `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`。


## 2026-12-22 独立复审 R3 增量修复（仅离线验证器）

报告：`../docs/kdma14-15-review-r3-fix-report.md`；证据：
`$HOME/uvm-cosim/logs/pi-kdma14-15-review-r3-fix-20261222/`。

- 抽取共用 `validate_xcore_round_line()`，scenario 5 与 scenario 7 恢复轮共用
  双 cookie/S/Q/D/CPU/回调/数据/状态/IRQ 分项校验。
- scenario 7 强制 alloc-fail-suite PASS 与 recovery PASS 之间恰有一条
  `XCORE round=0`，并校验 marker 顺序；缺失/重复/错序/链断/IRQ 矛盾/round
  非 0 均失败。
- 验证器样本扩至 88（新增 81–86）；final6 封存 119 份 UART 直接重放
  119/119 PASS；未重跑 QEMU；final4/5/6 与 provider 未改。
