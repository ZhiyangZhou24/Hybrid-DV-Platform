# Hybrid DV Platform 代码审查与回归记录（2026-12-26）

审查分支为 `feature/bidirectional-axi`，HEAD 为 `eb1442d`，最新功能提交为 `7057050`。以 `fc200f9` 为对照，重点检查多路 IRQ、ABI v4、AXI 扩展组件及 VCS 验收范围。本文记录审查时的状态，未修改实现或原有 [TODO](TODO.md)。

**结论：建议先修复 IRQ 统计和 ABI v4 构建，解决旧 QEMU 工作目录升级问题，再采集 AXI-20 性能基线。** 当前 CORE-04 在本机真实 VCS/UVM 下通过。AXI-13～17 已通过 Verilator 组件测试，真实 QEMU 到 DUT 的默认通信路径仍使用 ABI v3。

## 本机复测

| 测试 | 结果 | 验收范围 |
|---|---|---|
| `platform-check` | 12/12 通过 | 指定可用的 Verilator 5.052 后重跑，包含两项动态策略检查，无跳过 |
| `VCS_REQUIRE=1 make axi-vcs-test` | 通过，UVM_ERROR、UVM_FATAL 均为 0 | VCS O-2018.09-SP2，C peer 驱动双向访问、IRQ、复位和退出 |
| AXI-12 / `abi-v4-test` | **默认构建失败** | GCC 13.3.0 将可能未初始化警告视为错误。仅在临时诊断构建中降低该警告等级后，3758 项检查通过 |
| AXI-13 Burst | 通过 | INCR、窄传输、WSTRB、WLAST、4 KiB 边界及错误恢复 |
| AXI-14 Multi-outstanding | 224 项通过 | 最大在途数 4 |
| AXI-15 Direct RAM | 33 项通过 | 另通过 RAM 文件内容检查 |
| AXI-16 Differential | 通过 | 两组种子，每组 341 项检查，另成功检出 3 项故意注入的错误 |
| AXI-17 Multi-port | 117 项通过 | 独立路由测试 |
| AXI-19 真实 QEMU 多路 IRQ | **本机未验收** | 现有 QEMU 二进制仅支持旧版单 IRQ 配置 |

[原验收记录](TODO.md) 中的 VCS BLOCKED 可按环境和测试范围更新。此次确认的是 CORE-04，未覆盖新版 QEMU 多路 IRQ、ABI v4 全链路或 Linux 关机联动 UVM 退出。旧版 22/22、SMP、KASAN 和 lockdep 结果也不能直接作为当前提交的复测结果。

## 发现与验收建议

### R1 · P0 · 多路 IRQ 改造导致投递统计回退

**静态审查发现，尚待新版 QEMU 动态复现。** [QEMU 补丁](../patches/qemu.patch) 第 421～449 行仅在 edge 分支更新 `irq_delivered`、`irq_mean` 和 `irq_max`。level 分支仍调用 `qemu_set_irq`，但拉高时漏记投递。第 258、367、384 行还显示所有线路共用一个 `irq_start`，并发到达时后一次采样可能覆盖前一条线路的起始时间。影响范围包括 [observe 统计](time-observe.md) 和延迟基线，尚无证据表明 level IRQ 本身未送达。

建议逐线维护起始时间，在实际发出脉冲或拉高电平时统一更新统计。用单路 level、单路 edge、两路错峰到达且同一轮 BH 投递、混合触发四种场景复验。短脉冲合并时分别核对采样次数和实际投递次数。

### R2 · P0 · ABI v4 默认构建失败，失败路径存在无效索引风险

**本机已复现编译失败。** [test_abi_v4.c](../sim/tests/test_abi_v4.c) 第 21～27 行的 `CHECK` 只累计错误。第 1760、1836～1839 行的 `hd_h` 分配失败后，代码仍可能用 `hd_h.slot` 索引 payload 数组。

建议在分配失败时停止当前测试路径，检查其他依赖前置资源的断言。仅清零句柄仍可能误写 slot 0。验收应保留 `-Werror`，在 GCC 13 下通过默认目标，并注入分配失败确认不会继续访问对应槽位。

### R3 · P0 · 已应用旧补丁的 QEMU 工作目录无法直接升级

**本机已复现版本不匹配。** [prepare-qemu.sh](../scripts/prepare-qemu.sh) 第 14～18 行通过反向检查判断当前补丁是否已应用。本机旧版 `build/qemu` 对新版补丁的正向和反向检查都失败。现有二进制的 `-M virt,help` 仅列出 `uvm-proxy`，缺少 `uvm-proxy-num-irqs` 和 `uvm-proxy-irq-base`。

建议记录上游提交及补丁摘要，在独立目录重建，保留旧目录和本地修改。启动多 IRQ 测试前检查二进制能力。分别验证全新构建、重复执行和从旧补丁升级，再运行 `make axi19-multi-irq-test`。

### R4 · P0 · ABI v4 真实数据通路待集成

[ABI v4](abi-v4.md) 的队列和 payload 生命周期已有独立测试。下一步接通 QEMU axi-proxy、BridgeClient、DPI Bridge 和 qemu_soc。先验证单拍 CSR、反向 RAM、授权 MMIO 与 IRQ，再验证四队列并行、嵌套访问、复位排空和重启。事务层需要保留请求长度，拒绝长度不符或归属错误的响应。用相同工作量对照 v3/v4 的数据、响应和提交次数。

### R5 · 验证缺口 · CORE-04 未覆盖全部扩展组件

[VCS 文件清单](../sim/vcs/axi_core_vcs.f) 包含 qemu_soc 和 AXI 主从 BFM。当前 [C peer](../sim/vcs/axi_core_vcs_peer.c) 测试未覆盖真实 QEMU。多在途管理器、Direct RAM 后端和多端口路由器也未列入该入口。建议为各组件增加 VCS 执行目标，与 Verilator 复用种子、检查项和失败判据，并单列真实 QEMU 集成结果。

## 复验入口

从仓库根目录执行。若默认 Verilator 路径不可用，先将环境变量 `VERILATOR` 指向有效的可执行文件。本轮使用 5.052。各命令可独立运行。

```bash
source env.sh
make platform-check
VCS_REQUIRE=1 make axi-vcs-test
make abi-v4-test
make -k axi13-burst-test axi14-multi-outstanding-test axi15-direct-ram-test \
  axi16-differential-test axi17-multi-port-test
"$QEMU_BIN" -M virt,help | grep uvm-proxy
git -C build/qemu apply --check "$PWD/patches/qemu.patch"
git -C build/qemu apply --reverse --check "$PWD/patches/qemu.patch"
```

最后两条只检查补丁状态。干净基线预期正向检查通过，已应用当前补丁的目录预期反向检查通过。两项均失败时先检查版本和本地修改。

## 建议排期

1. **基线修复**：关闭 R1～R3，复测多路 IRQ、ABI v3 22/22、observe 和 timing，记录工具版本与补丁摘要。
2. **Sprint 4**：采集 AXI-20 基线，完成 R4 的单拍双向闭环及异常路径验证，同时补齐 R5 的 VCS 覆盖。
3. **Sprint 5**：集成 Burst、多在途、多 ID 和多端口，验证背压、公平性及慢目标隔离。
4. **Sprint 6**：用真实 QEMU AddressSpace 与 Direct RAM 做同种子差分，验证 CPU/DMA 所有权交接，再比较吞吐和延迟。

更多范围说明见 [AXI-12～17 开发记录](axi12-17-development.md) 和 [平台开发计划](TODO.md)。
