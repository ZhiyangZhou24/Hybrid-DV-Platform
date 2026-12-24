# CORE-04 VCS/UVM 验收记录（VCS-01..VCS-09）

状态：**PASS（真实 VCS/UVM，2026-12-24）**。目标版本：tag `hdvp-axi-sprint3`
（commit `51014a566ab308745161f88200eee41d38c2c743`）。本记录不修改历史封存证据，
未使用 Verilator 结果替代 VCS/UVM 验收。

## 环境与证据

- VCS：`/home/joey/eda/bin/vcs`，`VCS O-2018.09-SP2_Full64`（`vcs -ID` 已记录在
  证据目录 `env-and-commands.log` / `final-seed*/vcs-axi-core.log`）。
- UVM 实际布局：`$VCS_HOME/etc/uvm/uvm_pkg.sv`（**扁平目录**，不是 `src/uvm_pkg.sv`）。
  `verify_vcs_axi_core.sh` 已修正：`find_uvm` 同时识别 `<dir>/uvm_pkg.sv` 与
  `<dir>/src/uvm_pkg.sv`，编译命令统一使用检测到的 `UVM_PKG` / `UVM_INCDIR`，
  解决了原先检查 `$UVM_SRC/uvm_pkg.sv` 但编译拼接 `$UVM_DIR/src/uvm_pkg.sv` 的路径错配。
- 许可：本机站点 VCS license 可用（compile/elab/link/run 均成功；仓库与提交不保存
  license 文件或私有配置；详情见本地未入库证据 `env-and-commands.log`）。
- 新的证据目录（仓库外，未提交）：
  `/home/joey/workspace/uvm/evidence/regression/hdvp-core04-vcs-20261224-200925-4020/`
  其中包含 VCS 版本/命令记录、成功构建/运行日志、初始编译失败日志、负向日志及回归日志。
- 种子：真实 VCS 重复运行使用 seed `1`、`2`、`3`（见 `final-seed*/`）。

## 复跑命令

```bash
# 本地站点先配置 VCS/UVM/license（示例占位，勿提交私有 license 信息）
export VCS_BIN=/path/to/vcs
export VCS_HOME=/path/to/vcs_home
export UVM_SRC="$VCS_HOME/etc/uvm"   # 或指向包含 uvm_pkg.sv 的目录
export LM_LICENSE_FILE=<local-site>
source env.sh
VCS_REQUIRE=1 make axi-vcs-test
# VCS-07 负向（真实 VCS，验证失败时非零退出且保留日志）
make axi-vcs-negatives
```

`sim/vcs/verify_vcs_axi_core.sh` 现在使用 `-Mdir="$WORK/csrc"` 并把工作临时目录中的
`vcs-build.log`、`simv.log`、`peer.log` 复制到 `$VCS_AXI_CORE_LOG`，失败时日志保留；
成功时也保留完整日志用于验收。`VCS_AXI_CORE_SEED` 可覆写 seed（默认 1）；
`VCS_AXI_CORE_PEER_SRC` 仅用于负向注入（默认 `sim/vcs/axi_core_vcs_peer.c`）。

## 逐项验收结果

