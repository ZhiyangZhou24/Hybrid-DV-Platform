# 2026-12-19 代码审查问题修复记录

对应审查目录 `../vcore-review-20261219/`（P1 1–6、P2 7–12）。QEMU 基线
`3e0bcba1ca7d6607ca49a988d165f052a3a53323`，OpenTitan `7433c2bb...`。

| 审查项 | 修复 | 验证 |
|---|---|---|
| P1-1 QEMU 并发 MMIO 被 `engaged_in_io` 拒绝 | `axi-proxy.c` 在 `memory_region_init_io` 后调用 `memory_region_enable_lockless_io(&s->regs)`；已重新生成 `qemu-uvm-proxy-v10.2.4.patch` 并重编 QEMU | 新增 `QEMU-SMP-OVERLAP-01`：真实 2-vCPU TCG 同时读 offset 0/8，外部 responder 等两笔均入队后**反序**回包，两核分别校验 0x11111111/0x22222222 → PASS；`reproduce.sh` 第 1 项两笔均入队 |
| P1-2 客户端重建后旧响应完成新读 / 未知响应扣 credit | `bridge_client.c`：init 从 `dev->req_tail` 初始化 `next_seq`（重建不复用 seq）；仅匹配到 waiter 时归还 `in_flight`；未知/重复 response 只忽略 | 新增 `BRIDGE-RESTART-01`：旧请求取消→新客户端 seq 递增、延迟旧响应被丢弃且 `in_flight` 保持 1、新响应正确返回 0x2222，重复旧/新响应不使 credit 下溢；`reproduce.sh` 第 2 项通过 |
| P1-3 guest 先报 PASS / 脚本掩盖 simv 失败 | 四个 guest（main/irq/dma/vplan）改为先写调试页 finish 再输出 PASS/FAIL；`guest_smoke.py`/`irq_smoke.py`/`dma_smoke.py`/`m2_smoke.py` 统一校验：自然退出 rc=0、唯一 `VCORE_FINISH code=0`、`UVM_ERROR : 0`、`UVM_FATAL : 0`；超时/强制终止判失败并保留日志 | `reproduce.sh` 第 3 项（stub 退出 23）现在 `GUEST SMOKE: FAIL`、退出码 1；`GUEST-SMOKE-01`/`IRQ-SMOKE-01`/`DMA-SMOKE-01`/`M2-SMOKE-01` 全部 PASS |
| P1-4 AW/W 互等死锁 | `axi_master_agent.sv` 并行驱动 AW/W（`drive_w_beat`），独立追踪握手；4K 拆分子事务也继承 prot/master_id/attr。`axi_monitor.sv` 与 `axi_protocol_checker.sv` 缓存 W-before-AW 的 W 拍 | 新增 `AXI-AW-W-01`：slave 先收 W 再给 AWREADY（旧驱动会死锁），monitor/checker 正确处理早到 W 与 sideband → PASS |
| P1-5 AxPROT 特权位错误 | `axi_item::attr_to_prot()`：`AxPROT={instr=0, ~secure, ~user}`，即 `attr[0]=secure`、`attr[1]=user` 时 `AxPROT[0]=~user`、`AxPROT[1]=~secure`；`unspecified`(attr[5]) 明确默认安全值 `3'b011`（privileged/non-secure/data）；`dpi_bridge.sv` 使用统一函数；注释/`abi-v2.md`/`overview-guide.md` 同步修正 | `AXI-UVM-01` 检查四组 secure/user 组合 + unspecified 默认值，并验证 AW/AR 引脚经 monitor 捕获的 prot/master_id/attr（拆分两笔均保留非零属性） |
| P1-6 DMA CSR 窗口 512B 外镜像 | `axi2tlul_bridge.sv` 增加 `ADDR_LIMIT` + `addr_bad()`（覆盖完整传输范围），越界本地返回 DECERR（`2'b11`）且不发 TL-UL；`dma_dut_wrapper` 设 `.ADDR_LIMIT(512)` | 新增 `DMA-CSR-GUARD-01`：检查合法 0x38/0x44、+0x200/+0x238/+0x244 读 DECERR、+0x244 写 GO 不影响 CONTROL/STATUS、0x238 写不影响 0x38、debug page 0xF000 magic 保留 → PASS |
| P2-7 DDR 4K 判断未区分 burst | `axi_slave_ddr.sv` `bad4k_calc()` 按 FIXED/INCR/WRAP 计算访问范围；`ddr_tb.sv` 增加 0x40000ff8 起 4 拍 8B 的读写 burst 0/1/2 用例 | `RTL-DDR-01`（含 `+DDR_MULTIREGION_TEST`）PASS；`review/ddr.sh` 输出 FIXED=OKAY、INCR=SLVERR、WRAP=OKAY、0x40000000=OKAY |
| P2-8 timeout 字节拼接 TypeError | `run_tests.py` TimeoutExpired 的 stdout/stderr 分别用 `_txt()` 规范 None/bytes/str 后拼接 | `reproduce.sh` 第 4 项 timeout case 正常记录 FAIL 并输出 summary（无 TypeError） |
| P2-9 4K 拆分丢失 sideband | `axi_master_agent.sv` 拆分子事务复制 `prot/master_id/attr` | `AXI-UVM-01` 跨 4K INCR burst 后 monitor 两项均保留非零 prot/master_id/attr 且响应 OKAY |
| P2-10 IRQ 与通用信号向量互相清除 | ABI 保留 bit 56..63 为 per-dev IRQ（`BRIDGE_IRQ_BASE=56`，`BRIDGE_GENERIC_SIGNAL_MASK`/`BRIDGE_IRQ_MASK`）；`dpi_bridge_set_signal_mask()` 仅 CAS 更新通用位并保留 IRQ 位；`dpi_bridge_set_irq(dev)` 使用 bit 56+dev，`set_signal` 拒绝写保留区；SV `signal_loop` 只发布低 56 位；QEMU 默认 irq line 为 56+dev | `ABI-SELFTEST-01` 用 mmap 头验证 IRQ=1 时通用位 0→1→0 的抽象电平序列 **1→3→1**、IRQ 位保持且 rising event 不误增；`SIG-IF-01` 改用 line55 回归 PASS；QEMU IRQ smoke PASS |
| P2-11 sync monitor 读数据/非零 lane 错 | `axi_monitor.sv` 按拍归一化写数据并保留 strobe；`vcore_sync_monitor.sv` 读模式只在有 `rdata_beats`（完成阶段）后匹配 `rdata_beats[0]`，写默认 strb=0xff，保留总线 strobe | `VCORE-SYNC-01` 增加非零 lane（0x14 的 32bit 值 1，strb=0xf0）与读命中（0x200 读回 0xdeadbeef）用例 PASS |
| P2-12 DPI 32-bit 原型不一致 / 缺少一致性检查 | `ram_dpi.svh` 的 read32 返回值、write32 data/strb 改为 `int unsigned`；新增 `sim/check_dpi_protos.py` 对比 VCS 生成 `vc_hdrs.h` 与 `bridge/dpi_bridge.h` 的 24 个 DPI 原型（归一化整数宽度/指针/string），`run_tests.py` 构建后自动执行 | `make dpi-proto-check` → `PASS (24 DPI declarations match)` |

## 汇总验证（2026-12-19）
- clean/增量构建后 `python3 tests/run_tests.py`：**20/20 PASS**（新增
  `BRIDGE-RESTART-01`、`AXI-AW-W-01`、`QEMU-SMP-OVERLAP-01`、`DMA-CSR-GUARD-01`；
  `RTL-DDR-01` 启用多 region/4K burst 用例；其余原 16 例全通过）。
- `bridge-selftest` PASS；`reproduce.sh` 第 1/2 项修复、3 项按预期失败、4 项正常输出。
- `qemu/qemu-uvm-proxy-v10.2.4.patch` 已更新，`git apply --check --reverse` 通过。
