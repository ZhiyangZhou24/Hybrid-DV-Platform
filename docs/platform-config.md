# 平台统一配置源与自动生成机制（P0）

## 1. 单一权威与 schema

`platform/address-map.json` 是平台唯一权威配置（schema 2；加载器兼容旧 schema 1 并补齐默认值）。它统一描述：

| 配置段 | 字段 | 默认值 | 说明 |
|---|---|---|---|
| 顶层 | `schema` / `name` / `abi_version` | 2 / `hdvp-qemu-virt-gicv3-ns` / 3 | schema 2 为统一配置；旧 schema 1 可读 |
| `platform` | `profile` / `description` / `instance` | `default` / ... / `bridge_size=4096`, `socket_path_limit=100`, `resource_isolation=true` | 配置档与实例资源默认值；`axi_instance.py` 使用 `bridge_size`/`socket_path_limit` |
| `qemu` | `machine`, `gic_version`, `secure`, `gicv2m`, `smmu`, `cpu_model`, `cpu_count` | `virt`, 3, false, false, false, `cortex-a57`, 1 | QEMU 机器/CPU 配置；`cpu_count` 1..8 |
| `qemu` | `proxy_base/size`, `ram_base/size`, `pl011_*`, `gic_*` | 0x0e000000/64KiB, 0x40000000/256MiB, ... | QEMU 机器窗口与地址区间事实校验 |
| `axi` | `ports`, `max_outstanding_per_direction`, `aligned_single_beat`, `sizes_bytes` | 1, 1, true, [1,2,4,8] | AXI 首版约束 |
| `axi` | `m_addr_bits`, `s_addr_bits`, `data_bits`, `id_bits`, `addr_bits`(legacy alias) | 32, 64, 64, 4, 32 | 派生 qemu_soc/TB/guest 的 AXI 参数；地址位宽 32/64，数据 64，ID 1..8 |
| `axi.reverse` | `addr_mode`, `allow_mmio_default`, `allowed_ram_ranges`, `optional_mmio_ranges`, `mmio_opt_in` | system_physical, false, guest_ram, pl011, PL011 UARTIBRD | 反向权限与 MMIO 白名单（策略生成到 C/SV） |
| `axi.debug` | `base_offset`, `size`, `finish_offset`, `handled_by` | 0xf000, 0x100, 0x4, sv_bridge_before_dut | SV debug/finish 页 |
| `interrupts` | `proxy_spi`, `vcore_intid`, `gicv2m_*`, `lines[]` | SPI48/INTID80; line0: signal 56, trigger level, active_level high, enabled true | AXI-19 多路 IRQ：每行 `name/spi/intid/signal/trigger/active_level/enabled`；SPI 必须从 line0 `spi` 连续递增（`spi=base+i`，QEMU virt 实际按 `irq_base+i` 连线，整段不能跨/进入保留窗口）；信号必须落在 ABI IRQ 保留区 56..63 且连续唯一；`trigger` 为 `level` 或 `edge`，可选字段在 normalize 阶段补齐默认值；DTSI 按 trigger 生成 edge=1 / level=4 flags |
| `ranges[]` | `name/base/size/kind/class/...` | 全部 QEMU virt 固定区间 | 区间不可重叠/溢出/越界；条件性 `secure_ram`/`gic_v2m` 保持拒绝语义 |

RAM 校验收敛为：基址固定为 QEMU virt 1 GiB（`0x40000000`），大小必须为 64 MiB..1 GiB 的 2 的幂并与 `qemu.ram_size` 一致；默认仍是 256 MiB（兼容既有脚本/guest）。

## 2. 生成物与工具

`scripts/gen-address-map.py --write [--config PATH] [--out-root DIR]` 从单一配置确定性生成 8 个文件：

