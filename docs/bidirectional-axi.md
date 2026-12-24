# HDVP 双向 AXI 接口契约（Sprint 1 / AXI-01 / AXI-02 / AXI-06）

日期：2026-12-23
状态：Sprint 1（AXI-01/02/06）已验收并封存为 tag `hdvp-axi-sprint1`；Sprint 2（AXI-03/04/05/07/08）首版实现已加入，待独立复审。本页保留第一轮接口/API 契约；参数化接口、通用主从 BFM、backend 与错误策略见以下 Sprint 2 文档：
[axi-interface.md](axi-interface.md)、[axi-master.md](axi-master.md)、[axi-slave.md](axi-slave.md)、[axi-backend.md](axi-backend.md)、[axi-error-policy.md](axi-error-policy.md)、[axi-verification-plan.md](axi-verification-plan.md)。
配置权威：`platform/address-map.json`；生成物：`shared/hdvsoc_address_map.h`、`sim/guest/hdvsoc_address_map.h`、`sim/sv/hdvsoc_address_map.svh`、`docs/generated/hdvsoc-address-map.dtsi`、`docs/address-map.md`。

## 1. 首版支持范围与不兼容配置

| 维度 | 首版支持 | 明确不支持/拒绝 |
|---|---|---|
| 机器 | QEMU `virt` | 其他 machine |
| 中断 | GICv3，proxy SPI 48（INTID 80） | GICv2、GICv2m MSI（SPI 48..111 与 proxy SPI 48 冲突） |
| 安全态 | `secure=off`（非安全视图） | `secure=on`（`VIRT_SECURE_MEM` 0x0e000000..0x0f000000 与 proxy 0x0e000000..0x0e010000 数值重叠，安全视图不同） |
| SMMU/IOMMU | 关闭 | 首版不建模，不传递 StreamID |
| 端口/在途 | 1 个 M_AXI（QEMU→SV）、1 个 S_AXI（SV→QEMU）；每方向最多 1 笔 | 多端口、多 outstanding、跨 ID 乱序 |
| 事务形状 | 对齐单拍 1/2/4/8 字节；64-bit 数据；32-bit 兼容地址（64-bit 留待 AXI-03） | Burst、未对齐、部分写掩码（reverse）、原子/Exclusive |
| ABI | ABI v3（`BridgeHeader` 13280 B；槽 7 仅 reverse 启用时占用） | ABI v4、共享布局变更 |
| 重试/旁路 | 无自动重试、无静默旁路代理窗口 | reverse 回访任何 proxy 窗口/跨 window/DMA 重试 |

**条件性风险**（当前 GICv3 非安全配置未观察到故障，但启动器必须显式选择受支持配置并拒绝不兼容组合）：

- QEMU `third_party/qemu/hw/arm/virt.c` 的 `base_memmap[VIRT_SECURE_MEM]` 为 `{0x0e000000, 0x01000000}`，`create_secure_ram()` 把 `virt.secure-ram` 映射到独立的 `secure_sysmem`；`patches/qemu.patch` 把 `axi-proxy` 映射到同一数值基址 `0x0e000000/0x00010000`（`create_uvm_proxy()`）。仅在 `secure=on` 时会出现安全/非安全视图差异，因此首版拒绝 `secure=on`。
- `base_memmap[VIRT_GIC_V2M]` 为 `{0x08020000, 0x00001000}`，`irqmap[VIRT_GIC_V2M]=48`，`create_v2m()` 使用 `base-spi=48, num-spi=NUM_GICV2M_SPIS(64)`；proxy IRQ 恰为 SPI 48，因此首版拒绝 GICv2/GICv2m。proxy 的 SPI 48 在 GICv3 下不属于 GICv2m，无冲突。

配置守卫入口：

```bash
python3 scripts/qemu-platform-guard.py \
  --machine virt --gic-version 3 --secure off --gicv2m off \
  --proxy-base 0x0e000000 --proxy-size 0x00010000 --proxy-irq 48
```

受支持配置输出 `PLATFORM_CONFIG: SUPPORTED ...`（含 `ram=0x40000000/0x10000000`）；`secure=on`、`gic-version=2`、`gicv2m=on`、SMMU、proxy 基址/大小/IRQ 不匹配、RAM 基址/大小不匹配（`--ram-base`/`--ram-size` 或 `--config` 中错误/PCIe 重叠/超出 256 MiB）或未策略允许的 `reverse-mmio=on` 均以退出码 2 拒绝并给出具体原因。生成器对非法配置在写入任何生成文件前失败；`sim/run_reverse_async_qemu.sh` 与 `linux-driver/run_linux_dma_test.sh` 在启动 QEMU 前调用该守卫。`sim/tests/test_platform_address.py` 覆盖上述条件；现有首版启动脚本显式使用 `virt,uvm-proxy=on,gic-version=3`、`-m 256` 且不启用 secure/GICv2m。

