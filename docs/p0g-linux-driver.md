# P0-G：Linux + DTB + platform driver 驱动 OpenTitan DMA

## 1. 状态摘要

目标机（`uvm-qemu-cosim-handoff-2026-12-20`，2026-12-21）已完成 **P0-G 原型闭环**：

- **G1 完成**：本地解压 `gcc-11-aarch64-linux-gnu` + binutils 2.38 交叉工具链，
  构建 `$UVM_ROOT/sw/linux`（7.4.0-rc7，commit
  `d74658b96e25068f71203c4be3d2c2c827f8b10c`）的 arm64 `Image`；
  静态编译最小 initramfs `/init`，不加载 DMA 驱动时可正常启动到用户态并 poweroff。
- **G2 完成**：由 QEMU `dumpdtb` 导出 `virt` 基础 DTB，追加
  `vcore_dma@0e000000`（`compatible = "vcore,opentitan-dma"`，`reg` 64KiB，
  `interrupts = <0 48 4>`）并用 `dtc` 编译；Linux `/proc/device-tree` 可见该节点；
  out-of-tree platform driver 通过 `devm_platform_ioremap_resource()` +
  `platform_get_irq()` + `devm_request_irq()` 完成 probe。
- **G3 原型完成**：Linux 内核态 `dma_alloc_coherent()` + DMA CSR 配置完成 256B
  内存到内存拷贝；真实 OpenTitan DMA RTL 经 `uvm_ram` 共享内存搬运数据；
  SV 中断 → QEMU axi-proxy → GICv3 SPI48 → Linux IRQ handler → completion；
  同时验证了 `RANGE_VALID=0` 的错误路径（`STATUS.ERROR` + `ERROR_CODE=0x40`
  即 `ERR_RANGE_VALID`，且中断触发）。

> 这是 **P0-G 原型**：正常拷贝和一条错误路径已实测；`abort`/超时注入、
> 模块卸载/重绑、长传输、字符设备/sysfs 用户接口和 Buildroot rootfs 尚未完成。
> 目标机结果独立记录，不混入源机 22/22 基线。

## 2. 数据流

```
Linux init (static /init)
  └─ finit_module("/vcore_dma.ko")
       └─ platform_driver probe (DT compatible "vcore,opentitan-dma")
            ├─ ioremap 0x0e000000 (64 KiB)  ── AXI→TL-UL CSR 访问
            ├─ request_irq(SPI48)           ── GICv3 INTID 80
            ├─ dma_alloc_coherent(32-bit)   ── guest RAM 0x40000000..0x4fffffff
            └─ DMA CSR 写入 CONTROL.go
                 └─ QEMU axi-proxy (0x0e000000 MMIO)
                      └─ /dev/shm/uvm_bridge ── SV dpi_bridge 拉取
                           └─ dma_dut_wrapper → OpenTitan DMA RTL
                                └─ TL-UL → tlul_mem_shared → /dev/shm/uvm_ram
                                     └─ 与 QEMU memory-backend-file 同一文件
            ◄── dma_done / dma_error
                 └─ dma_dut_wrapper.irq → dpi_bridge_set_irq(0, level)
                      └─ shared IRQ bitmap 位 56 → QEMU axi-proxy irq_bh
                           └─ qemu_set_irq → GICv3 SPI48/INTID80
                                └─ Linux vcore_dma_irq()
                                     ├─ 读 INTR_STATE / STATUS / ERROR_CODE
                                     ├─ 写 STATUS=0x2e 清 W1C
                                     └─ complete(&done)
```

## 3. 工具链与内核构建

目标机无系统级 `aarch64-linux-gnu-gcc`，且 LLVM 14 低于内核最低要求
（`min-tool-version.sh` 要求 LLVM ≥ 17.0.1）。采用用户态解包方案，不修改系统：

```bash
# 包目录（临时下载缓存 /tmp/apt-test/aarch64）
apt-get download \
  binutils-aarch64-linux-gnu gcc-11-aarch64-linux-gnu cpp-11-aarch64-linux-gnu \
  gcc-11-aarch64-linux-gnu-base libgcc-11-dev-arm64-cross libc6-dev-arm64-cross \
  linux-libc-dev-arm64-cross libc6-arm64-cross libgcc-s1-arm64-cross
# 解包到 $HANDOFF_ROOT/.build/toolchain-aarch64，并建 symlink
#   aarch64-linux-gnu-gcc -> aarch64-linux-gnu-gcc-11
# 关键环境变量：
export PATH="$HANDOFF_ROOT/.build/toolchain-aarch64/usr/bin:$PATH"
export LD_LIBRARY_PATH="$HANDOFF_ROOT/.build/toolchain-aarch64/usr/lib/x86_64-linux-gnu"
```

