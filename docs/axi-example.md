# AXI-11 第三个参考 DUT：examples/bidirectional_axi

目录：`examples/bidirectional_axi/`。当前 Sprint 3 首轮已交付**裸机**流程；Linux 接入作为 Sprint 3 后续项继续（未声称完成）。

## 1. DUT（`rtl/bidir_axi_dma.sv`）

最小原生 AXI4 DMA 参考 DUT：

- 前向 AXI4 Slave（32-bit proxy offset）：CSR + 4 KiB local SRAM 窗口；仅接受对齐单拍 4/8B，其他显式 SLVERR 无副作用；
  - **WSTRB**（S3-R1-01）：零掩码对 CSR/SRAM 均返回 OKAY 且无副作用；合法 lane 内的部分掩码按字节更新（DESC_LO/HI、SCRATCH 支持低/高半字，SRAM 按字节更新）；越出寻址 lane 的掩码返回 SLVERR 且无副作用；CTRL.START 仅在 byte0 被写且 bit0=1 时触发；IRQ_CLEAR 仅在 byte0 被写时清 IRQ；
  - **非法 burst/WLAST**（S3-R1-03）：单拍仅允许 FIXED/INCR；单拍 WRAP/reserved 读写 SLVERR；单拍 WLAST=0 返回 SLVERR 无副作用并计 `protocol_error_count`；多拍写（任意 AxBURST）不执行副作用，吸收全部剩余 W 拍（到 AxLEN+1 或 WLAST 先到者）后仅返回一个 B SLVERR，早到/缺失 WLAST 计入协议错误；多拍读返回 AxLEN+1 拍 SLVERR 且仅末拍 RLAST；B/R 在背压下保持稳定，错误后合法事务可恢复；
- 反向 AXI4 Master（64-bit 系统物理地址）：单拍 8B，经 `qemu_soc.s_*` 访问 QEMU RAM；
- 单 IRQ：DMA done/error 置高，CSR `0x40` byte0 写清除。

CSR：

| 偏移 | 名称 | 说明 |
|---|---|---|
| `0x00` | CTRL | W 写 bit0=1 启动（idle 时）；R bit0=busy |
| `0x04` | STATUS | R `[0]busy [1]done [2]error [3]irq` |
| `0x10` | DESC_LO | DDR descriptor 地址低 32 位（RW） |
| `0x14` | DESC_HI | DDR descriptor 地址高 32 位（RW） |
| `0x1C` | SCRATCH | 独立 MMIO 读写寄存器（RW） |
| `0x20` | LAST_LEN | 最近一次 DMA 字节数（R） |
| `0x2C` | IRQ_DELAY | 测试/验证用 IRQ 延迟周期数（0=立即 IRQ，RW；Linux 超时恢复测试使用） |
| `0x40` | IRQ_CLEAR | byte0 写清 IRQ（兼容 `sim/guest/irq_support.h`） |
| `0x1000..0x1fff` | LOCAL_SRAM | 4 KiB 本地 SRAM，经 M_AXI 4/8B 单拍访问 |

DDR descriptor（4×64-bit LE）：`[0]=src_addr`、`[1]=dst_addr`、`[2]=byte_len (8..256, 8 的倍数)`、`[3]=flags`。
DMA 状态机：读 4 个 descriptor 字 -> 校验 -> 逐拍读 src 到 local SRAM + 内部 buffer -> 逐拍写 dst -> DONE/IRQ；任一 AXI 错误进入 error/IRQ。

## 2. 裸机 guest 测试

