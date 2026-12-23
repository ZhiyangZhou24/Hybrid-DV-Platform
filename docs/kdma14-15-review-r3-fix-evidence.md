# KDMA-14/15 R3 增量修复证据说明

对应报告：`docs/kdma14-15-review-r3-fix-report.md`
外层报告：`$HOME/uvm-cosim/KDMA-14-15-REVIEW-R3-FIX-REPORT-2026-12-22.md`
基线（未改）：final4/final5/final6 三个封存目录。

## 1. 增量证据根

```
$HOME/uvm-cosim/logs/pi-kdma14-15-review-r3-fix-20261222/
```

- `source/driver/check_linux_log.py`、
  `source/tests/test_log_validator.sh`：本轮变更源文件副本；
- `validator-samples/summary.log`、`validator-samples/`、`validator-samples.log`：
  更新后验证器 88 个正/负样本全部 PASS；
- `final6-replay/REPLAY-SUMMARY.log`、`results.tsv`、
  `validator-outputs/<case>.log`：使用 final6 封存 119 份 UART 逐例重放，
  `total=119 pass=119 fail=0`；
- `r3-direct-negatives/`：final6 4cpu scenario7 UART 原文件与六类变体
  （缺失/重复/错序/SQD 断裂/IRQ 矛盾/round 非 0）及
  `DIRECT-NEGATIVES-SUMMARY.log`；原文件 rc=0，全部变体 rc=1；
- `safety-old/`、`safety-new/`（旧/新目录安全负测 3+3 PASS）；
- `replay_final6_119.py`：119 份重放脚本；
- `baseline/KDMA-14-15-REVIEW-R3-BASELINE-HASHES.log`；
- `KDMA-14-15-REVIEW-R3-SOURCE-DIFF.patch`（相对 final6）；
- `docs/`、报告/证据副本、`EVIDENCE-MANIFEST.sha256`。

## 2. R3-01 验证器行为

- 共用 `validate_xcore_round_line()` 用于 scenario 5 全部轮次与 scenario 7
  恢复轮；校验字段与 fail 条件见报告 §1。
- scenario 7 额外检查：
  - `LIFECYCLE FAULT alloc-fail-suite PASS` 与
    `LIFECYCLE FAULT alloc-fail recovery round PASS` 各唯一、顺序正确；
  - 日志中 `XCORE round=` 行恰 1 条，严格位于两 marker 之间且 `round=0`；
  - 该行通过完整 XCORE 单轮检查（双 cookie、S/Q/D、CPU、回调、数据、状态、
    IRQ 分项）。
- 新增样本 81–86；总样本 88/88。

## 3. 关键哈希

- `check_linux_log.py`：
  `f13021bc2844ec94dcadc6b65904acae8038b242cbd75267c7f34fcd250458d3`
- `tests/test_log_validator.sh`：
  `3fda958d2ae51ac464a6c42dc919403892edb102075bf7982d93dbe7ac741c52`
- provider 保持 final6：
  `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`
- final6 4cpu scenario7 输入 UART：
  `ded29836f26089c7ec9d280e446484117617163f4a3ddb70e209db853c49c776`
- final4/final5/final6 manifest 自检 PASS；摘要未变。
- 增量 Manifest 哈希写入目录外
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-R3-MANIFEST-HASH.log`。
