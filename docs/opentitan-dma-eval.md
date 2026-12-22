# OpenTitan DMA 作为协同仿真 DUT 的可行性评估

- 日期：2026-12-16
- 来源：`opentitan/`（OpenTitan commit `7433c2bb5a488beddffcacf15f821bd194cc60f0`，master，Apache-2.0）
- DUT IP：`opentitan/hw/ip/dma`（`rtl/dma.sv`、`dma_reg_top.sv`、`dma_reg_pkg.sv`、`dma_pkg.sv`）
- 原型代码：`uvm-qemu-cosim-full/proto/opentitan_dma/`

## 结论

**可以集成，且是合适的下一步真实 DUT。** 已完成 VCS 最小可行性验证：
RTL 在本地 VCS O-2018.09-SP2 上编译/elaborate 通过；TL-UL CSR 读写正常；
真实的 memory-to-memory 拷贝（64B）与 `dma_done` 中断/清除均跑通。
集成到 QEMU + UVM 平台需要补一个 AXI→TL-UL 桥、一个 TL-UL 共享 RAM 响应器
和 wrapper/中断合并，工作量中等（约 2–4 天完成基本拷贝演示）。

## 已验证（原型实测）

原型位于 `proto/opentitan_dma/`，用 `OT_DIR=<opentitan> ./run_proto.sh` 重跑。

| 验证项 | 结果 |
|---|---|
| RTL 编译（VCS O-2018.09-SP2，`-assert svaext`） | ✅ 48 个文件，28 个模块，elab 通过 |
| CSR 读（TL-UL master + `tlul_cmd_intg_gen`） | ✅ `TRANSFER_WIDTH(0x40)=0x2`、`ADDR_SPACE_ID(0x20)=0x77` |
| CSR 写/读 | ✅ `SRC_ADDR_LO(0x10)=0x12345678` 回读一致 |
| DMA 拷贝 0x40000000 → 0x40000800，64B，4B 宽度 | ✅ `STATUS.done=1`、`ERROR_CODE=0`、16 个 word 数据一致 |
| 中断 | ✅ `intr_dma_done=1`、`INTR_STATE=0x1`；写 `STATUS.done`（0x50 bit1，W1C）后 IRQ 归零 |
| 断言（未定义 SYNTHESIS，`prim_assert` 打开） | ✅ 运行无报错 |

## DMA IP 接口与寄存器要点

- **寄存器从口**：`tl_d`（TL-UL，32-bit 数据，9-bit 地址 / 512B 空间），**不是 AXI**。
- **主口**：
  - `host_tl_h`：TL-UL master，32-bit 地址/数据（OT internal，ASID=0x7）
  - `ctn_tl_h2d`：TL-UL master（CTN，ASID=0xa）
  - `sys`：自定义 64-bit 地址/32-bit 数据系统总线（SoC system，ASID=0x9）
- **地址空间**：`ADDR_SPACE_ID`（0x20，复位 0x77 = src/dst 都为 OT internal）；
  可取 0x7（OT）/0xa（CTN）/0x9（SYS）。
- **中断**：3 条 level 中断 `intr_dma_done_o` / `intr_dma_chunk_done_o` / `intr_dma_error_o`；
  `Status` 类型——`INTR_STATE`（0x0）是 RO，清根因后中断才撤销：
  写 `STATUS`（0x50）W1C 位：done=bit1、error=bit3、chunk_done=bit5；
  中断使能 `INTR_ENABLE`（0x4）bit0/1/2。
- **关键配置约束**：
  - `ENABLED_MEMORY_RANGE_BASE`（0x24）/`..._LIMIT`（0x28）合法（base ≤ limit），
    `RANGE_VALID`（0x2c）= 1（**即使 src/dst 都用 SYS/CTN 端口也必须置 1**）；
  - `TOTAL_DATA_SIZE`（0x38）/`CHUNK_DATA_SIZE`（0x3c）非零；
  - `TRANSFER_WIDTH`（0x40）：0=1B、1=2B、2=4B（复位 2）；4B 宽时 src/dst 需 4B 对齐；
  - `SRC_CONFIG`（0x48）/`DST_CONFIG`（0x4c）：bit0 increment，bit1 wrap；
  - `CONTROL`（0x44）：go=bit31、initial_transfer=bit8、opcode[3:0]（0=COPY，
    1/2/3=SHA256/384/512 inline hashing）；
  - ASID 为 OT/CTN 时地址高 32 位（`SRC_ADDR_HI`/`DST_ADDR_HI`）必须为 0。
