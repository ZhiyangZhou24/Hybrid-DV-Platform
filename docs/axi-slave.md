# 通用 QEMU AXI Slave BFM（AXI-05）

实现：`sim/sv/qemu_axi_slave.sv`。测试：`sim/tests/axi_slave_tb.sv`、`sim/tests/axi_random_tb.sv`、`sim/tests/axi_bidir_tb.sv`。

## 1. 端口与职责

`qemu_axi_slave` 是 RTL DUT 的 AXI4 Master 所看到的 **S_AXI 从端**。它只负责 AXI 五通道协议、单拍子集校验、数据 lane 转换、读写仲裁和状态机；不直接依赖 QEMU MemoryRegion/共享内存，所有实际内存/设备访问通过扁平 backend transport（`be_req_*`/`be_rsp_*`）完成。

- 参数：`ADDR_WIDTH=64`（支持 32/64，默认 64 系统物理地址）、`DATA_WIDTH=64`（仅 64）、`ID_WIDTH=1..8`（默认 4）；非法参数 `$fatal`。
- 输入侧：完整 AW/W/B/AR/R 通道 + QEMU sideband `awmaster_id/awattr/armaster_id/arattr`（仅保留/调试，不参与权限假设）。
- backend 请求：`be_req_valid/ready/write/addr[63:0]/size(bytes)/wdata[63:0]/wstrb[7:0]`（右对齐数据、低 `size` 位宽度掩码；写仅 full-width；零 WSTRB 不提交）。响应：`be_rsp_valid/ready/rdata[63:0]/resp[1:0]/fault`。

## 2. 状态机与仲裁

状态：`S_IDLE, S_WR_SUBMIT, S_WR_RSP, S_B, S_RD_SUBMIT, S_RD_RSP, S_R, S_R_BURST, S_WR_DRAIN, S_FAULT`。

```text
IDLE --[AW+W buffered, arb write]--> WR_SUBMIT --> WR_RSP --> B --> IDLE
     --[AR buffered, arb read]-----> RD_SUBMIT --> RD_RSP --> R --> IDLE
     --[unsupported write burst]----> WR_DRAIN (collect all W beats) --> B(SLVERR) --> IDLE
     --[unsupported read burst]-----> R_BURST (len+1 beats, RLAST last) --> IDLE
     --[backend fault]--------------> FAULT (sticky until reset)
```

- **独立缓存**：`awready` 仅在无活跃写且 AW 缓存空时高；`wready` 独立，支持 AW 先到、W 先到、同拍到达；`arready` 独立，允许写执行时缓存一笔 AR、读执行时缓存 AW/W（但每方向最多一笔在途）。
- **唯一 reverse/backend 所有者**：`S_IDLE` 在 buffered write（AW+W 均到齐）和 AR 之间轮询仲裁（`prefer_read_q` 每次 dispatch 后翻转）；只有完整缓存的写才可提交；读与写共享单 backend 槽，绝不并行发布。
- **请求只提交一次**：`be_req_valid` 握手后拉低；等待 backend 响应期间不重复发布、不重发写数据。
- **ID 保留**：`bid=awid`、`rid=arid`；B/R 在背压下保持稳定（payload/valid 直到 ready）。
- **Backpressure**：BVALID/BID/BRESP 稳定直到 BREADY；RVALID/RDATA/RRESP/RID/RLAST 稳定直到 RREADY。
- **复位**：`aresetn=0` 清空缓存/活跃事务/VALID/READY/fault/counters；后端也复位/丢弃在途（QEMU backend 复位时 abort 已提交 seq，防止迟到响应污染）；复位后从 IDLE 恢复。
- **Fault**：backend `be_rsp_fault=1` 使 `fault` sticky、清 VALID、ready 全低、停止新事务；只有正常总线错误（OKAY/SLVERR/DECERR）允许后续事务继续。FAULT 需复位恢复（QEMU 会话 sticky fault 还需新建 shm/重新 attach）。

## 3. 事务规则

