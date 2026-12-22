# axi-proxy 多 producer 并发改造 —— 单元测试用例（先定义，再实现）

日期：2026-12-18
目标：支持 QEMU 侧多个线程（SMP vCPU、外部 DMA/设备线程）并发访问 `axi-proxy`
MMIO 窗口，同时保持与 SV `dpi_bridge` 的 ABI v2 兼容（单 QEMU 进程内不改共享内存布局）。

## 设计约束（本阶段）

- 共享内存 ABI 仍为 v2：`req_q`/`rsp_q` 保持 SPSC，由 QEMU 侧用互斥锁串行化 producer；
- QEMU 侧引入有界 in-flight credit（≤ `min(BRIDGE_TXN_QDEPTH, BRIDGE_RSP_QDEPTH)` = 16）；
- 每个请求按 `seq` 分配独立 waiter，响应由单独的 dispatcher 线程按 `seq` 匹配并唤醒；
- 等待响应/credit 时释放内部锁；不得在持锁时阻塞在 SV 响应上；
- SV 侧 `dpi_bridge.sv` 仍为单消费者、按顺序处理、带原 `seq` 返回响应；
- 不改变 `dpi_bridge.c` 的旧 API 兼容性。

## 测试分层

| 层 | 测试 | 说明 |
|---|---|---|
| L0 C 单元/压力 | `sim/tests/test_axi_proxy_mt.c` | 直接链接真实 `shared/bridge_client.c` + `sim/bridge/dpi_bridge.c`（mock SV 线程） |
| L2/L3 集成 | 现有 `ddr-share`、`dma-verilator-qemu` 等 | 验证真实 QEMU `axi-proxy` 与 SV harness 的无回归 |
| 后续 | QEMU 内多 vCPU/外部 DMA 设备线程端到端 | BQL/真实并发阶段单独加（不在本阶段硬编码测试设备） |

## 用例清单

### AC-01 单 producer 基线（兼容性）
- **输入**：单线程顺序提交 N=200 笔 1/2/4/8 字节读/写，地址/数据可区分；
- **期望**：
  - 每笔 `bridge_client_xfer()` 返回成功，`rdata` 与 mock SV 的确定性回显一致；
  - `seq` 非 0 且递增，无重复；
  - 无 `req ring full`、无未处理响应日志；
  - 通过 mock SV 收到事务数 = N。

### AC-02 多 producer 并发正确性
- **输入**：8 个 producer 线程 × 200 笔（共 1600 笔）并发 `bridge_client_xfer()`，地址/数据按线程和序号区分；
- **期望**：
  - 全部完成，失败数 = 0；
  - mock SV 收到总数 = 1600；
  - 每笔响应的 `rdata` 与自己的请求匹配（校验 seq/waiter 分发正确）；
  - `max_in_flight_seen` > 1，证明存在真实并发在途，而非被外部锁完全串行化；
  - 无重复/0 `seq`。

### AC-03 有界 credit / 慢 SV 背压
- **输入**：mock SV 暂停消费；并发启动 24 个 producer，每个提交 1 笔；
- **期望**：
  - 暂停期间完成的 producer 数为 0（请求都阻塞等待响应或 credit）；
  - `in_flight` 上限不超过 16；后到的 producer 阻塞在 credit 条件变量上，**不返回 `MEMTX_ERROR`**；
  - 不出现 ring 覆盖/丢请求；
  - 恢复 SV 后 24 笔全部完成且数据正确，mock SV 收到 24 笔。

### AC-04 响应乱序分发
- **输入**：mock SV 每收集 8 笔请求后按反序返回响应（使用原 `seq`）；8 个 producer 线程并发提交多轮（例如 4 轮 × 8 = 32 笔）；
- **期望**：
  - 每个 waiter 收到自己 `seq` 对应的 `rdata/resp`，不出现队头错配/永久等待；
  - 总数 32 笔全部正确完成。

### AC-05 错误响应与字段透传
- **输入**：mock SV 对特定地址返回 `AXI_RESP_SLVERR`；同时覆盖 size/wstrb/addr/写数据；
- **期望**：
  - 错误响应 `resp` 正确返回给调用者（QEMU 侧再映射为 `MEMTX_ERROR`）；
  - mock SV 观察到的 `size/addr/wdata/wstrb/seq` 与客户端提交完全一致；
  - 非错误请求不受影响。

### AC-06 延迟/间歇暂停（slow SV）不丢请求
- **输入**：多 producer 并发运行期间，mock SV 周期性地暂停/恢复（每次 50–100ms）并带随机小延迟；
- **期望**：
  - 全部事务最终成功，数量/数据正确；
  - 不出现 `MEMTX_ERROR`/ring full/响应丢失；
  - 无死锁（测试 watchdog 30s 内完成）。

### AC-07 生命周期 / start-stop / 空闲
- **输入**：重复 `bridge_client_init → start → 若干事务 → stop → destroy` 两轮；以及 start 后无事务直接 stop；
- **期望**：
  - start/stop 不挂起（dispatcher 在超时内退出）；第二轮仍可正常收发；
  - 无 use-after-free/崩溃。

### AC-08 现有回归不退化
- `make axi-proxy-mt-test`（AC-01..AC-07）；
- `make bridge-selftest`（ABI v2 C 自测）；
- `make abi-order-test`（ABI 顺序/字段/多设备）；
- `tests/test_abi_negative`；
- `make ddr-share`（真实 QEMU ABI v2 + 共享 RAM）；
- `make dma-verilator` / `make dma-verilator-qemu`（真实 QEMU + guest + Verilator DMA harness）；
- 若在有 VCS 环境，额外执行 `python3 tests/run_tests.py` 全量回归。

## 失败判据

- 任一请求丢失/重复/响应错配；
- 任一生产者收到 `MEMTX_ERROR`/`ring full`（在 SV 正常暂停、最终恢复的情况下）；
- 超过 in-flight 上限 16；
- 死锁/超时/崩溃；
- 现有回归失败。


## 实现结果（2026-12-18）

`shared/bridge_client.{h,c}` + QEMU `axi-proxy.c` 改造完成；`make axi-proxy-mt-test`
输出 `[AC-01]..[AC-07] PASS` 与 `AXI_PROXY_MT: PASS`；`ddr-share` / `dma-verilator` /
`dma-verilator-qemu` 回归 PASS。等待 SV 响应时释放 BQL，IRQ 通过 BH 在 BQL 上下文驱动。
