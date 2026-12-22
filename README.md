# hybrid_dv_platform

使用 QEMU 的 AArch64 虚拟平台驱动 SystemVerilog DUT。共享内存桥连接 QEMU 与 DPI，支持寄存器访问、中断和 DMA 数据传输。参考设计包括寄存器组和 OpenTitan DMA + SRAM。

[系统导览](docs/overview-guide.md) · [DMA + SRAM](docs/dma-sram.md) · [Linux 驱动](linux-driver/README.md) · [ABI v3](docs/abi-v3.md)

## 本机检查

在 Linux 干净终端中从仓库根目录执行。需要 Bash、GNU Make、C 编译器和 Python 3。请不要加载旧工作空间的 env.sh。

```sh
make check
```

该目标在临时路径运行 C 桥接自测，随后执行 Linux UART 日志验证器的 88 个用例。无需 VCS、QEMU 或子模块。VCS 环境可以另行执行 make -C sim dpi-proto-check。

## 第三方源码与仿真

```sh
make deps
make prepare-qemu
make qemu
make dma
```

- make deps 初始化两个顶层 Git 子模块。third_party/qemu 固定 QEMU v10.2.4，third_party/opentitan 固定 OpenTitan 完整仓库。实际 RTL 清单在 proto/opentitan_dma/rtl_files.txt。
- make prepare-qemu 在 build/qemu 创建依赖本地子模块的可再生工作副本，应用 patches/qemu.patch，并连接 shared/ 中的 ABI 及客户端。不要把唯一改动留在 build/ 下。变更代理后请同步更新补丁，含新增文件。
- make qemu 需要 QEMU 的构建依赖、Python 和 Ninja，首次配置可能需要下载额外依赖。make dma 需要 Verilator、Clang/LLD 和 AArch64 guest 构建工具。集成仿真使用共享内存，请避免多个实例同时使用默认路径。
- Linux 源码、内核镜像、initramfs、交叉编译工具链和 VCS 需另行提供。运行严格日志检查需要包含 snapshot 与 uart_drain 标记的 initramfs。

## 目录与维护

| 路径 | 用途 |
| --- | --- |
| sim/ | SV/UVM、DPI、guest、回归测试和性能基线 |
| shared/ | QEMU 和仿真侧共用的桥接接口 |
| linux-driver/ | DMA 驱动、init 程序、测试模块和日志样本 |
| proto/ | OpenTitan DMA 原型和 RTL 文件清单 |
| scripts/、patches/ | QEMU 工作副本准备及本项目的定制差异 |
| docs/ | 设计文档和历史开发记录 |

历史文档中的旧交接路径、验收证据和 session 引用仅供追溯。当前构建入口以根目录 Makefile 为准。运行产物、个人会话、工具链和封存证据不随仓库分发。

第三方代码各自遵循上游许可证。主项目尚未指定发布许可证。公开发布前请确认代码、补丁、历史文档和测试样本的分发权限。