- **支持单拍子集**：`AxLEN=0`，`AxSIZE=0/1/2/3`（1/2/4/8 字节），地址对齐；单拍 `AxBURST` 仅 FIXED(`00`)/INCR(`01`) 合法；**单拍 WRAP(`10`) 非法**（AXI4 WRAP 至少 2 拍），与 reserved(`11`) 一样读/写均返回 `SLVERR`、不提交 backend、无存储/MMIO 副作用。所有 `AxLEN>0` 事务均为不支持 burst（写吸收全部 W 拍后单 B SLVERR；读按 AxLEN+1 拍返回 SLVERR 及最终 RLAST，无 backend/副作用）。64-bit 加法溢出、非对齐、非法宽度 → DECERR；4 KiB 边界/不支持传输 → SLVERR（见 [axi-error-policy.md](axi-error-policy.md)）。
- **Narrow 写**：将 `WDATA >> 8*(addr&7)` 取右对齐 `size` 字节送 backend；`wstrb` 必须是 `0` 或与地址/宽度匹配的 full-lane mask。非零合法 full mask 才提交；**零掩码**返回 B OKAY 且不发布请求/无副作用；**稀疏或越位掩码**返回 B SLVERR 且不发布请求、不做 RMW。
- **Narrow 读**：backend 返回右对齐 `size` 字节；slave 将其左移 `8*(addr&7)` 放入 AXI R 数据对应 lane；其他 lane 为 0。
- **不支持写 Burst（AxLEN>0）**：不执行任何副作用；吸收全部 W beat（缓存首拍 + `S_WR_DRAIN` 后续拍），返回**恰好一个** B `SLVERR`；提前 WLAST/缺失 WLAST 记录 `protocol_error_count` 并在有界拍数内结束，避免 master 永久阻塞。
- **不支持读 Burst（AxLEN>0）**：不提交 backend；按 `AxLEN+1` 拍返回 `RRESP=SLVERR`、`RDATA=0`、`RID=arid`，仅最后一拍 `RLAST=1`，支持 RREADY 背压。
- **WLAST 不一致**：单拍写 `wlast!=1` 返回 B `SLVERR` 并增加 `protocol_error_count`；burst drain 在 WLAST 早到或缺失时同样返回 B `SLVERR`，遵循“吸收到 WLAST 或预期拍数先到者”的有界恢复策略；后续合法事务可继续（残余协议违例由 master 复位/清空其发送端处理）。
- **计数输出**：`write_done_count`、`read_done_count`、`backend_req_count`、`protocol_error_count`、`fault` 供 TB/scoreboard 断言无丢失/无重复。

## 4. 时序示例（AW before W）

```text
cycle:      0    1    2    3    4    5    6    7
awvalid:   __/‾‾‾‾‾‾‾‾\_______________________
awready:   __/‾‾\_____________________________
wvalid:    ________/‾‾‾‾‾‾‾‾\_________________
wready:    ________/‾‾\_______________________
be_req_*:  ____________/‾‾\____________________  (one handshake)
be_rsp_*:  ________________/‾‾\________________
bvalid:    ____________________/‾‾‾‾‾‾\________
bready:    ________________________/‾‾\________
```

W before AW 同理，仅缓冲写入顺序不同；B 只在 AW 与 W 都已握手后才产生。

## 5. 接入与测试

用户 RTL 的原生 AXI4 Master 接 `qemu_axi_slave` 的 S_AXI pins；backend 连接 `axi_qemu_backend`（生产/真实 QEMU）或 `axi_mock_backend`（纯 SV 协议单测）。示例见 `sim/tests/axi_bidir_dut.sv` / `axi_bidir_tb.sv`。运行：

```bash
make axi-slave-test      # AW/W order, backpressure, narrow, WSTRB, burst/WLAST, reset/fault
make axi-backend-test    # mock/QEMU backend + policy + timeout/fault
make axi-bidir-test      # 五通道真实双向闭环（真实 QEMU）
make axi-random-test     # 可复现随机 seed + 字节级参考模型
```