- **专用 tie-off**：
  - `scanmode_i = prim_mubi_pkg::MuBi4False`
  - `lsio_trigger_i = '0`
  - `alert_rx_i = '{default: prim_alert_pkg::ALERT_RX_DEFAULT}`；`alert_tx_o` 可悬空
  - `racl_policies_i = top_racl_pkg::RACL_POLICY_VEC_DEFAULT`；`racl_error_o` 悬空；
    `EnableRacl=0`（默认）

## 集成到 QEMU + UVM 平台需要补的组件

### 1. CSR 侧：`axi2tlul_bridge.sv`

保持平台统一接口：DUT wrapper 对外仍暴露 `axi_if`（S_AXI）+ `irq_if`，
内部把 AXI 单拍读写翻译成 TL-UL 请求给 DMA 的 `tl_d`。

要点：
- 实例化 `tlul_cmd_intg_gen #(.EnableDataIntgGen(1))` 生成 `a_user.cmd_intg` 与
  `a_user.data_intg`；`dma_reg_top` 无条件实例化 `tlul_cmd_intg_chk`，缺省的
  `TL_A_USER_DEFAULT` 会导致完整性错误。
- DMA CSR 为 32-bit：QEMU/guest 的 8B 访问拆成两笔 4B；1/2/4B 用 `a_size`/`a_mask` 映射。
- 响应 `tl_d_o.d_user` 完整性不必检查（master 忽略）。

### 2. 内存侧：`tlul_mem_shared.sv`

先使用 `host_tl_h`（ASID=0x7，32-bit 地址，最简单），以后需要 64-bit IOVA 时
再加 `dma_sys_tl_if` 类似适配器用 `sys` 端口。

要点：
- TL-UL slave 响应 Get / PutFullData / PutPartialData；地址映射
  `offset = addr - ram_base`（guest RAM 基址 0x40000000），读写
  `/dev/shm/uvm_ram` 直接用现有 DPI RAM accessor（`dpi_bridge_ram_valid/read64/write64`，
  与 `axi_slave_ddr` 同一套）。
- 越界/错误访问返回 `d_error=1`（DMA 会置 `DmaBusErr`）。
- 响应必须带合法完整性位：`dma` 默认 `EnableDataIntgGen=1`、
  `EnableRspDataIntgCheck=1`，`tlul_adapter_host` 会查 `rsp_intg` 和 `data_intg`；
  用 `tlul_rsp_intg_gen #(.EnableRspIntgGen(1), .EnableDataIntgGen(1))` 生成 `d_user`。
- `ctn_tl_d2h_i = tlul_pkg::TL_D2H_DEFAULT`、`sys_i = dma_pkg::SYS_RSP_DEFAULT` 先 tie-off。

### 3. `dma_dut_wrapper.sv` + `tb_dma_top.sv`

- 例化 `dma`、`axi2tlul_bridge`、`tlul_mem_shared`；
- 中断合并：`irq = intr_dma_done_o | intr_dma_chunk_done_o | intr_dma_error_o`
  接现有 `irq_if`（GIC SPI 48 / INTID 80）；handler 读 `INTR_STATE`/`STATUS` 区分来源；
- 新增 `tb_dma_top.sv`（或通过参数/宏切换）与 `simv_dma` 编译目标；
- 编译 RTL 文件清单：`proto/opentitan_dma/rtl_files.txt`（48 个文件），
  需要 `-assert svaext` 和 `+incdir+<opentitan>/hw/ip/prim/rtl`；
  若运行期 assert 噪声大，可加 `+define+SYNTHESIS` 关闭 `prim_assert`（原型未开）。

### 4. 测试（bare-metal guest，复用现有 guest/GICv3/共享 RAM 基础设施）

