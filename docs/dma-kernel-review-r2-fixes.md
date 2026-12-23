# OpenTitan DMA Linux 驱动第二轮复审（R2）· PI 修复报告

2026-12-21 · 修复人 PI Agent · 待 Codex 第三轮复审

## 0. 范围、版本与独立证据

- 工作区：`<legacy-handoff-root>`
  （`$HOME/uvm-cosim/pi` 指向目录）；未改 `original/`、`target/`。
- 驱动源码 `linux-driver/vcore_dma.c`
  - SHA-256：`79676dbe5b188036f6bfc1f880033ba4c8f21f643fda7fd61d534ec4fe2c0c4a`
- 新增/更新文件：
  - `vcore_dma.c`：R2-01/02/03/04、result_head u64
  - `init.c`：支持 `/pre.ko`（R2-01 injector 预加载）
  - `check_linux_log.py`：R2-05 严格 scenario 校验
  - `run_linux_dma_test.sh`：`EXPECT_SCENARIO`
  - `tests/vcore_dma_test.c`：R2-02/R2-03 scenario 2/3、R2-04、场景子项
  - `tests/vcore_irq_inject.c`：R2-01 非终态中断注入模块
  - `tests/test_log_validator.sh`：扩展到 23 个正/负样本
  - `tests/run_dma_fix_acceptance.sh`：R2-06 证据隔离与分层快照
- **本轮新独立证据目录**（未覆盖第一轮）：
  `$HOME/uvm-cosim/logs/pi-fix-r2-2026-12-21/`
  - `SUMMARY.md`：13 组用例，全部 exit_code=0（PASS）
  - `commands.log`、`RTL-EVIDENCE.md`（R2 依据）、`source/driver/`、
    `source/tests/`（分层且包含两个 Kbuild）、`build/`（ko/init/config/SHA256）
  - `cases/<case>/{meta.txt,run.log,uart.log,sv.log}`（meta 内使用相对路径）
  - `FIX-REPORT.md`：本报告副本
- 第一轮证据 `$HOME/uvm-cosim/logs/pi-fix-2026-12-21` 保持原样：
  修复前后目录内容哈希均为
  `0c24c54b98dba229095e3eefcc3c6c4b4ea004624d14505f169855ffdd84e278`
  （87 个文件）。
- R2-06 自检日志：`$HOME/uvm-cosim/R2-06-EVIDENCE-ISOLATION.log`。
- 源机 22/22 记录未修改；目标机仍未运行 VCS/UVM 与 KDMA-14/15。

结论：**R2-01 至 R2-06 全部修复并有针对性回归证据**；第一轮 10 组基线回归
（含 dmatest 8/8、polled 4/4、16 KiB 4/4、双线程各 4/4、selftest lost-IRQ、
hardware-delay、invalid-window、validator、provider core、lifecycle）均继续
通过。

## 1. 按 R2 编号修复情况

### R2-01（阻塞）自测被非终态 IRQ 提前结束 —— 已修复

**修改**（`vcore_dma.c`）：

1. `vcore_dma_irq()`：先判断 `STATUS.DONE | STATUS.ERROR` 终态，再进入
   selftest/active 完成分支；非终态只清 `chunk_done` 和 `INTR_TEST` 锁存，
   不 `complete()` selftest。
2. 新增 `vcore_dma_selftest_prepare_irq()`：在同一 `chan->lock` 下写
   `INTR_ENABLE=0`、`STATUS=W1C`、`INTR_TEST=0`、`selftest_active=false`，
   解锁后 `synchronize_irq()` 等在途 handler；`vcore_dma_program_locked()`
   也统一清 `INTR_TEST`。
3. `vcore_dma_selftest_one()`：在同一个 `spin_lock_irqsave` 内完成 CSR 配置、
   发布 `selftest_active=true` 和写 `CONTROL.go`，消除“先 active 后 GO”窗口。
4. 只要已 `GO` 且结果失败（超时、坏状态、数据不匹配、error-path 失败），
   统一先调用 `vcore_dma_selftest_quiesce()`（屏蔽 IRQ + abort + barrier）再
   释放 coherent buffer；probe 收到错误后禁止注册。