内核：`defconfig`（默认开启 GICv3、PL011、initramfs、`CONFIG_MODULES=y`、
`CONFIG_CMA=y` 等；无 `CONFIG_MODVERSIONS`）。命令：

```bash
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  defconfig
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  -j20 Image
```

产物：`.build/linux-build/arch/arm64/boot/Image`（51 MiB，arm64 Linux
`7.4.0-rc7-gd74658b96e25`）。日志：
`.build/target-2026-12-21/linux-{defconfig,build}.log`。

## 4. DTB 节点

`virt` 默认 DTB 没有 `0x0e000000` 节点。用 QEMU 导出基础 DTB（`-M virt,gic-version=3,dumpdtb=...`），
`dtc -I dtb -O dts` 反编译后在根节点末尾追加：

```dts
vcore_dma@0e000000 {
    compatible = "vcore,opentitan-dma";
    reg = <0x00 0x0e000000 0x00 0x10000>;
    interrupts = <0x00 48 0x04>;   /* GIC_SPI 48, level high */
    status = "okay";
};
```

`dtc -I dts -O dtb` 编译为 `.build/linux-test/vcore.dtb`；QEMU 通过 `-dtb` 启动。
启动后 `/proc/device-tree/vcore_dma@0e000000/compatible` 为
`vcore,opentitan-dma`。注意 `dtc` 仅警告节点 unit name 前导 0，不影响匹配。
驱动日志中 `platform_get_irq()` 返回 Linux virq 22（GICv3 外设中断分配号；
底层硬件是 QEMU 的 SPI48/INTID80；`/proc/interrupts` 与 IRQ 计数可验证）。

## 5. 驱动与 initramfs

源码位于 `uvm-qemu-cosim-full/linux-driver/`：

| 文件 | 说明 |
|---|---|
| `vcore_dma.c` | platform driver 原型：ioremap、request_irq、`dma_alloc_coherent`、DMA CSR 配置、普通拷贝自测、`RANGE_VALID=0` 错误路径、W1C 清 STATUS |
| `Kbuild` | `obj-m += vcore_dma.o` |
| `init.c` | 静态 initramfs `/init`：挂载 proc/sys/dev、`finit_module("/vcore_dma.ko")`、打印 `/proc/interrupts`、poweroff |
| `run_linux_dma_test.sh` | 一键启动 Verilator harness + QEMU、检查日志、输出 `LINUX-DMA-01: PASS/FAIL` |
| `README.md` | 构建与运行命令摘要 |

驱动模块构建（需要先在内核 build 目录生成 `scripts/module.lds` 并准备
`Module.symvers`；`Image` 构建已生成 `vmlinux.symvers`，复制为
`Module.symvers` 即可）：

```bash
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  modules_prepare
cp "$HANDOFF_ROOT/.build/linux-build/vmlinux.symvers" \
   "$HANDOFF_ROOT/.build/linux-build/Module.symvers"
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  M="$HANDOFF_ROOT/uvm-qemu-cosim-full/linux-driver" modules
```

initramfs 为静态 `/init` + `/vcore_dma.ko` 的 newc cpio.gz（约 304 KiB），位于
`.build/linux-test/initramfs-linux.cpio.gz`。

## 6. 目标机实测（LINUX-DMA-01）

命令（工作目录为包根）：

```bash
./uvm-qemu-cosim-full/linux-driver/run_linux_dma_test.sh \
  > .build/target-2026-12-21/linux-dma-test.log 2>&1
```

脚本使用独立 `/dev/shm/uvm-linux-test.*` 临时 shm/RAM 文件；Verilator harness
`~/.cache/qemu-sv-vcore/dma/Vdma_qemu_tb` 先启动并等待 `[VR] bridge ready`，
随后启动 QEMU：

```bash
qemu-system-aarch64 \
  -M virt,uvm-proxy=on,gic-version=3,memory-backend=ram \
  -object memory-backend-file,id=ram,size=256M,mem-path=<RAM>,share=on \
  -m 256 -cpu cortex-a57 -smp 1 \
  -kernel Image -initrd initramfs-linux.cpio.gz -dtb vcore.dtb \
  -append "console=ttyAMA0 rdinit=/init panic=-1" \
  -serial file:<UART> -display none -monitor none \
  -global axi-proxy.shm-path=<SHM>
```

结果：**PASS**（`LINUX-DMA-01: PASS (qemu_rc=0)`）。关键 UART 日志：

```
[VCORE_LINUX_INIT] start
[VCORE_LINUX_INIT] kernel=Linux release=7.4.0-rc7-gd74658b96e25
vcore_dma: loading out-of-tree module taints kernel.
vcore-opentitan-dma e000000.vcore_dma: probe: regs=0x000000000e000000 irq=22
vcore-opentitan-dma e000000.vcore_dma: VCORE_DMA_SELFTEST: src_dma=0x0000000044b57000 dst_dma=0x0000000044b60000 len=256 irq=22
vcore-opentitan-dma e000000.vcore_dma: VCORE_DMA_SELFTEST: error-path PASS (status=00000009 err=00000040)
vcore-opentitan-dma e000000.vcore_dma: VCORE_DMA_SELFTEST: PASS
[VCORE_LINUX_INIT] finit_module ret=0 errno=0 (Success)
[VCORE_LINUX_INIT] PASS
```