1. QEMU 启动参数增加：
   `-object memory-backend-file,id=ram,size=256M,mem-path=/dev/shm/uvm_ram,share=on`
   `-machine virt,uvm-proxy=on,gic-version=3,memory-backend=ram`
2. simv 侧带 `+DPI_RAM=/dev/shm/uvm_ram +DPI_RAM_BASE=40000000 +DPI_RAM_SIZE=10000000`
   （`dpi_bridge.sv` 已支持这些 plusarg，自动 map 共享 RAM）。
3. 新增 `sim/guest/dma_test.c`：
   - 在源地址（如 0x40001000）写测试图案；
   - 按上述寄存器顺序配置 DMA（range base/limit、RANGE_VALID、SRC/DST_ADDR、
     total/chunk、TRANSFER_WIDTH、SRC/DST_CONFIG、INTR_ENABLE、CONTROL=go|initial_transfer）；
   - 等待 `dma_done` 中断（GICv3 已验证）或轮询 `STATUS.done`；
   - 校验目标缓冲区数据；写 `STATUS=2` 清 done/IRQ；
   - 错误路径：`RANGE_VALID=0` → `ERROR_CODE.range_valid_error`；
   - 可选：1B/2B 宽度、wrap/fixed、inline SHA-256/384/512 digest 比对。
4. 新增 `sim/dma_smoke.py` + Makefile `dma-smoke` 目标。

## 工作量估算

| 项 | 估计 |
|---|---|
| RTL 文件清单 / 编译（已验证） | ~0.5 天纳入工程 |
| `axi2tlul_bridge` + `dma_dut_wrapper` + tie-offs | ~1 天 |
| `tlul_mem_shared`（DPI 共享 RAM + 响应完整性） | ~0.5–1 天 |
| bare-metal DMA 拷贝测试 + 中断 + 脚本 | ~1 天 |
| 错误路径 / 1B/2B / wrap / SHA2 回归 | +1–3 天 |

## 风险 / 注意事项

1. **TL-UL 完整性位**：CSR 侧必须用 `tlul_cmd_intg_gen`；内存响应侧必须用
   `tlul_rsp_intg_gen`，否则 `dma_reg_top` / `tlul_adapter_host` 报完整性错误。
2. **INTR_STATE 是 RO**（Status 型中断），不能通过写 `INTR_STATE` 清除；
   清 `STATUS`（0x50）的 W1C 位。
3. **RANGE_VALID 必置 1**、base/limit 合法、total/chunk 非零、对齐等配置检查
   （失败会写 `ERROR_CODE`，DMA 不启动）。
4. DMA 含 `prim_sha2_32` 与 `prim_clock_gating`，仿真比寄存器 bank 重；建议小数据量
   （64B–4KB），避免超长 transfer。
5. 单通道、`NUM_MAX_OUTSTANDING_REQS=1`，不能测并发多通道。
6. **没有主线 Linux 驱动**：`sw/device/lib/dif/dif_dma.c` 是 bare-metal DIF；
   Linux 阶段需自己写简化 platform driver，或先用 bare-metal 做 DUT 验证。
7. 打开 `prim_assert` 的仿真需要 VCS `-assert svaext`；原型运行干净，暂未发现断言问题。

## 原型文件

```
uvm-qemu-cosim-full/proto/opentitan_dma/
├── README.md            原型说明
├── run_proto.sh         重建/运行脚本（OT_DIR=<opentitan> ./run_proto.sh）
├── rtl_files.txt        48 个 OpenTitan RTL 文件（相对 OpenTitan 根）
├── dma_csr_tb.sv        CSR 读写原型
└── dma_copy_tb.sv       memory-to-memory 拷贝 + IRQ 原型
```

---

## 实现进展（2026-12-17，无 VCS 环境下完成）

已在平台中实现 OpenTitan DMA 集成代码：

