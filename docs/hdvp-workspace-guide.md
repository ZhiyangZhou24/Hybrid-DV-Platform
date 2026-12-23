# Hybrid-DV-Platform 工作空间与开发指南

本仓库是 Hybrid-DV-Platform 的正式开发基线（QEMU + SystemVerilog/UVM + OpenTitan DMA + Linux driver）。
平台从旧 UVM/QEMU 协同仿真工程迁移而来，但不再依赖旧工作空间的 `env.sh`、交接目录或构建产物。

## 1. 目录布局

工作空间根目录默认是仓库父目录（`$HDVP_WORKSPACE_ROOT`），可用同名环境变量覆盖：

```text
<workspace-root>/
├── hybrid_dv_platform/        # 本 Git 仓库（正式开发基线）
│   ├── env.sh                 # 可 source 的环境入口（任意 cwd）
│   ├── scripts/               # prepare-qemu / check-env / verify-workspace / pi-switch
│   ├── shared/                # ABI v3 与 bridge_client 唯一权威
│   ├── sim/                   # SV/UVM、DPI、guest、测试与性能基线
│   ├── linux-driver/          # Linux dmaengine provider、init、validator、KDMA 矩阵
│   ├── proto/                 # OpenTitan DMA 原型与 RTL 清单
│   ├── patches/qemu.patch     # 完整 QEMU 定制补丁（含 bridge symlink）
│   ├── docs/                  # 设计/验收文档
│   ├── third_party/{qemu,opentitan}  # 固定 commit 的 Git submodule
│   └── build/                 # 仓库内 QEMU 准备/构建产物（Git ignored）
├── deps/                      # Linux 源码、Verilator 等外部依赖（不提交 Git）
├── build/                     # Linux release/KASAN/lockdep、工具链、initramfs、Verilator 缓存
├── evidence/{baseline,regression}/  # 基线记录与每轮唯一回归证据
├── reviews/                   # 独立复审记录
├── archive/                   # PI 切换前快照、历史归档入口
└── workspace-local.conf       # 本机路径/基线配置（untracked；模板见仓库 workspace-local.conf.example）
```

## 2. 环境入口

```bash
source /path/to/hybrid_dv_platform/env.sh       # 任意 cwd、可重复 source
scripts/check-env.sh                            # 检查依赖/工具/构建产物
scripts/verify-workspace.sh                     # 静态与工作空间完整性检查
scripts/verify-workspace.sh --full              # 加跑快速功能回归（唯一证据目录）
```

- 根目录由 `env.sh` 物理位置推导；`HDVP_WORKSPACE_ROOT` 默认是仓库父目录，可在 source 前显式覆盖。
- 旧 UVM 工作空间变量（`UVM_ENV_ROOT`、`UVM_ROOT`、`HANDOFF_ROOT` 等）会被明确拒绝，防止新旧环境串用。
- 支持多个 HDVP 工作空间之间切换：只撤销旧 `env.sh` 自动提供且未被用户修改的默认值/PATH/LD，保留显式覆盖。
- 不修改 `~/.bashrc`，不导出 `DMA_SIMV`/`DMA_VERILATOR_SIMV`；显式路径变量（`VERILATOR`、`UVM_SRC`、`LINUX_SRC`、`QEMU_BIN` 等）优先于默认值。

关键变量：`HDVP_WORKSPACE_ROOT`、`HDVP_REPO_ROOT`、`COSIM_ROOT`、`SIM_DIR`、`LINUX_DRIVER_DIR`、`QEMU_SRC`、`QEMU_WORKTREE`、`QEMU_BIN`、`OT_DIR`、`LINUX_SRC`、`BUILD_ROOT`、`LINUX_BUILD`、`LINUX_KASAN_BUILD`、`LINUX_LOCKDEP_BUILD`、`TOOLCHAIN_ROOT`、`LINUX_TEST_DIR`、`VERILATOR`、`UVM_CACHE_DIR`、`EVIDENCE_ROOT`、`EVIDENCE_REGRESSION`。

## 3. 第三方依赖与构建

```bash
make deps               # 初始化 qemu / opentitan submodules
make prepare-qemu       # build/qemu 本地 worktree，应用 patches/qemu.patch，校验 shared symlink
make qemu               # configure + ninja 构建 build/qemu/build/qemu-system-aarch64
make check              # C bridge selftest + Linux 日志 validator 88 用例
make check-full         # scripts/verify-workspace.sh --full
```

外部依赖放在 `$HDVP_WORKSPACE_ROOT/deps` 和 `$HDVP_WORKSPACE_ROOT/build`：

