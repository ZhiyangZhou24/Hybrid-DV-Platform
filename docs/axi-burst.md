# AXI-13 突发传输（RAM INCR，R1 修复版）

日期：2026-12-26
实现：`sim/sv/qemu_axi_slave.sv`（`ENABLE_BURST` 默认 0，`MAX_BURST_BEATS=256`）
测试：`sim/tests/axi_burst_tb.sv`（`make axi13-burst-test`）

## 1. 范围与兼容

- `ENABLE_BURST=0`（默认）保持 Sprint 2 单拍契约；`ENABLE_BURST=1` 支持
  guest RAM 内 INCR 多拍读写（首/末拍策略检查），MMIO 多拍 burst 明确拒绝，
  FIXED/WRAP 多拍拒绝（SLVERR、无 backend 副作用）。
- 写突发先接收 AW+全部 W 到内部 payload 缓存（最多 256 拍），全量校验后执行：
  size 1/2/4/8、对齐、无 64-bit 溢出、不跨 4 KiB（结束于 4 KiB 边界合法）、
  WLAST 仅末拍、每拍 WSTRB 为 0 或 legal full lane mask。
- 逐拍提交单拍 backend；零 WSTRB 跳过 backend；首个非 OKAY 后停止后续 backend
  请求（前序已提交拍保留）；R 突发逐拍 lane 返回、RLAST 仅最后；错误拍后剩余
  错误拍数据 0、RLAST 正确；backend fault 进入 sticky fault。

## 2. Payload 缓存生命周期与观测（INC-10）

新增输出：
- `burst_payload_alloc_count`：合法写突发进入缓存时 +1；
- `burst_payload_release_count`：仅在 **B 握手完成** 时释放缓存并 +1；
- `burst_payload_abort_count`：传输 fault 丢弃活跃缓存时 +1；
- `burst_payload_active`：缓存占用期间为 1（B 背压期间保持 1，release 计数不增长）。

复位清空全部计数/active；AXI 完成事件用 `write_done_count`/`read_done_count`
单独计数。BVALID 被拉高不提前释放；B 长背压时 active=1/release 不变；transport
fault 走 abort 计数并清 active。

## 3. 验证

`make axi13-burst-test` 覆盖：全宽/窄 INCR、零 strobe、稀疏 WSTRB、WLAST
提前/缺失、4 KiB 跨界拒绝、FIXED/WRAP、MMIO burst 拒绝、中途错误、**B 长背压
下缓存/计数保持**、**256 拍恰好结束于 4 KiB**、**末拍 backend 错误**（前 3 拍
保留、末拍失败、payload release 于 B 握手）、**transport fault abort 计数 +
reset 清状态/恢复**、错误后恢复与单拍兼容。
