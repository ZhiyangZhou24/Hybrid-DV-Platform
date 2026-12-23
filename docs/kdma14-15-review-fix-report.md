# KDMA-14/15 独立复审（2026-12-22）· PI 修复报告

2026-12-22 · 实现人 PI Agent · 提交 Codex 复审

复审报告：`$HDVP_WORKSPACE_ROOT/KDMA-14-15-REVIEW-2026-12-22.md`
基线证据（已封存，未改动）：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`
本轮最终证据（新唯一目录）：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`

## 0. 结论摘要

- 复审提出的 **2 高 / 3 中**问题均已修复并复核；待解释现象已补足逐轮可归因计数器。
- 最终证据 `final5`：**122/122 组用例 PASS**（release 37、debug-kasan 41、
  debug-lockdep 41、15-C 3），validator 样本 **70/70**，旧/新脚本安全负测
  3/3 + 3/3。
- 新增 scenario 7 定向生命周期故障套件（callback-timeout、terminate-timeout、
  reuse-timeout、thread-create-failure 四子项），在 release 2/4 vCPU 与两个
  debug profile 2/4 vCPU 共 6 组全部 PASS。
- provider 为满足复审要求的“锁保护下 active cookie trace / 逐轮有效与空 IRQ
  计数”增加了**仅测试观测**（`test_trace` sysfs、扩展 `latency_stats`），
  DMA 主路径行为未改；`vcore_dma.c` 新 SHA-256：
  `b9ae204a925998cd6c0a19ffadced5e5706015d48d484daed01501eea32cbf2d`。
  R5 release `.config`/Image/QEMU/SIMV 与 R1–R4 旧证据树哈希仍保持不变。
- `final4` 及更早证据目录均未修改；源机 22/22 VCS/UVM 记录仍分开保留。

## 1. 复审问题逐项修复

### 1.1 高 · DMA 生命周期（tests/vcore_dma_test.c XCORE/XTERM）— 已修复

改动位置：`tests/vcore_dma_test.c` XCORE/XTERM/scenario 7。

1. **上下文改为堆分配**：`xcore_ctx`、`xterm_ctx`（含 `test_cb reuse_cb`、
   old/new buffers）全部 `kzalloc`；所有 DMA 回调参数只指向该堆上下文。仅在
   `dmaengine_terminate_sync()` 成功返回后释放；不再让回调指向本轮栈帧。
2. **统一清理顺序**：每个 round 的 `cleanup` 先 `kthread_stop()` 停止所有
   submit/terminate 线程（禁止新提交），再调用 `lifecycle_drain()`
   （`dmaengine_terminate_sync`），成功后才读取 cookie/status、校验数据、
   重读回调计数并释放 buffer/context；外层最终 terminate 仅作额外安全检查，
   不再依赖它兜底。
3. **覆盖所有异常返回路径**：
   - XCORE：线程创建失败、等待线程超时、回调超时、drain 失败；
   - XTERM：submit spawn 失败、issue 超时、terminate spawn 失败、terminate
     超时、reuse prep/submit 失败、reuse 回调超时、drain 失败。
4. **排空失败保留资源并中止后续轮次**：`lifecycle_drain()` 返回非 0 时打印
   `retaining context/buffers and aborting subsequent rounds`，设置
   `quarantined=true` 并直接返回 `-EIO`，不释放堆上下文/coherent buffer；
   外层循环因错误中止，且 `quarantined` 时跳过 `dmaengine_terminate_sync()`/
   `dma_release_channel()`。若驱动本身在 barrier 等待中阻塞（永久无响应），
   调用线程不会返回，堆上下文与 buffer 同样保持存活，由宿主超时兜底。
5. **定向故障测试（scenario 7）**：
   - `LIFECYCLE FAULT callback-timeout cleanup PASS`：XCORE 在延迟 DMA 上设置
     75 ms 回调等待，实测 timed_out0=1/timed_out1=1，停止线程→drain→安全释放；
   - `LIFECYCLE FAULT terminate-timeout cleanup PASS`：XTERM 旧 DMA active 后
     终止线程不调用 terminate（100 ms 超时），主线程停止线程→drain→验证旧
     cookie `DMA_ERROR`、`old_cb=0`；
   - `LIFECYCLE FAULT reuse-timeout cleanup PASS`：正常取消旧传输并 drain 后，
     reuse 提交后 0 ms 等待强制超时，主线程 drain→验证 old_cb_final=0、
     reuse cookie `DMA_ERROR`→释放；
   - `LIFECYCLE FAULT thread-create-failure cleanup PASS`：旧 DMA active 后
     模拟终止线程创建失败，停止 submit 线程→drain→验证清理。
   全部子项及 `LIFECYCLE FAULT SUITE PASS` 由 validator 精确计数校验。

### 1.2 高 · XTERM 迟到访问不可辨识 — 已修复

