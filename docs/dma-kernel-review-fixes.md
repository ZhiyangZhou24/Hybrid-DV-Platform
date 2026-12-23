# OpenTitan DMA Linux 驱动第一轮审查 · PI 修复报告

2026-12-21 · 修复人 PI Agent · 待 Codex 独立复审

## 0. 交付范围与证据目录

- 开发工作区：`<legacy-handoff-root>`
  （即 `$HOME/uvm-cosim/pi` 指向的目录）；未改 `original/`、`target/`。
- 驱动源码：`linux-driver/vcore_dma.c`
  - 当前 SHA-256：`c5e5e58c23fe3c9895fe64d96b4afd5e6793319b702ca3f21b47a2dff4c2f6d7`
  - 新增/更新：`init.c`、`check_linux_log.py`、`run_linux_dma_test.sh`、
    `tests/vcore_dma_test.c`、`tests/test_log_validator.sh`、
    `tests/run_dma_fix_acceptance.sh`
- 独立验收证据目录（本轮新建，未覆盖 Codex `logs/`）：
  `$HOME/uvm-cosim/logs/pi-fix-2026-12-21/`
  - `SUMMARY.md`：全部用例与退出码
  - `commands.log`：实际构建/运行命令
  - `build/`：驱动/测试/dmatest/init 二进制、构建日志、kernel.config、
    相关 config 摘要、SHA256SUMS
  - `source/`：本轮源码与脚本快照
  - `RTL-EVIDENCE.md`：RTL/kernel 依据（含具体行号）
  - `cases/<case>/`：每组 `meta.txt`（命令、退出码）、`run.log`、`uart.log`、`sv.log`
- 一键重跑脚本：
  `linux-driver/tests/run_dma_fix_acceptance.sh`
  （默认输出到上述证据目录；本轮实测 10/10 用例通过，返回 0）
- 源机 22/22 记录未修改；目标机仍为 standalone Verilator，未跑 VCS/UVM。

结论：**DMA-01 至 DMA-12 均已完成修复或按审查建议处理**；除 KDMA-14/15
（KASAN/lockdep/DMA API debug/SMP 扩展项，当前内核配置不支持）外，所有
KDMA 验收场景已在目标机独立跑通并保留日志。

## 1. 按 DMA 编号修复情况

### DMA-01 在途终止未证明硬件停止访问 —— 已修复

**修改位置**（`vcore_dma.c`）：

- `vcore_dma_terminate_all()`：保持原子上下文可用；在 `chan->lock` 内置
  `terminating=true`，对 active 写 `CONTROL.abort` 并置 `needs_quiesce=true`，
  按 **active → issued FIFO → submitted FIFO** 顺序把待取消描述符移入
  `chan->canceled`；不再在 terminate 阶段释放 descriptor 或乱序完成 cookie。
- `vcore_dma_synchronize()`：可睡眠阶段执行：
  1. 若仍有 active/issued/submitted 且未 terminate，先 terminate；
  2. `tasklet_kill()`，处理已完成描述符的 callback（保留完成序号）；
  3. 设置 `quiescing=true`，调用 `vcore_dma_quiesce_barrier()`；
  4. 确认硬件排空后，按 canceled 列表顺序 unmap、记录结果、完成 cookie
     （无 callback、无 dependency 执行），再清除 `terminating/quiescing`，
     允许复用。
- `vcore_dma_quiesce_barrier()`：写 abort 后等待 `STATUS.aborted`/终态，
  清 STATUS，禁用设备 IRQ，向驱动私有 4B barrier buffer 发一次 copy 并轮询
  `STATUS` 终态。依据 RTL：`dma.sv:667-674` abort 最高优先回 Idle；
  `dma.sv:147-155,270-285` 跟踪 `tlul_req_outstanding`；
  `dma.sv:689-691` DmaIdle 在 `!tlul_req_outstanding` 前不会启动新的 GO；
  `tlul_mem_shared.sv:206-211,236-242` RAM 写发生在 request 接收时、response
  之前。因此 barrier copy 完成证明旧 TL-UL response（及其写入）已全部到达。
- 超时策略：abort-wait/barrier-poll 超时只打印告警，**继续等待**，不返回
  “已安全”结论；避免 `device_synchronize()` 在未确认静止时返回。
- descriptor 仅在 barrier 完成后才 `dma_descriptor_unmap()` / `kfree()`。

**验收证据**：