SV 侧日志（`stdbuf -oL` 保证刷新）：

```
[VR] ram mapped
[VR] bridge ready
[VR] irq -> 1
[VR] irq -> 0
[VR] irq -> 1
[VR] irq -> 0
```

对应证据：
- 两次中断脉冲分别来自正常拷贝完成和 `RANGE_VALID=0` 错误路径；
- `src_dma`/`dst_dma` 落在 QEMU guest RAM（0x40000000 起 256 MiB）及 SV
  `dpi_bridge_ram` 映射范围内；
- 错误路径 `STATUS=0x9`（BUSY/ERROR）且 `ERROR_CODE=0x40`（`ERR_RANGE_VALID`），
  IRQ handler 读 `STATUS`/`ERROR_CODE` 后写 `0x2e` W1C 清状态并 `complete()`；
- `finit_module` 返回 0，init 打印 `PASS` 后 `reboot(RB_POWER_OFF)`，QEMU 退出码 0。

日志：
- `.build/target-2026-12-21/linux-dma-test.log`
- `.build/target-2026-12-21/linux-dma-test.uart.log`
- `.build/target-2026-12-21/linux-dma-test.sv.log`
- `.build/target-2026-12-21/linux-{defconfig,build,modules-prepare,module-build}.log`

## 7. 已知限制与后续

1. **缓存模型**：QEMU TCG 不建模 CPU data cache；`virt` DTB 根有 `dma-coherent`，
   驱动使用 `dma_alloc_coherent()`；真实 SoC 仍需按平台缓存属性检查。
2. **out-of-tree 模块**：当前内核会打印 `taints kernel`；后续可把驱动移入
   `drivers/misc/` 或使用 Buildroot 外部模块流程。
3. **G3 待补**：`abort`/在途读 abort/超时注入、长传输（> chunk）、模块卸载/重绑、
   DMA 映射失败回退、字符设备或 sysfs 用户态接口；建议按 `dma_vplan_test.c`
   的 V7/V11 时序补充。
4. **rootfs**：当前为静态 `/init` 最小 initramfs，无 busybox/shell；如需完整
   Linux 用户态，可在 `$UVM_ROOT/sw/buildroot` 配置最小 aarch64
   busybox initramfs（`LINUX_OVERRIDE_SRCDIR` 已指向 `sw/linux`，但需要
   Buildroot 工具链/下载缓存）。
5. **回归集成**：目标机尚无 VCS/UVM 22/22；`LINUX-DMA-01` 作为目标机独立
   Linux case 记录，后续可在有 VCS/UVM 环境补齐并加入 `run_tests.py`。
6. **DTB 生成脚本**：当前基础 DTB 用 QEMU `dumpdtb` 导出后手工追加节点；后续
   可脚本化（并保留 `dtc` 警告清理）。


## 8. dmaengine 抽象与 kernel dmatest（2026-12-21 后续）

### 8.1 驱动结构

`uvm-qemu-cosim-full/linux-driver/vcore_dma.c` 已从“platform driver + 内置拷贝”
重构为 **dmaengine provider**，同时对旧 `LINUX-DMA-01` 直接 selftest 保持兼容
（`self_test=1` 默认在 `probe` 注册 dmaengine 前运行；可 `self_test=0` 关闭）。

核心对象：

```c
struct vcore_dma_dev {                    /* platform device / dma_device */
    struct device *dev;
    void __iomem *base;                   /* 0x0e000000, 64 KiB */
    int irq;
    struct vcore_dma_chan chan;
    struct dma_device dma_dev;
    struct completion selftest_done;      /* 旧 probe selftest */
    ...
};

struct vcore_dma_chan {                   /* 单通道 dma0chan0 */
    struct dma_chan chan;
    struct vcore_dma_dev *vdev;
    spinlock_t lock;
    struct list_head submitted;           /* tx_submit 后 */
    struct list_head issued;              /* issue_pending 后 */
    struct list_head completed;           /* IRQ 完成、待 tasklet 回调 */
    struct vcore_dma_desc *active;        /* 当前硬件执行描述符 */
    struct tasklet_struct task;
};

struct vcore_dma_desc {
    struct dma_async_tx_descriptor tx;
    struct list_head node;
    dma_addr_t src, dst;
    size_t len;
    u32 width;                            /* TRANSFER_WIDTH: 0/1/2 */
    u32 status, error_code;               /* 来自 STATUS/ERROR_CODE */
};
```

