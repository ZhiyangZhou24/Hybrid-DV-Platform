# KDMA-14/15 复审修复证据索引（2026-12-22）

对应报告：`docs/kdma14-15-review-fix-report.md`
外层报告：`$HOME/uvm-cosim/KDMA-14-15-REVIEW-FIX-REPORT-2026-12-22.md`
基线（封存未改）：`$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`

## 1. 最终证据根

```
$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/
```

- `cases/` 122 个用例目录：
  - release 37：14-A 3、14-B 6、14-C 4、14-D 2、14-E 22
    （含 `release-{2,4}cpu-kdma14e-lifecycle-faults-r1`）。
  - debug-kasan 41：15-A 23（13 主 + 10 UART repeat）、15-B 18
    （2/4 vCPU 各 9，含 `debug-kasan-{2,4}cpu-kdma15b-lifecycle-faults-r1`）。
  - debug-lockdep 41：同构，含对应 lifecycle-faults 用例。
  - 15-C 3：`kdma15c-validator-selftest`（70 samples）、
    `kdma15c-script-safety-r4`、`kdma15c-script-safety-kdma`。
- 每例目录保持 `expected.txt`、`meta.txt`、`run.log`、`uart.log`、`sv.log`、
  `qemu.argv.txt`、`run-meta.txt`、`snapshots.txt`、`initramfs.txt`、
  `initramfs.cpio.gz`（实际运行文件哈希在 `meta.txt`）。
- `build/`、`dtb/`、`source/`、`docs/`、`SUMMARY.md`、`commands.log`、
  `paths.txt`；失败/基线分析沿用 `build/prep-*`。

## 2. 按复审问题的证据定位

1. **生命周期（高）**
   - 源码：`source/tests/vcore_dma_test.c` `lifecycle_drain()`、
     `xcore_run_round()`、`xterm_run_round()`、`xterm_lifecycle_fault_round()`、
     `xterm_reuse_timeout_fault()`、`test_lifecycle_faults()`；
   - 证据：
     `cases/release-{2,4}cpu-kdma14e-lifecycle-faults-r1/uart.log`，
     `cases/debug-{kasan,lockdep}-{2,4}cpu-kdma15b-lifecycle-faults-r1/uart.log`；
     每例含四子项 marker：
     `callback-timeout cleanup PASS`、`terminate-timeout cleanup PASS`、
     `reuse-timeout cleanup PASS`、`thread-create-failure cleanup PASS`、
     `LIFECYCLE FAULT SUITE PASS`。
   - 正常 XCORE/XTERM 清理顺序与 heap 上下文在源码；每轮日志字段
     `drain_rc`/`cleanup=ok` 或 `final_sync_ok=1`。
2. **XTERM 迟到访问（高）**
   - 源码 `xterm_run_round()`：独立 `new_src`、`XTERM_REUSE_LEN=4096`、
     `XTERM_SENTINEL=0xcc`、`xterm_check_reuse_image()`、最终 drain 后
     `old_cb_final` 重读；
   - 证据：所有 `*/kdma14e-xterm-terminate-r1/uart.log` 与
     `debug-{kasan,lockdep}-*-kdma15b-xterm-r1/uart.log` 含
     `old_cookie/reuse_cookie/reuse_len/guard_ok/tail_ok/pattern_ok/
     new_src_ok/final_sync_ok` 全部合格，且含两个 negative detector marker；
   - validator 负例：`tests/test_log_validator.sh` 样本 60/61/62。
3. **XCORE 交错证据（中）**
   - 源码 `source/driver/vcore_dma.c` trace ring（`S/I/G/Q/N/E/C/D/T`）与
     `test_trace_show`；`source/tests/vcore_dma_test.c`
     `trace_find_submit_active()`；
   - 证据：每个 `XCORE round=` 行含
     `trace_second_active_cookie=<cookie0>`、`second_submit_active_match=1`、
     `dev_*_delta`；validator 强制校验；
   - 负例：样本 59（trace active 不匹配）。
