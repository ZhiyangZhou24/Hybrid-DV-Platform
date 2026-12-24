# 共享内存 ABI v3

QEMU v10.2.4 的 axi-proxy 和仿真器必须同时升级。项目内的 `shared/bridge_abi.h` 定义二进制布局。v3 的 `BridgeHeader` 为 13280 字节，包含 8 个设备槽。每个槽有两个深度为 16 的环，请求为 64 字节，响应为 32 字节。QEMU 在映射前检查文件大小，再校验 magic、版本和结构大小。v2 的 11040 字节共享文件会在启动时被拒绝。

## 可选反向访问

[P0-E](reverse-access.md) 增加 BRIDGE_CAP_REVERSE（位 6）与两个 DPI 函数，原共 28 项声明；HDVP AXI-06 又增加 4 项非阻塞反向 API，Sprint 2 AXI-07/08 增加 1 项进程级 MMIO opt-in 配置 `dpi_bridge_reverse_set_mmio`，当前共 **33 项 DPI 声明**（见 [bidirectional-axi.md](bidirectional-axi.md)、[axi-backend.md](axi-backend.md)）；共享内存 `BridgeHeader` 布局和 ABI v3 版本号不变。双方显式启用时，槽 7 由 SV 发布请求、QEMU 发布响应，client_active 为 2 表示等待 QEMU，3 表示已握手。以下正向客户端的所有权与取消规则仅适用于正向槽。

## 可选时间观测

P0-A 使用 `sync_flags[0]` 选择被动观测，默认关闭。共享区大小和原有请求、响应时间戳语义保持不变。新的 SV 顶层需链接包含 `dpi_bridge_observe_tick` 的 DPI-C 实现。P0-A 版本各检查 25 项，P0-B 版本各检查 26 项 DPI 声明。详见[时间观测说明](time-observe.md)。

## 可选单核时间同步

[Quantum Sync](quantum-sync.md) 使用 `sync_flags[1]` 启动，位 2 表示结束，位 3 表示失败。原预留偏移 68 记录 SV 峰值领先量。时钟测试台必须声明 `BRIDGE_CAP_QUANTUM`。只有该模式使用相对 SV 时间。

[P0-C](quantum-faults.md) 保持 ABI v3 布局和 26 项 DPI 声明。量子模式故障同时置 FAILED 和设备槽的 `rsp_fault`，必须使用新映射重启。可选边沿模式读取既有的 `sv_to_qemu_events` 上升沿计数器。新增响应超时字段只在进程私有的 `BridgeClient` 中，使用者需重新编译。

## 重启与取消

每个设备槽只允许一个活动的 `BridgeClient`。同一客户端内的多个 vCPU 可以并发提交。分配请求时先持久化 64 位 `last_seq`，因此入队失败可以留下空号，32 位环游标回绕也不会复用请求编号。分配到最大编号后，新请求会失败。

正常停止客户端会唤醒等待线程，并将取消范围发布到 `cancel_through`。DPI 会跳过已取消的排队请求，并在发布响应前再次检查编号。已经在 AXI 上发生的写入会保留其副作用。响应环持续满时，DPI 会有限次重试，然后设置 `rsp_fault` 并通知客户端失败。

模拟器拥有共享文件的初始化权。若客户端进程异常退出并留下占用标志，或设备槽已置 `rsp_fault`，应停止旧的两端、用新的共享文件启动仿真器，再连接 QEMU。对仍在运行的共享文件重新执行 `dpi_bridge_attach` 会清空活动状态。

## 事务与中断

- 完整的 DPI 接口采用 `dpi_bridge_poll_txn` 和 `dpi_bridge_rsp_txn`，SV 两侧的序号均为 `longint unsigned`。旧接口 `poll/rsp` 只支持 32 位编号。超出范围时返回 DECERR。
- SV 向 QEMU 发布的通用信号使用位 0–55。设备 N 的 `set_irq` 写入位 56+N。QEMU 的 `irq-line` 属性只改变采样位。
- UVM 与独立 DMA 测试台共用 debug 页解码。默认读偏移 `0xf000` 返回 `0x56434f52`，写 `0xf004` 先回复请求再发布 finish。这两个操作都不访问 DMA CSR。普通寄存器访问透传 AXI 的 BRESP 或 RRESP。
- `bridge.txn_ap` 发布发起阶段的请求。默认的 `env.sync_mon` 连接 `bridge.sync_ap`，写请求在发起时发布，读请求在完成后发布一次，此时可匹配读值。

## 升级和复测

以下命令从工程根目录执行，假设同级 `../qemu` 已应用本工程的 v10.2.4 补丁并配置好构建目录。补丁内的符号链接指向同级 `../shared`。本机已同步这些文件。

```bash
mkdir -p ../shared
cp shared/bridge_abi.h shared/bridge_client.c shared/bridge_client.h ../shared/
ninja -C ../qemu/build qemu-system-aarch64
make -C sim bridge-restart-test
make -C sim dma-guard-verilator-qemu
make -C sim test-verilator-uvm
```

`test-verilator-uvm` 使用原有 SV/UVM 测试台。可用 `VERILATOR` 指定可执行文件，用 `UVM_SRC` 指定含 `uvm_pkg.sv` 的目录，用 `OT_DIR` 指定 OpenTitan 检出目录。默认构建缓存位于 `~/.cache/qemu-sv-vcore/uvm`，可通过 `UVM_BUILD_DIR` 修改。独立 DMA 测试可通过 `make -C sim dma-verilator-qemu dma-vplan-verilator-qemu` 运行。

在许可证可用的 VCS 环境中，从 `sim/` 执行 `python3 tests/run_tests.py`，让构建系统重编仿真器并校验新生成的 DPI 头。旧版 `simv`、`simv_dma` 和 DPI 头需要一起更新。

## 本机验证

2026-12-20 使用 QEMU v10.2.4、Verilator 5.052 和 Accellera UVM 从源码构建并运行 22 项功能回归，全部通过。两套 UVM 顶层各核对了 24 个 DPI 声明。同轮 VCS 编译曾因无法连接许可证服务器停止。

[逐项结果](../sim/tests/results/abi-v3-recheck/functional.json) · [功能回归日志](../sim/tests/results/abi-v3-recheck/functional.log) · [VCS 编译日志](../sim/tests/results/abi-v3-recheck/vcs-build.log)

2026-12-20 00:16 启动的 VCS O-2018.09-SP2 Full64 增量构建完成，DPI 校验匹配 24 项声明。L0–L3 的 22 个功能用例全部通过，退出码均为 0，超时数为 0。

[VCS 逐项结果](../sim/tests/results/vcs-abi-v3-20261220-001632/functional.json) · [VCS 构建与回归日志](../sim/tests/results/vcs-abi-v3-20261220-001632/run.log)