- `cases/kdma-02-07-09-10-11-16-provider-core/uart.log`
  - `in-flight terminate + immediate reuse PASS`
    （16 KiB 传输中 terminate_sync，立即毒化并复用 src/dst 再拷贝校验）
  - `active/issued/submitted cancel order PASS`
  - `cookie wrap sequence 2147483646 2147483647 1` +
    `cookie wrap cancel order PASS`
  - `unmap canceled descriptor PASS`
- `RTL-EVIDENCE.md` 给出上述 RTL 行号与排空证明。
- 说明：未使用波形抓取，使用 RTL 依据 + 16 KiB 在途取消/立即复用压力测试；
  同步返回后旧访问已排空由 barrier 协议保证。

### DMA-02 错误 cookie 被查询为成功 —— 已修复

**修改位置**：

- `struct vcore_dma_result results[32]` 每通道完成结果环（受 `chan->lock`
  保护）：记录最近 32 次完成/取消的 `cookie, status, error_code, result,
  canceled`；`vcore_dma_record_result_locked()` 在 `dma_cookie_complete()`
  前写入，`device_tx_status()` 在 cookie 已完成时查环，失败/取消返回
  `DMA_ERROR`，不会污染其他 cookie；环按完成顺序覆盖，cookie 回绕由最近
  32 条覆盖语义和回绕测试覆盖。
- `vcore_dma_hw_result()` 统一决定 `callback_result` 与 `tx_status` 的结论。
- 完成路径搬到 tasklet：先 unmap/记录结果，再完成 cookie，再回调；
  普通 callback 之后查询、`callback_result`、polled 三条路径均看到失败。
- 主动取消记录 `canceled=true`，完成 cookie 但**不触发 callback**；硬件错误
  记录 `canceled=false` 且 `result != DMA_TRANS_NOERROR`，两者内部可区分。

**验收证据**（`provider-core/uart.log`）：

- `error ordinary callback -> DMA_ERROR PASS`
- `error callback_result result=3 + DMA_ERROR PASS`
- `error polled -> DMA_ERROR PASS`
- `post-error next copy PASS`（错误后下一笔成功且数据正确）
- 3 条 `descriptor error:` 原始日志给出 cookie/status/error_code/地址。

### DMA-03 自测超时后释放 buffer 并继续注册 —— 已修复

**修改位置**：

- `vcore_dma_selftest_one()`/`vcore_dma_selftest()` 返回 `int`；
  超时分支调用 `vcore_dma_selftest_quiesce()`（abort + INTR_ENABLE=0 +
  barrier 排空）后才释放 coherent buffer。
- `vcore_dma_probe()` 在 selftest 失败时打印
  `probe: self-test failed (%d), not registering dmaengine` 并通过
  `err_resources` 清理 IRQ/iomap/barrier buffers/tasklet 后返回错误，不再注册。
- 保留 probe-time 故障注入参数（均 0444）：
  `self_test_inject` bit0 = 屏蔽完成 IRQ（丢 IRQ）；`self_test_timeout_ms`
  配合 SV delay window 注入硬件延迟超时。

**验收证据**：

- 丢 IRQ：`cases/kdma-08-selftest-lostirq/uart.log`
  - `copy timeout after 500 ms ... inject=1`
  - `probe: self-test failed (-110), not registering dmaengine`
  - `expected selftest failure OK (device unbound)`
  - `delete_module vcore_dma ret=0` → 重新加载 → `VCORE_DMA_SELFTEST: PASS`
    → `registered dmaengine device dma0` → dmatest `summary 2 tests, 0 failures`
    证明重新 probe 和拷贝可用。
- 硬件延迟：`cases/kdma-08-selftest-hwdelay/uart.log`
  - SV 注入 `+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000
    +TLUL_MEM_DELAY_CYCLES=1000`，`self_test_timeout_ms=1`
  - `copy timeout after 1 ms (status=00000001 ...)`
  - 安全 aborted+barrier 后失败退出、未注册；重试加载 `timeout=20000` 后
    selftest PASS、注册成功。

### DMA-04 解绑与 DMAengine 引用生命周期不一致 —— 已修复

**修改位置**：

- `vcore_dma_dev` 改为 `kzalloc()`，`get_device(dev)` 持有平台设备引用；
  `ioremap`/`request_irq`/barrier `dma_alloc_coherent` 均为手动生命周期，不再
  随 devres 在 unbind 时提前释放。
