# P0-E 从 SV 访问 QEMU 系统地址空间

示例寄存器 DUT 可在 CPU 写命令尚未收到 AXI B 响应时，读写 QEMU 普通 RAM 或 PL011 的 UARTIBRD 寄存器。CPU 暂停在启动点时，独立的 DPI 发起端也能访问 RAM。此阶段提供单笔反向访问接口，OpenTitan DMA 默认使用共享 RAM，可选的 [P0-F 地址路由](dma-routing.md) 已将反向接口接入其 TL-UL 主端口。

## 构建与复测

从干净的 QEMU v10.2.4 使用[全量补丁](../qemu/qemu-uvm-proxy-v10.2.4.patch)。已应用 P0-C 或 P0-D 版本时，使用[P0-E 增量补丁](../qemu/p0e-from-p0d.patch)。P0-D 没有单独的 QEMU 改动。应用补丁前在 QEMU 仓库执行 `git apply --check`。QEMU 内的符号链接指向同级 shared 目录，须同步新的头文件。已更新的工作区不需要重复应用补丁。

以下命令从工程根目录执行，假设 QEMU 已配置，并且同级 shared 没有独立修改。

```bash
mkdir -p ../shared
cp shared/bridge_abi.h shared/bridge_client.{c,h} ../shared/
ninja -C ../qemu/build qemu-system-aarch64
make -C sim reverse-test
python3 sim/check_dpi_protos.py

# 可选 Verilator/UVM，先重建使用最新 DPI-C 的测试台
bash sim/run_uvm_verilator.sh --case GUEST-SMOKE-01
make -C sim guest/reverse.elf
VCORE_SIMV=$HOME/.cache/qemu-sv-vcore/uvm/bin/simv python3 sim/tests/test_reverse.py -v
```

启动 SV 时添加 `+VCORE_REVERSE`。等 bridge ready 后启动 QEMU，保留原有 `virt,uvm-proxy=on`、共享内存路径等参数，并添加 `-global axi-proxy.reverse=on`。两端必须一致。此选项允许测试台向 QEMU 系统地址空间发出有副作用的操作，只应在可信仿真环境中开启。

## 如何接入新的 SV 发起端

> Sprint 1 / AXI-06 新增非阻塞 `dpi_bridge_reverse_try_submit/poll_response/status/abort` API 与单槽所有权规则，见 [bidirectional-axi.md](bidirectional-axi.md)；旧阻塞 `dpi_bridge_reverse` 保持兼容，用于既有参考回归。

> Sprint 2 / AXI-07/08：MMIO 反向访问默认关闭；`axi-proxy.reverse-mmio=off` 时 QEMU 侧仅允许 guest RAM。显式 opt-in 需同时设置 QEMU `-global axi-proxy.reverse-mmio=on` 与 SV `dpi_bridge_reverse_set_mmio(1)`/后端 `mmio_enable=1`，白名单仅 PL011 UARTIBRD `0x09000024` 4 字节读写；详见 [axi-backend.md](axi-backend.md) 与 [axi-error-policy.md](axi-error-policy.md)。旧阻塞 API 与 P0-E 回归保留，P0-E/DMA route 启动器对 UARTIBRD 测试显式打开 `reverse-mmio=on`。


[测试台](../sim/sv/dpi_bridge.sv) 在 attach 后、ready 前调用一次 `dpi_bridge_reverse_enable()`。等待 QEMU 接受握手后，由一个 SV 进程调用下面的阻塞函数。示例由 CPU 写入启动，天然满足握手完成条件。

```systemverilog
longint unsigned value;
int rc;
rc = dpi_bridge_reverse(64'h4800_0000, 4, 0, 0, value, 2000);
if (rc < 0) $fatal(1, "reverse transport failed");
```

参数依次为系统物理地址、字节数、读写方向（读 0、写 1）、写数据、读数据输出、宿主机超时毫秒数。支持对齐的 1、2、4、8 字节小端访问，数据右对齐，写入覆盖该宽度内全部字节。超时范围 1 到 60000 毫秒。一次调用占用 SV 调度线程，等待期间仿真时钟不前进。当前接口仅支持一个发起者和一笔在途事务。

