# KDMA-14/15 独立复审 R2 · PI 修复报告

2026-12-22 · 实现人 PI Agent · 提交 Codex R3 复审

复审报告：`$HDVP_WORKSPACE_ROOT/KDMA-14-15-REVIEW-R2-2026-12-22.md`
封存基线（未改动）：
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`
本轮最终证据（新唯一目录）：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final6/`

## 0. 结论摘要

- R2-01 至 R2-04 全部修复；OBS-01 保持历史未复现，新增计数口径不变。
- final6：**122/122 组用例 PASS**（release 37、debug-kasan 41、
  debug-lockdep 41、15-C 3）；validator 样本 **82/82 PASS**；旧/新目录安全
  脚本 3/3 + 3/3 PASS。
- 因 R2-04 修改 provider 完成事件 trace，已重新执行 release、
  debug-kasan、debug-lockdep 三套回归（各 profile 独立源码副本重编模块）。
- provider 新 SHA-256（仅 trace 修复，不改 DMA 数据/完成语义）：
  `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`。
- final4/final5 封存证据及 R1–R4 旧证据哈希未变；R5 内核 Image/QEMU/SIMV
  未变。

## 1. R2-01（高）XCORE 分配失败后的空指针风险 — 已修复

改动位置：`tests/vcore_dma_test.c` `xcore_run_round()`、
`xcore_free_req_bufs()`、`xcore_verify_bufs()`、scenario 7。

1. **分配阶段独立早退**：四个 coherent buffer 分配点依次为
   `r0->src / r0->dst / r1->src / r1->dst`；分配循环记录 `alloc_ok`、
   `alloc_attempt`。任一失败立即进入 `alloc_fail_cleanup`：
   - 此时尚未创建任何提交线程、未调用 `tx_submit/issue_pending`；
   - 仅对实际已分配的非空指针调用 `dma_free_coherent`，`xcore_free_req_bufs`
     返回实际释放数并置空指针；
   - 校验 `alloc_freed == alloc_ok`、四个请求指针均为 NULL、driver
     `submit_delta=0` 与 `issue_delta=0`；
   - 日志输出
     `XCORE FAULT alloc-fail slot=N err=-12 alloc_ok=.. alloc_freed=.. submit_delta=0 issue_delta=0 cleanup=ok`；
   - 返回**原始错误 `-ENOMEM`（-12）**，不进入 verify、不启动线程、不排空。
2. **其他失败路径仍按安全顺序**：spawn/wait 失败仍然停止已创建线程 →
   `lifecycle_drain()` 成功 → 才根据 buffer 非空状态决定是否校验；`xcore_verify_bufs`
   本身也加 `if (!s || !d) return false` 空指针保护。
3. **四处故障注入**：scenario 7 依次注入 slot=1..4（r0.src、r0.dst、r1.src、
   r1.dst）分配失败，逐项要求返回 -ENOMEM、cleanup=ok、无提交/issue，并在
   四次失败之后执行一个正常 XCORE 恢复 round（`alloc-fail recovery round PASS`），
   验证通道与资源可继续正常工作。release 2/4 vCPU 与 debug-kasan/debug-lockdep
   2/4 vCPU 共 6 组 scenario 7 全部 PASS，validator 逐项校验四行 detail 唯一、
   slot 覆盖 1..4、`alloc_freed==alloc_ok`、`submit_delta=issue_delta=0`。
4. **validator 负例**：样本 76（缺 slot3 detail）、77（slot2 矛盾 submit/cleanup）
   均被拒绝。

## 2. R2-02（中）scenario 7 详细记录与 PASS 冲突 — 已修复

改动位置：`tests/vcore_dma_test.c`、`check_linux_log.py`、
`tests/test_log_validator.sh`。

1. **测试模块拒绝 submit_err**：XCORE callback-timeout 故障分支计算
   `submit_bad = r0->submit_err || r1->submit_err`，并把它纳入返回值，任一提交
   失败即返回 -EINVAL；详细行增加
   `submit_err0/submit_err1`，并记录 `thread_err/drain_rc/cleanup`。
2. **详细记录唯一且一致**：validator 对 scenario 7 强制：
   - `XCORE FAULT callback-timeout` 行**恰好 1 条**；
     `timed_out0+timed_out1 >= 1`、`thread_err=0`、`submit_err0=0`、
     `submit_err1=0`、`drain_rc=0`、`cleanup=ok`；
   - `XCORE FAULT alloc-fail` 行恰好 4 条且 slot 为 1..4；每个
     `err=-12`、`alloc_ok=slot-1`、`alloc_freed=alloc_ok`、
     `submit_delta=0`、`issue_delta=0`、`cleanup=ok`；
   - `XTERM FAULT kind=terminate-timeout/thread-create-failure` 各恰好 1 条：
     `fault_seen=1`、`old_cb=0`、`cookie_status=DMA_ERROR`、`drain_rc=0`、
     `cleanup=ok`；`kind=reuse-timeout`：`fault_seen=1`、`old_cb_final=0`、
     `reuse_status=DMA_ERROR`、`drain_rc=0`、`cleanup=ok`。
3. **新增负例**：
   - 69（复审原变体：timed_out 全 0 + drain_rc=-5 仍保留 PASS marker）；
   - 70（缺 callback 详细行）、71（重复详细行）；
   - 72（submit_err0=-5）、73（cleanup=bad）；
   - 74（缺 XTERM 详细行）、75（XTERM 矛盾 drain/cleanup）；
   - 76/77（alloc-fail 缺失/矛盾）。
   原 70 个样本全部保持通过，总数 82/82。

