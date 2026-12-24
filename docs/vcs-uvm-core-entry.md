# CORE-04：VCS/UVM 接入入口与独立待验项

状态：**PASS（2026-12-24，真实 VCS/UVM）**。已在 VCS O-2018.09-SP2_Full64 环境完成
VCS-01..VCS-09 编译/DPI 链接/运行/负向/重复运行验收；未使用 Verilator 结果替代 VCS/UVM 验收。
逐项结果、环境与证据路径见 `sim/vcs/VCS-AXI-CORE-PENDING.md`。

## 1. 交付文件

| 文件 | 用途 |
|---|---|
| `sim/vcs/axi_core_vcs.f` | 可复跑编译源列表（qemu_soc_if -> qemu_axi_master/slave -> backend -> qemu_soc -> SoC DUT -> UVM TB） |
| `sim/vcs/axi_core_ctrl_if.sv` | UVM 控制/观测 vif：`aresetn`、`init_done`、`irq_level`、`finished/finish_code`、fault/stale、IRQ 计数 |
| `sim/vcs/axi_soc_uvm_tb.sv` | UVM testbench（CORE-R1-03）：独立初始块在仿真时间 0 执行 `uvm_config_db::set` 与 `run_test()`（之前无任何 `#`/`@`/wait）；独立延迟初始化进程执行 attach/reverse enable/`repeat(4)@(posedge aclk)`/enable/`dpi_bridge_ready`，置 `ctrl.init_done` 后打印 `AXI_CORE_UVM_READY`；UVM `run_phase` 在时间 0 启动、保持复位直到 `init_done`，再释放复位并校验双向/IRQ/FINISH/复位/退出 |
| `sim/vcs/axi_core_vcs_peer.c` | C peer（ABI v3 dev0 + reverse slot）：forward START → M_AXI CSR → DUT reverse S_AXI read → forward B → result 读 → debug FINISH |
| `sim/vcs/check_uvm_startup_static.py` | CORE-R1-03 静态检查（带 3 项变异自检）：校验 time-zero `config_db`/`run_test` 前无时序控制、延迟初始化/READY/`init_done` 独立进程、编译清单和 DPI 链接命令；即使 VCS 缺失也会运行 |
| `sim/vcs/verify_vcs_axi_core.sh` | 可复跑入口：先跑静态启动/编译/DPI 检查（失败非零），再检测 VCS/UVM；支持 UVM 扁平 `<dir>/uvm_pkg.sv` 与 `<dir>/src/uvm_pkg.sv` 两种布局；真实 VCS 编译/运行并校验严格 marker/UVM 汇总/VCORE_FINISH，保留完整 build/run 日志；`VCS_AXI_CORE_SEED` 可覆写 seed |
| `sim/vcs/test_vcs_axi_core_negatives.sh` | VCS-07 负向：用真实 VCS 验证缺 marker、错误 seq、peer 强制非零退出时入口非零退出并保留日志 |
| `sim/vcs/VCS-AXI-CORE-PENDING.md` | 独立待验清单（VCS-01..09：版本、编译/DPI、双向、IRQ、复位、退出、负向、UVM 配置、time-zero/READY 动态确认） |

## 2. DPI 链接与编译命令

- DPI 源：`sim/bridge/dpi_bridge.c`，头文件目录 `shared/` 与 `sim/bridge/`；仅 SV→C `import "DPI-C"`，无 `export "DPI-C"`，无 C→SV 回调。
- 共享头/生成策略包含：`sim/sv/cosim_dpi.svh`、`sim/sv/hdvsoc_address_map.svh`、`sim/sv/vcore_mmio.svh`（由源文件 include，`+incdir+sim/sv`）。
- 标准命令（脚本自动执行）：

