# R2 复审修复的 RTL / 内核依据与测试说明

OpenTitan：`$OT_DIR` commit
`7433c2bb5a488beddffcacf15f821bd194cc60f0`；内核：`$LINUX_SRC`
7.4.0-rc7-gd74658b96e25。驱动源码在修复后 SHA-256 以证据 `build/SHA256SUMS` 为准。

## R2-01：selftest 只接受终态并先屏蔽旧中断源

- `dma.sv:147-155,270-285,689-691`：`tlul_req_outstanding` 跟踪在途 TL-UL
  请求；abort 后 DmaIdle 必须等其返回才能启动新的 GO（上一轮已引用）。
- `dma.sv:1119-1163`：done/chunk/error 为 `prim_intr_hw` Status 型中断；
  `prim_intr_hw.sv` 中 Status 型 `intr_state = status_bit | test_q`，
  `INTR_TEST` 是保持型 test 锁存，写入 0 才会撤销。
- 修复：
  1. `vcore_dma_selftest_prepare_irq()` 在同一 `chan->lock` 下先写
     `INTR_ENABLE=0`、`STATUS W1C`、`INTR_TEST=0`、`selftest_active=false`，
     解锁后 `synchronize_irq()`；
  2. `vcore_dma_selftest_one()` 在同一锁内完成 CSR 编程、发布
     `selftest_active=true` 和写 `CONTROL.go`，消除“先发布 active 后 GO”窗口；
  3. `vcore_dma_irq()` 在任何 selftest 分支前先检查
     `STATUS.DONE|STATUS.ERROR`，非终态只清 `chunk_done`/`INTR_TEST` 并记录
     统计，不 complete selftest；
  4. selftest 任何在 GO 之后的失败分支（超时、坏状态、数据不匹配、error-path
     失败）都先执行 `vcore_dma_selftest_quiesce()`（abort + barrier）再释放
     coherent buffer，并把错误返回 probe 阻止注册。
- 测试 `r2-01-selftest-irq-inject`：
  - `vcore_irq_inject.ko` 作为 `/pre.ko` 先加载，参数
    `mask=7 delay_ms=2 interval_ms=10 count=3`；
  - SV TL-UL 注入 `+TLUL_MEM_DELAY_BASE=40000000
    +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000`；
  - UART 证据中注入 #1 在 selftest copy 启动前/启动边沿，#2、#3 在 selftest
    BUSY 期间（时间戳在 copy 开始与 PASS 之间）；selftest 未提前唤醒/失败，
    最终 `VCORE_DMA_SELFTEST: PASS`，随后 dmatest 2/2 通过。
  - 同时回归 `kdma-08-selftest-lostirq`（丢 IRQ）与
    `kdma-08-selftest-hwdelay`（超时恢复/reprobe）。

## R2-02：中断源屏蔽先于所有权切换

- 根因：旧 `remove()` 先 `dead=true`，IRQ handler 对 dead 直接
  `IRQ_HANDLED` 返回，而设备 `INTR_ENABLE` 仍为 0x7 且 GIC 为电平触发；
  DONE/ERROR 已挂起时会反复重入。旧 `terminate_all()` 在 abort 前也未屏蔽源。
- 修复：
  1. `vcore_dma_remove()` 在同一 `chan->lock` 中设置 `dead=true` 且
     `writel(0, INTR_ENABLE)`，解锁后 `synchronize_irq()` 等在途 handler，
     再 `terminate_all`/`synchronize`/清状态/注销；
  2. `vcore_dma_terminate_all()` 在 active 存在时于锁内先
     `writel(0, INTR_ENABLE)` 再写 `CONTROL.abort`；
  3. `vcore_dma_synchronize()` 在 `need_drain` 时锁内设置 `quiescing=true` 且
     写 `INTR_ENABLE=0`，解锁后 `synchronize_irq()` 再执行 barrier；
  4. helper 统一清 `INTR_TEST`，避免 Status 型 test 锁存造成 level IRQ 风暴。
- 测试 `r2-02-pending-irq-unbind`（test scenario 2）：
  - **done-pending**：测试模块 `disable_irq(22)` 后在通道上发起 1 KiB 正常传输，
    轮询 STATUS 确认 DONE 已置位、INTR_ENABLE=0x7、GIC 尚未处理；持通道
    `device_release_driver()`；检查 INTR_ENABLE 被清 0、unbind 耗时
    (~4ms < 2s)、再 `enable_irq(22)` 并睡眠 5ms 无 storm、回调 0、cookie
    DMA_ERROR、释放通道/重绑/copy PASS。
  - **error-pending**：同上但源地址 `0x40a00000` 触发 TL 错误，预解绑
    `STATUS` 含 ERROR 位；解绑/重绑/copy PASS。
  - **BUSY unbind + INTR_TEST injector**：16 KiB 在途传输期间启动 kthread 持续
    写 `INTR_TEST=7`，同时 `device_release_driver()`；检查源已屏蔽、unbind
    ~0.6ms、无 callback/cookie DMA_ERROR、重绑/copy PASS。
  - 每轮解绑日志含 `quiesce: barrier start count=1`/`done`；SV 日志 IRQ 上升沿
    无风暴（计数见证据日志）。