- `guest/dma_test.c`（`AXI_DMA_001`，S3-R1-02 修复完整）：
  1. GIC 初始化后**在写 CTRL.START 之前屏蔽 IRQ**，整个 START 窗口 IRQ 保持 masked；
  2. **Round 1（立即完成）**：8B DMA，IRQ masked 下在受控窗口内轮询 STATUS done（复现原 START..WFI 竞态），再 `WFI`（pending masked IRQ 立即唤醒）并放行 IRQ；等待 loop 同时检查 `g_irq_count`、INTID80、STATUS done、LAST_LEN（有界轮询避免死等）；IRQ handler 经 M_AXI 写 CSR `0x40` 清 IRQ；
  3. **Round 2（延迟完成）**：重新在 START 前屏蔽 IRQ，32B DMA，START 后立即进入 `WFI`，完成中断唤醒后再放行 IRQ；同样检查 IRQ+done+LAST_LEN；
  4. 两轮均验证 DDR destination 全匹配、**经 M_AXI 读取 DUT local SRAM** 全匹配；打印 `GUEST_AXI_DMA_IMMEDIATE_PASS` / `GUEST_AXI_DMA_DELAYED_PASS` / `GUEST_AXI_DMA_PASS`，写 debug finish。
- `guest/mmio_test.c`（`AXI_MMIO_001`）：仅经 forward M_AXI 写/读 SCRATCH、DESC_LO/HI 与 STATUS；验证 DUT DMA 与 reverse backend 完全空闲（`backend_req_count=0`、无反向 AXI 事务），避免用 RAM 通过替代 MMIO 设备访问验证。
- **forward 单元回归** `tb/axi_dma_forward_tb.sv`（无 QEMU，直接驱动 DUT forward slave）：覆盖零/部分/高低半字 WSTRB（CSR/SRAM）、非法 lane 掩码、CTRL/IRQ_CLEAR mask 语义、单拍 WLAST=0、单拍 WRAP/reserved、多拍写收全再回一次 B（含早到/缺失 WLAST + protocol_error_count + BREADY 背压）、多拍读 LEN+1 拍 SLVERR+RLAST（含 RREADY 背压、WRAP）、错误后合法读写恢复。

## 3. 测试台与入口

- `tb/bidir_axi_example_tb.sv`：`qemu_soc` + `bidir_axi_dma`；参数 `+MODE=dma|mmio`。
  - DMA 模式断言（两轮合计）：反向 AW/W/B=5，AR/R=13，backend=18（read=13/write=5），DUT done/last_len=32，local SRAM 内容，IRQ 上升/下降=2/2，protocol_error_count=0，无 fault/stale。
  - MMIO 模式断言：forward AW/W/B 与 AR/R 配平且 ≥3，全部反向计数=0，backend=0，SCRATCH=`0x12345678`，DMA idle/无 IRQ。
- `run_axi_dma_example_verilator.sh`：编译 Verilator TB 与两个 guest ELF，顺序运行真实 QEMU（`axi-proxy.reverse=on`、GICv3、256 MiB virt）。入口 `make axi-example-test`。
- 当前结果（真实 QEMU + Verilator 5.038）：
  - `AXI_DMA_FORWARD_TB: PASS`（WSTRB/burst/WLAST/backpressure/recovery 全项）；
  - `AXI_DMA_001: PASS`：两轮合计 `rev_aw=5 rev_ar=13 backend=18 irq_rises=2 irq_falls=2 last_len=32`（具体 cycles/forward 计数见日志；R3 新增 Linux 端到端见下节）；
  - `AXI_MMIO_001: PASS`：`backend=0 scratch=0x12345678`。

## 4. Linux 端到端接入（Sprint 3 R3 完成首版，R4 完成可靠性修复）

目录：`examples/bidirectional_axi/linux/`