```bash
source env.sh
UVM_SRC=/path/to/uvm VCS_BIN=/path/to/vcs make axi-vcs-test
# 等价（脚本按实际布局选择 UVM_PKG/UVM_INCDIR，支持扁平或 src/ 嵌套布局）：
vcs -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps \
  -Mdir=/tmp/csrc +incdir+$UVM_INCDIR +incdir+sim/sv +incdir+sim/tests +incdir+sim/vcs \
  $UVM_PKG -f sim/vcs/axi_core_vcs.f sim/bridge/dpi_bridge.c \
  -CFLAGS "-I$PWD/shared -I$PWD/sim/bridge -O2" -o /tmp/simv
/tmp/simv +DPI_SHM=/tmp/shm +ntb_random_seed=1 +UVM_TESTNAME=axi_core_uvm_test +UVM_VERBOSITY=UVM_LOW &
cc -std=gnu11 -O2 -Ishared sim/vcs/axi_core_vcs_peer.c -o /tmp/peer && /tmp/peer /tmp/shm
# 负向验收（真实 VCS）：
make axi-vcs-negatives
```

## 3. UVM 配置与验收条件

- `uvm_config_db#(virtual axi_core_ctrl_if)::set(null, "*", "ctrl_vif", ctrl)` 与 `run_test("axi_core_uvm_test")` 位于同一 initial 块且在仿真时间 0 无时序控制执行；**不存在 `#4` 后再 `run_test` 的 RUNPHSTIME 风险**。
- 独立延迟初始化进程负责 `dpi_bridge_attach`/`dpi_bridge_reverse_enable`/`dpi_bridge_set_ram` → 延时 `repeat(4) @(posedge aclk)` → `enable=1` → `dpi_bridge_ready(0)` → `ctrl.init_done=1` → `AXI_CORE_UVM_READY`；UVM `run_phase` 在时间 0 启动并等待 `init_done` 后才释放复位。
- 静态检查（本机无 VCS 也可运行）：`python3 sim/vcs/check_uvm_startup_static.py --self-test` → `VCS_AXI_CORE_STATIC: PASS` + `VCS_AXI_CORE_STATIC_SELFTEST: PASS (3/3 mutations rejected)`。
- 双向访问：peer `AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0`（forward START/result/debug-finish 3 笔，reverse descriptor read 1 笔，反向 R 早于 forward B）。
- IRQ：`ctrl.irq_rises>=1 && ctrl.irq_falls>=1`。
- 复位：UVM 释放初始复位后事务完成；结束前 reset 脉冲清 `finished/irq_level`。
- 退出：debug FINISH 写 `0xf004` → `finished=1`、`finish_code=0`，UVM objection drop，simv/peer 自然退出 0。
- 负向：marker 缺失、peer/编译/运行非零时脚本非零。

## 4. 真实验收结果（2026-12-24）

VCS `O-2018.09-SP2_Full64` 下 `VCS_REQUIRE=1 make axi-vcs-test` PASS：
- 编译/DPI 链接：`sim/vcs/axi_core_vcs.f` + `$VCS_HOME/etc/uvm/uvm_pkg.sv` + `sim/bridge/dpi_bridge.c`（纯 SV→C `import "DPI-C"`）。
- 双向访问：`AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0`；结果 `0x88888888`；`VCORE_FINISH code=0 txns=3`。
- IRQ/复位/退出：`irq_rises_pre=1 irq_falls_pre=1`；最终 reset 后 `finished=0/irq_level=0` 且无 X；`UVM_ERROR : 0`、`UVM_FATAL : 0`；simv/peer 自然退出 0。
- 启动时序：`UVM_INFO @ 0: Running test axi_core_uvm_test`、`run_phase start t=0 init_done=0`、`AXI_CORE_UVM_READY t=14000`、`init_done observed at t=18000`。
- seed 1/2/3 重复运行 PASS；`make axi-vcs-negatives` → `VCS_AXI_CORE_NEGATIVES: PASS (3/3 rejected)`。
- 证据目录：`/home/joey/workspace/uvm/evidence/regression/hdvp-core04-vcs-20261224-200925-4020/`
  （`final-seed1..3/`、`negatives/`、`static-startup.log`、`platform-check.log`、
  `axi-instance-isolation.log`、`axi18-real-multi-test.log`）。
- 回归：`make axi-instance-isolation-test` 73/73 PASS；`make axi18-real-multi-test` 17/17 PASS。