**验证**：

- 新用例 `r2-01-selftest-irq-inject`：预加载 `vcore_irq_inject.ko`
  (`mask=7 delay_ms=2 interval_ms=10 count=3`)，SV TL-UL 延迟
  `+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000
  +TLUL_MEM_DELAY_CYCLES=1000`。
  - 日志时间戳：copy 启动 `0.885371`，注入 #1 `0.888387`、#2 `0.904046`、
    #3 `0.920129`（均在 BUSY 期间），`VCORE_DMA_SELFTEST: PASS` 直到
    `1.012819` 才出现；无提前唤醒/失败/释放，随后 dmatest `2 tests, 0 failures`。
  - selftest error-path 仍 PASS。
- 回归：`kdma-08-selftest-lostirq`、`kdma-08-selftest-hwdelay` 均 PASS，
  probe 失败不注册、重新 probe 成功。

### R2-02（阻塞）解绑/排空前未先屏蔽电平 IRQ 源 —— 已修复

**修改**：

1. `vcore_dma_remove()`：在同一 `chan->lock` 内设置 `dead=true` 并立即
   `writel(0, DMA_INTR_ENABLE)`；解锁后 `synchronize_irq(vdev->irq)` 等在途
   handler，再执行 `terminate_all()`/`synchronize()`/清状态/注销。
2. `vcore_dma_terminate_all()`：active 存在时在锁内先写
   `INTR_ENABLE=0`，再写 `CONTROL.abort`，保证普通 terminate→quiesce 前源已
   屏蔽。
3. `vcore_dma_synchronize()`：`need_drain` 时锁内置 `quiescing=true` 且写
   `INTR_ENABLE=0`，解锁后 `synchronize_irq()` 再启动 barrier。
4. 保留轮询需要的 `STATUS`（remove 不在锁内提前清 STATUS），barrier 结束后
   统一 W1C 清理；IRQ handler 对 dead/quiescing 直接返回时源已经被屏蔽。

**验证**：新用例 `r2-02-pending-irq-unbind`（test scenario 2）：

- **DONE 已挂起**：测试 `disable_irq(22)` 后发起 1 KiB 传输，轮询确认
  `pre-unbind STATUS=00000002`（DONE）且 `INTR_ENABLE=0x7`（GIC 尚未处理）；
  持通道 `device_release_driver()`：remove 后 `INTR_ENABLE==0`、unbind
  `3.91 ms`（< 2s 限制）、`enable_irq(22)` + `msleep(5)` 无 IRQ 风暴/Oops、
  回调 0、cookie `DMA_ERROR`、重绑后 copy PASS。
- **ERROR 已挂起**：同样流程，`pre-unbind STATUS=00000009`（ERROR），unbind
  `2.55 ms`，无回调、cookie `DMA_ERROR`、重绑 copy PASS。
- **BUSY 期间解绑 + INTR_TEST injector**：16 KiB 在途传输期间 kthread 持续
  写 `INTR_TEST=7`，同时解绑；unbind `0.71 ms`、源被清 0、无回调、cookie
  `DMA_ERROR`、重绑 copy PASS。
- 该用例 3 次解绑均只有 `quiesce: barrier start count=1`，无
  Oops/WARNING/panic；SV 日志 IRQ 上升沿计数收敛（无风暴）。

### R2-03（高）并发同步排空可同时进入 —— 已修复

**修改**：

- `struct vcore_dma_chan` 增加 `struct mutex sync_lock`；probe 中初始化。
- `vcore_dma_synchronize()` 入口 `might_sleep()` 后持有 `sync_lock` 直到整轮
  完成（tasklet 停止、completed callback、barrier、unmap/canceled 完成、
  `terminating` 复位）；第二调用者阻塞等待同一轮完成后发现队列空/无 drain
  直接返回；`vcore_dma_terminate_all()` 仍只用自旋锁，保持原子上下文可用。
- 锁竞争时打印 `synchronize: serialized behind active drain caller`；
  `barrier_count` 加入 `latency_stats` sysfs 便于统计屏障次数。

