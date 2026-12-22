# OpenTitan DMA 官方 vplan → CPU/QEMU guest case 映射（Phase 1）

日期：2026-12-18
官方基准：
- testplan：`opentitan/hw/ip/dma/data/dma_testplan.hjson`
- DV 配置/测试：`opentitan/hw/ip/dma/dv/dma_sim_cfg.hjson`、`env/seq_lib/*`
- 官方 C 测试/驱动参考：`sw/device/tests/dma_inline_hashing.c`、`dma_abort.c`、
  `sw/device/lib/dif/dif_dma.{c,h}`、`sw/device/lib/testing/dma_testutils.{c,h}`

## 定位

CPU-side case 是**按 vplan test intent 移植的 system-level 验证**：
- 真实 QEMU AArch64 guest 指令产生 MMIO/IRQ/共享 RAM 访问；
- 经 `axi-proxy`/`BridgeClient`/`dpi_bridge` → `dma_dut_wrapper` → OpenTitan DMA RTL；
- 访问 /dev/shm/uvm_ram 的 DMA 数据面；
- **不是**官方 UVM vseq 的逐行 port，不宣称替代官方 IP-level DV/scoreboard/covergroup。

## 官方 testpoint 与 CPU case 映射

| 官方 testpoint | 官方 DV test / vseq | CPU guest case（Phase 1） | 状态 | 说明 / 缺口 |
|---|---|---|---|---|
| `dma_memory_smoke` | `dma_memory_smoke` / `dma_memory_smoke_vseq` | V1 `dma_memory_smoke` | ✅ 基础覆盖 | width 1/2/4、单 chunk/多 chunk；随机 ASID/opcode 组合待 Phase 2 |
| `dma_generic_smoke` | `dma_generic_smoke` / `dma_generic_smoke_vseq` | V2 `dma_generic_smoke` | ✅ memory-mode 子集 | inc/fixed/wrap、width 2/4；hardware handshake 待 Phase 2 |
| `dma_short_transfer` | `dma_short_transfer` / `dma_short_transfer_vseq` | V3 `dma_short_transfer` | ✅ | 1/2/4B 最小传输、1/7B、2/6B、4/12B |
| `dma_longer_transfer` | `dma_longer_transfer` / `dma_longer_transfer_vseq` | V4 `dma_longer_transfer` | ✅ | 16KiB 4B 拷贝 + WFI/IRQ，数据校验 |
| `dma_generic_stress` / `dma_memory_stress` / `dma_stress_all` | 对应 stress vseq | **V12** `dma_memory_stress` | ⚠ 部分覆盖 | 确定性 LFSR 20 组随机 width/size/addr data；尚未覆盖 handshake/随机 chunk/错误注入组合/digest，seed 记录输出待补 |
| `dma_abort` | `dma_abort` / `dma_abort_vseq` | V7 `dma_abort` | ✅ 基础覆盖 | memory-mode 长传输中写 `CONTROL.abort`，检查 `STATUS.aborted`；handshake abort 待 Phase 2 |
| `dma_abort_inflight_read` | `dma_abort_inflight_read` / `dma_abort_inflight_read_vseq` | **V11** `dma_abort_inflight_read` | ✅ memory-mode 基础覆盖 | `tlul_mem_shared` 增加可编程延迟响应区域（默认 `0x40b0_0000/4K`、20000 cycles）；延迟首个读 → abort → 立即以新数据重启，检查仅新数据落入目的；晚到响应不污染（guest 侧检查） |
| `dma_memory_region_lock` | `dma_memory_region_lock` / `dma_memory_region_lock_vseq` | V9 `dma_memory_region_lock` | ✅ 基础覆盖 | 检查 `RANGE_REGWEN` 0x6→0x9、锁定后 range 寄存器写忽略；复位解锁未做（无 guest reset 接口） |
| `dma_config_lock` | `dma_config_lock` / `dma_config_lock_vseq` | V6 `dma_config_lock` | ✅ | 长传输中 `CFG_REGWEN=0x9`，尝试写 src/size/width 被忽略，传输完成后回 0x6 |
| `dma_illegal_addr_range` | 使用 generic/handshake stress/mem_enabled | V8 `dma_illegal_range` | ⚠ 部分覆盖 | 检查 `RANGE_VALID=0`(bit6) / `base>limit`(bit5)；OT internal 与 SoC 跨域地址范围检查需 ctn/sys |
| `dma_mem_enabled` | `dma_mem_enabled` / `dma_mem_enabled_vseq` | Phase 2 | ⏳ | 官方只在 OT internal ↔ SoC ctn/sys 导入导出时检查 range；当前 `ctn`/`sys` tie-off |
| `dma_memory_tl_error` / `dma_handshake_tl_error` | 使用 stress/mem_enabled | **V10** `dma_memory_tl_error` | ✅ memory-mode 基础覆盖 | `tlul_mem_shared` 增加可编程错误注入区域（默认 `0x40a0_0000/4K`，`+TLUL_MEM_ERR_BASE/SIZE`）；源/目的读错误触发 `STATUS.error+ERR_BUS`；handshake 路径仍待 Phase 2 |
| `dma_handshake_smoke` / `dma_handshake_stress` / `dma_handshake_mem_buffer_overflow` | 对应 handshake vseq | Phase 2 | ⏳ | 当前 `dma_dut_wrapper` 把 `lsio_trigger='0`、`ctn`/`sys` tie-off，需暴露握手/FIFO 接口 |
| 公共 CSR / alert / intr / TL access testplan | 官方 common testplan/tests | 部分 | ⚠ 部分覆盖 | 已测部分 CSR/INTR/STATUS W1C；完整 CSR 遍历、alert（当前 tie-off）/RACL/SecCM 需 Phase 2 |
| `dma_inline_hashing`（官方 C `dma_inline_hashing.c`） | 官方 SW/OTTF + DV sequence | V5 `dma_inline_sha2` | ✅ memory-mode 覆盖 | SHA-256/384/512 固定 64B 向量 + digest + copy 校验；官方 SPI handshake 路径待 handshake 模型 |

## Phase 1 已实现 CPU guest 文件

- `sim/guest/dma_vplan_test.c`
- `sim/guest/dma_vplan_test.elf`（由 `make guest/dma_vplan_test.elf` 构建）
- 运行方式：
  - 无 VCS（Verilator harness + 真实 QEMU）：
    ```bash
    make dma-vplan-verilator-qemu
    ```
  - VCS/UVM（`simv_dma` + 真实 QEMU）：
    ```bash
    make dma-vplan-smoke
    ```
  - 运行结束打印 `[guest] DMA PASS` / `[guest] DMA FAIL`，每个子 case 打印
    `[guest] VPLAN ... PASS/FAIL`。

## Phase 2（下一步）

1. `tlul_mem_shared` 增加可编程错误区域/响应类型/延迟（支持 `dma_memory_tl_error`、`abort_inflight_read`、`dma_mem_enabled`）。
2. `dma_dut_wrapper` 暴露 `lsio_trigger`/`ctn`/`sys` 到 SV testbench/DPI，建 LSIO handshake 模型（支持 `dma_handshake_*` 系列）。
3. guest 侧随机配置生成器 + seed 记录 + 数据/digest/status 检查，接入 `dma_memory_stress`/`dma_generic_stress`/`dma_stress_all`。
4. 连接 alert 输出/RACL/完整 CSR 测试；建立 vplan testpoint 通过情况 JSON 报告（不冒充官方 covergroup closure）。
5. 增加 SV 侧 `tlul_mem_shared` 访问计数/数据检查（key scoreboard-lite），补强 CPU 侧检查强度。