- `device_release()`（`vcore_dma_device_release`）在 dmaengine 最终引用释放时
  才 `tasklet_kill` → `free_irq` → `tasklet_kill` → 释放 barrier/coherent →
  `iounmap` → `put_device` → `kfree_rcu(vdev)`，保证 `dma_release_channel()`
  后续访问安全。
- `vcore_dma_remove()`：设置 `dead=true` 阻止新 prep/tx_submit/issue_pending，
  `terminate_all`+`synchronize` 排空/取消，关闭硬件 IRQ 并清 STATUS，
  `device_async_device_unregister()` 后不再访问 `vdev`；若仍有客户端持有通道，
  `dma_device` 引用使 vdev/资源存活到最终 release。
- `device_free_chan_resources()` 释放残留 unacked descriptor。

**验收证据**（`cases/kdma-04-05-11-12-lifecycle/uart.log`）：

- `idle unbind/rebind copy PASS`
- `held-channel unbind/rebind copy PASS`（持有通道解绑后 prep 返回 NULL，
  release channel 后重新 probe 并拷贝成功）
- `inflight unbind/rebind copy PASS`（16 KiB 传输中解绑：取消无回调，
  cookie 为 DMA_ERROR，重绑后拷贝成功）
- `VCORE_DMA_TEST: unbind/rebind lifecycle PASS`
- 说明：测试模块调用 `device_release_driver()`，与 sysfs `unbind` 最终调用的
  driver core 路径一致；不是通过 shell 写 sysfs 文件。

### DMA-05 IRQ 快照与 active 归属竞争 —— 已修复

**修改位置**：

- `vcore_dma_irq()` 在 `chan->lock` **内**完成 `INTR_STATE`/`STATUS`/
  `ERROR_CODE` 采样、`INTR_TEST` 清理、终态判定、`STATUS` W1C、active 摘除和
  tasklet 调度；`terminate_all()`/`start_next_locked()` 也在同一锁下，避免
  旧 IRQ 采样后与新 active 交错。
- `quiescing`/`dead` 状态下 IRQ 直接返回 `IRQ_HANDLED` 且不访问状态/不完成；
  barrier 使用轮询，不依赖迟到 IRQ。
- 只有当前 active 存在且状态为 `DONE|ERROR` 才移动 active；非终态/空闲 IRQ
  不改变 active/cookie/回调。
- 清理 `INTR_TEST` 测试锁存，避免 Status 型中断的 level IRQ 风暴。

**验收证据**（`provider-core/uart.log`）：

- `nonterminal IRQ ignored PASS`（16 KiB active 期间注入 `INTR_TEST=7`，
  不提前完成；真实完成后 1 次回调、数据正确）
- `late/duplicate IRQ isolation PASS`（取消后新传输 active 时注入伪 IRQ，
  不误完成；完成后重复 IRQ 不重复回调）
- `in-flight terminate + immediate reuse PASS` 同样覆盖终止/重启交错。

### DMA-06 完整地址区间缺少检查 —— 已修复

**修改位置**：

- `vcore_dma_range_ok()` 使用 u64 检查 `len!=0`、`len<=U32_MAX`、
  `addr<=U32_MAX`、`range_base<=range_limit`、`addr>=range_base`、
  `addr+len-1<=range_limit`（覆盖回绕/末字节/闭区间上界）。
- `vcore_dma_prep_memcpy()` 对 src、dst 均检查，任何越界/零长度/回绕返回
  NULL，不启动硬件。
- `probe` 在分配/自测前校验 `range_base <= range_limit`，否则
  `probe: invalid DMA range ...` 返回 `-EINVAL`、不绑定/不注册。
- selftest 与 quiesce barrier 同样检查 buffer 和 range；barrier buffer 也要求
  落在配置窗口内，否则 probe 失败。

**验收证据**：

- `provider-core/uart.log`：`range boundaries PASS`
  （覆盖 last-byte/4bytes、base、超 1B/2B、below base、32 位回绕、len=0、
  len=u32max、dst 越界等 13 个 prep 检查）
- `cases/kdma-09-invalid-window/uart.log`：
  `probe: invalid DMA range 50000000..40000000`，
  `expected probe failure OK (device unbound)`，无 `registered dmaengine`。

### DMA-07 描述符释放与客户端契约 —— 已修复

**修改位置**：

- 正常完成、取消、未提交 `desc_free` 三条路径统一调用
  `dma_descriptor_unmap()`（内部置 `tx->unmap=NULL`，确保恰好释放一次），
  且位置在 `dma_cookie_complete()` 之前、回调之前。
