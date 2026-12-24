# CORE-04 VCS/UVM 独立待验项（当前 BLOCKED）

状态：**BLOCKED** — 本机无 VCS 可执行文件、VCS license 与 UVM 源码目录；未以 Verilator 结果替代。

## 可复跑入口与文件

- 编译文件清单：`sim/vcs/axi_core_vcs.f`
- UVM testbench：`sim/vcs/axi_soc_uvm_tb.sv` + `sim/vcs/axi_core_ctrl_if.sv`
- 双遍历/IRQ/复位/退出 peer：`sim/vcs/axi_core_vcs_peer.c`
- DPI 链接：`sim/bridge/dpi_bridge.c`（编译命令 `-CFLAGS "-Ishared -Isim/bridge -O2"`，纯 SV→C `import "DPI-C"`，无 export）
- 入口：`sim/vcs/verify_vcs_axi_core.sh` 或 `make axi-vcs-test`（`VCS_REQUIRE=1` 时 BLOCKED 变失败）
- 启动时序静态检查：`sim/vcs/check_uvm_startup_static.py --self-test`（time-zero config_db/run_test、独立延迟 init/READY/init_done、文件清单、DPI 链接命令；3/3 变异负向拒绝）
- 检测条件：PATH 中 `vcs` 或 `VCS_BIN`；`UVM_SRC` 或 `$VCS_HOME/etc/uvm[-1.2]` 下 `uvm_pkg.sv`。

## 待真实 VCS 验收清单（逐项记录版本/命令/逐例结果）

| 项 | 验收条件 | 当前状态 |
|---|---|---|
| VCS-01 工具记录 | 记录 `vcs -ID` 版本、license、编译命令、seed | BLOCKED |
| VCS-02 编译与 DPI 链接 | `axi_core_vcs.f` + `uvm_pkg.sv` + `dpi_bridge.c` 编译成功 | BLOCKED |
| VCS-03 双向访问 | peer forward START -> M_AXI CSR -> DUT reverse S_AXI read -> forward B -> result CSR -> debug FINISH | BLOCKED |
| VCS-04 IRQ | `qemu_soc` IRQ 上升/下降计数 >=1，GIC 信号路径无 X | BLOCKED |
| VCS-05 复位 | UVM 释放复位后事务完成；最终 reset 脉冲清 finished/irq_level，输出无 X | BLOCKED |
| VCS-06 退出 | debug FINISH 置 finished/finish_code=0，UVM objection drop，simv 自然退出；peer 自然退出 0 | BLOCKED |
| VCS-07 负向 | 缺所需 marker/错误 seq 或强制失败时脚本非零退出，保留 build/run 日志 | BLOCKED |
| VCS-08 UVM 配置 | `uvm_config_db` 绑定 `ctrl_vif`，`+UVM_TESTNAME=axi_core_uvm_test` 可重复运行 | BLOCKED |
| VCS-09 UVM 启动时序 | run_test/config_db 在仿真时间 0（无 RUNPHSTIME）；独立延迟 init 驱动 enable/dpi ready/`ctrl.init_done`/`AXI_CORE_UVM_READY`；UVM run_phase 等 init_done 后释放复位 | 静态 PASS（3/3 变异拒绝）；真实 VCS 动态确认 BLOCKED |

## 复跑命令

```bash
source env.sh
VCS_REQUIRE=1 make axi-vcs-test
# 或显式环境：
UVM_SRC=/path/to/uvm/src VCS_BIN=/path/to/vcs sim/vcs/verify_vcs_axi_core.sh
```