- **设备树**：`build_assets.sh` 从 workspace QEMU `virt,gic-version=3` dumpdtb 注入 `/bidir_axi_dma@0e000000`，`compatible="vcore,bidir-axi-dma"`、`reg=<0 0x0e000000 0 0x10000>`、`interrupts=<0 48 4>`（SPI48/INTID80）；支持 `AXI11_DTB_DEBUG=1` 时禁用 `/pcie@10000000`、`/flash@0`（供 KASAN/Lockdep debug kernel 使用）；校验后输出 `vcore-axi11.dtb/.dts`。
- **Linux 驱动**：`driver/bidir_axi_dma.c` + `Kbuild` + `uapi/bidir_axi_dma_uapi.h`：out-of-tree platform/misc 驱动（match `vcore,bidir-axi-dma`），ioremap 64KiB、`platform_get_irq`/`request_irq`、`dma_alloc_coherent` 4KiB descriptor/src/dst、`/dev/bidir_axi_dma`；UAPI 请求含 `delay_cycles`（测试用 `IRQ_DELAY`）与 `quiesce_ms`，结果含 `irq_delta`/`busy_after`/`recovered`。
  - **S3-R3-01 DMA/IRQ 归属状态机**：所有 DMA 经串行化所有权，IRQ handler 以 active/fault 标志 + active_irq/late_irq 计数归属；正常/error/timeout/signal 路径都确认 DUT idle、等待旧 IRQ handler 完成并 `synchronize_irq` 后才清 active/复用 coherent 缓冲区；timeout 且 quiesce 窗口后仍 BUSY 时置 sticky fault，立即复用返回 `-EBUSY` 且不覆盖 descriptor/buffer；硬件最终 idle 且迟到 IRQ 被记录/sync 后，下一次请求自动恢复（`recovered=1`），`irq_delta` 只统计新请求；信号打断（无 SA_RESTART）在 quiesce 旧 DMA 后返回 EINTR；原始 MMIO 写 CTRL/STATUS/IRQ_DELAY/IRQ_CLEAR/LAST_LEN 一律 `EPERM`，active/fault/BUSY 时写 DESC/SCRATCH 返回 `EBUSY`，禁止绕过请求所有权启动/清 IRQ。
  - **S3-R3-02 生命周期**：`bidir_dev` 用 `kref`（driver + 每个 open fd 引用）；remove 先置 `removing`、唤醒等待者、`misc_deregister`，再等 mutex 排空在途 ioctl；若 DMA 在途，等待 busy 清零/IRQ 同步后才 `free_irq`/`dma_free_coherent`/`iounmap` 并 drop driver ref；旧 fd 解绑及重绑后均安全返回 `-ENODEV`，对象存活至最后 close。
- **rootfs/initramfs**：`init_axi11.c` 静态 init（挂载 proc/sys/devtmpfs、`finit_module /bidir_axi_dma.ko`、检查平台绑定与 `/dev/bidir_axi_dma`、打印 `/proc/interrupts` 中 `bidir-axi-dma` 行、fork/exec `/axi11_test`、uart drain 后 poweroff）；`initramfs-axi11.cpio.gz` 含 `/init`、`bidir_axi_dma.ko`、`/axi11_test`。
- **用户态测试**：`axi11_linux_test.c`（静态 AArch64）验证：
  - `AXI11_LINUX_MMIO_PASS`（SCRATCH/DESC_LO/DESC_HI/STATUS）+ `MMIO_GUARD_PASS`（raw CTRL/IRQ_DELAY/IRQ_CLEAR → EPERM）；
  - `AXI11_LINUX_DMA_PASS len=32/256`（DDR 与 local SRAM via M_AXI 数据一致，status=0x2，last_len 正确，irq_delta=1，busy=0）；
  - `AXI11_LINUX_ERROR_PASS`（status=0x6，EIO）+ `ERROR_RECOVER_PASS`；
  - `AXI11_LINUX_TIMEOUT_PASS`（ETIMEDOUT，busy_after=0，irq_delta=1）+ `TIMEOUT_RECOVER_PASS`；
  - `AXI11_LINUX_SIGNAL_PASS`（SIGALRM 打断 delayed DMA → EINTR，busy_after=0，irq_delta=1）+ `SIGNAL_RECOVER_PASS`；
  - `AXI11_LINUX_BUSY_TIMEOUT_PASS`（delay 500k/quiesce20ms → ETIMEDOUT busy_after=1 sticky fault）、`BUSY_REJECT_PASS`（立即复用 EBUSY，不写 buffer）、`MMIO_FAULT_REJECT_PASS`（EBUSY）、`MMIO_START_REJECT_PASS`（EPERM）、`BUSY_RECOVER_PASS`/`LATE_IRQ_RECOVER_PASS`（等待迟到 IRQ 后 recovered=1、irq_delta=1、数据一致）；
  - `AXI11_LINUX_UNBIND_FD_PASS`/`REBIND_PASS`（持 fd 解绑，旧 fd 解绑/重绑后均 ENODEV，新 fd DMA 成功）；
  - `AXI11_LINUX_UNBIND_INFLIGHT_PASS`/`UNBIND_INFLIGHT_REBIND_PASS`（传输中 unbind 等待 DMA idle+IRQ sync ~209ms，子进程 ioctl ENODEV，重绑 DMA 成功）；
  - `AXI11_LINUX_FINISH_PASS`、`ALL_PASS`。
