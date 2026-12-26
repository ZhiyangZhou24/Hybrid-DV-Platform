# Hybrid-DV-Platform

使用 QEMU 的 AArch64 虚拟平台驱动 SystemVerilog DUT 的软硬协同验证平台。共享内存桥把 QEMU 的 MMIO 访问、DMA 数据面、中断和信号转发到 SystemVerilog DPI 测试台；参考 DUT 包括寄存器组和 OpenTitan DMA + SRAM，Linux 侧提供 dmaengine provider、dmatest 与 KDMA-14/15 验收矩阵。

## 快速开始

在干净 shell 中从任意目录加载仓库环境（不要 source 旧 UVM 工作空间的 `env.sh`）：

```bash
source /path/to/hybrid_dv_platform/env.sh
scripts/check-env.sh
make check
```

`make check` 在临时路径运行 C 桥接自测并执行 Linux UART 日志验证器的 88 个用例；不需要 VCS、QEMU 或已初始化的子模块。

## 第三方源码与构建

```bash
make deps               # 初始化 qemu / opentitan submodules（固定 commit）
make prepare-qemu       # build/qemu 可再生产 worktree + patches/qemu.patch + shared symlink
make qemu               # configure + ninja 构建 QEMU aarch64-softmmu
make dma                # QEMU + Verilator DMA + SRAM 联合仿真
```

- `third_party/qemu` 固定 QEMU v10.2.4（`3e0bcba1ca7d6607ca49a988d165f052a3a53323`），`third_party/opentitan` 固定 OpenTitan（`7433c2bb5a488beddffcacf15f821bd194cc60f0`）。第三方子模块保持干净；定制只存在于 `patches/qemu.patch` 和 `shared/`。
- `patches/qemu.patch` 包含 `axi-proxy`、`bridge_client`、ABI header 与 `virt` 机器接线；`prepare-qemu.sh` 通过 symlink 把 QEMU 源码中的 bridge 文件解析到本仓库 `shared/`，确保 ABI 单一权威。
- 外部依赖、工具链、Linux 构建树、initramfs 与回归证据位于仓库父级工作空间（`HDVP_WORKSPACE_ROOT`）的 `deps/`、`build/`、`evidence/`，不提交 Git。布局和约束见 [工作空间与开发指南](docs/hdvp-workspace-guide.md)。
- `make dma` 需要 Verilator 5.x、Clang/LLD 和 AArch64 guest 构建工具；集成仿真使用 `/dev/shm`，每个脚本使用唯一路径并自终止。Linux 默认回归需要 `build/linux-release`、`build/initramfs` 与 `build/toolchain-aarch64`。
- VCS 环境可执行 `make -C sim dpi-proto-check`、`python3 sim/tests/run_tests.py` 等；无 VCS/UVM 的机器只运行 Verilator/C/Linux 流程，并如实记录 BLOCKED/UNVERIFIED。

## 目录与维护

| 路径 | 用途 |
| --- | --- |
| `env.sh` | 任意 cwd 可 source 的环境入口；防止与旧 UVM 工作空间环境串用 |
| `scripts/` | `prepare-qemu.sh`、`check-env.sh`、`verify-workspace.sh`、`pi-switch.sh`、`pi-rollback.sh` |
| `sim/` | SV/UVM、DPI、guest、回归测试与性能基线 |
| `shared/` | QEMU 和仿真侧共用的 ABI v3 与 BridgeClient 唯一权威 |
| `linux-driver/` | dmaengine provider、init、测试模块、日志 validator 与 KDMA-14/15 验收脚本 |
| `proto/` | OpenTitan DMA 原型和 RTL 文件清单 |
| `patches/` | QEMU 完整定制补丁 |
| `docs/` | 平台设计、ABI、DMA/Linux 验收与历史开发记录 |
| `workspace-local.conf.example` | 本机配置模板（复制到工作空间根目录 `workspace-local.conf`，不提交） |