| 生成物 | 用途 |
|---|---|
| `shared/hdvsoc_address_map.h` | C 策略/地址表（QEMU 与 C 测试共用） |
| `sim/sv/hdvsoc_address_map.svh` | SV 地址/反向策略函数 |
| `sim/guest/hdvsoc_address_map.h` | guest C 副本 |
| `shared/hdvsoc_platform_config.h` | 统一平台 C 配置：CPU count/model、RAM、AXI 位宽/ID、IRQ 行表 `hdvsoc_irq_lines[]`、实例默认资源 |
| `sim/sv/hdvsoc_platform_config.svh` | 统一平台 SV 配置：参数、`hdvsoc_irq_spi/intid/signal/is_edge` 函数 |
| `docs/generated/hdvsoc-address-map.dtsi` | DTS overlay：proxy 节点、全部 IRQ interrupts、CPU/AXI/IRQ/platform profile 属性 |
| `docs/generated/hdvsoc-platform-config.json` | 机器可读派生配置：`qemu_machine`、`qemu_platform_args`、`sv_platform_params`、`config_sha256`、IRQ 行 |
| `docs/address-map.md` | 可读地址表与统一配置摘要 |

辅助入口：

- `scripts/platcfg.py --config PATH <qemu-args|sv-plusargs|json|show|check|irq-map>`：启动器/TB 从同一配置取 QEMU 参数（`-machine/-cpu/-smp/-m -global axi-proxy.irq-line=<signal> [-global axi-proxy.irq-edge-mask=...]`）、SV plusargs、校验摘要；不复制配置逻辑。
- `scripts/qemu-platform-guard.py --config PATH [--cpu-model ... --cpu-count ... --ram-size ... --irq-signal-base ...]`：启动前拒绝不兼容/冲突/越界配置（machine、GIC、secure/gicv2m/SMMU、proxy/RAM/CPU/IRQ/signal-base 不匹配）。
- `scripts/gen-address-map.py --check` 被 `make platform-check` 调用，生成物漂移即失败。
- `scripts/axi_instance.py` 从 `platform.instance` 读取并记录 `default_bridge_size` 与 `socket_path_limit`，实例清单包含同一配置 SHA-256 与资源所有权。

## 3. 默认配置与第二套配置

- 默认配置 `platform/address-map.json`：profile `default`；QEMU virt/GICv3、`cortex-a57` x1、256 MiB RAM、M/S 地址 32/64、data 64、ID 4、1 路 IRQ（SPI48/INTID80/signal56 level）。生成结果保持既有地址策略与 `make axi-s*` 默认兼容。
- 第二套配置 `platform/address-map-alt.json`：profile `alt-4irq-2cpu-128m-id8`；2 vCPU、128 MiB RAM、ID 8、4 路 IRQ（SPI48/49/50/51 -> INTID80..83，signal 56..59，level/edge/level/edge）；派生 QEMU 参数：
  `-machine virt,uvm-proxy=on,gic-version=3,uvm-proxy-num-irqs=4,uvm-proxy-irq-base=48 -cpu cortex-a57 -smp 2 -m 128 -global axi-proxy.irq-line=56 -global axi-proxy.irq-edge-mask=10`
- 端到端验证：
  - `make axi-platform-multi-dut-test`：同一标准入口分别运行 SoC 测试 DUT 与原生 DMA DUT，在默认配置与第二套配置下均生成对应 C/SV/QEMU 参数并核对地址/响应握手、IRQ 和复位；
  - `make axi19-multi-irq-test`：4 路 IRQ 单元 + 真实 QEMU GICv3 集成 + 两个并发真实 4-line IRQ 实例隔离 + 单路/8 路/偏移 SPI96/重定位 signal 57..60 矩阵（`test_axi19_config_matrix.py`） + observer 关闭双 vCPU 并发 MMIO/IRQ timer/BH 竞态定向测试（`test_qemu_irq_race.py`）；guest 使用生成配置动态计算 GIC 字/INTID/触发类型；
  - `python3 sim/tests/test_platform_address.py` 覆盖默认兼容、第二套生成/编译/静态检查、guard/CLI、非法配置拒绝。

## 4. 启动入口硬编码盘点与迁移状态

