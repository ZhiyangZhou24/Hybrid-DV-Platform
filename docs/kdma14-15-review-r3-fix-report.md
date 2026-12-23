# KDMA-14/15 独立复审 R3 · PI 增量修复报告

2026-12-22 · 实现人 PI Agent · 待 Codex R4 复审

复审报告：`$HDVP_WORKSPACE_ROOT/KDMA-14-15-REVIEW-R3-2026-12-22.md`
封存基线（未改动）：
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`
- `$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final6/`

本轮增量证据目录（新唯一目录）：
`$HOME/uvm-cosim/logs/pi-kdma14-15-review-r3-fix-20261222/`

## 0. 范围与结论

- 本轮只修改离线验证器与验证器测试样本，未改 provider、测试模块、init、
  内核、DTB、脚本入口，未重新运行 QEMU/Linux 仿真；按复审要求直接复用
  final6 封存的 119 份原始 UART 做回归。
- **R3-01 已修复**：抽取共用 XCORE 单轮校验函数，scenario 5 与 scenario 7
  恢复轮共用全部字段校验；scenario 7 强制在分配失败套件 PASS 与恢复 PASS
  之间恰有一条 `XCORE round=0`，并校验双 cookie、S/Q/D、CPU、回调、数据、
  状态和 IRQ 分项。
- 验证器样本：**88/88 PASS**（原 82 + 新增 6；覆盖缺失、重复、错序、
  S/Q/D 链断裂、IRQ 分项矛盾、恢复轮次非 0）。
- final6 原始 UART 重放：**119/119 PASS**。
- 目录安全负测：旧 3/3、新 3/3 PASS。
- 对封存 final6 的 `release-4cpu-kdma14e-lifecycle-faults-r1/uart.log`
  做 R3 原三项变体及扩展变体，全部返回非 0；原文件返回 0。
- final4/final5/final6 清单校验通过且哈希未变；OBS-01 维持历史未复现状态。

## 1. R3-01 修复内容

改动文件：`check_linux_log.py`、`tests/test_log_validator.sh`。

1. **抽取共用 XCORE 单轮验证函数**：
   `validate_xcore_round_line(line, expect_cpus, all_cookies, orders4,
   require_round=None)` 校验：
   - round / cpus / submit_cpu0/1 / irq_cpu / term_cpu 与 2/4 核角色约束；
   - actual_submit0/1、callback CPU 在线范围、cb0/cb1=1；
   - cookie0/1 有效、互异、跨轮未重复；
   - `second_before_first_done=1`、`trace_second_active_cookie==cookie0`、
     `second_submit_active_match=1`；
   - `trace_sqd0=1 trace_sqd1=1`（S/Q/D cookie 链）；
   - submit_err0/1=0、timed_out0/1=0、status0/1=COMPLETE、data0/1=ok；
   - affinity 生效及 method/rc 一致性；
   - IRQ delta：target≥1、other=0、total=target+other；
   - 设备计数：start/submit/issue/active=2、valid+empty=total、
     active≤valid、valid=active=2 (empty≥0)。
2. **scenario 5**：保留多轮数量、轮次 0..N-1、跨轮 cookie 唯一、2 核角色
   互换、4 核 submit 角色互换与 IRQ CPU 集合等既有约束；每轮调用共用函数。
3. **scenario 7 恢复轮**：
   - 要求 `LIFECYCLE FAULT alloc-fail-suite PASS` 与
     `LIFECYCLE FAULT alloc-fail recovery round PASS` 各唯一且顺序正确；
   - 整个 scenario 7 日志中 `VCORE_DMA_TEST: XCORE round=` 行**恰有 1 条**；
   - 该行必须严格位于上述两个 marker 之间，且 `round=0`；
   - 用共用单轮函数校验双笔 cookie、S/Q/D、CPU、回调、数据、状态及 IRQ 分项。
   - 缺行、重复、错序、S/Q/D 断裂、IRQ 分项矛盾、round 非 0 均输出错误并
     返回非 0。

## 2. 新增验证器负例（样本 81–86）

`tests/test_log_validator.sh` 在 fixture `kdma14_faults.uart.log` 上新增：

| 样本 | 变体 | 预期 |
|---|---|---|
| 81 | 删除恢复轮 `XCORE round=` 整行 | fail |
| 82 | 重复恢复轮整行 | fail |
| 83 | 恢复轮移到 `alloc-fail-suite PASS` 之前 | fail |
| 84 | 恢复轮 `trace_sqd0=1 -> 0`（S/Q/D 链断裂） | fail |
| 85 | 恢复轮 valid/empty 2/0 -> 0/2（保留 active=2） | fail |
| 86 | 恢复轮 `round=0 -> 1` | fail |

原有 82 个样本（含 R2 全部负例）全部保持通过；合计 **88/88 PASS**。

## 3. 对封存 final6 的直接负例与 119 份 UART 重放

证据目录 `.../r3-direct-negatives/`：以封存 final6
`release-4cpu-kdma14e-lifecycle-faults-r1/uart.log`
（SHA-256 `ded29836...`）生成只读临时副本：

- 原文件：`rc=0`；
- 删除恢复轮：`rc=1`（`scenario7 recovery XCORE round lines 0 != 1`）；
- 重复恢复轮：`rc=1`（`... lines 2 != 1`）；
- 恢复轮错序：`rc=1`（`scenario7 recovery round order invalid ...`）；
- S/Q/D 链断裂：`rc=1`（`missing S/Q/D cookie chain trace (0/1)`）；
- IRQ 分项矛盾：`rc=1`（`active 2 > valid 0` 与 `valid=active=2` 失败）；
- round=1：`rc=1`（`round=1 != required round 0`）。

`.../final6-replay/`：
- `replay_final6_119.py` 按 final6 各例 `expected.txt` 重建
  mode/profile/vCPU/scenario/xcore-rounds/injection/threads 参数；
- `REPLAY-SUMMARY.log`：`FINAL6_REPLAY total=119 pass=119 fail=0`；
- `results.tsv` 与 `validator-outputs/<case>.log` 保留逐例命令、退出码与输出。

## 4. 证据与哈希

增量证据目录：
`$HOME/uvm-cosim/logs/pi-kdma14-15-review-r3-fix-20261222/`

- `source/driver/check_linux_log.py`、
  `source/tests/test_log_validator.sh`；
- `validator-samples/`（88 样本 summary 与输出）、`validator-samples.log`；
- `final6-replay/`（119 份重放结果与逐例 validator 输出）；
- `r3-direct-negatives/`（final6 4cpu 原文件与 6 个变体及 summary）；
- `safety-old/`、`safety-new/`（3+3 目录安全负测）；
- `baseline/`、`docs/`、报告/证据副本、源码差异、Manifest。

哈希：
- `check_linux_log.py`：
  `f13021bc2844ec94dcadc6b65904acae8038b242cbd75267c7f34fcd250458d3`
- `tests/test_log_validator.sh`：
  `3fda958d2ae51ac464a6c42dc919403892edb102075bf7982d93dbe7ac741c52`
- provider 未改，保持 final6：
  `0d25500db489158880fbeb0a2ee6e910f630df7c11ee7ce954ad728b877fd26a`
- final4/final5/final6 manifest 自检 PASS，摘要分别保持
  `3d8a8b62...`、`64761a28...`、`6401495b...`；R1–R4 旧证据哈希未变。
- 增量 Manifest：`EVIDENCE-MANIFEST.sha256`；SHA-256 写入目录外
  `$HOME/uvm-cosim/KDMA-14-15-REVIEW-R3-MANIFEST-HASH.log`。
- 增量源码差异（相对 final6）：`KDMA-14-15-REVIEW-R3-SOURCE-DIFF.patch`。
