# AXI-14 多笔在途与 ID 归属管理（R3 修复版）

日期：2026-12-26
实现：`sim/sv/axi_multi_outstanding_manager.sv`
测试：`sim/tests/axi14_multi_outstanding_tb.sv`（`make axi14-multi-outstanding-test`，224 checks）

## 1. 语义（R1 修复 INC-02/INC-08；R2 修复 R2-01；R3 修复 R3-04）

- 每槽保存 `seq/AXI ID/requester_id/port_id/write 通道/addr/size/attr/order`。
- 响应输入新增 `rsp_write`（1=B/写通道，0=R/读通道）；匹配规则为同 ID **且同
  通道**的最小 order 槽：同 ID/同通道严格 FIFO，跨 ID 及同 ID 读/写通道可独立
  乱序完成，不会再因读/写共用有序响应域而错配。
- 队列耗尽 `full`/`req_ready=0`；`out_valid && !out_ready` 反压 `rsp_ready`；
  孤儿响应计入 `stale_drop_count` 且无完成输出。
- **restart 同拍禁止握手**：`req_ready/rsp_ready` 由 `!restart` 屏蔽；空闲/非空闲
  下 restart=req_valid/rsp_valid 同拍均不分配槽、不消费响应、不产生假握手。
- restart 清空挂起输出（取消契约：旧 completion 不交付），generation 自增，所有
  未完成槽转为 stale tombstone；`protocol_fault` 在显式 restart 时清除。
- **旧 ID 复用保护**：存在同 ID+通道 stale tombstone 时，该 ID+通道的 `req_ready=0`
  （不同 ID 或相反通道/读通道可继续）；其他 ID 正常受理。响应先消费 tombstone
  并丢弃（`stale_drop_count++`），才允许后续同 ID/通道完成。
- **下游清空确认**：若旧响应永不到达，下游/测试可拉高 `stale_drain_ack` 脉冲，
  释放全部 stale tombstone 并累加 `stale_flush_count`；随后同 ID+通道可复用。
- **非 LAST 协议故障（普通槽）**：`rsp_last=0` 时递增 `protocol_error_count`、置
  sticky `protocol_fault`，丢弃该响应且不释放槽/不输出完成；故障期间后续同 ID
  响应也被忽略（不能错配给下一笔请求）；`req_ready=0`，需 reset 或 restart（随后
  用 stale tombstone/`stale_drain_ack` 清空）恢复。
- **R2-01 stale 非 LAST 隔离**：
  - 匹配 stale tombstone 的响应**先检查 `rsp_last`**；`rsp_last=0` 时不释放
    tombstone、不输出/不增加 `stale_drop_count`，递增 `protocol_error_count` 并
    置 stale 侧 sticky protocol fault（`protocol_fault` 输出为 1），保持该旧槽
    及同 ID+通道复用阻塞；后续旧尾拍 `rsp_last=1` 只会消费对应 oldest stale
    tombstone 并丢弃，不可能匹配到新的同 ID 请求。
  - `stale_drain_ack`（下游确认旧响应流已排空/不再到达）在清空全部 stale
    tombstone 的同时清除 stale 协议故障；若故障来自普通 live 槽，仍需 reset/restart
    清除。显式 restart/reset 也清除两侧故障。`stale_drain_ack` 与响应握手互斥
    （`rsp_ready=0`），避免同拍清空与匹配冲突。
  - 同 ID 多个旧槽按 order 依次消费/保留；在全部 stale tombstone 清空前，新的
    同 ID+通道请求始终不被接受，旧数据不会完成新请求。
- **R3-04 stale 故障期间保留无关 live 完成**：
  - stale 故障（`stale_protocol_fault_q`）只隔离旧响应流并阻塞新请求
    （`req_ready=0`，由 tombstone 保持同 ID+通道阻塞）；**不再屏蔽无关的已有
    live 槽 completion**。由于同 ID+同通道的新请求在 stale tombstone 清空前无法
    被接受，已存在的 live 槽只可能属于不同 ID 或相反通道，允许其 `rsp_last=1`
    正常完成输出并按 `completed_count` 退休/释放槽，不会丢响应或永久占槽。
  - 若 stale 故障期间 live 槽收到 `rsp_last=0`，则按 live 协议故障处理：递增
    `protocol_error_count`、置 `protocol_fault` 并进入 live 全流隔离（需
    reset/restart），不会静默丢弃后仅靠 drain ack 恢复。
  - `stale_drain_ack` 清 stale tombstone+fault 后 live 槽/新同 ID 请求均可继续
    正常完成；测试覆盖 A（stale）与 B（live）交错、B 恰好完成一次、槽位回收、
    旧 A 尾拍只清 tombstone、drain ack 后同 ID 复用。

## 2. 验证

`make axi14-multi-outstanding-test`（224 checks）覆盖：满队列/第 5 笔背压、跨 ID
乱序 + 同 ID/同通道 FIFO、同 ID 读/写通道独立完成、restart 同拍 req/rsp 不握手、
tombstone 期间同 ID/通道复用被阻塞而其他 ID/相反通道可受理、迟到响应消费
tombstone、旧响应永不到达时 `stale_drain_ack` 释放并恢复复用、restart 取消挂起
输出、普通非 LAST 故障流隔离且连续同 ID 响应不得错配、R2-01 逐拍 stale
LAST=0→B 阻塞→旧 LAST=1 不得完成 B/同 ID 两旧槽按序排空/drain 恢复、**R3-04
A(stale)+B(live) 交错：B 在 stale 故障期间恰好完成一次、A 尾拍仅清 tombstone、
槽位回收、drain 后同 ID 复用**、孤儿响应、输出背压不丢完成。