注册的 `struct dma_device` 能力/回调：

- `cap_mask`：`DMA_MEMCPY`；`directions = BIT(DMA_MEM_TO_MEM)`
- `copy_align = DMAENGINE_ALIGN_1_BYTE`（允许任意字节 alignment；按
  `src|dst|len` 自动选 4B/2B/1B `TRANSFER_WIDTH`）
- `src_addr_widths`/`dst_addr_widths`：1/2/4 字节
- `residue_granularity = DMA_RESIDUE_GRANULARITY_DESCRIPTOR`
- `device_alloc_chan_resources` / `device_free_chan_resources`
- `device_prep_dma_memcpy`
- `device_tx_status = dma_cookie_status`
- `device_issue_pending`
- `device_terminate_all` / `device_synchronize`
- `device_release`（空实现；资源由 platform dev 管理）
- 单通道 `dma0chan0`，注册 `dma_async_device_register()`

### 8.2 传输执行流程

```text
dmatest kthread
  ├─ dma_map_page()（32-bit DMA mask；guest RAM 0x40000000..0x4fffffff）
  ├─ device_prep_dma_memcpy()
  │    └─ kzalloc(vcore_dma_desc); 计算 width; dma_async_tx_descriptor_init()
  ├─ tx->callback = dmatest_callback
  ├─ tx->tx_submit()   → dma_cookie_assign() + 进入 submitted 队列
  └─ dma_async_issue_pending()
       └─ submitted → issued; 若 active 为空则 vcore_dma_start_next_locked()
            └─ 写 RANGE/SRC/DST/TOTAL/CHUNK/WIDTH/SRC_CONFIG/DST_CONFIG/INTR_ENABLE
               → CONTROL.go（硬件一次一个描述符）
IRQ: vcore_dma_irq()
  ├─ 读 INTR_STATE / STATUS / ERROR_CODE
  ├─ 写 STATUS=0x2e W1C
  ├─ dma_cookie_complete(&active->tx)  // cookie 先完成
  └─ 移入 completed; tasklet_schedule()
tasklet: vcore_dma_tasklet()
  ├─ completed 列表取出
  ├─ 启动 issued 中下一个（如果有多线程/排队的描述符）
  └─ dmaengine_desc_get_callback_invoke()
       └─ dmatest_callback() → wake_up(done_wait)
       └─ kfree(desc)
```

说明：

- IRQ 在硬中断中仅清状态、完成 cookie、移队列、调度 tasklet；回调在 tasklet
  上下文调用，符合 dmaengine 常见语义。
- 多个 dmatest 线程共享 `dma0chan0` 时，`submitted/issued` 软件队列串行化硬件执行；
  cookie/completed_cookie 由 `dma_cookie_assign()`/`dma_cookie_complete()` 维护。
- 错误路径：若 `STATUS.ERROR` 置位，`dmaengine_result.result` 报告
  `DMA_TRANS_READ_FAILED`；正常路径为 `DMA_TRANS_NOERROR`。
- 旧直接 selftest 使用 `vdev->selftest_active` + `vdev->selftest_done`，在同一 IRQ
  handler 中优先分支处理；不会进入 dmaengine 队列。
- 为获得 `dma_cookie_*`/`dmaengine_desc_get_callback_invoke` 等核心 inline helper，
  `Kbuild` 加入 `ccflags-y += -I$(srctree)/drivers/dma` 并 `#include "dmaengine.h"`
  （与树内 Xilinx DMA 驱动的做法一致；后续进树时改用相对路径）。

### 8.3 dmatest 模块

内核 `.build/linux-build/.config` 增加 `CONFIG_DMATEST=m`（`olddefconfig` 后
`CONFIG_DMA_ENGINE_RAID=y` 已自动满足），只构建单模块目标：

```bash
make -C $UVM_ROOT/sw/linux O="$HANDOFF_ROOT/.build/linux-build" \
  ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld \
  drivers/dma/dmatest.ko
# 产物：.build/linux-build/drivers/dma/dmatest.ko
```

注意：`make ... M=drivers/dma modules` 会尝试构建同目录其他厂商 DMA 模块并因
未构建依赖符号（如 `ti/k3-udma`）导致 modpost 失败；单目标 `drivers/dma/dmatest.ko`
可正常构建。日志：`.build/target-2026-12-21/linux-dmatest-{config,build}.log`。

initramfs 现在包含 `/vcore_dma.ko`、`/dmatest.ko` 和静态 `/init`；init 先加载
`vcore_dma.ko`（probe 完成 selftest 并注册 dmaengine），再加载 `dmatest.ko`
（参数由可选 `/dmatest.params` 覆盖），轮询
`/sys/module/dmatest/parameters/run` 直到变为 `N`（dmatest 完成并释放通道）后 poweroff。