## R2-03：同步排空单执行者

- 根因：`device_free_chan_resources()` 与 `remove()` 可并发调用
  `vcore_dma_synchronize()`；旧实现取 `needs_quiesce` 后解锁，两个调用者可能
  同时发 barrier/清终态/抢 canceled 列表。
- 修复：
  - 新增 `chan->sync_lock` mutex，`vcore_dma_synchronize()` 全程持锁；
    第二调用者等待第一轮完成后发现队列空/无 drain 直接返回；`terminate_all`
    仍只使用自旋锁，原子上下文可用。
  - 锁争用时打印 `synchronize: serialized behind active drain caller`；
    `barrier_count` 纳入 `latency_stats` sysfs 以便核对。
- 测试 `r2-03-concurrent-drain`（test scenario 3）：
  - 通道上发起 16 KiB 传输并附加 `dma_set_unmap()`（um kref=2），
    `dmaengine_terminate_async()` 后同时启动两个 kthread：一个调用
    `device_release_driver()`，一个调用 `dma_release_channel()`（内部进入
    `dmaengine_synchronize` + `device_free_chan_resources`）；SV TL-UL 延迟
    `+TLUL_MEM_DELAY_CYCLES=2000` 拉长 barrier 窗口以确保重叠；
  - 证据检查：日志仅一条 `quiesce: barrier start count=1`，含
    `synchronize: serialized behind active drain caller`；回调 0；um 引用
    2→1（取消只 unmap 一次）；无挂死；重绑后 copy PASS。
- 永久无响应恢复策略：OpenTitan DMA 无软件复位 CSR；若 SV/TL-UL 永久不返回，
  `vcore_dma_quiesce_barrier()` 在告警后继续等待（不返回不安全状态），需要
  平台级复位/重启恢复；该限制记录在报告与注释中。

## R2-04：拒绝 tx_submit 时回收 descriptor/mapping

- `Documentation/driver-api/dmaengine/client.rst`：submit 之后客户端不得再使用
  descriptor。`vcore_tx_submit()` 在 `dead/terminating/quiescing` 拒绝路径解锁后
  调用 `dma_descriptor_unmap(&desc->tx)` 并 `kfree(desc)`；不进入队列、无回调。
- 测试：scenario 0 的 `test_submit_reject_unmap`
  - prep 成功 → `dma_set_unmap(tx, um)`（kref 1→2）→
    `dmaengine_terminate_async()` → `tx->tx_submit()` 返回负错误 →
    `kref_read(um)==1`（驱动释放唯一 tx ref）→ 回调 0 → 客户端
    `dmaengine_unmap_put()` 归零 unmap → `terminate_sync()` 清理 →
    后续 basic memcpy PASS；日志标记 `rejected submit cleanup + unmap PASS`。

## R2-05：严格场景校验

- `check_linux_log.py --mode provider --expect-scenario N`：
  - 强制唯一 `VCORE_DMA_TEST: start scenario=N`；
  - 强制唯一 `VCORE_DMA_TEST: PASS scenario=N`；
  - 强制唯一 `finit_module /vcore_dma_test.ko params="... scenario=N ..." ret=0`；
  - 按 scenario 0/1/2/3 校验必需核心子项（缺项/错配/重复均失败）。
- `test_log_validator.sh` 扩展至 23 个正/负样本：包含 PASS 改为 99、
  scenario 0/1 互换、重复 start/PASS、缺核心子项、加载参数 scenario 不匹配、
  缺 start、scenario 1 缺子项等，全部符合预期。
- 备注：结果环 `result_head` 由 u32 改为 u64，避免 2^32 回绕时查询深度短暂
  归零；仍保留最近 32 条完成记录（成功/失败均入环；旧错误超出环后按
  `dma_cookie_status` 退化 COMPLETE，这是文档化的保留策略）。

## R2-06：验收脚本证据隔离

- `run_dma_fix_acceptance.sh`：
  - 未指定 `EVID` 时用 `mktemp -d "$EVID_BASE/pi-fix-r2-<UTC>-XXXXXX"` 创建
    唯一目录；显式 `EVID` 若已存在且非空则退出码 2 拒绝覆盖；
  - 不再 `rm -rf "$EVID"`；中间文件用
    `mktemp -d "${TMPDIR:-/tmp}/dmafix-r2-work.XXXXXX"` 唯一 WORK，退出 trap
    清理；并行运行互不干扰；
  - 证据 `source/driver/` 与 `source/tests/` 分层复制，两个 Kbuild 都保存；
    meta 使用相对路径；同时复制修复报告与 RTL 证据。
- 自检：对已交付 R2 证据目录重复执行显式 `EVID` 必须拒绝且哈希不变；
  连续两次默认执行创建两个不同目录，原目录哈希不变；第一轮
  `logs/pi-fix-2026-12-21` 哈希保持 `0c24c54b98dba229...` 不变。