## 2. 端口、地址语义与字节通道

### 2.1 M_AXI（QEMU CPU → SV DUT，正向）

- **地址空间**：QEMU 代理窗口 `0x0e000000`，大小 `0x00010000`（64 KiB）。默认向 SV 发送**窗口内偏移**（`forward.addr_mode="proxy_offset"`、`add_base_to_bfm=false`）；可选 BFM 配置在需要时由配置层加回基址，首版默认关闭。
- **调试/结束页优先级**：在 AXI/DUT 分发之前，SV 桥先截获代理窗口内 debug 页 `0xf000..0xf0ff`（`vcore_mmio::debug_access()`；magic `0x56434F52`、`+0x04` finish code、`+0x08` sim time、`+0x10` putchar）。整页（含保留偏移）由 SV 处理，**不转发给 DUT**；finish 写先回复该笔正向事务，再发布 `VCORE_FINISH`，避免新地址窗口吞掉测试结束事务。
- **AXI 信号**：复用 `sim/sv/axi_if.sv`：32-bit 地址（首版）、64-bit 数据、4-bit ID、`awprot/arprot`、`awmaster_id/armaster_id`、`awattr/arattr`。正向只允许对齐单拍（`len=1`，AXI `AxLEN=0`，`AxSIZE` 对应 1/2/4/8 字节）。不得合并相邻 CPU 寄存器访问、不得重排/伪装响应。
- **字节通道**：窄访问数据在该拍内按 `addr & 7` 字节通道放置；QEMU 生成 `wstrb = ((1<<size)-1) << (addr & 7)`（低 8 lane）；读响应由 SV 返回右对齐/对应 lane 的数据；写响应/读响应透传 `AXI_RESP` 映射（见 §5）。
- **副作用**：CPU 的 MMIO 写可能已有侧效；超时/失败不自动重试。
- **requester 属性**：`BridgeTxn.master_id[15:0]=MemTxAttrs.requester_id`，`attr=bridge_attr_pack(secure,space,user,memory,debug,pid,address_type,unspecified)`；`AxPROT` 由 SV BFM 从属性生成，不能据此假设已做访问控制。

### 2.2 S_AXI（SV DUT → QEMU 系统地址空间，反向）

- **地址空间**：**QEMU 系统物理地址**（`reverse.addr_mode="system_physical"`），不使用代理偏移。首版 RAM 固定为 QEMU virt 1 GiB 基址 `0x40000000`、大小 256 MiB（`0x40000000..0x4fffffff`，与启动参数 `-m 256` 一致），位于 QEMU `VIRT_PCIE_MMIO`（`0x10000000..0x3efeffff`）之上；错误 RAM 基址/大小、PCIe MMIO 重叠、超出实际 RAM 末尾或与其它区间重叠的配置在生成器/平台守卫/启动前被拒绝。默认只允许 `guest_ram`；PL011 UART0 `0x09000000..0x09000fff` 属可选 MMIO，默认关闭，只有显式 `allow_mmio` 策略开启才允许。
- **访问形状**：对齐单拍 1/2/4/8 字节；写数据右对齐、宽度内全字节覆盖（`wstrb=(1<<size)-1`）；读数据右对齐返回；首版不支持部分写掩码 reverse。
- **地址策略（AXI-02）**：访问区间必须完整落入一个允许区间；溢出（`addr+size-1 > UINT64_MAX`）、未对齐、非法宽度、跨区间边界、未映射地址、访问任意 proxy 窗口（含部分重叠/回访）均返回 `DECERR`（不发出事务、不消耗序号、不重试）；默认不允许反向 MMIO（PL011 仅可在后续 AXI-08 显式 opt-in 策略放行，Sprint 1 异步 API 本地只放行 `guest_ram`），GIC/安全 RAM 等不可作为 reverse 目标。旧阻塞 `dpi_bridge_reverse()` 为兼容 P0-E/既有 UVM 参考用例保留原有传输语义（并增加了 64-bit 溢出检查）；新代码应使用异步 API 并遵守本策略。
- **字节通道**：系统小端；`address_space_rw()` 按系统物理地址与字节宽度访问；不做隐式拆分、读改写、合并或超时重试。
- **权限/错误**：未映射/禁止访问返回 `DECERR`；设备访问错误返回 `SLVERR`（QEMU `MEMTX_DECODE_ERROR` 映射为 DECERR，其余非 OKAY 为 SLVERR）；`OKAY` 携带读数据。副作用操作失败不自动重试。