改动位置：`tests/vcore_dma_test.c` `xterm_*`、`check_linux_log.py`、
`tests/fixtures/kdma14_xterm.uart.log`、`tests/test_log_validator.sh`。

1. **独立新源 + 不同图案**：新增独立 coherent `new_src`（与旧 `src` 分开），
   复用图案 `xterm_reuse_pattern_byte = old_pattern ^ 0x5a`，与旧图案逐字节
   不同；`new_src_ok=1` 校验新源 guard（0x55）与图案未被破坏。
2. **缩短复用长度 + 双侧 guard + 未覆盖尾段**：
   - `XTERM_REUSE_LEN=4096`（旧传输 16384）；
   - 旧传输 drain 后把整个旧 dst buffer（含 guard 与旧区域）填为哨兵 `0xcc`；
   - 复用只写 `[GUARD, GUARD+4096)`，分别独立校验：
     `guard_ok=1`（左右 guard 保持 `0xcc`）、`tail_ok=1`（未覆盖尾段
     `[GUARD+4096, GUARD+16384)` 保持 `0xcc`）、`pattern_ok=1`（复用区域
     等于新图案）；
   - 记录 `reuse_len=4096`、`old_cookie`、`reuse_cookie`（要求 >0 且互异）。
3. **最终同步后重读旧回调计数**：reuse 回调完成后执行最终
   `dmaengine_terminate_sync()`，再 `msleep(10)`，重读 `old_cb_final` 并再次
   校验复用图像/新源（`final_sync_ok=1`）；日志同时记录 `old_cb`（旧传输
   drain 后）与 `old_cb_final`（最终同步后），两者均须为 0。
4. **负例**：
   - 模块内 detector 自测：模拟延迟旧回调必须被计数发现；向缩短复用图像的
     未覆盖尾段注入一个旧图案字节必须被 `tail_ok` 检测；输出
     `XTERM negative delayed-old-callback detected PASS` 与
     `XTERM negative late-write detected PASS`；
   - validator 新增样本：`old_cb_final=1`、`tail_ok=0`、复用/取消 cookie 相同
     均拒绝（样本 60–62）。
5. 14-E/15-B 的 scenario 6 已在 release 2/4 vCPU 与 KASAN/lockdep 2/4 vCPU
   全部重验通过，所有轮次 `guard_ok=tail_ok=pattern_ok=new_src_ok=
   final_sync_ok=1`。

### 1.3 中 · XCORE 交错证据 — 已修复

改动位置：`vcore_dma.c`、`tests/vcore_dma_test.c`、`check_linux_log.py`。

1. **驱动的测试专用 trace（锁保护）**：`vcore_dma_chan` 增加 32 项 trace ring
   （`seq/kind/active_cookie/cookie/status`）及复用计数；在以下位置持
   `chan->lock` 记录：
   - `tx_submit` 加入 `submitted` 时记录 `kind=S`，`active_cookie` 为当时
     `chan->active->tx.cookie`（无 active 则为 0）；
   - `issue_pending` 记录 `kind=I`；`start_next` 记录 `kind=G`；
   - IRQ 终端/非终端/空 IRQ 分别记录 `Q/N/E`，active 摘除记录 `C`；
   - 完成结果记录 `D`。
   通过只读 sysfs `test_trace` 暴露；不改变 DMA 控制/完成顺序。
2. **测试验证第二笔入队时首笔仍 active**：XCORE round 开始前记录 trace 最大
   `seq`，drain 后读取 trace，查找 `kind=S`、`seq>before`、
   `cookie==cookie1` 的事件，要求其 `active_cookie==cookie0`；日志输出
   `trace_second_active_cookie` 与 `second_submit_active_match=1`，validator
   强制校验二者及 `trace == cookie0`。这比原 `first_done`（callback 置位）
   更强：IRQ 已可先清 active 再调度 tasklet，而 trace 直接记录锁保护下的
   active cookie。
3. 2 核仍为两个提交者同 CPU、IRQ 另一 CPU 并逐轮交换；4 核 submit CPU0/1
   互换、IRQ CPU2、terminate CPU3；validator 的 2/4 核 CPU 约束保留。
4. final5 全部 20 个 XCORE 轮次 `trace_second_active_cookie == cookie0`、
   `second_submit_active_match=1`。

### 1.4 中 · 日志误通过 — 已修复

改动位置：`check_linux_log.py`、`tests/test_log_validator.sh`。

1. **RCU stall fatal 匹配**：按 Linux `kernel/rcu/tree_stall.h` 的实际消息补充
   `rcu: INFO: rcu_<x> self-detected stall on CPU`、
   `rcu: INFO: rcu_<x> detected stalls on CPUs` 及 `rcu_<x> self-detected
   stall`。
