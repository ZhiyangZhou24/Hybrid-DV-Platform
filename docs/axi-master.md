# 通用 QEMU AXI Master BFM（AXI-03 / AXI-04）

实现：`sim/sv/qemu_axi_master.sv`，包含可复用的 `axi_master_bfm` 与桥接适配器 `qemu_axi_master`。测试：`sim/tests/axi2_master_tb.sv`、`sim/tests/axi_master_bridge_tb.sv`、`sim/tests/axi_master_peer.c`。

## 1. 职责分离

1. **Bridge transport**（`qemu_axi_master` 内 Q_IDLE/Q_SUBMIT/Q_WAIT_RSP）：调用 `dpi_bridge_poll_txn()` 获取 QEMU 正向 `BridgeTxn`，完成 debug/finish 页拦截与地址转换，完成后调用 `dpi_bridge_rsp_txn()` 回传响应。
2. **AXI pin driver**（`axi_master_bfm`）：独立完成 AW/W 与 AR 通道、背压、响应捕获、ID/RLAST 检查、32/64-bit 地址宽度检查；不依赖具体 DUT/寄存器地址。
3. **Channel transport**（`req_*`/`rsp_*` 握手）：将逻辑请求（字节宽度、右对齐数据、lane WSTRB）与 AXI 引脚解耦，供 UVM 或非 UVM 顶层集成。

## 2. 请求/响应转换

| `BridgeTxn` / 通用请求 | AXI 信号 |
|---|---|
| `addr` | `awaddr/araddr`；`ADDR_WIDTH=32/64` 显式检查，溢出/超宽 DECERR |
| `size`（字节 1/2/4/8） | `awsize/arsize = $clog2(size)`；其他宽度拒绝 SLVERR |
| `len=1`（ABI v3 单拍） | `awlen/arlen = 0`；`len != 0` 拒绝 SLVERR |
| `wdata`/`req_wdata`（右对齐） | 左移 `8*(addr&7)` 放入 AXI byte lanes |
| `wstrb` | 校验不越出 `lane_mask = ((1<<size)-1)<<(addr&7)`，原样驱动；桥接提供 lane 已移位值 |
| `attr` | `vcore_mmio::attr_to_prot(attr)` → `awprot/arprot`；`master_id/attr` 保留 QEMU sideband |
| `id=master_id[ID_WIDTH-1:0]` | `awid/arid`；正常优先使用 `master_id` 低位；若该方向存在未排空旧 ID（stale set），线性探测分配下一个空闲 ID；`awmaster_id/armaster_id` sideband 不变；全部 ID busy 时本地 SLVERR 不驱动 AXI；响应要求 `bid/rid` 与当前 ID 匹配、`rlast=1` |
| 读回数据 | R 数据按 `addr&7` 右对齐提取并掩码到 `size` 字节 |

## 3. 状态机

`axi_master_bfm`：`M_IDLE → (write 合法) M_WR_AW_W → M_WR_B → M_RSP`；读 `M_IDLE → M_RD_AR → M_RD_R → M_RSP`。本地拒绝直接进入 `M_RSP`（不驱动 AXI VALID，不产生握手）。

- AW 与 W 独立推进，同拍或任意顺序；`awvalid/wvalid/arvalid` 只在握手后撤销，VALID 期间 payload 保持稳定（TB 有 stall 稳定性检查）。
- `bready/rready` 在对应等待状态拉高；B/R 响应反压时等待。
- BID 不匹配、RID 不匹配、`rlast != 1`、EXOKAY/保留响应 → 拉高 `protocol_error`，返回 `SLVERR`。
- 复位（`aresetn=0`）清空本地状态/VALID/READY；若 Bridge 请求已出队，由 wrapper 的显式终止路径向该 seq 发布唯一终结响应（见 §4.1）。wrapper 在 B/R 握手同一 posedge 直接捕获真实响应，因此 R/B 握手后的**第一个下降沿**复位也按 completed 返回实际响应的 `rdata/resp`（不会降级为 abort/SLVERR）。迟到的旧 B/R 在空闲或新事务等待响应期间由 core/wrapper 按方向 stale ID 集合丢弃（`AXI_MASTER_STALE_DROP`，不匹配新 seq、不产生 BridgeRsp）。
- 不自动重发任何请求；调用者必须遵守一次请求最多一次提交。

### 4.1 Bridge Wrapper 复位、取消、完成与 Session Fault 语义（S2-R1-01）

`qemu_axi_master` 在 `Q_IDLE` 从 AXI v3 正向环取出 `BridgeTxn` 后，保存 `cur_seq` 并置 `bridge_inflight`；在复位断言时按 AXI 提交阶段给出唯一终结 BridgeRsp，**不静默丢弃上游等待者、不依赖上游超时、不自动重放**：