## 3. 反向能力协商、槽 7 所有权与 API

### 3.1 能力协商

- 未启用反向时，8 个槽均可用于正向（槽 7 不参与正向轮询）。
- 启用流程：
  1. SV 在 `attach` 后、`ready` 前调用 `dpi_bridge_reverse_enable()`：要求本进程绑定 dev0、header 未 ready、槽 7 `client_active==0`、无历史 seq/ring/fault 状态；成功置 `BRIDGE_CAP_REVERSE`（bit 6）并把槽 7 `client_active` 从 0 置为 `BRIDGE_REVERSE_OFFER (2)`，再次调用拒绝。
  2. QEMU `-global axi-proxy.reverse=on`（dev0）检查 SV 的 `BRIDGE_CAP_REVERSE` 和 offer，使用 CAS 将槽 7 `client_active` 从 2 置为 `BRIDGE_REVERSE_ACTIVE (3)`；不匹配/已占用/故障时拒绝启动（两端都不进入半初始化会话）。
- 同一槽 7 只允许一个 SV 发起者/一种 API 模式（阻塞或非阻塞）；同一映射/会话内禁止两种 API 混用。

### 3.2 非阻塞 API（AXI-06）

声明在 `sim/bridge/dpi_bridge.h`、SV import 在 `sim/sv/cosim_dpi.svh`：

```c
int dpi_bridge_reverse_try_submit(unsigned long long addr, int size,
                                  int is_write, unsigned long long data,
                                  unsigned long long *seq_out);
int dpi_bridge_reverse_poll_response(unsigned long long seq,
                                     unsigned long long *result, int *resp);
int dpi_bridge_reverse_status(void);
int dpi_bridge_reverse_abort(unsigned long long seq);
```

返回码契约（R2 / S1-R1-04 统一）：正常结果为 `DPI_REVERSE_OK(0)`、`DPI_REVERSE_BUSY(1)`、`AXI_RESP_DECERR(3)`；负值区分调用者参数/状态错误 `DPI_REVERSE_ERR_ARG(-2)` 与传输/会话协议故障 `DPI_REVERSE_ERR_FAULT(-1)`。`-2` **不改变** pending/seq/请求环/fault（修正调用后仍可继续）；`-1` 将 session 置 sticky fault（清除 pending；迟到响应不能匹配新请求；需新建 shm/重新 attach 恢复）。已知 session 故障优先于 busy（`try_submit` 返回 `-1` 而非 `1`）。

- **try_submit**：非阻塞，不等待/不休眠。
  - 返回 `DPI_REVERSE_OK(0)`：已接受，`*seq_out` 为新单调序号，且仅向槽 7 请求环发布一次 `BridgeTxn`。
  - 返回 `DPI_REVERSE_BUSY(1)`：**busy**——已有异步请求在途且 session 健康；不递增 `seq`、不重复 push、不改变请求数据/环尾，调用者应稍后重新 `poll_response` 而不能重复提交同一请求。
  - 返回 `AXI_RESP_DECERR(3)`：AXI 请求本身不合法（宽度/对齐/地址溢出/未映射或策略外区间/proxy 回访；`is_write` 非 0/1 也按请求参数拒绝）；不递增 seq、不 push，调用者本地完成 DECERR，session 保持健康。
  - 返回 `DPI_REVERSE_ERR_FAULT(-1)`：session 已知故障（`BRIDGE_SYNC_FAILED` 或两侧 `rsp_fault`）或发布请求时发生传输故障（序号耗尽不递增；若 push 失败则可能已分配新序号，不重发）；已知故障的拒绝不改 seq/环/请求数据；sticky fault。
  - 返回 `DPI_REVERSE_ERR_ARG(-2)`：调用参数/状态错误——`seq_out==NULL`、未启用 reverse/未 active、与阻塞 API 所有权冲突；不发布请求、不改变 seq/环。
