# CORE-04 VCS Run 复审意见与后续 TODO

日期：2026-12-25
范围：对真实 VCS 环境完成 CORE-04 后的提交 `fc200f96fa40e209c1809e500b19bc115833cc68` 进行本地 review 后整理的后续事项。本文只记录本轮 VCS run 的 review 结论和下次进入 VCS 环境时的 TODO；常规项目排期仍以 `docs/TODO.md` 为准，不修改任何历史封存证据。

## 1. 当前状态

- 分支：`feature/bidirectional-axi`
- 当前 HEAD：`fc200f96fa40e209c1809e500b19bc115833cc68`
  - 提交信息：`fix(vcs): pass real VCS/UVM CORE-04 acceptance for AXI core`
  - 已存在于 `origin/feature/bidirectional-axi`
- 旧冻结 tag：`hdvp-axi-sprint3` 仍指向 `51014a566ab308745161f88200eee41d38c2c743`
  - 当前 `git describe` 为 `hdvp-axi-sprint3-1-gfc200f9`
  - 该 VCS 修复提交尚未打新 tag / 正式冻结
- VCS 环境记录（来自提交文档，原证据位于 VCS 机器本地且未入库）：
  - VCS：`O-2018.09-SP2_Full64`（`$VCS_HOME=/home/joey/eda/synopsys/vcs/O-2018.09-SP2`）
  - UVM：`$VCS_HOME/etc/uvm/uvm_pkg.sv`（扁平目录）
  - 证据目录：`/home/joey/workspace/uvm/evidence/regression/hdvp-core04-vcs-20261224-200925-4020/`
  - 报告结论：VCS-01..09 PASS，seed 1/2/3 重复运行 PASS，`make axi-vcs-negatives` 3/3 rejected

> 注：当前 `/data/zhiyang/hybrid_dv_plat` 环境没有 VCS，且访问不到 `/home/joey/workspace/uvm/evidence/...`；本轮 review 的 VCS-01..09 PASS 结论来自 VCS 环境运行记录及提交文档，代码审查和在当前环境的静态/Verilator 回归已独立复核。

## 2. Review 结论与已核对项

总体结论：VCS 兼容修复方向正确，未发现阻塞 CORE-04 功能结论的严重代码问题；建议完成后述低风险健壮性/文档/证据归档事项后再为 VCS 版本打 tag。

已核对通过：

- `sim/sv/qemu_soc.sv`、`sim/sv/qemu_axi_master.sv`：`always_ff` 改为语义等价的 `always`，解决 VCS 对 `initial` 初始化 + `always_ff` 单驱动的 `Error-[ICPD] Illegal combination of drivers`；未删除断言、复位或功能逻辑。
- `sim/vcs/verify_vcs_axi_core.sh`：
  - 修复 UVM 路径错配，同时支持 `<dir>/uvm_pkg.sv`（扁平）和 `<dir>/src/uvm_pkg.sv`（嵌套）；
  - 严格校验 `AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0`、`AXI_CORE_UVM_TEST: PASS bidirectional=1 irq=1 reset=1 finish=1`、`VCORE_FINISH code=0`、`UVM_ERROR/FATAL: 0`；
  - 保留 `vcs-build.log`、`simv.log`、`peer.log`；支持 `VCS_AXI_CORE_SEED`；
  - 使用独立 `-Mdir` 避免污染仓库。
- `sim/vcs/test_vcs_axi_core_negatives.sh`：覆盖缺失 peer marker、错误 reverse seq、peer 强制非零退出三类真实 VCS 负向，要求非零退出并保留日志。
- `sim/vcs/axi_soc_uvm_tb.sv`：补充 reset 前后控制/IRQ 输出无 X 检查、IRQ/复位统计和 `init_done`/READY 时间日志，支撑 VCS-04/05/09。
- 文档已记录 CORE-04 PASS、VCS 环境、证据路径和 VCS-01..09 逐项结果。

当前环境独立回归（全部在提交 `fc200f9` 上执行，工作树干净）：

- `python3 sim/vcs/check_uvm_startup_static.py --self-test`：PASS（3/3 mutations rejected）
- `make axi-vcs-test`：本机无 VCS，按预期 `VCS_AXI_CORE: BLOCKED`，静态检查 PASS
- `make axi-soc-test`：PASS
- `make axi-core-test`：PASS
- `make axi18-real-multi-test`：PASS（checks=17）
- `make axi-instance-isolation-test`：PASS（checks=73）

## 3. 下次进入 VCS 环境的 TODO

