# AXI-12..17 开发总览

日期：2026-12-25
范围：在 P0 复审前按用户授权开展 AXI-12..17 开发；不修改 `docs/TODO.md`、
历史证据、旧 tag；工作树保持未 commit/未 push。

| 任务 | 交付 | 验证入口 / 结果 | 详细文档 |
|---|---|---|---|
| AXI-12 ABI v4 | `shared/bridge_abi_v4.h` 独立 opt-in v4 协议：4 独立队列、协商、端序、内存序、信用、重启代次、payload 池、IRQ/sync 事件；v3 布局不变 | `make abi-v4-test`：`ABI_V4_TEST: PASS checks=3758`（R1：payload 独占回收/发布序、op_gate quiesce-drain-ack-restart、event expected generation、并发压力；R2：租约句柄/cancel 排空、PREPARING/FINALIZING 发布与重试、并发重启仅一次；R3：slot 锁消除 ABA、control_lock 代次绑定/延迟 begin/ack/restart、有界 lease 防回绕、严格单侧 ack；R4：producer→queue→consumer→return 全生命周期、descriptor payload_lease 绑定/消费者 token、入队失败回滚、提前 release/pop 后复用拒绝、四队列异常与 quiesce/restart；R5：明确可信协作模型/token 非认证且禁止生产者伪造、响应长度校验未在 ABI v4 实现而由未来高层关联层负责） | [abi-v4.md](abi-v4.md) |
| AXI-13 Burst | `qemu_axi_slave` 新增 `ENABLE_BURST`/`MAX_BURST_BEATS`；RAM INCR 读写、payload 缓冲/回收、每拍 WSTRB/WLAST/RLAST/4 KiB/中途错误；FIXED/WRAP 评估后拒绝；MMIO 保持单拍 | `make axi13-burst-test`：`AXI_BURST_TEST: PASS`（R1：B 握手回收/abort 计数、256 拍 4KiB 边界、末拍错误、B 长背压、fault/reset） | [axi-burst.md](axi-burst.md) |
| AXI-14 多在途 | `axi_multi_outstanding_manager.sv`：独立 seq/ID/requester/port、同 ID FIFO/跨 ID 乱序、队列耗尽、重启 generation tombstones、孤儿/迟到响应隔离 | `make axi14-multi-outstanding-test`：`PASS checks=224`（R1：restart 握手屏蔽、ID+通道 tombstone/stale_drain_ack、非 LAST 协议故障隔离；R2：stale 非 LAST 保留 tombstone/stale fault，旧尾拍不得完成新同 ID 请求、多旧槽按序；R3：stale 故障期间保留无关 live completion、槽位回收/同 ID 复用） | [axi-multi-outstanding.md](axi-multi-outstanding.md) |
| AXI-15 Direct RAM | `axi_direct_ram_backend.sv` + DPI byte 访问；显式授权/策略检查；CPU/DMA owner、barrier、cancel/drain/reuse（H02）；MMIO 不旁路 | `make axi15-direct-ram-test`：`PASS checks=33`（R1：实际映射长度/session 绑定、整笔预检、remap 失败失效） | [axi-direct-ram.md](axi-direct-ram.md) |
| AXI-16 差分验证 | mock vs direct RAM 两后端同种子/数据/地址/同步点逐笔比较响应、数据、错误、IRQ、完成顺序；未同步竞争只诊断不宣称原子性 | `make axi16-differential-test`：2 seeds `PASS checks=341` + 3 negative mutations rejected（R1：两侧独立实际握手/IRQ/顺序 monitor） | [axi-differential.md](axi-differential.md) |
| AXI-17 多端口 | `axi_multi_port_router.sv`：地址路由、RR 公平仲裁、相同 ID 响应归属、慢端口/目标隔离、每端口背压 | `make axi17-multi-port-test`：`PASS checks=117`（R1：源单占用不覆盖、目标 grant 背压锁存、双 DECERR 计数聚合/窄端口；R2：65 位地址溢出/窗口排他末端/合法最后拍边界） | [axi-multiport.md](axi-multiport.md) |

汇总入口：`make axi12-17-check`（并已加入 `axi-core-check` 依赖）。
兼容性：默认 `qemu_axi_slave(ENABLE_BURST=0)`、ABI v3 与既有 Sprint 2 测试保持
原行为；`make axi-slave-test` 已复跑 PASS。