2. **回调 CPU 在线校验**：XCORE 校验 `0 <= cb_cpu0/1 < expect_cpus`；XTERM
   校验 `old_cb_cpu` 为 -1 或在线 CPU，拒绝 99 等离线值。
3. **IRQ 总数一致性**：XCORE 校验
   `irq_delta_total == irq_delta_target + irq_delta_other`；另校验逐轮设备
   计数 `dev_start/submit/issue/active_irq_delta == 2`，且
   `dev_valid_irq_delta + dev_empty_irq_delta == irq_delta_total`（见 §1.6）。
4. **新增 15-C 负例**：样本 56（rcu stall）、57（cb_cpu0=99）、58
   （irq_delta_total=99）、59（trace active 不匹配）、60（old_cb_final=1）、
   61（tail_ok=0）、62（复用 cookie 相同）、63–66（DMA debug 缺失/none/
   空字段）、67（scenario7 positive）、68（scenario7 缺 marker）。
   validator 总样本 70/70 通过；原 41 个样本保持通过。

### 1.5 中 · DMA debug 快照 — 已修复

改动位置：`init.c`、`check_linux_log.py`、fixtures 与 15-C 样本。

1. **读错误与空读分离**：新增 `read_file_all_status()`，`read()` 返回负值立即
   判为错误并返回 NULL（不再当 EOF 容忍）；新增 `read_snap_value()` 将成功
   非空值输出为原值、成功空读输出为 `empty`、打开/读取失败输出为 `missing`。
2. **`dma_debug_present` 语义收紧**：仅当 6 个 dma-api debugfs 项全部读取成功
   时为 1；任一 missing/unreadable 则 present=0 且对应字段为 `missing`。
   `driver_filter` 成功空读编码为 `empty`（不再映射为 `none`）。
3. **validator lockdep profile**：要求 `dma_debug_present=1`、
   `dma_api_disabled in (N,0)`、`dma_error_count=0`、
   `dma_driver_filter=empty`、数值项非空/非 missing 且 `free/min <= total`；
   任何缺失/unreadable/none 值失败。KASAN/release profile 不误报。
4. **实测与负例**：lockdep 快照输出
   `dma_debug_present=1 ... dma_driver_filter=empty`；15-C 样本 63（filter
   missing）、64（filter none）、65（numeric empty）、66（error_count missing）
   全部被拒绝（另有 50/51 原 disabled/error 非零样本）。

### 1.6 待解释现象 · `/proc/interrupts` 与设备端有效 IRQ 口径

- 新增逐轮设备计数（均持 `chan->lock`）：
  - `valid_irq_count`：INTR_STATE 非零、进入处理路径的 IRQ；
  - `empty_irq_count`：INTR_STATE 为零、驱动返回 `IRQ_NONE` 的 IRQ；
  - `active_irq_count`：实际将 active descriptor 移入 completed 的次数；
  - `start_count`/`submit_count`/`issue_count`；
  - 通过 `latency_stats` 扩展字段暴露，并由 test 日志逐轮记录
    `dev_start/submit/issue/valid_irq/empty_irq/active_irq_delta`。
- validator 要求正常 XCORE 每轮 `dev_valid_irq_delta +
  dev_empty_irq_delta == irq_delta_total`、`dev_active_irq_delta == 2`，
  从而可区分“内核收到一次空/重复调用”与“设备端重复完成”。
- 兼容性说明：`/proc/interrupts` 统计所有进入 handler 的调用（包括返回
  `IRQ_NONE` 的空 IRQ）；驱动 `valid/empty/active` 计数器用于分解该口径，
  不再仅凭 `/proc/interrupts` 增量判断重复完成。
- final5 的 release 2/4 vCPU 共 20 个 XCORE 轮次全部为
  `irq_delta_target=2, irq_delta_total=2, dev_valid_irq_delta=2,
  dev_empty_irq_delta=0, dev_active_irq_delta=2`，未复现 final4 round=2 的
  delta=3 现象；新增计数器与 validator 约束已就绪，若复现可直接判定是空 IRQ
  （empty=1）还是有效/重复完成（valid/active 异常）。原 final4 日志仅保留
  为历史记录，不据此判重复完成。

## 2. final5 验收结果

- **总计 122/122 PASS**：
  - release 37：14-A 3、14-B 6、14-C 4、14-D 2、14-E 22（新增 2 组
    scenario 7 lifecycle fault）。
  - debug-kasan 41：15-A 23（13 主用例 + 10 UART 复跑）、15-B 18（2/4 vCPU
    各 9 组，含新增 scenario 7）。
  - debug-lockdep 41：同 debug-kasan。
  - 15-C 3：validator（70/70 PASS）、旧脚本安全 3/3、新 KDMA 脚本安全 3/3。
