# AXI 地址权限与错误策略（AXI-08）

统一原则：整个访问范围先校验；任何错误都不产生未授权副作用、不自动重试；普通总线错误允许后续合法事务，传输/会话故障为 sticky fault（需按契约重启/新映射）。

## 1. 响应映射

| 情形 | 响应 | 副作用 / 恢复 |
|---|---|---|
| 合法对齐单拍读/写 | `OKAY` | 正常执行；零 WSTRB 写也不产生副作用 |
| 未映射地址 / 超出 RAM 范围 | `DECERR` | 不执行；后续合法事务可继续 |
| 未授权地址 / MMIO 默认关闭 / 非白名单寄存器 / 错误宽度或方向 | `DECERR` | 不执行；SV backend 本地拒绝；QEMU 侧也独立拒绝 |
| 回访 QEMU proxy 窗口（任意部分重叠/递归） | `DECERR` | 不执行；禁止 QEMU→SV→RTL→SV→QEMU proxy 递归 |
| GIC / secure RAM / PCIe 区域 | `DECERR` | 不执行；不因 SV 侧遗漏而到达设备 |
| 地址加法 64-bit 溢出 | `DECERR` | 本地拒绝 |
| 非对齐访问 / 非法 AxSIZE（非 1/2/4/8B） | `DECERR` | 写仍吸收 W 拍后回 B；读按一拍返回错误 |
| 4 KiB 边界 / 保留 burst（11）/ **非法单拍 WRAP（AxLEN=0, AxBURST=10）** | `SLVERR` | 单拍合法仅 FIXED(00)/INCR(01)；非法单拍 WRAP/reserved 读写均 SLVERR、无 backend/无副作用 |
| 不支持的 Burst（AxLEN>0，任意 AxBURST） | `SLVERR` | 写吸收全部 W 拍后仅一个 B；读按 AxLEN+1 拍返回错误及最终 RLAST；不执行 |
| 稀疏/部分/越位 WSTRB | `SLVERR` | 不 RMW、不提交 backend；零掩码除外（OKAY 无副作用） |
| WLAST 不一致 / 协议错误 | `SLVERR` | 有界吸收/结束并增加 `protocol_error_count`；后续合法事务可继续（master 残余拍需按 AXI 规则清理） |
| 设备执行失败（QEMU 非 DECODE MemTxResult / backend SLVERR） | `SLVERR` | 不重试；会话保持健康 |
| 传输/会话故障（DPI fault、错序/畸形响应、超时/abort、backend fault） | 独立 `fault` / `rsp_fault` | sticky fault；不发正常 B/R；停止发布新请求；复位/新会话恢复 |

AXI 响应编码：`OKAY=0`、`SLVERR=2`、`DECERR=3`；`EXOKAY=1` 首版不支持，收到时归一化 `SLVERR`/协议错误。QEMU 侧 `address_space_rw()` 的 `MEMTX_DECODE_ERROR` 映射 DECERR，其他非 OKAY 映射 SLVERR。

## 2. 地址窗口与权限（首版）

- 配置权威：`platform/address-map.json` → 生成 `shared/hdvsoc_address_map.h`、`sim/sv/hdvsoc_address_map.svh`、guest C、DTSI、`docs/address-map.md`；Python `scripts/hdvsoc_platform.py`、C/SV helper、QEMU `axi-proxy` 使用同一策略定义。
- **guest RAM**：固定 `0x40000000..0x4fffffff`（256 MiB，匹配 `-m 256`）；PCIe MMIO `0x10000000..0x3efeffff`、PIO/ECAM、GIC、secure RAM 均不在反向白名单；错误 RAM 基址/大小/PCIe 重叠配置在生成器/守卫/启动前拒绝。
- **MMIO**：默认关闭；显式 opt-in 只允许 PL011 UARTIBRD `0x09000024`，size=4，读写，full-width WSTRB；其他 PL011 寄存器、错误宽度、部分写均 DECERR/SLVERR；无拆分/RMW/合并/超时重试。
- **proxy 递归保护**：SV backend/policy 在发布前拒绝任意与 `0x0e000000..0x0e00ffff` 重叠的地址；QEMU `reverse_tick` 同样在 `address_space_rw` 前按生成策略拒绝；`axi_proxy_xfer` 保留 reverse 模式下非 vCPU 线程访问拒绝，形成双侧边界。
- **32-bit 地址模式**：高位非零明确 DECERR，不截断；**64-bit**：检查 `addr+size-1` 溢出和 4 GiB 上下边界。

## 3. Reset / Abort / 恢复

- BFM 复位清空输入缓存、活跃事务、VALID/READY、fault/counters；不保留旧响应。
- `qemu_axi_master` 复位语义（S2-R1-01/S2-R2/S2-R3）：B/R 握手同 posedge 直接捕获实际响应，第一下降沿复位也按 completed 返回真实 `rdata/resp`；已启动但未完成响应的事务 abort 返回 `SLVERR` 并置 sticky `session_fault`，把实际发出的旧 AXI ID 加入对应方向跨复位保留的 stale ID bitmap（`master_id` sideband 不变），直到该旧 R/B 响应被观测丢弃才释放；后续 AXI 请求在对应方向空闲 ID 中优先 `master_id` 低位并线性探测避开所有 pending stale ID（跨/同 `master_id` 均不会碰撞；连续 abort 累积多个 stale ID）；旧响应在空闲或新事务等待期间被裁剪/丢弃；若该方向全部 ID 耗尽则本地 `SLVERR` 且不发出 AXI 请求（安全阻止复用），stale 响应排空后 ID 可回绕复用。
- `qemu_axi_backend` 复位时若有已提交 reverse seq 则调用 `abort(seq)`，防止迟到响应进入复位后事务；DPI 会话进入 sticky fault 时需新建 shm/重新 attach（ABI v3 规则）。
- 传输错误不得继续 `try_submit`；`qemu_axi_backend` 将 DPI 负返回映射为 `rsp_fault`，`qemu_axi_slave` 置 `fault` sticky 并阻塞全部通道直到复位。
- 普通 AXI 错误（DECERR/SLVERR）不置 fault，`test_reverse_async` 与 `axi_backend_qemu_tb` 均验证错误后合法事务恢复。

## 4. Python/C/SV/QEMU 一致性验证

- `make platform-check`（10 tests）：配置/生成物/QEMU 布局/拒绝 RAM 错误/MMIO 白名单 mutation；Python/C/SV 动态向量一致。
- `make policy-consistency`：72 个 RAM 向量 + 15 个 MMIO 向量，Python=`validate_reverse_access`/`validate_axi_reverse_access`、生成 C、Verilator 执行生成 SV、期望值逐项一致。
- `make axi-backend-test`：真实 QEMU 验证 RAM/边界/proxy/GIC/PCIe 拒绝、MMIO 关闭、SV opt-in+QEMU off 仍被 QEMU 拒绝、QEMU+SV opt-in 成功读写 UARTIBRD；mock peer 验证 wrong-seq 与 timeout/abort fault。
- `make axi-slave-test` / `make axi-random-test`：WSTRB/对齐/宽度/burst/WLAST/4K/地址错误、恢复与独立字节模型核对。