4. **日志误通过（中）**
   - `source/driver/check_linux_log.py` RCU stall fatal、cb CPU 范围、IRQ
     total 等式、设备计数一致性；
   - 负例：样本 56（rcu stall）、57（cb_cpu0=99）、58（total=99）；
   - `cases/kdma15c-validator-selftest/samples/summary.log`：70/70 PASS。
5. **DMA debug 快照（中）**
   - `source/driver/init.c` `read_file_all_status()`/`read_snap_value()`；
     lockdep 用例 `snapshots.txt` 显示
     `dma_debug_present=1 ... dma_driver_filter=empty`；
   - negative 样本 63（filter missing）、64（filter none）、65（numeric
     empty）、66（error_count missing）；另有 50/51。
6. **待解释现象（逐轮 IRQ 计数）**
   - `latency_stats` 新字段 `valid_irq_count/empty_irq_count/
     active_irq_count/submit_count/issue_count`；
   - 每轮 XCORE 日志含 `dev_valid_irq_delta/dev_empty_irq_delta/
     dev_active_irq_delta`；final5 的 20 个 release XCORE 轮次均为
     `/proc` target=2、total=2，`dev_valid=2/empty=0/active=2`，未复现
     final4 round=2 的 delta=3；validator 现强制 `valid+empty==total` 和
     active=2。

## 3. 关键构建/源码哈希（final5）

- 内核 Image 未变：
  - release `335aac2a3f7dd7595f048026326d048510a7285073b478eef3ac4e6e83f4fd5f`
  - debug-kasan `c43c94c03c9a845a5c9ebdde5bba811cbe7d537067c49b75ba1422d487dae38c`
  - debug-lockdep `18cdbd29c4f81050178e93aba1073703915d0ade8e2132fd843c2deabcb2cdbe`
- init：`5e51e330c6373e501ef1ce037eff05605645b2608dd1a044eb529c43593ac346`
- 源码：
  - `vcore_dma.c`：`b9ae204a925998cd6c0a19ffadced5e5706015d48d484daed01501eea32cbf2d`
  - `tests/vcore_dma_test.c`：`865d5f404bd7534f4a67a2c13a2272586bd12cd9019f092736315461b5d394cb`
  - `init.c`：`1c47a7085f04695b9561d5b8ccac00d7a8fe66dd1b7f587a4a82e4e0c528b9d7`
  - `check_linux_log.py`：`583a124594aa3e4eeea755aadc3e38937b3bd0a0cf12ac1f0c45a1527dda1953`
- final5 模块（vermagic：release `7.4.0-rc7-gd74658b96e25`；debug
  `7.4.0-rc7-kdma15-gd74658b96e25`）：
  - release：`vcore_dma.ko 8b68dc9d...`、`vcore_dma_test.ko 04e851e2...`
  - debug-kasan：`vcore_dma.ko 152166e4...`、`vcore_dma_test.ko e9a4af73...`
  - debug-lockdep：`vcore_dma.ko 8d0e6f2f...`、`vcore_dma_test.ko f780ff90...`
  - 完整 4 模块哈希和 `__asan_*` 引用计数见
    `build/<profile>/module-sha256.txt`、`MODULE-BUILD.txt`、
    `nm-asan-*.txt`。

## 4. 清单与基线校验

- 相对路径清单：`EVIDENCE-MANIFEST.sha256`（排除自身）；`sha256sum -c --quiet`
  自检 PASS，文件数见外部文件
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-FIX-MANIFEST-HASH.log`。
- 清单算法：
  ```bash
  (cd "$EVID" && find . -type f ! -path ./EVIDENCE-MANIFEST.sha256 -print0 |
      LC_ALL=C sort -z | xargs -0 sha256sum > EVIDENCE-MANIFEST.sha256)
  ```
- final4 基线及 R1–R4 旧证据树哈希在
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-FIX-BASELINE-HASHES.log` 记录并
  复核未变；final4 本身未改。