`run=1` 应放在模块参数串末尾：dmatest 的 `run` 是 `module_param_cb`，解析到它时
即创建通道线程；放末尾可确保 `threads_per_chan` 等参数先生效。

### 8.4 目标机 dmatest 实测

默认 initramfs 参数：

```
iterations=8 test_buf_size=4096 timeout=5000 verbose=1 run=1
```

| 模式 | 参数补充 | 结果 | 日志 |
|---|---|---|---|
| 默认 IRQ 回调 | 8 次随机 offset/len（4 KiB buffer） | `dma0chan0-copy0: summary 8 tests, 0 failures` | `.build/target-2026-12-21/linux-dmatest-run.log` / `.uart.log` |
| Polled | `polled=1`，4 次 | `summary 4 tests, 0 failures` | `linux-dmatest-polled.log` / `.uart.log` |
| 默认 16 KiB buffer | `test_buf_size=16384`，4 次随机 offset/len | `summary 4 tests, 0 failures` | `linux-dmatest-16k.log` / `.uart.log` |
| 双线程共享单通道 | `threads_per_chan=2`，每线程 4 次 | copy0 4/4、copy1 4/4，0 failures | `linux-dmatest-2threads.log` / `.uart.log` |

默认模式 UART 关键日志：

```
vcore-opentitan-dma e000000.vcore_dma: VCORE_DMA_SELFTEST: PASS
vcore-opentitan-dma e000000.vcore_dma: registered dmaengine device dma0 (channel dma0chan0, irq=22)
dmatest: Added 1 threads using dma0chan0
dmatest: Started 1 threads using dma0chan0
dmatest: dma0chan0-copy0: result #1: 'test passed' with src_off=0x3b8 dst_off=0x2a9 len=0xa4e (0)
...
dmatest: dma0chan0-copy0: summary 8 tests, 0 failures 138.42 iops 224 KB/s (0)
[VCORE_LINUX_INIT] dmatest finished (run=N)
[VCORE_LINUX_INIT] PASS
```

双线程日志：

```
dmatest: Added 2 threads using dma0chan0
dmatest: Started 2 threads using dma0chan0
dmatest: dma0chan0-copy1: summary 4 tests, 0 failures ...
dmatest: dma0chan0-copy0: summary 4 tests, 0 failures ...
```

`run_linux_dma_test.sh` 已更新为同时检查：`VCORE_DMA_SELFTEST: PASS`、错误路径、
`registered dmaengine device dma0`、`dmatest: .*summary N tests, 0 failures`、
init PASS、SV IRQ；默认测试返回 `LINUX-DMA-01: PASS (qemu_rc=0)`。

### 8.5 当前限制

- 仅实现 `DMA_MEMCPY`（单描述符单次拷贝）；未实现 `device_prep_dma_sg`、
  `memset`、`xor`、`pq`，OpenTitan inline SHA 也未通过 dmaengine 暴露。
- `device_terminate_all` 对正在执行的描述符写 `CONTROL.abort` 后立即释放描述符；
  正常 dmatest 路径不会中止在途传输，但生产环境应等待 aborted IRQ/STATUS 后再安全
  释放 DMA buffer。
- 未做 runtime PM/clock/reset；out-of-tree 模块 taint kernel；未测试 `rmmod`/unbind-rebind。
- QEMU TCG 不建模 CPU cache、无 IOMMU；`dma_alloc_coherent`/`dma_map_page` 依赖
  `virt` DTB 根 `dma-coherent` 和 32-bit DMA mask。
- 完整 Buildroot rootfs 仍未构建；当前使用静态 initramfs + dmatest 模块。


## 9. Codex 第一轮审查修复（DMA-01..12）

2026-12-21 按 `DMA-KERNEL-REVIEW-2026-12-21.md` 完成修复，完整逐项说明与
KDMA 证据映射见 `docs/dma-kernel-review-fixes.md`，独立证据位于
`$HOME/uvm-cosim/logs/pi-fix-2026-12-21/`，源码快照在该目录
`source/`，RTL 依据在 `RTL-EVIDENCE.md`。

要点：

- **DMA-01/03/05/09**：`terminate_all()` 原子写 abort/记录取消；
  `synchronize()` 通过 RTL `tlul_req_outstanding` 约束的 barrier copy 排空后
  才释放/完成 canceled descriptor；cookie 按 active→issued→submitted 顺序完成
  并验证回绕；IRQ 在 `chan->lock` 内采样/W1C/摘除 active，只接受
  `DONE|ERROR` 终态；selftest 超时先 abort+barrier 再释放并令 probe 失败，
  不再注册 provider。
- **DMA-02/06/11**：每通道 32 项结果环保证 error/canceled cookie 查询返回
  `DMA_ERROR` 且不污染后续请求；`dma_prep_memcpy`/probe/selftest 全区间检查
  `[base, limit]`、零长度、u32 回绕；bus error 因 RTL 无方向位映射
  `DMA_TRANS_ABORTED` 并打印原始 status/error/cookie/地址。