- `deps/linux`：Linux 7.4.0-rc7 源码（commit `d74658b96e25068f71203c4be3d2c2c827f8b10c`）。
- `build/linux-release`、`build/linux-kasan`、`build/linux-lockdep`：三套内核构建树（含 `Image`、`Module.symvers`、`dmatest.ko`）。
- `build/toolchain-aarch64`：AArch64 GCC 11 工具链（用户态解包）。
- `build/initramfs`：由当前 `linux-driver/init.c` 生成的新默认 initramfs（含 `SNAP` 与 `uart_drain` 标记）及 `vcore.dtb`。
- `deps/verilator-5.038`：Verilator 5.038；`build/verilator/cache` 为生成的 DMA/UVM 模型缓存。

Linux 构建目录若从别处复制，必须检查 `.cmd` 与自动生成文件中的绝对路径；本项目采用新源码路径下的独立构建树，不复用旧工作空间构建产物。

## 4. 常用开发命令

```bash
source "$HDVP_REPO_ROOT/env.sh"

# DMA / QEMU + Verilator
make -C "$SIM_DIR" dma-guard-verilator-qemu
make -C "$SIM_DIR" dma-verilator-qemu
make -C "$SIM_DIR" dma-vplan-verilator-qemu
make -C "$SIM_DIR" dma-route-verilator
make -C "$SIM_DIR" dma-sram-verilator-qemu

# Linux dmatest（唯一 LOGDIR）
LOGDIR="$HDVP_WORKSPACE_ROOT/evidence/regression/my-run" "$LINUX_DRIVER_DIR/run_linux_dma_test.sh"

# 离线 validator
OUTDIR="$HDVP_WORKSPACE_ROOT/evidence/regression/my-validator" \
  "$LINUX_DRIVER_DIR/tests/test_log_validator.sh"

# KDMA-14/15 完整矩阵（显式唯一 EVID，拒绝非空目录）
"$LINUX_DRIVER_DIR/tests/run_kdma14_15_acceptance.sh" --evid "$NEW_EVID/kdma" \
  --group all --profile all --release-repeat 3 --release-xcore 10 --debug-xcore 2 --uart-repeat 10
```

VCS/UVM 入口（有 VCS 与 UVM 的机器）：`make -C sim dpi-proto-check`、`python3 sim/tests/run_tests.py`、`make -C sim vcore-sync-test`、`make -C sim dma-vplan-smoke`、`make -C sim dma-route-test`；无 VCS/UVM 环境必须标记 BLOCKED/UNVERIFIED，不得记作 PASS。详见 `../HDVP-VCS-REGRESSION-GUIDE.md`（工作空间根目录）。

## 5. Git 工作流与证据

- 当前迁移开发分支：`migration/hdvp-workspace-bringup`（基线 `6dad23687b7fbce6429ae3d9c3bf665e6a66a39c`）。
- 不在 `main` 直接开发；不 force push；本阶段仅本地提交。
- 新证据写入 `$HDVP_WORKSPACE_ROOT/evidence/regression/hdvp-bringup-<日期>-<唯一>/`，不覆盖历史证据。
- 大型二进制、工具链、Linux 构建、VCS 输出、私有配置和回归日志不提交 Git（见 `.gitignore`）。
- 旧工作空间 `/data/zhiyang/uvm` 及旧证据按使用约定只读保留，不删除/移动/重命名；**不修改其文件系统权限**。旧树旧文件仍归原用户所有，操作系统仍允许写；所谓“只读”是使用约定，**不是强制只读隔离**。

## 6. PI 入口与回滚

```bash
# 切换（默认 PI_DIR=$HOME/uvm-cosim）；首次只接受已知 legacy 目标或缺失链接
scripts/pi-switch.sh --dry-run
scripts/pi-switch.sh
# 回滚（读取 archive 中最新 pi-switch-* manifest）
scripts/pi-rollback.sh --dry-run
scripts/pi-rollback.sh --manifest "$HDVP_WORKSPACE_ROOT/archive/pi-switch-<ts>-<pid>"
```

切换后 `$HOME/uvm-cosim/{workspace,build,pi}` 指向新仓库/新构建根，`legacy-*` 链接保留旧工程参考访问。`legacy-*` 的只读语义仅为**使用约定**：脚本不修改旧工作空间权限，也不创建强制只读视图，因此通过 legacy 链接写入仍可能修改旧树，严禁写入。用户改过或未经可信清单验证的 PI 文档/链接不会被覆盖或删除；`PROJECT.md`、`pi-context.env` 记录当前开发上下文与工作目录约定。