- 所有 scenario 6 轮次：`old_cb=0 old_cb_final=0 old_cookie/reuse_cookie` 互异、
  `reuse_len=4096`、`guard_ok=tail_ok=pattern_ok=new_src_ok=final_sync_ok=1`。
- scenario 7 release/debug 2/4 vCPU 全部输出 4 个 fault cleanup PASS 与
  `LIFECYCLE FAULT SUITE PASS`。
- KASAN/lockdep 检测器拆分仍符合指南：
  KASAN `kasan_symbols_present=1`；lockdep `debug_locks=1`、
  `lockdep_bytes=1651`；DMA-API `present=1/disabled=N/error_count=0/
  driver_filter=empty`；组合仍为 NOT RUN。

## 3. 构建与关键哈希（final5）

- 内核镜像不变（未重新配置/构建 kernel）：
  - release Image `335aac2a...`；debug-kasan Image `c43c94c0...`；
    debug-lockdep Image `18cdbd29...`。
- init 静态二进制：
  `5e51e330c6373e501ef1ce037eff05605645b2608dd1a044eb529c43593ac346`。
- 源码 SHA-256：
  - `vcore_dma.c`：`b9ae204a925998cd6c0a19ffadced5e5706015d48d484daed01501eea32cbf2d`
  - `tests/vcore_dma_test.c`：`865d5f404bd7534f4a67a2c13a2272586bd12cd9019f092736315461b5d394cb`
  - `init.c`：`1c47a7085f04695b9561d5b8ccac00d7a8fe66dd1b7f587a4a82e4e0c528b9d7`
  - `check_linux_log.py`：`583a124594aa3e4eeea755aadc3e38937b3bd0a0cf12ac1f0c45a1527dda1953`
- 模块（每 profile 独立源码副本重编；vermagic 与对应 kernel 一致）：
  - release：`vcore_dma.ko 8b68dc9d...`、`vcore_dma_test.ko 04e851e2...`
  - debug-kasan：`vcore_dma.ko 152166e4...`、`vcore_dma_test.ko e9a4af73...`
  - debug-lockdep：`vcore_dma.ko 8d0e6f2f...`、`vcore_dma_test.ko f780ff90...`
  - 完整哈希列表见各 profile `module-sha256.txt` 与每例 `meta.txt`。

## 4. 证据与复跑

- 最终证据目录：
  `$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`
  - `cases/` 122 目录（逐例 argv/params/expected/meta/run/uart/sv/snapshots/
    initrd）；
  - `build/`、`dtb/`、`source/`、`docs/`、`SUMMARY.md`、`commands.log`；
  - `KDMA-14-15-REVIEW-FIX-REPORT.md`、`KDMA-14-15-REVIEW-FIX-EVIDENCE.md`；
  - `KDMA-14-15-REVIEW-FIX-SOURCE-DIFF.patch`（相对 final4 source 的完整 diff）；
  - `EVIDENCE-MANIFEST.sha256`（相对路径清单；自检 PASS），清单哈希写入目录外
    `$HOME/uvm-cosim/KDMA-14-15-REVIEW-FIX-MANIFEST-HASH.log`。
- 复跑命令（已有 O_KASAN/O_LOCK 树时）：

```bash
export HANDOFF_ROOT=<legacy-handoff-root>
# 先按前一份报告 §7.1 创建/确认 O_KASAN、O_LOCK
PREP_RUN=$HOME/uvm-cosim/logs/pi-kdma14-15-mnAtiaRW \
DEBUG_KASAN_O="$O_KASAN" KASAN_IMAGE="$O_KASAN/arch/arm64/boot/Image" \
DEBUG_LOCK_O="$O_LOCK" LOCK_IMAGE="$O_LOCK/arch/arm64/boot/Image" \
  "$HANDOFF_ROOT/uvm-qemu-cosim-full/linux-driver/tests/run_kdma14_15_acceptance.sh" \
  --group all --profile all --release-repeat 3 --release-xcore 10 \
  --debug-xcore 2 --uart-repeat 10
```

## 5. 未覆盖/限制

- KASAN + lockdep + DMA_API_DEBUG 同内核组合仍未运行（拆分验证，指南允许；
  组合需扩大 RAM 并同步 DTB/backend/DPI_RAM/DMA 范围/路由边界测试）。
- 未注入“driver barrier 永久无响应”以测试 drain 永久挂起（会阻塞至宿主
  超时）；代码保留堆上下文/buffer 且后续轮次不执行；非零 `terminate_sync`
  返回路径已实现 quarantine 并中止后续轮次。scenario 7 覆盖复审要求的两种
  超时（callback/terminate）并额外覆盖 reuse 超时与线程创建失败。
- 未修改 provider DMA 数据路径；新增 trace/counters 默认开启仅增加少量
  内存操作与 sysfs 只读视图。
- 源机 22/22 VCS/UVM 未在目标机重跑，旧记录保持独立。
