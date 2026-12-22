# OpenTitan DMA 协同仿真：Verilator harness vs VCS + UVM

两套流程共用同一个 QEMU 侧、同一个 `guest/dma_test.elf`、同一个
`dma_dut_wrapper`（`axi2tlul_bridge` + OpenTitan `dma` + `tlul_mem_shared`）、
同一份共享内存与同一套 DPI-C 函数（`sim/bridge/dpi_bridge.c`）。
区别只是**仿真器 + 测试台调用层**。

## 1. 结构与数据流对比

![Structure and data flow](figures/dma_arch_compare.svg)

- **A（`make dma-verilator-qemu`，无 VCS）**：Verilator 5.038 编译出
  `Vdma_qemu_tb`（`sim/sv/dma_qemu_tb.sv`，非 UVM 模块）。模块 initial 循环
  直接调用 DPI import；AXI 事务由内联 `axi_write()/axi_read()` BFM 任务驱动
  `s_axi_if`。构建带 `+define+SYNTHESIS`（OpenTitan `prim_assert` 宏变空）。
- **B（`make dma-smoke`，VCS + UVM）**：VCS 编译 `simv_dma`
  （`tb_dma_top.sv` + `uvm_env.sv` + `dma_smoke_test.sv`）。`dpi_bridge.sv`
  是 `uvm_component`，在 `@(posedge aclk)` 里调同一批 DPI import；
  AXI 由 `axi_master_driver`/`axi_item`（`axi_master_agent.sv`）驱动；
  构建带 `-assert svaext`（OpenTitan 断言生效）+ `-ntb_opts uvm`（UVM 1.1d）。

两条流程的 ① 控制面（MMIO → axi-proxy → `uvm_bridge` → DPI poll/rsp → AXI →
TL-UL → DMA CSR）、② 数据面（DMA `host_tl_h` → `tlul_mem_shared` → DPI RAM
accessor → `/dev/shm/uvm_ram`，与 guest RAM 同一文件）、③ 中断（DMA irq →
`dpi_bridge_set_irq` → `irq_level` → QEMU `qemu_set_irq` → GICv3 INTID 80 →
guest handler → STATUS W1C 清中断）完全一致。

## 2. 函数 call 关系

![Function call relationship](figures/dma_call_graph.svg)

关键点：

- 所有 DPI 函数都在 `sim/bridge/dpi_bridge.c`，声明在 `sim/sv/cosim_dpi.svh`
  （其中 include `ram_dpi.svh`）；全部是 `import "DPI-C"`（SV → C），**没有
  `export "DPI-C"`**。
- A 的直接调用点：`dma_qemu_tb.sv` 的 `initial` 初始化段、
  `poll_loop`（`dpi_bridge_poll` / `dpi_bridge_rsp`）、`irq_loop`
  （`dpi_bridge_set_irq`）。
- B 的直接调用点：`dpi_bridge.sv` 的 `build_phase` / `run_phase` /
  `poll_loop` / `irq_loop`，函数和 A 完全相同；另有 `dpi_bridge.sv` 调
  `axi_master_driver.do_transfer(it)`，driver 通过 `s_axi_if` 接
  `axi2tlul_bridge`。
- 共享 RAM 访问：`tlul_mem_shared.sv` 调
  `dpi_bridge_ram_base/size/valid/read32/write32`（两套流程相同）。
- 内部 SV 模块调用链（两套相同）：
  `s_axi_if → axi2tlul_bridge(tlul_cmd_intg_gen) → dma.tl_d`；
  `dma.host_tl_h → tlul_mem_shared(tlul_rsp_intg_gen, DPI RAM accessors)`；
  `dma.intr_* → OR → wrapper.irq → poll/irq 路径 → dpi_bridge_set_irq()`。