| 复位时阶段 | 终结响应 | 语义 / 副作用 |
|---|---|---|
| 请求已出队，但尚无任何 AW/W/AR 握手（`bridge_inflight=1, axi_started=0`） | `DECERR (3)` | **取消**（cancel）；无 AXI 副作用；不置 session fault；`reset_cancel_count++` |
| 仅 AW 或仅 W 握手后复位 | `SLVERR (2)` | **中止**；写副作用不确定/不完整；禁止重放；置 sticky `session_fault`；`reset_session_fault_count++` |
| AW/W 均握手、等待 B 时复位 | `SLVERR (2)` | 同上；不产生重复写/重复 B；置 `session_fault` |
| AR 握手、等待 R 时复位 | `SLVERR (2)` | 同上；不产生重复 AR/R；置 `session_fault` |
| AXI B/R 响应已捕获（含握手同拍直接捕获，以及 `Q_REPLY` 窗口），Bridge 回复尚未发送 | 捕获的实际响应（含 `rdata/resp`） | **完成**（complete）；不重复发送；`reset_complete_count++`；不置 fault；R/B 握手后第一个下降沿复位也保持真实响应（读数据正确） |
| 复位后到达的旧 AXI 响应（ID 属于该方向 stale set） | 不发送 BridgeRsp | 空闲时由 core 以 BREADY/RREADY 丢弃；新事务等待 B/R 期间由 core 丢弃并继续等待（不误完成新 seq），`stale_response_count++`；wrapper 在握手时置 `QEMU_AXI_MASTER_STALE_RETIRE` 并从 stale set 移除该 ID；日志 `AXI_MASTER_STALE_DROP ... active` |
| 复位后新会话合法请求（相同或不同 `master_id`） | 正常处理并回复 | `session_fault` 在新 Bridge 事务被接受时清除；可继续正常收发；旧请求不会重放；分配 ID 避开该方向所有 pending stale ID；旧响应不会污染新 seq |
| 该方向所有 AXI ID 均处于 pending stale set（ID 耗尽） | `SLVERR (2)` 本地拒绝 | **安全阻止复用**：不驱动 AW/W/AR、不产生 AXI 握手、不增加 stale bit；`error_count++`，日志 `QEMU_AXI_MASTER_ID_EXHAUSTED`；后续 stale 响应排空后可恢复分配（ID 回绕/复用） |

- **S2-R3-01 stale ID 集合隔离与分配器**：wrapper 维护跨复位保留的按方向 bitmap `stale_read_ids_q[2^ID_WIDTH-1:0]` / `stale_write_ids_q[...]`（初始化 0）。复位 abort 一个已启动但未完成响应的 AXI 事务时，将实际发出的 `cur_axi_id_q` 对应方向 bit 置 1（`QEMU_AXI_MASTER_STALE_ADD R/W id=...`），保留该 ID 直到对应旧 R/B 响应被 core 丢弃并被 wrapper 观测到（`QEMU_AXI_MASTER_STALE_RETIRE`）才清 bit。下一次 AXI 请求在**该方向**选择 ID：优先 `master_id[ID_WIDTH-1:0]`，若其 bit 为 1 则按 `(base + k) mod 2^ID_WIDTH` 线性探测第一个空闲 ID（`ID_WIDTH=1..8` 均支持）；因此旧 master_id=5（旧 ID=5）未排空时，新 master_id=4 使用 ID=4，不会发生 XOR 碰撞；同 master_id 连续请求探测到 6/7 等。`stale_read_ids`/`stale_write_ids` 传入 BFM：`M_RD_R`/`M_WR_B` 中若响应的 `rid/bid` 位于对应方向 stale set，则丢弃该响应并继续等待当前 `cur_id`，不置 `protocol_error`、不完成当前 seq；`M_IDLE` 排空同样计数。连续 abort 会累积多个 stale bit（不再只有单个 guard）；若该方向所有 ID 都 busy，本地返回 SLVERR 且不发出任何 AXI 事务，安全阻止复用；stale 响应排空后 bit 释放，ID 可复用（含 ID 位宽回绕）。`master_id` sideband 原样传递，不改变 ABI v3 布局。
- 端口观测：`bridge_inflight`、`reply_pending`、`session_fault`、`stale_response_count`、`reset_cancel_count`、`reset_session_fault_count`、`reset_complete_count`。
- 复位期间重复时钟只发送一次终结响应（`bridge_inflight` 首次复位即清）；日志标记 `QEMU_AXI_MASTER_RESET_CANCEL`、`QEMU_AXI_MASTER_SESSION_FAULT`、`QEMU_AXI_MASTER_RESET_COMPLETE`、`QEMU_AXI_MASTER_STALE_ADD`、`QEMU_AXI_MASTER_STALE_RETIRE`、`QEMU_AXI_MASTER_ID_EXHAUSTED`、`AXI_MASTER_STALE_DROP`。
- 完整 Bridge 层 **17 场景**测试 `sim/run_axi_master_reset_verilator.sh`（`make axi-master-test` 包含）：1 cancel、2 仅 AW、3 仅 W、4 AW/W 等 B、5 AR 等 R、6 Q_REPLY 完成未回传、7 迟到响应 idle 丢弃、8 新会话恢复；9 R 握手后第一个下降沿复位返回真实 OKAY+数据、10 B 握手后第一个下降沿复位返回真实 OKAY、11 同 `master_id` 连续两读（旧 R 在新读等待时迟到）、12 同 `master_id` 连续两写（旧 B 在新写等待时迟到）；13 跨 master_id 两读（旧 5/stale，新 4 用 ID4，旧 R 重叠）、14 跨 master_id 两写（旧 5/stale，新 4 用 ID4，旧 B 重叠）、15 连续两次读 abort 累积 stale ID 5/6 后新读探测 ID7 并排空两旧 R、16/17 `ID_WIDTH=1` 读/写连续 abort 耗尽全部 ID 后本地 SLVERR 不发出 AXI，排空旧 R/B 后回绕复用 ID 并恢复；C peer 逐笔核对 seq/resp/rdata、`elapsed_ms` 且检查无重复/额外响应。