| 文件 | 作用 |
|---|---|
| `sim/sv/axi2tlul_bridge.sv` | AXI4 slave（单拍/64-bit）→ TL-UL host；支持 1/2/4/8B（8B 拆两笔 4B）、`wstrb`→`a_mask`、`a_size=2` 字对齐 `PutPartialData`/`Get`、`tlul_cmd_intg_gen`（`EnableDataIntgGen=1`）生成命令/数据完整性位；`d_error`→AXI SLVERR |
| `sim/sv/tlul_mem_shared.sv` | TL-UL slave 内存响应器：Get/PutFullData/PutPartialData；GPA→偏移用 `dpi_bridge_ram_base/size/valid`，读写 `dpi_bridge_ram_read32/write32`；越界 `d_error=1`；`tlul_rsp_intg_gen(1/1)` 生成响应完整性位 |
| `sim/sv/dma_dut_wrapper.sv` | 例化 OpenTitan `dma` + `axi2tlul_bridge` + `tlul_mem_shared`；`host_tl_h` 接内存响应器；`ctn`/`sys`/`lsio`/`alert`/`racl` tie-off；3 个中断 OR 成单条 `irq`；对外暴露 `axi_if` + `irq` |
| `sim/sv/tb_dma_top.sv` + `sim/sv/dma_smoke_test.sv` | UVM 平台 top（250MHz、reset、`uvm_env` + `dma_smoke_test`） |
| `sim/guest/dma_test.c` | bare-metal AArch64 guest：GICv3 初始化 + DMA 256B 4B 宽度拷贝 + WFI 等待 `dma_done` IRQ + 数据校验 + STATUS W1C 清中断；`[guest] DMA PASS` |
| `sim/dma_smoke.py` | VCS 环境端到端脚本（simv_dma + QEMU `memory-backend-file,share=on`） |
| `sim/sv/dma_tb_verilator.sv` + `sim/run_dma_verilator.sh` | 无 VCS 时的 Verilator 非 UVM 单测（AXI BFM + 共享 RAM DPI） |
| `sim/sv/dma_qemu_tb.sv` + `sim/run_dma_verilator_qemu.sh` | 无 VCS 时用 Verilator 非 UVM harness 替代 simv，接真实 QEMU + bare-metal guest |
| `sim/bridge/dpi_bridge.{c,h}` | 新增 `dpi_bridge_ram_read32/write32`；`mmap` 加显式 cast 兼容 Verilator C++ 编译 |
| `sim/sv/ram_dpi.svh` / `cosim_dpi.svh` | RAM accessor DPI import 独立成 `ram_dpi.svh`，供非 UVM 模块 include |

Makefile 新增目标：

```bash
cd uvm-qemu-cosim-full/sim
make dma-verilator        # 无 VCS：Verilator 编译 DMA wrapper + AXI BFM，功能+错误路径测试
make dma-verilator-qemu   # 无 VCS：Verilator harness 替代 simv + 真实 QEMU + guest/dma_test.elf
make dma-smoke            # 需 VCS：simv_dma + QEMU + guest/dma_test.elf
```

### 无 VCS 环境实测结果（Verilator 5.038）

1. `./run_dma_verilator.sh`：
   - `DMA_TB: STATUS.done after 16 polls`
   - `DMA_TB: ERROR_CODE=0x00000000`、`irq=1`、`INTR_STATE=0x00000001`、`irq after clear=0`
   - `DMA_TB: PASS` → `DMA VERILATOR TEST: PASS`

2. `./run_dma_verilator_qemu.sh`（真实 QEMU `-M virt,uvm-proxy=on,gic-version=3,memory-backend=ram`
   + `-object memory-backend-file,id=ram,size=256M,mem-path=/dev/shm/uvm_ram,share=on`
   + `guest/dma_test.elf`）：
   ```
   [guest] DMA test start
   [guest] CurrentEL = 0x0000000000000001
   [guest] starting DMA copy, waiting for dma_done IRQ ...
   [guest] IRQ count=0x1 intid=0x50 intr_state=0x1 status=0x2 error_code=0x0
   [guest] DMA PASS
   DMA VERILATOR QEMU TEST: PASS
   ```
   （intid 0x50 = 80 = SPI 48；说明 QEMU axi-proxy → 共享内存 → DMA wrapper → 共享 RAM
   → GICv3 → guest handler → CSR 清中断 全链路在真实 QEMU 上跑通。）