- **DMA-04/07**：`dma_device` 生命周期由最终 `device_release` 管理
  （`kfree_rcu`），解绑时 dead 阻止新请求；descriptor 正常/取消/未提交路径
  统一 `dma_descriptor_unmap()`，支持 `DMA_CTRL_ACK` 保留、未 ACK 列表回收和
  `dma_run_dependencies()`。
- **DMA-08/10/12**：init 传播加载/等待失败；`check_linux_log.py` 严格校验
  线程集合/迭代/结果/fatal，12 个正负样本自测通过；新增
  `latency_stats` 测量（实测持锁 MMIO max < 0.7 ms）；参数均 0444 probe-time
  只读，CSR 配置统一 helper。

目标机验收：`tests/run_dma_fix_acceptance.sh` 全部 10 组用例 PASS；KDMA-14/15
（SMP/KASAN/lockdep/DMA API debug）因当前 defconfig 未启用对应 debug 配置且
QEMU 运行 `-smp 1`，记录为未运行。源机 22/22 未改动。


## 10. Codex 第二轮复审（R2-01..R2-06）修复

- **R2-01**：selftest IRQ 同样只接受 `DONE|ERROR` 终态；先屏蔽/清旧源、
  `synchronize_irq`，同锁发布 selftest_active+GO；任何 GO 后失败先 quiesce
  再释放并阻止 probe 注册；注入测试 `r2-01-selftest-irq-inject` PASS。
- **R2-02**：remove/terminate/synchronize 在同一锁内先清 `INTR_ENABLE` 再切换
  dead/quiescing，锁外 `synchronize_irq`；DONE/ERROR pending 与 BUSY+injector
  解绑测试 `r2-02-pending-irq-unbind` PASS。
- **R2-03**：`sync_lock` mutex 串行化可睡眠 synchronize；并发 release+unbind
  测试 `r2-03-concurrent-drain` 仅 1 次 barrier、回调 0、unmap 一次、重绑
  PASS；永久无响应记录为需平台复位恢复。
- **R2-04**：拒绝 tx_submit 时锁外 unmap + kfree descriptor；测试标记
  `rejected submit cleanup + unmap PASS`。
- **R2-05**：validator 强制 `--expect-scenario`、唯一 start/PASS/加载参数及
  核心子项；负例扩展至 23 个全部 PASS。
- **R2-06**：验收脚本默认唯一 EVID、拒绝覆盖非空目录、唯一 WORK、分层
  source、相对路径 meta；连续两次运行原证据哈希不变（自检日志见
  `$HOME/uvm-cosim/R2-06-EVIDENCE-ISOLATION.log`）。

R2 证据：`$HOME/uvm-cosim/logs/pi-fix-r2-2026-12-21/`（13/13 PASS）；
第一轮证据 `$HOME/uvm-cosim/logs/pi-fix-2026-12-21` 未变。


## 11. Codex 第三轮复审（R3-01..R3-03）修复

- **R3-01**：`tests/vcore_dma_test.c` 并发测试重构：`chan_owned` 所有权、
  可取消启动等待、所有返回路径先停线程再释放栈 ctx/资源、不可恢复超时保持
  阻塞由宿主兜底；scenario4 独立验证 pre-submit failure、wait-timeout
  cancellation、second-thread-create failure，scenario3 保持正常并发并维持
  单 barrier/contention 证据。
- **R3-02**：`check_linux_log.py` 核心子项精确计数；R2-01 `--expect-injection`
  校验 pre.ko 加载参数、schedule/write 次数、掩码、注入时间戳阶段和
  `nonterminal_irq_count`；scenario3 严格校验唯一 barrier start(count=1)/done
  (status=0x2)/contention 以及 start<contention<done；`test_log_validator.sh`
  扩至 37 个正/负样本（含 no-injection/no-barrier/duplicate drain 等）。
  注入模块迁移 `system_percpu_wq`。
- **R3-03**：`run_dma_fix_acceptance.sh` 改为 `set -euo pipefail`、先创建并
  校验私有 WORK 再创建 EVID、拒绝非空 EVID (rc=2)、去预删除并在私有副本构建
  模块；`test_script_safety.sh` 覆盖 invalid TMPDIR、unavailable EVID_BASE、
  nonempty EVID 三项受控负测；R3 证据根保存相对路径 manifest 与基线哈希。

R3 独立证据：`$HOME/uvm-cosim/logs/pi-fix-r3-2026-12-21/`（14/14 PASS）；
前两轮证据哈希未变；KDMA-14/15 未运行（配置限制同前）。


## 12. Codex 第四轮复审（R4-01..R4-03）修复