- `vcore_dma_complete_desc()` 在回调之后调用 `dma_run_dependencies(&tx)`
  （cancel 路径不执行 callback/dependency）。
- 实现 `DMA_CTRL_ACK` 保留语义：callback+dependency 后，若
  `async_tx_test_ack()` 为真则释放；否则移入 `chan->unacked` 保留描述符，
  后续 `tasklet/issue_pending` 在 `async_tx_ack()` 后回收，通道释放时统一清理
  残留 unacked 描述符，避免未 ACK 描述符被过早释放/复用。
- 未实现 `DMA_CTRL_REUSE`（能力未广告），`desc_free` 路径仅处理未提交描述符。

**验收证据**（`provider-core/uart.log`）：

- `unmap completed descriptor PASS`（回调中 `tx->unmap==NULL`、
  `um->kref=1`，客户端释放最后引用后正常 unmap）
- `unmap unsubmitted desc_free PASS`（ref 2→1，再客户端释放）
- `unmap canceled descriptor PASS`（在途取消，sync 后 ref=1，无回调）
- `dependency chain PASS`（`txd_chain` A→B，A 回调先于 B，数据链正确）
- `unacked descriptor retention + ack PASS`（无 `DMA_CTRL_ACK` 提交，完成后
  描述符仍有效/未 ACK，`async_tx_ack()` 后回收并继续拷贝）

### DMA-08 回归脚本可能假通过 —— 已修复

**修改位置**：

- `init.c`：`failed` 状态贯穿全部加载/等待步骤；`load_module` 失败、
  `vcore_dma` probe 未绑定、dmatest 加载失败/等待超时、测试模块失败均输出
  `[VCORE_LINUX_INIT] RESULT: FAIL (...)`，仅全部成功才输出 PASS；支持
  `/vcore_dma.params`、`/vcore_dma_retry.params`、`/dmatest.params`、
  `/vcore_dma_test.params` 和 probe-fail/reprobe 场景。
- `check_linux_log.py`：严格校验模式：
  - `dmatest`：模块加载 ret=0、selftest PASS+error-path PASS、注册日志、
    Added/Started 线程数、每个预期线程唯一 summary 且 tests==预期、
    failures==0、result #1..N 全为 `test passed` 且无多余线程、
    `dmatest finished (run=N)`，拒绝 Oops/BUG/panic/WARNING/fatal/超时等；
  - `provider`/`probe-fail`/`selftest-fail-reprobe` 分别校验预期成功/预期失败
    marker，区分预期错误注入与意外错误（provider 允许 `descriptor error:`
    的预期硬件错误日志但拒绝 FAIL/timeout/fatal）。
- `run_linux_dma_test.sh`：传入严格 validator；支持 `CHECK_MODE`、
  `EXPECT_THREADS`（显式空值不再回退默认）、`SV_ARGS`、独立 `LOGDIR`。
- 新增 `tests/test_log_validator.sh` 负例自测。

**验收证据**：

- 正例：`cases/kdma-01-default-dmatest/run.log`、`kdma-01-polled`、
  `kdma-01-16k`、`kdma-01-2threads` 均 `LOG VALIDATION PASS` +
  `LINUX-DMA-01: PASS`。
- 负例：`cases/kdma-13-negative-log-validator/samples/summary.log`
  12 项全部符合预期：2 个正例 PASS，其余 10 个变体（另一线程失败、缺失线程、
  少跑迭代、缺 result、等待超时、模块加载失败、缺 summary、Oops/BUG/panic）
  均返回非零：`DMA08-LOG-VALIDATOR: PASS (12 cases)`。

### DMA-09 三路 IRQ 与终态完成 —— 已修复

**修改位置**：

- 驱动始终配置 `INTR_ENABLE=0x7`（done/chunk_done/error 三路开启）。
- `vcore_dma_irq()` 仅接受 `STATUS.DONE | STATUS.ERROR` 为终态；非终态时
  只清 `chunk_done`（如置位）并清 `INTR_TEST` 锁存，不完成 active。
- RTL 依据：`dma.sv:997-1013` 先判断 `transfer_byte_d >= total_data_size`
  再判断 chunk；本驱动 `CHUNK_SIZE == TOTAL_SIZE`，所以正常情况下
  `chunk_done` 不可达；仍通过 `INTR_TEST=7` 覆盖非终态 done/chunk/error 注入。