| 项 | 验收条件 | 结果与证据 |
|---|---|---|
| VCS-01 工具记录 | 记录 `vcs -ID` 版本、license、编译命令、seed | **PASS**：`vcs -ID` → `VCS O-2018.09-SP2_Full64`；`VCS_HOME`、`UVM_SRC`、完整 `COMMAND=` 与 `SEED=` 见 `final-seed1/vcs-axi-core.log`、`env-and-commands.log`；seed 1/2/3 |
| VCS-02 编译与 DPI 链接 | `axi_core_vcs.f` + `uvm_pkg.sv` + `dpi_bridge.c` 编译成功 | **PASS**：真实 VCS 编译/elab/link 成功，`dpi_bridge.c` 在链接命令中编译为 `dpi_bridge.o`；完整日志 `final-seed1/vcs-build.log`；初始失败日志 `run1/vcs-build.log`（见下） |
| VCS-03 双向访问 | peer forward START -> M_AXI CSR -> DUT reverse S_AXI read -> forward B -> result CSR -> debug FINISH | **PASS**：`AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0`；peer 检查 reverse R 早于 forward B；结果 `0x88888888`；`VCORE_FINISH code=0 txns=3`；见 `final-seed1/peer.log`、`simv.log` |
| VCS-04 IRQ | `qemu_soc` IRQ 上升/下降计数 >=1，GIC 信号路径无 X | **PASS**：`AXI_CORE_UVM_STATS irq_rises_pre=1 irq_falls_pre=1 post_reset_irq_level=0`；UVM 对 `ctrl.irq_level/irq_rises/irq_falls/finished/finish_code/fault/stale` 做 `$isunknown` 检查（reset 释放后、FINISH 后、最终 reset 后均无 X） |
| VCS-05 复位 | UVM 释放复位后事务完成；最终 reset 脉冲清 finished/irq_level，输出无 X | **PASS**：UVM 在 `init_done` 后释放复位，事务完成；最终 reset 脉冲后 `post_reset_finished=0`、`post_reset_irq_level=0`，无 X；`UVM_ERROR/FATAL=0` |
| VCS-06 退出 | debug FINISH 置 finished/finish_code=0，UVM objection drop，simv 自然退出；peer 自然退出 0 | **PASS**：`VCORE_FINISH code=0 txns=3`、`AXI_CORE_UVM_TEST: PASS bidirectional=1 irq=1 reset=1 finish=1`、`UVM_ERROR : 0`、`UVM_FATAL : 0`；script 校验 simv/peer 自然退出 rc=0；见 `final-seed*/` |
| VCS-07 负向 | 缺所需 marker/错误 seq 或强制失败时脚本非零退出，保留 build/run 日志 | **PASS**：`make axi-vcs-negatives` → `VCS_AXI_CORE_NEGATIVES: PASS (3/3 rejected)`；真实 VCS 运行 `missing_peer_marker`、`wrong_reverse_seq`、`forced_peer_exit` 均 rc=1 且保留 `vcs-build.log`、`simv.log`、`peer.log` 于 `negatives/<case>/` |
| VCS-08 UVM 配置 | `uvm_config_db` 绑定 `ctrl_vif`，`+UVM_TESTNAME=axi_core_uvm_test` 可重复运行 | **PASS**：time-zero `uvm_config_db#(virtual axi_core_ctrl_if)::set(null,"*","ctrl_vif",ctrl)`；同一真实 VCS 流程 seed 1/2/3 三次均 PASS，见 `final-seed1..3/` 与 `make-axi-vcs-test-final-seed*.log` |
| VCS-09 UVM 启动时序 | run_test/config_db 在仿真时间 0（无 RUNPHSTIME）；独立延迟 init 驱动 enable/dpi ready/`ctrl.init_done`/`AXI_CORE_UVM_READY`；UVM run_phase 等 init_done 后释放复位 | **PASS**：真实 VCS 日志 `UVM_INFO @ 0: [RNTST] Running test`、`run_phase start t=0 init_done=0 aresetn=0`、`AXI_CORE_UVM_READY t=14000`、`init_done observed at t=18000; releasing reset`；静态检查 `VCS_AXI_CORE_STATIC_SELFTEST: PASS (3/3 mutations rejected)` 见 `static-startup.log` |

## 真实 VCS 兼容修复记录

首次真实 VCS 编译（证据 `run1/vcs-build.log`）在 O-2018.09-SP2 报 `Error-[ICPD]
Illegal combination of drivers`：`sim/sv/qemu_soc.sv` 的 IRQ 同步块与
`sim/sv/qemu_axi_master.sv` 的主时序块均同时由 `initial` 初始化并在 `always_ff`
驱动，旧版 VCS 对 `always_ff` 单驱动检查更严格。修复为等价的
`always @(posedge aclk or negedge aresetn)`（保留全部断言/复位/逻辑），未删除或
弱化任何校验；复编后 VCS-02..09 全部通过。

## 回归确认（2026-12-24）

- 静态检查：`python3 sim/vcs/check_uvm_startup_static.py --self-test` → PASS；
  `make platform-check` → PASS（10 tests，含 Verilator 可用时的全部测试）。
- `make axi-instance-isolation-test` → `AXI18_INSTANCE_TEST: PASS checks=73 errors=0`。
- `make axi18-real-multi-test` → `AXI18_REAL_MULTI_TEST: PASS checks=17 errors=0`
  （真实 QEMU + SV/Verilator；本机使用 `/home/joey/workspace/uvm/qemu/build/qemu-system-aarch64`
  与 `/home/joey/.local/verilator-5.034/bin/verilator`；`third_party/qemu`/`opentitan`
  已按固定 pin 准备）。