## 验证与证据

```bash
scripts/verify-workspace.sh              # 工作空间、ABI、QEMU patch/submodule、PI 与旧证据只读检查
scripts/verify-workspace.sh --full       # 另跑 L0/validator/DMA-QEMU/Linux-default（唯一证据目录）
```

新证据只写入 `$HDVP_WORKSPACE_ROOT/evidence/regression/<唯一目录>`，不覆盖既有证据；旧 UVM 工作空间、历史 final4/5/6 证据和封存 Manifest 只作参考基线，**仅按使用约定只读，不修改其文件系统权限**（不是强制只读隔离，禁止写入）。当前迁移分支为 `migration/hdvp-workspace-bringup`，开发约定、PI 切换/回滚和环境隔离规则见 [docs/hdvp-workspace-guide.md](docs/hdvp-workspace-guide.md)。

## 文档索引

[系统导览](docs/overview-guide.md) · [双向 AXI 契约](docs/bidirectional-axi.md) · [AXI 接口](docs/axi-interface.md) · [AXI Master](docs/axi-master.md) · [AXI Slave](docs/axi-slave.md) · [AXI Backend](docs/axi-backend.md) · [AXI 错误策略](docs/axi-error-policy.md) · [AXI 验证计划](docs/axi-verification-plan.md) · [地址表](docs/address-map.md) · [统一配置源](docs/platform-config.md) · [Bridge Review Guide](docs/bridge-review-guide.md) · [ABI v3](docs/abi-v3.md) · [ABI v4](docs/abi-v4.md) · [AXI-12..17 总览](docs/axi12-17-development.md) · [Burst](docs/axi-burst.md) · [多笔在途](docs/axi-multi-outstanding.md) · [Direct RAM](docs/axi-direct-ram.md) · [差分验证](docs/axi-differential.md) · [多端口](docs/axi-multiport.md) · [DMA + SRAM](docs/dma-sram.md) · [地址路由](docs/dma-routing.md) · [Linux 驱动](linux-driver/README.md) · [P0-G Linux 验收](docs/p0g-linux-driver.md) · [KDMA-14/15 报告](docs/kdma14-15-report.md) · [TODO](docs/TODO.md)

第三方代码各自遵循上游许可证。主项目尚未指定发布许可证；公开发布前请确认代码、补丁、历史文档和测试样本的分发权限。


## Sprint 3 AXI 快速验证

```bash
source ./env.sh
make axi-soc-test
make axi-example-test
make axi-concurrency-check
make axi-linux-test
make axi-sprint3-check
make axi-core-check            # platform core regression (no Linux assets required)
make axi-core-test             # qemu_soc integration matrix (CORE-02)
make axi-core-process-test     # supervisor exit/cleanup tests (CORE-01)
make axi-soc-mmio-test         # qemu_soc reverse RAM/MMIO matrix (CORE-03)
make axi-vcs-test              # VCS/UVM entry (BLOCKED when VCS/UVM absent, CORE-04)
make axi-linux-early-exit-test # real Linux early-poweroff negative (CORE-01)
make axi-instance-isolation-test # AXI-18/H01 multi-instance config/locks/identity/cleanup
make axi18-real-multi-test      # AXI-18 real two-instance QEMU + SV/Verilator cosim
make axi19-multi-irq-test       # AXI-19 multi-line IRQ unit + real QEMU GICv3
make axi-platform-multi-dut-test # P0 standard multi-DUT entry (SoC/DMA x default/alt config)
make axi12-17-check             # AXI-12..17: ABI v4/burst/multi-outstanding/direct-RAM/differential/multi-port
```

## Sprint 2 AXI 快速验证

```bash
source ./env.sh
make axi-interface-check
make axi-master-test
make axi-slave-test
make axi-backend-test
make axi-bidir-test
make axi-random-test
make axi-sprint2-check
```