## 3. R2-03（中）IRQ 分项自相矛盾 — 已修复

改动位置：`tests/vcore_dma_test.c`、`check_linux_log.py`。

1. validator 对 scenario 5 每轮解析
   `dev_valid_irq_delta/dev_empty_irq_delta/dev_active_irq_delta` 并强制：
   - `0 <= active <= valid`；
   - 普通双拷贝轮次 `valid == active == 2`；
   - `valid + empty == irq_delta_total`（与 `/proc/interrupts` 总增量一致）；
   - `empty` 可非零并会在日志中单列（作为额外空 IRQ 调用），但额外**有效**
     IRQ（valid>2）直接失败，要求单列原因。
2. 测试模块 `checks_ok` 同样加入 `dev_valid_d == 2 && dev_active_d == 2 &&
   dev_empty_d >= 0`。
3. 新增负例：78（把首轮 valid/empty 改为 0/2，保留 active=2，仍失败）、79
   （valid=3/empty=0/active=2，额外有效 IRQ 无原因，失败）。
4. final6 release 2/4 vCPU 全部 XCORE 轮次均为 valid=2、active=2、empty=0。

## 4. R2-04（中）完成事件丢失 cookie — 已修复

改动位置：`vcore_dma.c` `vcore_dma_complete_desc()`；
`tests/vcore_dma_test.c` trace 校验。

1. **保存完成前 cookie**：进入锁内先 `dma_cookie_t cookie = desc->tx.cookie;`，
   执行 `vcore_dma_record_result_locked`（使用原 cookie）后再
   `dma_cookie_complete()`（内核会清零 `tx.cookie`），随后用保存值记录
   `kind=D` trace 事件。
2. **测试验证 S/Q/D 按 cookie 关联**：读取本轮 trace 缓冲，对每个正常请求
   cookie 查找 `kind=S`、`kind=Q`、`kind=D` 事件（要求 `seq > before`、事件
   `cookie` 完全相同且 `S < Q < D`）；日志输出 `trace_sqd0`、`trace_sqd1`；
   `checks_ok` 要求均通过。
3. **validator**：scenario 5 强制 `trace_sqd0=1 trace_sqd1=1`；新增负例 80
   （trace_sqd0=0）。
4. provider 新 SHA：
   `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`。
   已重跑 release/debug-kasan/debug-lockdep 全矩阵回归。

## 5. OBS-01

- 保持历史未复现状态：final4 round2 的 `/proc/interrupts` target delta=3
  未在 final5/final6 复现；final6 新增逐轮 `dev_valid/empty/active` 计数与
  validator 约束（valid+empty==total, valid=active=2）继续保留。
- 若再次出现：empty=1 且 valid/active=2 归因为空 IRQ 调用；valid>2 或
  active!=2 会触发校验失败并按新计数单列原因。

## 6. 最终验收与哈希（final6）

- 122/122 PASS：release 37、debug-kasan 41、debug-lockdep 41、15-C 3；
  validator 82/82；旧/新脚本安全 3/3 + 3/3。
- 内核 Image 未变：release `335aac2a...`、debug-kasan `c43c94c0...`、
  debug-lockdep `18cdbd29...`。
- 源码 SHA-256：
  - `vcore_dma.c`：`0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`
  - `tests/vcore_dma_test.c`：`c7d5727377a0de4ec7a559bf24d52278f46dc40ba99da796bc9e026edca32e44`
  - `init.c`：`1c47a7085f04695b9561d5b8ccac00d7a8fe66dd1b7f587a4a82e4e0c528b9d7`
  - `check_linux_log.py`：`4b0638ccfde6a43259cd287892f6bc92d30695178d9522069e90aa6653a7053c`
- final6 模块（全部重新编译）：
  - release：`vcore_dma.ko 63951fd9...`、`vcore_dma_test.ko 0f25f9af...`
  - debug-kasan：`vcore_dma.ko 99ea3038...`、`vcore_dma_test.ko 13b7c9f6...`
  - debug-lockdep：`vcore_dma.ko 55c19f9b...`、`vcore_dma_test.ko 5568bfc6...`
- 证据清单：`final6/EVIDENCE-MANIFEST.sha256`（相对路径自检 PASS）；
  清单 SHA-256 写入目录外
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-R2-MANIFEST-HASH.log`。
- 源码差异（相对 final5）：
  `final6/KDMA-14-15-REVIEW-R2-SOURCE-DIFF.patch`；外层同名副本
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-R2-SOURCE-DIFF.patch`。

## 7. 复跑

```bash
export HANDOFF_ROOT=<legacy-handoff-root>
PREP_RUN=$HOME/uvm-cosim/logs/pi-kdma14-15-mnAtiaRW \
DEBUG_KASAN_O="$O_KASAN" KASAN_IMAGE="$O_KASAN/arch/arm64/boot/Image" \
DEBUG_LOCK_O="$O_LOCK" LOCK_IMAGE="$O_LOCK/arch/arm64/boot/Image" \
  "$HANDOFF_ROOT/uvm-qemu-cosim-full/linux-driver/tests/run_kdma14_15_acceptance.sh" \
  --group all --profile all --release-repeat 3 --release-xcore 10 \
  --debug-xcore 2 --uart-repeat 10
```

未覆盖项不变：组合 KASAN+lockdep+DMA_API_DEBUG 未运行；源机 22/22 VCS/UVM
记录独立保留。