| ID | 优先级 | 事项 | 验收/完成条件 |
|---|---|---|---|
| VCS-FOLLOWUP-01 | P1 | **清理 trap 未回收 simv**：`sim/vcs/verify_vcs_axi_core.sh` 的 `cleanup()` 只 kill/wait `PEER_PID`，未处理 `SIMPID`；异常中断时 simv 可能依靠 `timeout 60` 才退出。将 `SIMPID` 纳入 cleanup（先 TERM/KILL，再 wait，再删 `$WORK`），保持日志复制逻辑。 | 中断/失败注入场景脚本退出后无遗留 simv/peer 进程；正常 PASS/负向 3/3 仍通过。 |
| VCS-FOLLOWUP-02 | P1 | **负向测试日志与提前终止**：`test_vcs_axi_core_negatives.sh` 目前只检查 `vcs-axi-core.log`、`vcs-build.log` 非空，未检查 `simv.log`/`peer.log`；`wrong_reverse_seq`/forced exit 场景下 simv 可能继续等待 UVM timeout。补充 `simv.log`/`peer.log` 非空断言，并在 peer 提前失败时及时终止 simv（或缩短负向超时）。 | `make axi-vcs-negatives` 3/3 rejected，四类日志均保留且失败场景不长时间挂起。 |
| VCS-FOLLOWUP-03 | P2 | **日志脱敏**：`verify_vcs_axi_core.sh` 当前把 `LM_LICENSE_FILE` / `SNPSLMD_LICENSE_FILE` 原值写入日志。改为只记录 set/unset 或脱敏值，避免共享日志泄漏站点私有配置。 | 新 VCS 日志无原始 license 配置值，但保留 VCS_HOME/命令/seed 可复现信息。 |
| VCS-FOLLOWUP-04 | P1 | **VCS 证据归档与可复核性**：`/home/joey/workspace/uvm/evidence/regression/hdvp-core04-vcs-20261224-200925-4020/` 目前仅在 VCS 机器本地，未进入共享 workspace/Manifest。整理脱敏后的环境记录、编译/运行/负向/回归日志及 SHA-256 Manifest，归档到共享证据目录（不复制 license 文件或私有配置）。 | 共享工作区存在独立证据目录 + Manifest，`sha256sum -c` PASS；VCS-01..09 日志/版本/seed/命令可独立复核。 |
| VCS-FOLLOWUP-05 | P1 | **文档一致性清理**：`docs/TODO.md` 中 `AXI-18 / CORE-R5-02` 仍写隔离测试 `60/60`（实际 `73/73`），P1 仍列 `CORE-R6R7-01`（已修复），而 Codex R8 复审遗留 P1 是 `CORE-R8-01`（单独 `.bak.pin` 归属边界）；`docs/axi-verification-plan.md` 中 `CORE-R8-01` 行实际描述 `CORE-R6R7-01` 修复，与复审缺陷编号重名；`UVM-1.1d` 版本需与 VCS 证据统一确认；顶部 PI 矩阵为 VCS 验收前快照。统一修正/注明后再冻结 VCS 版本。 | TODO/验证计划编号无歧义、计数与现状一致，UVM 版本与证据一致。 |
| VCS-FOLLOWUP-06 | P1 | **新 VCS 版本 tag 决策**：若完成上述修改并重新通过 VCS，创建新的 annotated tag（例如 `hdvp-axi-sprint3-vcs` 或 `hdvp-axi-core04-vcs`），不要移动旧的 `hdvp-axi-sprint3`。 | `git describe --tags --exact-match` 指向新 tag；tag 说明记录 VCS 版本、VCS-01..09 和证据路径；旧 tag 保持不动。 |
| VCS-FOLLOWUP-07 | P2 | **双工具回归**：再次在 VCS 环境和常规环境分别确认 SV 兼容修改不退化；特别保留 VCS 编译/运行和 Verilator `axi-soc-test`/`axi-core-test`/`axi18-real-multi-test`/`axi-instance-isolation-test` 结果记录。 | VCS 与 Verilator 回归均有独立日志；若改动 `always`/SV 逻辑，VCS 重新跑 VCS-01..09。 |
| VCS-FOLLOWUP-08 | 参考 | **非本轮范围但需跟踪**：Codex R8 复审遗留的 P1 `CORE-R8-01`（正常提交后单独 `.bak.pin` 被误认领）；S3-R4-01（P2 Linux 示例驱动竞态）。与 CORE-04 VCS 验收解耦，单独排期修复。 | 独立复审/证据；不阻塞本轮 VCS 功能验收。 |

## 4. 下次在 VCS 环境复跑清单

```bash
cd /path/to/hybrid_dv_platform
git fetch origin --tags
git checkout feature/bidirectional-axi
git pull --ff-only origin feature/bidirectional-axi

export VCS_BIN=/path/to/vcs
export VCS_HOME=/path/to/vcs_home
export UVM_SRC="$VCS_HOME/etc/uvm"       # 或包含 uvm_pkg.sv 的目录
# export LM_LICENSE_FILE=<site-license>  # 本地站点配置，勿提交/勿写入共享日志

source env.sh
python3 sim/vcs/check_uvm_startup_static.py --self-test
VCS_REQUIRE=1 make axi-vcs-test
VCS_AXI_CORE_SEED=2 VCS_REQUIRE=1 make axi-vcs-test
VCS_AXI_CORE_SEED=3 VCS_REQUIRE=1 make axi-vcs-test
make axi-vcs-negatives
```

成功判定：

- `VCS_AXI_CORE_STATIC: PASS` + `3/3 mutations rejected`
- `VCS_AXI_CORE: PASS`
- `VCS_AXI_CORE_NEGATIVES: PASS (3/3 rejected)`
- 日志中出现：`AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0`、`AXI_CORE_UVM_TEST: PASS bidirectional=1 irq=1 reset=1 finish=1`、`UVM_ERROR : 0`、`UVM_FATAL : 0`、`VCORE_FINISH code=0`
- 启动时序日志：`RNTST @ 0`、`run_phase start t=0 init_done=0`、`AXI_CORE_UVM_READY`、`init_done observed at t=...`（实际时间以 VCS 日志为准）
- 共享证据目录已归档并生成 SHA-256 Manifest；未包含 license 文件/私有配置。

## 5. 约束提醒

- 保留 `hdvp-axi-sprint3` 旧 tag、`hdvp-axi-sprint2`/`hdvp-axi-sprint1`、`v0.1.0` 和 `main` 不变；不要自动合并 main 或 force push。
- 不用 Verilator 结果冒充 VCS；真实 VCS 失败不得标记 PASS/BLOCKED。
- 不删除断言、不降低校验、不跳过失败测试；不修改历史封存证据。
- 不升级 ABI v4，不启动未授权 backlog；纯 SV→C DPI 约束保持。
