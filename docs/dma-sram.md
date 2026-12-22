# 第二个参考 DUT · OpenTitan DMA + SRAM

在交接包的 uvm-qemu-cosim-full/sim 目录执行。下列路径适用于 2026-12-21 目标机。

```bash
export OT_DIR=$(realpath ../../../opentitan)
export VERILATOR=$(realpath ../../../deps/src/verilator-5.038/bin/verilator)
export BUILD_DIR=$(realpath ../../.build)/refdma
make dma-sram-verilator-qemu
```

启动脚本使用包内 QEMU 和独立的 `$BUILD_DIR-sram`。仅该目标启用
`DMA_SRAM`，默认 DMA 目标继续使用 512 B CSR 保护。无需修改 QEMU 或 ABI。

| Guest 物理地址 | 用途 |
| --- | --- |
| 0x0e000000–0x0e0001ff | OpenTitan DMA CSR |
| 0x0e000200–0x0e000fff | CPU 访问返回 DECERR |
| 0x0e001000–0x0e001fff | CPU 和 DMA 共用的 4 KiB SRAM |
| 0x40000000 起 | 原有共享 DDR |

CPU 经 axi-proxy、AXI 到 TL-UL 桥访问偏移 0x1000。DMA 使用物理地址，
源和目的 ASID 均为 OT_INTERNAL。sv/dma_sram.sv 在 TL-UL 上分流请求，
未命中的 CPU 请求进入 CSR，未命中的 DMA 请求进入 tlul_mem_shared。
P0-F 的可选 LOCAL 窗口独立，勿与 SRAM 重叠。

SRAM 按 1024 × 32 bit 组织，支持逐字节写使能。复位仅清响应状态，
读取前应先写入。两个主端各自最多一笔未完成请求。单端口同拍竞争时
CPU 优先，响应保持到 D 握手。CPU 访问 SRAM 时 DMA 新请求也会暂停。

测试先执行 T1–T8，再逐项检查 S1–S5 的 UART PASS 和最终退出状态。

| 用例 | 检查 |
| --- | --- |
| S1 | CPU 写 SRAM，DMA 搬到 DDR，比较 256 B |
| S2 | DMA 从 DDR 写到 SRAM 最后 256 B，CPU 回读 |
| S3 | DMA 修改末字的一个字节，检查其他字节保持 |
| S4 | DMA 读取窗口后一字，检查总线错误 0x10 和目标未变 |
| S5 | 错误后从 SRAM 末字搬到首字 |

本轮覆盖裸机 QEMU + Verilator。尚未专项验证同拍竞争、持续背压、Linux 驱动和 UVM。