- **Linux TB**：`tb/bidir_axi_linux_tb.sv`（`qemu_soc` + DUT）在 finish 页写入后断言：finish_code=0、无 fault/stale、forward balanced、**reverse AW/W/B=76、AR/R=128、backend=204（read=128/write=76）**、**IRQ rises/falls=13/13**、最终 DUT done/no error/last_len=32、protocol_error_count=0；实测 release `AXI_LINUX_TB: PASS cycles=10053365 fwd_aw=124 fwd_ar=302 rev_aw=76 rev_ar=128 backend=204 irq_rises=13 irq_falls=13 last_len=32`。
- **DUT 测试支持**：`rtl/bidir_axi_dma.sv` 的 `0x2C IRQ_DELAY`（默认 0；>0 时 DONE 保持 busy 并延迟 IRQ 周期数），用于稳定测试 timeout/signal/persistent-busy/late-IRQ；正常 0 延迟路径不变。
- **入口与资产**：`examples/bidirectional_axi/linux/build_assets.sh`、`run_linux_axi11_test.sh`、`make axi-linux-test`；默认资产 `$BUILD_ROOT/axi11-linux-assets`（不覆盖既有 `build/initramfs` 基线）；`PROFILE=debug-kasan|debug-lockdep` + `AXI11_DTB_DEBUG=1` + 对应 `LINUX_BUILD/KERNEL_IMAGE/AXI11_ASSET_DIR` 可运行 debug 内核验证。
- **CORE-01 进程退出/资源回收**：`run_linux_axi11_test.sh` 已改用共享 `scripts/sim_supervisor.py`，QEMU 与 SV 双侧有界退出/日志排空/只回收本实例进程组，输出 `supervisor-meta.json`（qemu/sv rc、reason、pids、logs）。真实 guest 提前 poweroff 且无 FINISH 负例：`examples/bidirectional_axi/linux/test_linux_early_exit.sh` / `make axi-linux-early-exit-test`（要求有界非零、reason=`sv_hang_after_qemu_exit`、qemu_rc=0、日志保留、PIDs 消失，并验证并行正常实例+立即重跑成功）。详见 `docs/process-supervisor.md`。
- **实测**：
  - release：`LINUX-AXI11-01: PASS`；UART `/proc/interrupts` bidir-axi-dma IRQ 计数 0→13、`[AXI11_LINUX_INIT] PASS`、`uart_drain`；SV `AXI_LINUX_TB: PASS`。
  - **KASAN**（`build/linux-kasan`，debug DTB + `cma=0`）：全测试 PASS，无 `BUG: KASAN`/panic；TB 计数 128R/76W/backend204/IRQ13/13。
  - **Lockdep + DMA-API debug**（`build/linux-lockdep`，debug DTB）：全测试 PASS，无 lockdep warning/BUG/panic；TB 计数 128R/76W/backend204/IRQ13/13。

## 5. 后续

- 更多 DMA 错误路径（越界地址、协议错误、在途复位）与 AXI-09 并发/复位矩阵进一步联动；
- Linux 驱动可继续完善 runtime PM/clock/reset、DMAengine 封装等产品化项；当前为示例/验收驱动。