- **R4-01**：`tests/vcore_dma_test.c` 并发测试使用 `remove_claimed`/
  `release_claimed` 原子交接；所有返回路径先停止线程，再依据最终 claim 决定
  主线程是否释放通道；scenario 4 新增超时采样后、cleanup 前由释放线程接管的
  controlled interleave（`concurrent timeout-release handoff PASS`）。
- **R4-02**：`init.c` `drain_and_poweroff()` 对 stdout 与 `/dev/ttyAMA0`
  调用 `tcdrain`、打印 `uart_drain` 返回值、fsync+150ms 延迟后排空并 reboot；
  validator 强制唯一 `uart_drain`、tcdrain 成功与尾部 PASS/latency_stats；
  r2-01 注入组连续 10 次复跑原始 UART 全部完整；验证器单元测试使用
  `tests/fixtures/` 独立完整基准，新增缺失尾部负例。
- **R4-03**：全部 5 处 `dma_map_page()` 仅在成功后设置 `to_cnt=1`；新增
  mapping-failure `to_cnt=0` 无无效 unmap 检查；零长度 prep 意外成功分支
  `desc_free` 后置 `tx=NULL`，cleanup 使用单一释放点。

R4 独立证据：`$HOME/uvm-cosim/logs/pi-fix-r4-2026-12-21/`（24/24 PASS，
validator 41 cases；前三轮证据哈希未变）。


## 13. KDMA-14/15（多 vCPU 并发与调试内核验收，2026-12-21）