**验证**：新用例 `r2-03-concurrent-drain`（test scenario 3）：

- 16 KiB 在途传输 + `dma_set_unmap()`（um kref=2），
  `dmaengine_terminate_async()` 后同时启动两个 kthread：
  一个 `device_release_driver()`，一个 `dma_release_channel()`
  （进入 `dmaengine_synchronize` + `device_free_chan_resources`）；
  SV TL-UL 延迟 `+TLUL_MEM_DELAY_CYCLES=2000` 拉长重叠窗口。
- 证据日志：仅一条 `quiesce: barrier start count=1`；出现
  `synchronize: serialized behind active drain caller`（证明两个调用者重叠并
  被 mutex 串行化）；回调 0；um 引用 `2→1`（保留客户端 ref，取消路径只 unmap
  一次）；无挂死/Oops；释放通道后重绑并 copy PASS。
- 永久无响应恢复策略：OpenTitan DMA 无软件复位 CSR；若 SV/TL-UL 永久不返回，
  barrier 告警后继续等待（不返回不安全状态），需平台级复位/重启恢复；该限制
  已记录在 `RTL-EVIDENCE.md` 与源码注释。

### R2-04（高）拒绝提交时泄漏 descriptor 和附带映射 —— 已修复

**修改**：`vcore_tx_submit()` 在 `dead || terminating || quiescing` 拒绝路径
先解锁，再调用 `dma_descriptor_unmap(&desc->tx)` 释放随附 unmap 引用并
`kfree(desc)`，返回 `-ESHUTDOWN`；descriptor 不入队，不产生回调。符合
`Documentation/driver-api/dmaengine/client.rst`：submit 后客户端不得再使用
descriptor。

**验证**：scenario 0 新增 `test_submit_reject_unmap()`：
- prep 成功 → `dma_set_unmap(tx, um)`（um kref 1→2）→
  `dmaengine_terminate_async()` → `tx->tx_submit()` 返回负错误 →
  `kref_read(um)==1`（驱动释放 tx ref）→ 回调 0 → 客户端
  `dmaengine_unmap_put()` 归零 unmap → `terminate_sync()` 清理 →
  后续 basic memcpy PASS。
- 日志标记：`VCORE_DMA_TEST: rejected submit cleanup + unmap PASS`。

### R2-05（中）场景校验假通过 —— 已修复

**修改**：`check_linux_log.py --mode provider` 必须带 `--expect-scenario N`：

- 唯一 `VCORE_DMA_TEST: start scenario=N`；
- 唯一 `VCORE_DMA_TEST: PASS scenario=N`；
- 唯一 `finit_module /vcore_dma_test.ko params="... scenario=N ..." ret=0`；
- 按 scenario 0/1/2/3 校验必需核心子项（缺失/错配/重复均失败）：
  - scenario 0 包含 R2-04 marker、错误三路径、range、unmap×3、dependency、
    unacked、nonterminal/late IRQ、terminate/reuse、cancel order、cookie wrap；
  - scenario 1 包含 idle/held/inflight unbind 与 lifecycle；
  - scenario 2 包含 done-pending/error-pending/busy-injector/IRQ lifecycle；
  - scenario 3 包含 concurrent drain/lifecycle。
- `run_linux_dma_test.sh` 增加 `EXPECT_SCENARIO` 透传。
- `test_log_validator.sh` 从 12 例扩展到 **23 例**：新增 provider 正例 2 个，
  以及 9 个负例（PASS 改 99、scenario 0/1 互换×2、重复 start、重复 PASS、
  缺核心子项、加载参数 scenario 错配、缺 start、scenario 1 缺子项）。
- 证据：`cases/kdma-13-negative-log-validator/samples/summary.log`：
  `DMA08-LOG-VALIDATOR: PASS (23 cases)`。

### R2-06（高）默认重跑覆盖交付证据 —— 已修复

**修改**（`tests/run_dma_fix_acceptance.sh`）：