- **poll_response**：非阻塞，不等待/不休眠。
  - 返回 `1`：收到与 `seq` 匹配的合法 `OKAY/SLVERR/DECERR` 响应，写 `result/resp`，清除 pending。
  - 返回 `0`：仍在等待；不改变状态，SV 时钟、IRQ、正向事务可继续推进，调用者可在后续时钟/调度点再次轮询。
  - 返回 `DPI_REVERSE_ERR_ARG(-2)`：调用者参数/状态错误——`result/resp==NULL`、未处于 ASYNC 模式、当前无 pending、或健康 session 上传入的 `seq` 与 pending 不符；不弹出响应、不清除 pending/seq/环、不置 fault，调用者修正 `seq` 后仍可轮询。
  - 返回 `DPI_REVERSE_ERR_FAULT(-1)`：session 已知故障，或环中弹出响应的 `seq`/`resp` 畸形/错序；session sticky fault，清除 pending，迟到响应不得匹配新请求；恢复必须新建映射并重连。
- **status**：返回位图 `DPI_REVERSE_STATUS_ENABLED(1) | PENDING(2) | FAULT(4) | BLOCKING(8) | ASYNC(16)`，不产生副作用。`ENABLED` 要求 reverse capability、槽 7 ACTIVE 且 session 健康；故障时置 `FAULT`，并抑制 `ENABLED`/`PENDING`（保留模式位 `BLOCKING`/`ASYNC` 以说明原所有权）。
- **abort**：调用者超时/取消时使用；健康 session 上要求当前 pending `seq`，清除 pending 并置故障（返回 `0`）；错误/缺失 `seq` 或非 ASYNC 模式返回 `-2` 且不改状态；已故障但仍有匹配 pending 的 session 返回 `-1` 并清除 pending。随后到达的迟到响应被隔离，新 `try_submit` 在故障会话上拒绝，直到重新 attach。
- **阻塞兼容 API**：`dpi_bridge_reverse(addr,size,write,data,result,timeout_ms)` 保留给旧 UVM/DMA/TL-UL 用例（`timeout_ms` 1..60000，内部 20µs 轮询等待）；返回 AXI 响应 `0/2/3`，API 参数/所有权错误返回 `-2`，传输/超时/会话故障返回 `-1`。首次合法调用确立 BLOCKING 所有权，一旦使用 ASYNC 模式将拒绝阻塞调用，反之亦然且都不改变 seq/环。新 BFM/异步测试必须使用非阻塞 API 或旧的阻塞参考路径，不得混用。
- **超时和会话失效**：非阻塞 API 本身没有宿主 sleep/timeout；调用者用单调时钟/仿真时间判定超时后调用 `abort(seq)`。传输故障、环中 seq/响应失配、abort、非法响应均使槽 7 session 失效（sticky fault）；只有新建 shm/两端重启才恢复。阻塞 API 超时/故障维持旧行为（置 fault、`sync_flags|BRIDGE_SYNC_FAILED`、返回 `-1`）。

### 3.3 时序与嵌套推进

- QEMU 正向等待时释放 BQL（`axi_proxy_xfer`），避免阻塞其他 vCPU/DMA/主循环 timer；反向服务在主循环实时 timer（约 50µs 周期）中每次至多服务一笔，不依赖虚拟 CPU 前进。
- SV 侧在反向 pending 期间必须继续驱动时钟、采样/发布 IRQ 与处理可继续的正向事务；禁止在 DPI 内等待或休眠（非阻塞 API）。
- 验证目标（AXI-06）：CPU 写正向 `START` 后，SV 读描述符的 reverse 请求先完成，正向 B 才完成；在等待 reverse 响应期间 SV 时钟周期数/IRQ 置位可被 peer 观察到；重复提交 busy 不产生额外请求或序号；延迟/乱序/失败响应不会污染新会话。

## 4. 复位、超时与恢复契约

- **复位**：`aresetn` 释放前不得发布 ready；SV 复位/新运行必须新建 bridge shm 和 RAM 映射。复位或会话故障会废弃槽 7 所有在途事务；迟到响应不能归入新会话（序号检查 + sticky fault；恢复必须重新 attach/重连，不复用旧映射）。
- **正向超时**：QEMU `sync-timeout-ms` 100..60000（默认 10000）；正向请求超时视为同步失败，停止/重启两端，不自动重试。
- **反向超时**：阻塞 API 1..60000ms；异步调用者负责判定超时并调用 `abort`。超时/序号错/环满/发布失败/非法响应均为传输故障，置 session fault；不重试可能有副作用的访问。
- **退出/异常**：任一端退出后，另一端检测 fault/取消并停止；不得继续使用旧 shm 或旧 simv/QEMU 组合（ABI v3 必须两侧同时重编）。