完整报告见 [kdma14-15-report.md](kdma14-15-report.md)，证据说明见
[kdma14-15-evidence.md](kdma14-15-evidence.md)；最终独立证据目录：
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`（116 组用例
全部 PASS）。provider 主路径未改，`vcore_dma.c` SHA-256 保持
`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`；
R5 单核基线哈希和 R1–R4 旧证据哈希未变。

### 13.1 KDMA-14 多核并发 — PASS

- `run_linux_dma_test.sh` 支持 `VCPUS=1|2|4` 与 `-accel tcg,thread=multi
  -smp N`；`init.c` 输出 before/after CPU、IRQ、KASAN/lockdep/DMA-API 快照。
- `tests/vcore_dma_test.c` 新增：
  - scenario 5：跨核并发提交（16 KiB + guard），2 核 submit/IRQ 角色互换，
    4 核 submit CPU0/1 互换 + IRQ CPU2 + term CPU3；校验实际 submit/callback
    CPU、cookie 唯一、`second_before_first_done`、`/proc/interrupts` 目标
    CPU 增量与非目标 0；`/proc/irq/N/smp_affinity_list` 写失败（-22）时回退
    `irq_force_affinity()` 并校验 `effective_affinity_list`。
  - scenario 6：跨核 submit + `dmaengine_terminate_sync`，校验 active 确认、
    单次 barrier(status=0x2)、旧回调 0、cookie `DMA_ERROR`、复用缓冲内容。
  - scenario 3/4 记录 `CONC_CPUS` 并绑定 CPU0/1。
- release 35/35 PASS：14-A 1/2/4 vCPU 默认回归 3；14-B 2/4 vCPU IRQ
  dmatest 3 轮 6；14-C polled/16 KiB 4；14-D 跨核 submit/IRQ 2（每拓扑 10
  轮）；14-E scenario 6（20 轮）、scenario 0–2（6）、scenario 3 并发
  release/unbind 3 轮（6）、scenario 4 cleanup/timeout-release 3 轮（6）。
- validator 对 SMP scenario 3 允许 1..2 条合法 contention（`dma_release_channel`
  内两次 synchronize + remove synchronize），仍校验唯一 barrier start/done、
  status=0x2 与窗口邻接；单核保持 R3 严格 1 条且 `start < contention < done`。

### 13.2 KDMA-15 调试内核 — PASS（拆分 profile，组合未验证）

- 组合 debug（Generic KASAN + lockdep + DMA_API_DEBUG）在 256 MiB 下因
  KASAN 大 Image/影子页导致 memblock 连续空闲不足，触发 Linux 7.4-rc7
  stackdepot 低内存回退缺陷（`init_stack_table` 用未回退的 1<<20 entries
  覆盖 kernel Image）；保留失败日志（`build/prep-full-debug-memory-pressure-analysis.txt`）。
- 按指南拆分：
  - `debug-kasan`：Generic KASAN + DEBUG_FS（无 lockdep/DMA API debug），
    Image SHA `c43c94c0...`；debug DTB 禁用未用 `/pcie@10000000`、`/flash@0`
    节点，cmdline 增 `loglevel=7 earlycon=pl011,0x09000000 cma=0`；
  - `debug-lockdep`：PROVE_LOCKING/lockdep + DEBUG_ATOMIC_SLEEP +
    DMA_API_DEBUG（无 KASAN），Image SHA `18cdbd29...`，标准 DTB +
    `loglevel=7 earlycon`。
  模块均在各 O 树私有源码副本重编，vermagic `-kdma15`；KASAN provider/test
  各 8 个 `__asan_*` 引用，lockdep 为 0。
- 每个 profile 39/39 PASS：15-A 1 vCPU 13 组 R4 主用例 + 10 次 UART 复跑
  （23）；15-B 2/4 vCPU 各 8 组（16）。KASAN 39 例均有
  `KernelAddressSanitizer initialized (generic)` 与 `kasan_symbols_present=1`；
  lockdep 39 例均有 lockdep 启动信息、`debug_locks=1`、`lockdep_bytes=1651`、
  DMA-API `disabled=N`/`error_count=0`/`driver_filter=none` 及 before/after
  起止计数，无 detector fatal。
- 15-C：validator 57 个正/负样本（保留原 41 + 新增 16）、旧脚本安全 3/3、
  新 KDMA 脚本安全 3/3 全部 PASS。
- 未覆盖：KASAN+lockdep+DMA API debug 同内核组合未运行；源机 VCS/UVM 22/22
  仍分开记录，未在目标机重跑。


## 14. 2026-12-22 独立复审修复（KDMA-14/15 review）

复审报告：`$UVM_ROOT/KDMA-14-15-REVIEW-2026-12-22.md`；修复报告：
[kdma14-15-review-fix-report.md](kdma14-15-review-fix-report.md)；证据：
[kdma14-15-review-fix-evidence.md](kdma14-15-review-fix-evidence.md)；最终证据
`$HOME/uvm-cosim/logs/pi-kdma14-15-20261222-final5/`（122/122 PASS，
validator 70/70）。final4 原样保留。

- **生命周期**：XCORE/XTERM 回调上下文 heap 化；停止线程→drain 成功→读数据/
  释放；drain 失败保留资源并 quarantine、中止后续轮；新增 scenario 7 四类
  定向故障（callback/terminate/reuse timeout + thread-create failure）。
- **XTERM 迟到访问**：独立 new_src/图案、reuse_len=4096、0xcc 哨兵、双侧 guard
  与尾段检查、最终同步后 old_cb_final 重读、cookie 记录、negative detector
  自测；14-E/15-B 重验通过。
- **XCORE 证据**：provider 增加锁保护 trace ring 与只读 `test_trace`；validator
  强制第二笔 submit 的 active cookie == 第一笔 cookie。
- **validator/init**：RCU stall fatal、cb CPU 在线、total delta 等式、设备
  valid+empty==kernel total；`init.c` 区分 `empty`/`missing`/非空并失败缺失
  DMA debug 快照；负样本 70 个全 PASS。
- **现象记录**：新增逐轮 valid/empty/active IRQ 计数；final5 20 个 XCORE 轮次
  均 target=2、valid=2、empty=0、active=2，未复现 final4 delta=3；口径已可
  直接归因。
- provider 新 SHA：
  `b9ae204a925998cd6c0a19ffadced5e5706015d48d484daed01501eea32cbf2d`
  （仅测试观测 trace/counters；DMA 主路径未改）。


## 15. 2026-12-22 独立复审 R2 修复

报告：[kdma14-15-review-r2-fix-report.md](kdma14-15-review-r2-fix-report.md)；
证据：[kdma14-15-review-r2-fix-evidence.md](kdma14-15-review-r2-fix-evidence.md)；
最终证据 `final6`（122/122 PASS，validator 82/82）。

- R2-01：XCORE 分配失败空指针安全分支、原始 -ENOMEM、无提交/issue、四分配点
  scenario 7 注入 + recovery round；R2-02：scenario 7 详细记录一致性与
  submit_err 拒绝；R2-03：valid/active/empty IRQ 分项约束；R2-04：D trace
  保存完成前 cookie，正常请求验证 S→Q→D cookie 链。final4/final5 与旧证据
  未改；release/KASAN/lockdep 全回归重跑。


## 16. 2026-12-22 独立复审 R3 修复（离线验证器）

报告：[kdma14-15-review-r3-fix-report.md](kdma14-15-review-r3-fix-report.md)；
证据：[kdma14-15-review-r3-fix-evidence.md](kdma14-15-review-r3-fix-evidence.md)。

- R3-01：共用 XCORE 单轮校验函数；scenario 7 恢复轮要求位于 alloc-fail-suite
  与 recovery marker 之间唯一 `XCORE round=0`，并完整校验双 cookie、S/Q/D、
  CPU/回调/数据/状态/IRQ 分项；新增缺失/重复/错序/链断/IRQ 矛盾负例。
- 仅改离线验证器与测试样本；final6 封存 119 份 UART 直接重放 119/119，
  验证器 88/88，目录安全 3+3；未重跑仿真；final4/5/6 与 provider 未改。
