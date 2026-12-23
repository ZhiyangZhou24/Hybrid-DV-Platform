# KDMA-14/15 复审 R2 修复证据索引（2026-12-22）

对应报告：`docs/kdma14-15-review-r2-fix-report.md`
外层报告：`$HOME/uvm-cosim/KDMA-14-15-REVIEW-R2-FIX-REPORT-2026-12-22.md`
封存基线（未改）：
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`

## 1. 最终证据根

```
$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final6/
```

- 122 个 `cases/`：release 37、debug-kasan 41、debug-lockdep 41、15-C 3。
- 每例保持 `expected.txt`、`meta.txt`、`run.log`、`uart.log`、`sv.log`、
  `qemu.argv.txt`、`run-meta.txt`、`snapshots.txt`、`initramfs.txt`、
  `initramfs.cpio.gz`；实际运行文件哈希在 `meta.txt`。
- `build/`（每 profile 内核副本/config/System.map/模块 SHA/vermagic/
  `nm-asan`/完整模块构建日志）、`dtb/`、`source/`、`docs/`、`SUMMARY.md`、
  `RUN-CONSOLE.log`、`commands.log`、`paths.txt`。
- `KDMA-14-15-REVIEW-R2-FIX-REPORT.md`、
  `KDMA-14-15-REVIEW-R2-FIX-EVIDENCE.md`、
  `KDMA-14-15-REVIEW-R2-SOURCE-DIFF.patch`（相对 final5）。

## 2. 按 R2 问题的证据定位

1. **R2-01 分配失败空指针**
   - 源码：`source/tests/vcore_dma_test.c` `xcore_alloc_fail_fault()`、
     `xcore_run_round()` `alloc_fail_cleanup` 分支、`xcore_verify_bufs()`；
   - 证据：六份 scenario 7 日志
     `cases/release-{2,4}cpu-kdma14e-lifecycle-faults-r1/uart.log`、
     `cases/debug-{kasan,lockdep}-{2,4}cpu-kdma15b-lifecycle-faults-r1/uart.log`
     均含 4 行
     `XCORE FAULT alloc-fail slot=1..4 err=-12 alloc_ok=0..3 alloc_freed=0..3
     submit_delta=0 issue_delta=0 cleanup=ok`；
     以及 `LIFECYCLE FAULT alloc-fail-slot1..4 cleanup PASS`、
     `alloc-fail-suite PASS`、`alloc-fail recovery round PASS`；
   - validator 负例：样本 76、77。
2. **R2-02 scenario 7 详细记录**
   - 证据：同六份 scenario 7 日志各含唯一
     `XCORE FAULT callback-timeout timed_out0=1 timed_out1=1 thread_err=0
     submit_err0=0 submit_err1=0 drain_rc=0 cleanup=ok`；
     `XTERM FAULT kind={terminate-timeout,thread-create-failure,reuse-timeout}`
     各 1 条，字段与 PASS 一致；
   - validator 负例：69（复审原变体）、70–75、76–77；
   - 测试模块 `xcore_run_round()` fault 分支拒绝任何 `submit_err`。
3. **R2-03 IRQ 分项**
   - 证据：所有 `XCORE round=` 行含
     `dev_valid_irq_delta=2 dev_empty_irq_delta=0 dev_active_irq_delta=2`，
     `irq_delta_target=2 irq_delta_other=0 irq_delta_total=2`；
   - validator 强制 `active<=valid`、`valid=active=2`、
     `valid+empty==total`；测试模块 checks_ok 强制 valid/active=2；
   - 负例：样本 78（0/2 + active=2）、79（valid=3 无原因）。
4. **R2-04 完成事件 cookie**
   - 源码：`source/driver/vcore_dma.c` `vcore_dma_complete_desc()` 保存
     `cookie` 后再 `dma_cookie_complete()`，D trace 使用保存值；
     `source/tests/vcore_dma_test.c` `trace_check_sqd_chain()`；
   - 证据：所有 `XCORE round=` 行 `trace_sqd0=1 trace_sqd1=1`；
     validator 强制；负例样本 80；
   - provider 新 SHA：
     `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`。
5. **OBS-01**
   - 保留 final4 历史未复现记录；final6 release 20 个 XCORE 轮次均为
     valid=2/empty=0/active=2；validator 已可把 empty 与 valid/active 区分。

## 3. 哈希

- 内核 Image（未变）：
  - release `335aac2a3f7dd7595f048026326d048510a7285073b478eef3ac4e6e83f4fd5f`
  - debug-kasan `c43c94c03c9a845a5c9ebdde5bba811cbe7d537067c49b75ba1422d487dae38c`
  - debug-lockdep `18cdbd29c4f81050178e93aba1073703915d0ade8e2132fd843c2deabcb2cdbe`
- init：`5e51e330c6373e501ef1ce037eff05605645b2608dd1a044eb529c43593ac346`
- 源码：
  - `vcore_dma.c`: `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`
  - `tests/vcore_dma_test.c`: `c7d5727377a0de4ec7a559bf24d52278f46dc40ba99da796bc9e026edca32e44`
  - `init.c`: `1c47a7085f04695b9561d5b8ccac00d7a8fe66dd1b7f587a4a82e4e0c528b9d7`
  - `check_linux_log.py`: `4b0638ccfde6a43259cd287892f6bc92d30695178d9522069e90aa6653a7053c`
- 模块（final6，vermagic 与对应 kernel 一致）：
  - release：`vcore_dma.ko 63951fd95a5643d4eee6e158cfcd90da32cc90e51b261b5aaf20c0152d8e54d8`、
    `vcore_dma_test.ko 0f25f9af26aeaa0c23a30a2aa64391a30ada80d60f70e1ac19dcf194c6b053b5`
  - debug-kasan：`vcore_dma.ko 99ea30384dd9c9defcfba9bd9a17cb226d5799392d56351051fae478cce2ab43`、
    `vcore_dma_test.ko 13b7c9f6b137952e70fc74454b425fa4ae6214a9e53b867e4139e0d31161d058`
  - debug-lockdep：`vcore_dma.ko 55c19f9b3da50357e0d3129e2c5799fe3b09acd9108690f301d6315c91fa53d4`、
    `vcore_dma_test.ko 5568bfc6d6e49ab0d9d3cd0341155beadb44f878279cc99f85f1be159525b093`
  - 完整哈希与 `__asan_*` 计数见 `build/<profile>/module-sha256.txt`、
    `MODULE-BUILD.txt`、`nm-asan-*.txt`。

## 4. 清单与基线

- 相对路径清单：`EVIDENCE-MANIFEST.sha256`（排除自身，`sha256sum -c
  --quiet` 自检 PASS）；清单哈希写目录外
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-R2-MANIFEST-HASH.log`。
- 基线哈希记录：
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-R2-BASELINE-HASHES.log`；
  包含 final4/final5 manifest 自检与哈希、R1–R4 旧树哈希、R5
  内核/QEMU/SIMV 哈希、新 provider hash 与 source diff hash。
- 算法：
  ```bash
  (cd "$EVID" && find . -type f ! -path ./EVIDENCE-MANIFEST.sha256 -print0 |
      LC_ALL=C sort -z | xargs -0 sha256sum > EVIDENCE-MANIFEST.sha256)
  ```
- final6 源码差异（相对 final5）：
  `KDMA-14-15-REVIEW-R2-SOURCE-DIFF.patch`。
