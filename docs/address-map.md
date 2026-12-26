# HDVP 平台地址表（生成文档）

由 `platform/address-map.json` 经 `scripts/gen-address-map.py` 生成，不要手工编辑。

平台：`hdvp-qemu-virt-gicv3-ns`（profile `default`）；ABI v3；QEMU virt、GICv3、secure=off、GICv2m=off；CPU `cortex-a57` x1；RAM `256` MiB；AXI M/S 地址位宽 32/64，数据 64，ID 4；IRQ 1 路（SPI 48..48）。支持配置：单端口、每方向最多一笔、对齐单拍 1/2/4/8 字节。
正向地址默认向 SV 发送**代理窗口偏移**（`add_base_to_bfm=false`）；反向地址是 **QEMU 系统物理地址**。debug/finish 页在 SV 桥中先于 DUT 截获，不转发给外设。

## 地址区间

| 名称 | 基址 | 大小 | 结束（闭） | 类型 | 类别 | 反向默认/说明 |
|---|---:|---:|---:|---|---|---|
| `proxy_window` | `0xe000000` | `0x10000` | `0xe00ffff` | proxy | operational | QEMU axi-proxy window; numerical overlap with VIRT_SECURE_MEM is incompatible with secure=on |
| `guest_ram` | `0x40000000` | `0x10000000` | `0x4fffffff` | ram | operational | Fixed 256 MiB guest RAM at QEMU virt 1 GiB (0x40000000..0x4fffffff, above PCIe MMIO 0x10000000..0x3efeffff); reverse system-physical address space, default reverse target |
| `pl011` | `0x9000000` | `0x1000` | `0x9000fff` | mmio | operational | PL011 UART0; reverse MMIO disabled by default, explicit opt-in only |
| `gic_dist` | `0x8000000` | `0x10000` | `0x800ffff` | gic | qemu_fixed | GICv3 distributor |
| `gic_redist` | `0x80a0000` | `0xf60000` | `0x8ffffff` | gic | qemu_fixed | GICv3 redistributors |
| `gic_v2m` | `0x8020000` | `0x1000` | `0x8020fff` | gic_v2m | incompatible_if_enabled | GICv2m MSI frame; SPI 48..111 conflicts with proxy SPI 48 |
| `secure_ram` | `0xe000000` | `0x1000000` | `0xeffffff` | secure_ram | incompatible_if_enabled | VIRT_SECURE_MEM; 16 MiB secure RAM overlaps proxy window when secure=on |

## 中断与调试页

- proxy IRQ: SPI 48（GIC INTID 80，即 48+32）。
- debug/finish 页：偏移 `0xf000`，大小 `0x100`，finish 寄存器偏移 `0x4`，SV 桥在 DUT 前处理。
- 生成 C 头：`shared/hdvsoc_address_map.h`、`sim/guest/hdvsoc_address_map.h`；SV：`sim/sv/hdvsoc_address_map.svh`；DTSI：`docs/generated/hdvsoc-address-map.dtsi`。

## 条件性不兼容与拒绝规则

- `VIRT_SECURE_MEM`（`0xe000000`，大小 `0x1000000`）与 proxy 窗口 `0xe000000`/`0x10000` 数值重叠；`secure=on` 使用独立安全视图，首版明确拒绝。
- `VIRT_GIC_V2M`（`0x8020000`，大小 `0x1000`）MSI SPI 范围 48..111 包含 proxy SPI 48；GICv2/GICv2m 配置首版明确拒绝。
- 拒绝区间重叠、长度/地址溢出、跨越区间边界、部分覆盖、以及对 proxy 窗口任意一字节的回访（reverse re-entry -> DECERR）；反向 MMIO（PL011）默认关闭，只能显式 opt-in。
- 首版配置白名单固定为 `guest_ram`（`reverse_default=true`）与可选 `pl011`（`reverse_default=false`/`reverse_opt_in=true`）；生成器拒绝其他白名单、额外 RAM/MMIO 区间或矛盾的 `reverse_default` 标志，确保 Python/C/SV 策略一致。
- 首版 RAM 固定为 QEMU virt 1 GiB 基址 `0x40000000`、大小 `0x10000000`（256 MiB，与启动参数 `-m 256` 绑定）；错误 RAM 基址/大小、与 QEMU `VIRT_PCIE_MMIO`/`VIRT_PCIE_PIO`/`VIRT_PCIE_ECAM` 重叠、以及超出 RAM 末尾（`0x4fffffff` 之后）的反向访问均拒绝。
- Sprint 2 AXI-07/08 MMIO 默认关闭（QEMU 属性 `axi-proxy.reverse-mmio=off`）；显式 opt-in 后仅允许白名单寄存器 `pl011_uartibrd`（`0x9000024`，大小 `0x4`，读/写，全宽度；其他 PL011/UART/GIC/PCIe 地址仍返回 DECERR）。

## 统一配置派生信息（default）

- CPU：`cortex-a57` × 1。
- RAM：`0x40000000` / `0x10000000`（256 MiB）。
- AXI：M 地址 32 位，S 地址 64 位，数据 64 位，ID 4 位。
- 实例默认资源：bridge_size=4096，socket_path_limit=100。
- 中断线路：

| 名称 | SPI | INTID | bridge signal | 触发 |
|---|---:|---:|---:|---|
| `irq0` | 48 | 80 | 56 | level |

- 派生 QEMU 参数：`-machine virt,uvm-proxy=on,gic-version=3 -cpu cortex-a57 -smp 1 -m 256 -global axi-proxy.irq-line=56`。
- 机器可读配置：`docs/generated/hdvsoc-platform-config.json`；C/SV 配置头：`shared/hdvsoc_platform_config.h`、`sim/sv/hdvsoc_platform_config.svh`。