| 返回值 | 含义 |
|---|---|
| 0 | OKAY，读取成功时 value 有效 |
| 2 | SLVERR，QEMU 设备访问错误 |
| 3 | DECERR，宽度、对齐、未映射地址或回访代理错误；不消耗 seq/不发布 |
| -1 (`DPI_REVERSE_ERR_FAULT`) | 传输/会话故障（超时、错序、环满、已故障）；sticky fault，需重新 attach/重启 |
| -2 (`DPI_REVERSE_ERR_ARG`) | 调用参数/所有权错误（null 输出、非法 timeout、与异步 API 混用、未 active）；不改 seq/环，可修正重试 |

## 协议、锁与失效处理

1. [共享头文件](../shared/bridge_abi.h) 保持 ABI v3 的 13280 字节布局。启用时置 caps 位 6，槽 7 的 client_active 从 0 变成 2，再由 dev 0 的 QEMU 代理原子改为 3。未启用时全部八槽仍可正向使用。
2. [DPI-C](../sim/bridge/dpi_bridge.c) 在槽 7 的请求环发布 BridgeTxn。QEMU 在响应环返回同序号的 BridgeRsp。序号从 1 开始，禁止复用，正向轮询器跳过该槽。反向请求使用独立的序号空间。
3. [QEMU 代理](../qemu/p0e-from-p0d.patch) 在正向等待前释放 BQL。主循环使用宿主机时钟定时器，每次服务最多一笔，再等约 50 µs 重新检查。即使 icount 停止也可推进。DPI 侧以 20 µs 休眠轮询。两个周期都是宿主机调度参数，不代表 RTL 访问延迟。
4. 服务端使用 address_space_rw 和 MEMTXATTRS_UNSPECIFIED，访问系统物理地址。反向模式下，代理拒绝非 vCPU 线程对自身的访问，防止递归等待。这也限制了 monitor 对该代理窗口的直接访问。当前未传递设备 StreamID，也未实现 SMMU 转换、部分写掩码或地址白名单。
5. 总线错误可返回后继续请求。序号错误、环满或超时导致会话失效。正向等待使用 sync-timeout-ms，默认 10000 ms。示例反向等待为 2000 ms。错误后两端应使用新映射重启。对已产生副作用的操作不自动重试。

## 验收设计

[寄存器模型](../sim/sv/regbank_dut.sv) 在反向模式下使用 0x80 作为目标地址，0x88 作为写数据，0x90 作为命令（低 8 位字节数，位 8 写使能），0x98 返回读数据，0xa0 返回响应。命令写入后，DUT 先执行反向操作，再返回正向写响应。

[裸机固件](../sim/guest/reverse.c) 通过 CPU 直接访存与 SV 访问交叉核对数据，覆盖高字节通道、相邻字节保护、PL011 读写及恢复、未映射地址和代理回访。非法宽度和未对齐在本地拒绝。随后继续读取 32 次，覆盖深度 16 的环多次跨界。每次成功运行包含 231 笔正向 MMIO、46 次 SV 调用和 44 笔实际反向事务。

- [VCS 与传输测试](../sim/tests/results/p0e/combined.log) 和 [Verilator/UVM](../sim/tests/results/p0e/verilator.log) 各通过异步、1 µs quantum、缺少 SV 能力和缺少 QEMU 开关四项测试。
- [独立传输测试](../sim/tests/test_reverse_transport.c) 覆盖无响应、迟到响应、错误响应序号、环满、序号耗尽，以及 QEMU 暂停时独立读写和错误请求序号。日志中的反向传输故障是这些负向测试的预期结果。
- VCS 常规回归通过 [off 22/22](../sim/tests/results/p0e/off.json)、[observe 4/4](../sim/tests/results/p0e/observe.json) 和 [quantum 4/4](../sim/tests/results/p0e/q1000.json)。
- 未开启反向模式时，[P0-C 故障回归](../sim/tests/results/p0e/faults.log) 和 [P0-D 一轮 6 项时间测试](../sim/tests/results/p0e/timing/timing.json) 通过。