## 4. 地址模式与 Debug/finish 优先级

`qemu_axi_master` 参数：

- 默认 `ADDR_MODE_SYSTEM_PHYSICAL=0`, `ADD_BASE_TO_BFM=0`：桥请求 `addr` 按**代理窗口偏移**直接发给 M_AXI（既有 `proxy_offset` 模式）。
- `ADD_BASE_TO_BFM=1`, `ADDR_BASE=...`：在偏移上叠加基址，使用 65-bit 加法检查溢出；32-bit 模式高位非零返回 `DECERR`。
- `ADDR_MODE_SYSTEM_PHYSICAL=1`：输入已是系统物理地址，不额外加基址；禁止同时 `ADD_BASE_TO_BFM=1`（elaboration `$fatal`）。
- Debug/finish 页（`DEBUG_BASE=0xF000`，长度 `0x100`）在地址转换/普通 DUT 请求之前由 `qemu_axi_master` 使用 `vcore_mmio::debug_access()` 截获并回复，不进入 DUT；finish 写先回应该笔 BridgeRsp，再输出 `VCORE_FINISH` 并置 `finished`。`-` 不自动重发副作用 MMIO。

## 5. 错误与边界

- 32-bit 高位非零/地址溢出：`DECERR`，不驱动 AXI。
- 非法 size、`len!=0`、WSTRB 越出合法 lane 范围：`SLVERR`，不驱动 AXI。
- 对齐/地址检查不通过：`DECERR`。
- AXI SLVERR/DECERR 透传；EXOKAY/保留/ID/RLAST 错误归一化 `SLVERR` 并计数。
- 复位在途：清状态；B/R 握手当拍响应直接捕获，第一下降沿复位 completes 实际响应；ABORT 事务通过按方向 stale ID 集合和空闲 ID 分配器隔离旧响应，连续 abort/ID 回绕/耗尽均安全处理，新会话恢复不重放/不串旧响应。

## 6. 测试与 UVM 集成

```bash
make axi-master-test
# 单独运行：sim/run_axi_master_verilator.sh、sim/run_axi_master_bridge_verilator.sh
```

覆盖：single 8B、1/2/4/8 narrow 所有 lane、AWREADY/WREADY/BVALID/ARREADY/RVALID 延迟、SLVERR/DECERR、BID/RLAST mismatch、32-bit 高地址拒绝、64-bit 4GiB 上下边界与溢出、reset in-flight、桥接 offset/base 两种地址模式、debug/finish 截获、BridgeRsp 回传与重复/无握手检查；Bridge reset 17 场景覆盖 Q_REPLY、R/B 第一下降沿 reset、同/跨 `master_id` 迟到响应重叠、连续 abort stale ID 集合、`ID_WIDTH=1` 耗尽阻止复用与排空后回绕恢复。

UVM 集成：旧 `axi_master_driver`/`axi_master_agent` 保持默认 32-bit `axi_if` config_db 路径；`axi_item.addr` 为 64-bit，driver 对高 32 位非零明确拒绝。新的通用 BFM 为参数化非 UVM 模块，可直接在 UVM 顶层实例化并复用同一协议实现；本机无 VCS/UVM，VCS 编译/旧 UVM 22 项标记 BLOCKED。
