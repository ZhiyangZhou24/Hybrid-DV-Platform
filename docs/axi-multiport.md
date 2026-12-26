# AXI-17 多端口路由与公平仲裁（R2 修复版）

日期：2026-12-26
实现：`sim/sv/axi_multi_port_router.sv`
测试：`sim/tests/axi17_multi_port_tb.sv`（`make axi17-multi-port-test`，117 checks；PW=1 窄端口号；窗口内存模型 64KiB）

## 1. 源端占用与响应归属（INC-03）

- 默认 2 端口、2 目标窗口；初始化拒绝零 size、窗口上界溢出 64 位地址空间
  （`base+size > 2^64` 使用 65 位计算）以及重叠窗口，且校验
  `(1 << PORT_WIDTH) >= NUM_PORTS`（不可编码组合 `$fatal`）。
- 每源端口 `p_busy` 从请求被接受起保持到该笔 response 握手完成；同一源不能
  同时占用两个目标，也不能在旧响应未交付时把后续同 ID 请求越过先发请求。
- 目标响应按目标活跃槽 `(owner_port, AXI ID, requester_id)` 返回原端口；同拍
  上述不同端口/目标响应各自写入独立端口缓冲，不覆盖。
- **R2-02 地址边界**：`target_of()` 全程使用 65 位 `{1'b0,addr}` +
  `{61'd0,size}` 计算排他末端；`addr=0xffffffffffffffff,size=1` 与对齐的
  `0xfffffffffffffff8,size=8` 不会回绕命中目标 0；窗口排他末端 `base+size`
  使用 65 位并与 `base`/窗口上界比较。仅当请求区间完整落在 `[BASE, BASE+SIZE]`
  内时路由；未命中本地 DECERR、所有 `t_req_valid=0`、计数正确。合法窗口最后
  一拍 `BASE+SIZE-8,size=8` 正常路由。
- 未映射请求本地 DECERR；**同拍多笔未映射聚合** `unmapped_count` 累加（INC-09），
  不发往任何目标。

## 2. 背压稳定与公平仲裁（INC-04）

- 目标仲裁选中后先锁存 `t_req_valid_q` 与 payload（write/addr/size/wdata/
  wstrb/grant_port）到目标请求寄存器，直到 `t_req_ready` 握手才释放/推进 RR；
  背压期间即使其他端口到达，VALID 与全部字段保持稳定。
- 每目标 RR 指针在握手后推进到 `(owner+1)%NUM_PORTS`；持续竞争下最大同端口
  连续 grant run ≤1。
- 目标响应入端口缓冲后即释放目标（`t_busy=0`），慢端口响应未消费不阻塞其他
  端口访问其他目标或同一已释放目标。

## 3. 验证

`make axi17-multi-port-test`（117 checks）覆盖：双目标路由读写、同 ID 跨端口
并发响应归属、未映射 DECERR、**R2-02 顶部溢出两向量/窗口排他末端/跨边界
DECERR（目标 valid=0、计数准确）/合法窗口最后一拍写读**、同源双目标阻塞/
不覆盖、双目标同拍/乱序返回、目标背压期间 VALID/payload 全字段稳定（后到
竞争请求不改变 grant）、双端口同拍未映射计数+2、窄端口号编码、16 次持续竞争
RR max run≤1、慢端口/慢目标隔离、恢复与计数。