- 未指定 `EVID` 时使用 `mktemp -d "$EVID_BASE/pi-fix-r2-<UTC>-XXXXXX"` 新建
  唯一目录；显式 `EVID` 若已存在且非空立即退出码 2，拒绝覆盖（不再
  `rm -rf "$EVID"`）；
- `WORK` 改为 `mktemp -d "${TMPDIR:-/tmp}/dmafix-r2-work.XXXXXX"`，trap 清理，
  并行运行互不干扰；
- 证据分层保存 `source/driver/` 与 `source/tests/`（含驱动 Kbuild 和测试
  Kbuild）；`meta.txt` 使用相对路径（`uart=uart.log` 等）；
- 保存修复报告/R2-RTL 证据（存在时复制到证据根）；
- 不再重编已存在的 `dmatest.ko`（可选用已有产物），但每次重建驱动、测试
  模块、injector 和静态 init。

**自检证据**（`$HOME/uvm-cosim/R2-06-EVIDENCE-ISOLATION.log`）：

- 显式传入非空 R2 证据目录：退出码 `2`，拒绝覆盖，目录哈希不变；
- 连续两次默认执行（`EVID_BASE=/tmp/r2-double-run`）：均返回 0，生成两个
  不同目录：
  - `pi-fix-r2-20261221-073638-o4G7rf`
  - `pi-fix-r2-20261221-073702-n2M3hI`
- 两次执行前后：第一轮证据哈希保持
  `0c24c54b98dba229095e3eefcc3c6c4b4ea004624d14505f169855ffdd84e278`；
  R2 交付目录哈希保持
  `e32438c7e0245d64dc565202af1b5fc34be2406f897785d7ca8627d8faf26ba4`
  （复制本报告前）；`distinct_dirs=yes`, `round1_unchanged=yes`,
  `r2_unchanged=yes`, `R2-06 SELF-CHECK PASS`。

## 2. 其他边界说明

- **DMA-02 result ring**：`result_head` 已由 u32 改为 u64，避免 2^32 回绕时
  查询深度短暂归零；每通道保留最近 32 条完成记录（成功/失败均入环），超出
  保留范围的历史错误按 `dma_cookie_status` 退化为 COMPLETE，这是明确的保留
  策略；当前测试覆盖即时查询、取消/错误/后续成功与 cookie 回绕。
- **KDMA-14/15 未运行**：目标 kernel 为 defconfig，未启用 KASAN/
  PROVE_LOCKING/DEBUG_SPINLOCK/DMA_API_DEBUG；QEMU+Verilator 回归仍为
  `-smp 1`。证据见 `cases/kdma-14-15-not_run.txt` 与
  `build/kernel-relevant.config`。
- 未实现 SG/memset/xor/pq/inline SHA dmaengine 暴露（按第一轮建议保持
  MEMCPY 路径）。
- 所有本轮证据路径均相对 R2 证据根（`cases/<name>/...`）；第一轮证据与
  源机 22/22 保持原样。

## 3. 本轮用例清单（R2 证据目录，全部 exit_code=0）

| 用例 | 覆盖 |
|---|---|
| kdma-01-default-dmatest / polled / 16k / 2threads | 第一轮基线回归（8/8, 4/4, 4/4, 2×4/4） |
| r2-01-selftest-irq-inject | R2-01：SV delay + 3 次非终态 IRQ 注入，selftest 不提前完成，dmatest 2/2 |
| kdma-02-07-09-10-11-16-provider-core | 第一轮 provider core + R2-04 rejected submit/unmap |
| kdma-04-05-11-12-lifecycle | 第一轮 unbind/rebind lifecycle |
| r2-02-pending-irq-unbind | R2-02：DONE/ERROR pending、BUSY+injector 解绑、IRQ 源屏蔽、重绑 copy |
| r2-03-concurrent-drain | R2-03：并发 release+unbind、单 barrier、单 unmap、无回调/挂死 |
| kdma-08-selftest-lostirq / hwdelay | 第一轮 selftest 超时/reprobe 回归 |
| kdma-09-invalid-window | 第一轮 range 窗口回归 |
| kdma-13-negative-log-validator | R2-05 + DMA-08：23 个正/负日志样本 |