**验收证据**（`provider-core/uart.log`）：

- `nonterminal IRQ ignored PASS`（三路 INTR_TEST 位同时置位、status 非终态，
  不误完成；真实完成一次回调/数据正确）
- `late/duplicate IRQ isolation PASS`
- `RTL-EVIDENCE.md` DMA-09 节。

### DMA-10 锁粒度与延迟测量 —— 已评估/测量（保留统一锁协议）

**处理**：

- 按审查要求“不能以缩短持锁时间牺牲归属一致性”，保留 `chan->lock` 覆盖
  IRQ 采样/W1C/active 判定及 descriptor CSR 批量配置。
- 新增 `latency_stats` sysfs 属性：
  `/sys/devices/platform/e000000.vcore_dma/latency_stats`
  统计 `start_count/start_max_ns/irq_count/irq_max_ns`（持锁 MMIO 时间）。
- 实测（QEMU TCG + Verilator，`-smp 1`）：
  - `provider-core/uart.log`：`start_count=18 start_max_ns=388192
    irq_count=19 irq_max_ns=686816`
  - 四组 dmatest：`start_max_ns` 0.23–0.34 ms，`irq_max_ns` 0.19–0.68 ms
  - `lifecycle/uart.log`：`start_count=1 start_max_ns=206560
    irq_count=3 irq_max_ns=88304`
- 结论：当前测试环境下单次持锁 < 0.7 ms（约 5 次 IRQ MMIO / 14 次启动写）
  可接受；最坏阻塞上界等于 QEMU axi-proxy/SV 响应时间（SV 无响应时无上界）。
  未改变锁粒度以避免 DMA-05 竞态；详细见 `RTL-EVIDENCE.md` DMA-10 节。

### DMA-11 错误分类与原始信息 —— 已修复

**修改位置**：

- `vcore_dma_hw_result()` 按 RTL 可区分程度分类：
  - 仅 `ERR_SRC_ADDR` → `DMA_TRANS_READ_FAILED`
  - 仅 `ERR_DST_ADDR` → `DMA_TRANS_WRITE_FAILED`
  - `bus_error` / 其他配置类错误 → `DMA_TRANS_ABORTED`（通用失败，避免
    误报读写方向；与内核 `arm-dma350.c` 的通用错误用法一致）
- 对每个硬件错误 descriptor 记录：
  `descriptor error: cookie=%d status=%08x error_code=%08x result=%d src=%pad dst=%pad len=%zu width=%u`。
- RTL 依据：`dma.sv:955-957,982-984` 读写 response error 共用单一
  `DmaBusErr`；无方向位。`RTL-EVIDENCE.md` DMA-11 节。

**验收证据**：

- `provider-core/uart.log`：
  - `descriptor error: cookie=3 status=00000009 error_code=00000010 result=3 ...`
    （结果为 `DMA_TRANS_ABORTED`，非误报 READ/WRITE）
  - `error callback_result result=3 + DMA_ERROR PASS`
  - 普通 callback/polled 后 `DMA_ERROR` 且下一笔正常。

### DMA-12 probe-time 自测参数与 CSR 配置去重 —— 已修复

**修改位置**：

- `self_test`、`self_test_inject`、`self_test_timeout_ms`、`range_base`、
  `range_limit` 全部改为 `module_param(..., 0444)`，明确为 probe-time 参数，
  不再允许运行时写入。
- 抽出 `vcore_dma_program_locked()` + `vcore_dma_go()`，统一 selftest copy、
  selftest 错误路径（仅 `range_valid=false`/IRQ 差异）、dmaengine 启动和
  quiesce barrier 的 CSR 配置，减少重复。
- `range_base/range_limit` 在 probe 入口校验，`invalid DMA range` 直接失败。

## 2. KDMA 验收清单对应关系