| 入口 / 文件 | 默认硬编码 | 当前状态 |
|---|---|---|
| `sim/run_platform_multi_dut_verilator.sh` | 无机器/RAM/CPU/AXI 硬编码 | **已迁移**：读取 `platcfg.py qemu-args/sv-plusargs`，支持 `--config` 与 `soc/dma` DUT 切换 |
| `sim/run_axi19_real_irq_verilator.sh` | 无机器/RAM/CPU/AXI/IRQ 硬编码；支持 `[config]`/`AXI19_CONFIG` | **已迁移**：guest/TB 编译包含生成 C/SV 配置（`hdvsoc_platform_config.h` 等），输出动态 profile/SPI/signal 摘要 |
| `sim/run_axi_soc_verilator.sh` | 机器/CPU/RAM 原为 `-M virt,... -cpu cortex-a57 -m 256` | **已迁移**：guard/`platcfg qemu-args`；guest/TB 仍使用默认地址契约 |
| `sim/run_axi_soc_mmio_verilator.sh` | 同上 + paused QEMU | **已迁移**：guard/`platcfg qemu-args` |
| `examples/bidirectional_axi/run_axi_dma_example_verilator.sh` | 同上 | **已迁移**：guard/`platcfg qemu-args` |
| `examples/bidirectional_axi/linux/run_linux_axi11_test.sh`、`linux-driver/run_linux_dma_test.sh` | Linux 启动脚本保留 `-m 256`/Linux DTB/资产路径 | **待迁移**：Linux 资产与 initramfs 尺寸仍按默认配置；在第二配置上运行 Linux 前需重建相应资产/DTB |
| `sim/dma_smoke.py`、`sim/ddr_share_test.py`、`sim/tests/test_reverse.py`、`sim/tests/test_quantum.py`、`sim/tests/test_quantum_faults.py`、`sim/tests/run_timing.py`、`sim/tests/dma_csr_guard_test.py`、`sim/irq_smoke.py`、`sim/tests/qemu_smp_overlap_test.py` | 保留显式默认 `-m 256`/`-smp`/GIC SPIs/旧测试地址 | **盘点保留**：均需通过 `qemu-platform-guard.py` 默认配置校验；第二配置迁移留后续，不影响统一配置作为权威源 |
| `sim/guest/start.S`、`sim/guest/irq_support.h`、`sim/guest/irq_multi_test.c` | stack top 0x47e00000；guest 中断配置从生成头动态计算 INTID/GIC word/trigger；guest 编译加 `-mstrict-align` 且 `link.ld` 16B 对齐 | 支持 >=128 MiB RAM、偏移 SPI96（INTID128）、单路/8 路/重定位 signal 的 bare-metal guest |
| `sim/tests/axi18_real_multi_test.py`、`sim/axi_instance.py` | 实例资源由 `InstanceConfig` 统一生成；默认配置校验 | **已使用同一地址表/实例配置源**；RAM/CPU 仍按默认配置启动（二配置 AXI-19/多 DUT 入口覆盖） |

## 5. 拒绝矩阵与兼容性保证

- 配置校验失败发生在任何生成物写入或 QEMU 启动之前；`gen-address-map.py --write` 先 `validate_map` 再写所有文件。
- 覆盖拒绝：重复/重叠/溢出/未对齐区间、proxy 与 guest RAM/PCIe/USB 等冲突、secure/gicv2m/SMMU 开启、RAM 非 2 的幂/越界/与 `qemu.ram_size` 不一致、CPU model 空/count 越界、AXI 位宽/ID 非法、IRQ SPI 非从 line0 连续/中间留洞/交换次序/跨保留窗口、signal 超出 ABI 保留区 56..63/非连续/重复、trigger/active_level/enabled 非法、实例 bridge_size/socket_limit 非法、guard 参数与配置不匹配；缺失可选字段按默认值 normalize，缺失必填字段给出路径化诊断。
- 默认配置的 C/SV 策略向量（72 RAM + 15 MMIO）与既有 `make platform-check`/`make policy-consistency` 保持通过；第二配置生成物可独立编译/运行。
- DTSI 实际 DTB 校验：`test_platform_address.py` 用 `dtc` 编译生成 DTSI 并解析实际 DTB，逐项核对 interrupts cells 的 SPI 与 flags（edge=1/level=4）；SPI/INTID/signal 变更与 QEMU machine args（`uvm-proxy-num-irqs`/`uvm-proxy-irq-base`/`axi-proxy.irq-line`）及 C/SV 生成头逐项一致。