## 4.1 Sprint 2 通用五通道 BFM 扩展

Sprint 2 在不改变 ABI v3 布局、不启用 ABI v4/Burst/多 outstanding 的前提下，提供面向任意 RTL DUT 的通用接口：

- **AXI-03**：`sim/sv/axi_if.sv` 参数化 `ADDR_WIDTH=32/64`、`DATA_WIDTH=64`（其他宽度明确拒绝）、`ID_WIDTH=1..8`、`STRB_WIDTH=DATA_WIDTH/8`；拥有五个通道完整信号、modport 和 QEMU sideband `master_id/attr`；32-bit 高地址显式 DECERR，无静默截断；64-bit 覆盖 4 GiB 上下边界与溢出检查。
- **AXI-04**：`qemu_axi_master.sv` = 可复用 `axi_master_bfm` + 桥接适配器；独立 AW/W 握手与各通道背压，严格 VALID payload 稳定，支持 narrow 1/2/4/8B、合法 WSTRB、SLVERR/DECERR、ID/RLAST 检查；保留 debug/finish 页优先截获；支持 proxy offset 与配置化 system-physical/base 转换和溢出检查；不自动重发 MMIO。复位语义完备：B/R 握手当拍捕获真实响应（第一下降沿复位 completes 实际响应，Q_REPLY 窗口保留）；已启动未完成事务 abort(SLVERR+session fault) 将旧 AXI ID 记入按方向 stale ID bitmap，新请求优先 `master_id` 低位并线性探测避开所有 pending stale ID（`master_id` sideband 不变），连续 abort 可累积多个 stale ID；迟到旧响应在空闲或新事务等待期间丢弃并释放对应 stale bit；若该方向 ID 耗尽则本地 SLVERR 且不发出 AXI 请求（安全阻止复用），排空后可回绕复用；同/跨 `master_id` 连续两读/两写均不被旧响应污染。
- **AXI-05**：`qemu_axi_slave.sv` = S_AXI 五通道时钟状态机；AW/W 独立缓存（AW 先/W 先/同拍），读写共享单 backend/reverse 槽轮的轮询仲裁，保留 ID，B/R 背压稳定；只接受对齐单拍子集；零 WSTRB 无副作用，稀疏掩码 SLVERR 不 RMW；不支持的 burst 正确吸收/返回规定拍数与 RLAST；区分普通总线错误与 sticky 会话 fault；复位清状态且不污染新事务。
- **AXI-07/08**：`axi_mock_backend.sv`（MOCK）与 `axi_qemu_backend.sv`（QEMU_TRANSACTION，只用非阻塞 DPI）；MMIO 默认关闭，QEMU 属性 `axi-proxy.reverse-mmio=on` 与 SV/DPI 显式 opt-in 双重允许，仅白名单 PL011 UARTIBRD `0x09000024/4B` 读写 full-width；QEMU `reverse_tick` 在 `address_space_rw` 前使用同一生成策略，proxy/GIC/secure/PCIe/越界均拒绝；`dpi_bridge_reverse_set_mmio()` 为进程级显式配置（默认 0），不改变共享内存 ABI 布局。
- 本阶段仍为事务级 QEMU + 信号级 AXI BFM；不实现 Burst 数据搬运、多 outstanding/乱序、ACE/CHI、Exclusive/Atomic、缓存一致性、SMMU/IOMMU、多 AXI Port；接口/BFM 结构为这些能力保留扩展点。
- 验证入口：`make axi-interface-check`、`make axi-master-test`、`make axi-slave-test`、`make axi-backend-test`、`make axi-bidir-test`、`make axi-random-test`、`make axi-sprint2-check`；详细矩阵见 [axi-verification-plan.md](axi-verification-plan.md)。

## 5. 错误码映射

