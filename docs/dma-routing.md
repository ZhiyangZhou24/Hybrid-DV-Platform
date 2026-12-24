# P0-F OpenTitan DMA 地址路由

同一个 OpenTitan DMA 的 `host_tl_h` 主端口现在可以访问共享 RAM、QEMU 系统 RAM、QEMU 设备寄存器和一块 SV 本地 RAM。每次 TL-UL A 通道握手单独解码地址，允许一次 DMA 拷贝跨越两个窗口。默认保留原来的共享 RAM 路径，其他窗口默认关闭。

## 复测

沿用 [P0-E 的 QEMU 和 ABI v3](reverse-access.md)。本阶段没有新增 QEMU 补丁或 DPI 函数。以下命令从工程根目录执行。

```bash
# VCS/UVM
make -C sim dma-route-test

# 独立 Verilator 仿真器，仍使用真实 QEMU 和 OpenTitan DMA
make -C sim dma-route-verilator

# Verilator/UVM，先更新测试台和固件
bash sim/run_uvm_verilator.sh --case DMA-SMOKE-01
make -C sim guest/dma_route.elf
DMA_SIMV=$HOME/.cache/qemu-sv-vcore/uvm/bin/simv_dma python3 sim/tests/test_dma_route.py -v
```

[测试脚本](../sim/tests/test_dma_route.py) 自动创建临时 RAM 和桥接文件。使用自定义仿真器时可设置 DMA_SIMV，独立非 UVM 测试台还需设置 DMA_STANDALONE=1。测试包含故意触发仿真器 fatal 的配置检查，日志中的相应拒绝属于预期行为。

## 测试地址表

所有窗口左闭右开，表内最后一列给出不包含的上界。例子中 QEMU 仍使用 256 MiB 的 memory-backend-file，SV 只映射前 128 MiB。后半段无法通过 DPI 共享 RAM 指针访问。

| 目标 | 起始地址 | 上界 |
|---|---|---|
| 共享 RAM，DPI 直接访问 | 0x40000000 | 0x48000000 |
| QEMU RAM，经反向槽 7 | 0x48000000 | 0x50000000 |
| PL011 UARTIBRD，经反向槽 7 | 0x09000024 | 0x09000028 |
| 4 KiB SV 本地 RAM，仅供 DMA 访问 | 0x30000000 | 0x30001000 |

SV 示例参数如下。QEMU 还需 `-global axi-proxy.reverse=on`。该测试访问 PL011 UARTIBRD，因此还需显式 `-global axi-proxy.reverse-mmio=on`（Sprint 2 AXI-07/08：反向 MMIO 默认关闭，白名单仅 UARTIBRD；`sim/tests/test_dma_route.py` 已传入）。只有两侧都启用时，才可使用反向通道。

```text
+DPI_RAM_BASE=40000000 +DPI_RAM_SIZE=08000000
+VCORE_REVERSE +TLUL_ROUTE_TRACE
+TLUL_QRAM_BASE=48000000 +TLUL_QRAM_SIZE=08000000
+TLUL_MMIO_BASE=09000024 +TLUL_MMIO_SIZE=4
+TLUL_LOCAL_BASE=30000000
```

地址和大小均为十六进制，每个目标可配置一个连续窗口。QRAM 与 MMIO 各要求 BASE 和 SIZE 成对出现，SIZE 为零则关闭。本地 RAM 给出 BASE 即启用，初始化为零，复位不清空。独立 Verilator 测试台的共享 RAM 基址固定为 0x40000000。所有窗口需按 4 字节对齐，且在 32 位地址空间内。窗口相交、越界或缺少反向开关会终止仿真。

## 事务语义与边界

- [TL-UL 响应器](../sim/sv/tlul_mem_shared.sv) 先检查请求格式和错误注入区。任何未配置地址返回 d_error，禁止自动转交 QEMU。原有延迟注入和响应完整性生成保留。D 通道响应保持到握手。
- 适配器的 Get 始终读取对齐的 32 位字。设备窗口只应包含允许整字读取的寄存器。MMIO 部分写在 SV 拒绝，避免对有副作用的设备执行读改写。QRAM 和 MMIO 都访问 QEMU 系统物理地址，窗口类别由配置者保证，不做 SMMU 转换或底层设备类型探测。
- 共享和本地 RAM 按字节掩码写入。QRAM 的整字和对齐半字写只需一次反向操作，其余掩码按有效字节拆分。拆分写不具备原子性，后续字节失败不会回滚先前的写入。
- 总线错误映射为 TL-UL d_error 和 DMA 的 DmaBusErr。反向传输超时或协议损坏则终止会话。该通路仍为单笔阻塞式，等待期间 SV 时间暂停。SV 本地 RAM 是示例存储模型，未接入任意外部 RTL 从设备。

## 验收

[裸机固件](../sim/guest/dma_route.c) 以 0x77 选择 OpenTitan 内部地址空间。首笔 8 字节拷贝从 0x47fffffc 开始写入，前一拍走共享 RAM，后一拍走 QEMU，再跨界读回。后续检查高字节、半字、三字节尾部、SV 本地 RAM 末字以及 UARTIBRD 双向读写和恢复。

每轮正常固件运行核对全部 31 笔 TL-UL 请求的路径、地址、方向、掩码与结果，另核对槽 7 的四个队列游标。正常映射下实际产生 11 笔反向事务。扩展 QRAM 上界到 0x50000004 后，原本在本地拒绝的 0x50000000 写入改由 QEMU 返回解码错误，反向事务增至 12 笔。两种错误后均须成功完成下一笔拷贝。

| 环境 | 异步、量子、QEMU 解码错误、非法配置 |
|---|---|
| [VCS/UVM](../sim/tests/results/p0f/vcs.log) | 4/4 |
| [Verilator/UVM](../sim/tests/results/p0f/uvm-route.log) | 4/4 |
| [独立 Verilator](../sim/tests/results/p0f/standalone-route.log) | 4/4 |

量子测试使用 Q = 1000 ns。非法配置测试含六个子场景，覆盖反向开关缺失、两类窗口重叠、溢出、参数缺失和未对齐。独立 Verilator 还通过了[默认 DMA 与 VPLAN](../sim/tests/results/p0f/standalone-final.log)。

同轮 VCS 兼容性回归通过 [off 22/22](../sim/tests/results/p0f/off.json)、[observe 4/4](../sim/tests/results/p0f/observe.json) 和 [quantum 4/4](../sim/tests/results/p0f/q1000.json)。