### VCS 环境实测结果（2026-12-17，VCS O-2018.09-SP2）

`make dma-smoke`（`simv_dma` + QEMU + `guest/dma_test.elf`）在 VCS 上实测通过：

- `simv_dma` 用 VCS 编译：`-assert svaext -ntb_opts uvm` + 48 个 OpenTitan RTL
  文件，OpenTitan `prim_assert` 断言打开，运行无报错；
- UART：`[guest] DMA PASS`；simv 日志确认 CSR 配置、`CONTROL=0x80000100`、
  `INTR_STATE` 读、`STATUS=0x2e` 清中断等事务；
- 脚本输出：`DMA SMOKE: PASS`。

### 扩展功能测试（Verilator 单测已覆盖，2026-12-17）

`sim/sv/dma_tb_verilator.sv`（`make dma-verilator`）已扩展并全部通过：

1. 4B 宽度 64B copy + `dma_done` IRQ/STATUS 清除；
2. 1B 宽度 copy（16B）；
3. 2B 宽度、非 4B 对齐地址（src/dst 偏移 +2）copy（16B，按字节比对）；
4. FIXED source（`increment=0`）copy（同一 word 写 4 次）；
5. 多 chunk WRAP source（2 个 16B chunk，`src_config=increment|wrap`）：
   `chunk_done` 后写 `CONTROL.go`（不带 `initial_transfer`）启动第 2 chunk，
   验证第 2 chunk 源地址回绕到起始地址；
6. inline SHA-256（`opcode=1`，4B 宽度）：校验拷贝数据与 `SHA2_DIGEST_0..7`
   （输入 bytes 0..63，期望 digest `fdeab9ac f3710362 bd2658cd c9a29e8f
   9c757fcf 9811603a 8c447cd1 d9151108`）；
7. 错误路径：`RANGE_VALID=0`(bit6)、非法 ASID(bit7)、`TOTAL_DATA_SIZE=0`(bit3)、
   非法 opcode=4(bit2)、base>limit(bit5)、4B 宽度下未对齐源地址(bit0)、
   在 range 内但超出已映射 RAM 的地址(bit4 DmaBusErr)。

上述扩展用例已同步到 **VCS/QEMU 的 bare-metal guest 流程** `sim/guest/dma_test.c`
（`make dma-smoke`，2026-12-17 VCS 实测全部 PASS）：

| 用例 | 内容 |
|---|---|
| T1 | 256B 4B 宽度 copy + `dma_done` IRQ（WFI）+ STATUS W1C |
| T2 | 1B 宽度 16B copy |
| T3 | 2B 宽度 +2 非 4B 对齐 copy |
| T4 | FIXED source 地址 copy |
| T5 | 多 chunk WRAP source：`chunk_done` IRQ（WFI）→ go（不带 initial）→ `dma_done` IRQ，回绕数据校验 |
| T6 | inline SHA-256（opcode=1）：digest `SHA2_DIGEST_0..7` 比对 + copy 数据校验 |
| T7a–T7g | 7 类错误路径（range_valid/ASID/size/opcode/base>limit/未对齐/bus error） |
| T8 | `dma_error` IRQ via WFI |

（错误路径中 `T7g` 为触发 bus error，把 `ENABLED_MEMORY_RANGE_LIMIT` 设为
`0x5fffffff`，源地址 `0x50000000` 在配置范围内但超出实际映射的 256MB 共享 RAM，
`tlul_mem_shared` 返回 `d_error` → `ERROR_CODE.bus_error`。）

### 后续待做（DMA 相关）

- 可选扩展：inline SHA-384/SHA-512 digest 比对、`lsio_trigger` 硬件握手、
  `sys` 端口（ASID=0x9，64-bit IOVA）；
- UVM 侧 monitor/scoreboard/SVA 与覆盖率（当前 `dma_smoke_test` 仅保持仿真存活，
  事务检查在 `dma_smoke.py` 日志检查中）；
- 下一步大项：Linux guest + DTB + 驱动（`sw/linux`、`sw/buildroot` 已就绪），
  以及 USB3 控制器 DUT / VIP。