| AXI 响应 | 正向（CPU→SV） | 反向（SV→QEMU） | 备注 |
|---|---|---|---|
| `OKAY` (`0`) | 正常完成；读数据有效 | 正常完成；读数据有效 | — |
| `SLVERR` (`2`) | 设备/协议错误；QEMU `MEMTX_ERROR` | QEMU 非 DECODE 的 `MemTxResult` 错误 | 不重试 |
| `DECERR` (`3`) | 未映射/范围/宽度/对齐错误；QEMU `MEMTX_DECODE_ERROR` | 未映射、禁止区间、反向 MMIO 未放行、proxy 回访、参数/溢出/跨区错误 | 本地/策略拒绝不产生实际访问 |
| `EXOKAY` (`1`) | 首版不支持，拒绝 | 首版不支持，响应非法->故障 | 保留编码 |
| `DPI_REVERSE_ERR_ARG` (`-2`) | — | 调用者参数/所有权/模式错误（null 输出、错误 seq、无 pending、未 active、API 混用、非法 timeout） | 不影响 session/seq/环，修正后重试 |
| `DPI_REVERSE_ERR_FAULT` (`-1`) | — | 传输/会话故障（fault、超时、环中错序/畸形响应、环满、seq 耗尽、abort） | sticky fault；停止并重新 attach/重启 |

## 6. 验证入口

```bash
source ./env.sh
make platform-check          # 生成物一致性 + QEMU 布局/拒绝策略 + 配置守卫（含动态 SV 策略检查，共 9 tests）
make policy-consistency      # 正式动态 Python/C/SV 72 向量策略一致性（需要 VERILATOR）
make incremental-deps-test   # 地址头变更后全部 C/DPI 目标重编、无变更不重编的增量构建测试
make reverse-transport       # 阻塞 + 异步 C 回归（绝对 QEMU_BIN，paused QEMU/mock 延迟）
make reverse-async           # Verilator 非 UVM + mock peer：嵌套正向 B/反向读时序 + SV 时钟/IRQ 推进
make reverse-async-qemu      # 真实 QEMU 裸机 guest + Verilator：CPU START/反向描述符读/正向 B/调试结束页
make reverse-async-negatives # S1-R1-01/04 负例：wrong START/direction/data/width/WSTRB/early/duplicate + 反例响应
make axi-sprint1-check       # platform-check + policy-consistency + incremental-deps-test + reverse-transport + reverse-async + reverse-async-qemu + negatives
make axi-interface-check     # Sprint 2 AXI-03 参数化/非法参数/旧 Verilator 兼容
make axi-master-test         # Sprint 2 AXI-04 master 协议 + 桥接集成
make axi-slave-test          # Sprint 2 AXI-05 slave 五通道状态机
make axi-backend-test        # Sprint 2 AXI-07/08 mock/QEMU backend + MMIO/QEMU侧拒绝/fault
make axi-bidir-test          # Sprint 2 AXI2-BIDIR-001 真实 QEMU 五通道双向闭环
make axi-random-test         # Sprint 2 F 随机种子 + 独立字节模型
make axi-sprint2-check       # 上述 6 项
make check                   # 原有 C bridge selftest + validator 88
```

负向/边界矩阵：`sim/tests/test_platform_address.py`（地址重叠/溢出/跨区/proxy 回访/debug 页优先级/secure/GICv2m/launcher 拒绝、固定白名单、RAM 1 GiB 基址/256 MiB 大小/PCIe 重叠/越界拒绝、生成器写前拒绝、Python/C 72 向量一致与动态 SV 校验）、`sim/tests/policy_consistency.py`（正式 Python/C/SV 72 向量动态一致性，`make policy-consistency`）、`sim/tests/test_incremental_deps.sh`（地址头依赖与增量重编，`make incremental-deps-test`）、`sim/tests/test_reverse_async.c`（invalid/busy/pending/delayed/abort-late/wrong-seq/arg-vs-fault/sync-fault/busy-fault/owner-mix/paused QEMU；提交前/在途故障、迟到响应与 seq/环/请求数据不变）、`sim/tests/test_reverse_async_qemu_negatives.sh`（默认使用仓库内置 `sim/tests/fixtures/wrong-start-r1.diff`，真实 QEMU guest 错地址/错数据/错方向/错宽度/提前 finish/重复 START，以及 mock peer 错响应数据/响应码/错序/错 WSTRB）、`sim/tests/test_reverse_transport.c`（旧阻塞 API 超时/错序/环满/seq 耗尽/paused QEMU）、`sim/tests/reverse_async_peer.c` + `sim/sv/reverse_async_tb.sv`（严格 START/IRQ/时钟推进/嵌套事务与 finish 校验）。VCS/UVM 集成路径仍按 `HDVP-VCS-REGRESSION-GUIDE.md`，本机无 VCS/UVM 时标记 BLOCKED/UNVERIFIED。