| KDMA | 场景 | 结果 | 证据（相对 `logs/pi-fix-2026-12-21/cases/`） |
|---|---|---|---|
| KDMA-01/02 | 默认 IRQ 8/8、polled 4/4、16 KiB 4/4、双线程各 4/4 | PASS | `kdma-01-default-dmatest/`、`kdma-01-polled/`、`kdma-01-16k/`、`kdma-01-2threads/`（各含 UART/SV/run.log/meta.txt） |
| KDMA-03 | provider 硬件错误：普通 callback/polled/callback_result + 下一笔正常 | PASS | `kdma-02-07-09-10-11-16-provider-core/uart.log` 标记：error ordinary/callback_result/polled/post-error |
| KDMA-04/05/06 | 在途终止、立即复用 buffer、重启（含 active/issued/submitted、cookie 回绕） | PASS（RTL 排空依据 + 16 KiB 压力测试） | `provider-core/uart.log`：in-flight terminate + immediate reuse、active/issued/submitted cancel order、cookie wrap cancel order、unmap canceled；`RTL-EVIDENCE.md` DMA-01 节 |
| KDMA-07 | 迟到/非终态 IRQ 不误完成新传输、无重复回调 | PASS | `provider-core/uart.log`：nonterminal IRQ ignored、late/duplicate IRQ isolation |
| KDMA-08 | 自测超时：丢 IRQ、硬件延迟，安全退出且重新 probe 可用 | PASS | `kdma-08-selftest-lostirq/`、`kdma-08-selftest-hwdelay/` |
| KDMA-09 | 地址边界：合法边界通过、非法在 GO 前拒绝、无效窗口 probe 失败 | PASS | `provider-core/uart.log`：range boundaries；`kdma-09-invalid-window/` |
| KDMA-10 | active/issued/submitted 共存取消：无悬挂 cookie、无队列残留、无回调 | PASS | `provider-core/uart.log`：active/issued/submitted cancel order、cookie wrap cancel order |
| KDMA-11/12 | 空闲/持引用/传输中解绑，释放引用后 rebind 可拷贝 | PASS（测试调用 `device_release_driver`，等价 sysfs unbind 路径） | `kdma-04-05-11-12-lifecycle/` 三个 copy PASS + lifecycle PASS |
| KDMA-13 | 脚本负例：部分失败/缺失线程/少迭代/缺 result/超时/加载失败/Oops/BUG/panic | PASS（12/12） | `kdma-13-negative-log-validator/` |
| KDMA-14/15 | SMP、KASAN、lockdep、DMA API debug | **未运行**：目标 kernel defconfig 未启用 KASAN/PROVE_LOCKING/DEBUG_SPINLOCK/DMA_API_DEBUG，QEMU 现有测试 `-smp 1`；见 `build/kernel-relevant.config` 与 `cases/kdma-14-15-not_run.txt` | 不适用 |
| KDMA-16 | 附带 unmap、未 ACK、依赖链客户端 | PASS | `provider-core/uart.log`：unmap completed/unsubmitted/canceled、dependency chain、unacked descriptor retention + ack |

## 3. 对审查结论的处理说明（无异议，补充 RTL 依据）

1. **abort 无独立 IRQ**：RTL 只有 done/chunk/error 三路中断（`dma.sv:1119-1163`），
   abort 不置 done/error；因此同步排空不能等 aborted IRQ，采用 `STATUS.aborted`
   + barrier copy 轮询方案（见 DMA-01）。
2. **chunk_done 在单 chunk 不可达**：`dma.sv:997-1013` 先判 total 再判 chunk；
   驱动总设 `CHUNK_SIZE==TOTAL_SIZE`；仍开启三路 IRQ 并用 `INTR_TEST=7` 验证
   非终态不误完成（见 DMA-09）。
3. **bus_error 无读写方向**：RTL 读/写 response error 共用 `DmaBusErr`
   （`dma.sv:955-957,982-984`）；因此无法区分时映射为 `DMA_TRANS_ABORTED` 而非
   猜测 READ/WRITE，并记录原始 STATUS/ERROR_CODE/cookie/地址（见 DMA-11）。
4. **同步超时契约**：`device_synchronize()` 的 abort-wait/barrier-poll 超时后
   仅告警并继续等待，不返回不安全结论；未采用“打印日志后返回”的方式（见 DMA-01）。

## 4. 未测原因与后续

- KDMA-14/15 未运行：当前 kernel 为 defconfig，未启用 KASAN/lockdep/
  DEBUG_SPINLOCK/DMA_API_DEBUG；目标机 Verilator 回归使用 `-smp 1`。需要单独
  构建 debug kernel（耗时较长）或由有 VCS/UVM/调试内核环境补跑。
- 未实现 `device_prep_dma_sg`、memset/xor/pq、inline SHA dmaengine 暴露
  （审查建议暂缓扩展，保持 MEMCPY 路径）。
- 证据与源码快照已放入 `$HOME/uvm-cosim/logs/pi-fix-2026-12-21/`，
  供 Codex 独立复审。
