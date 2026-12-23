# KDMA-14 / KDMA-15 PI 开发与验收报告

2026-12-21 · 实现人 PI Agent · 待 Codex 独立复审

## 0. 结论摘要

- **KDMA-14（多 vCPU 并发）：PASS**。release 基线 1/2/4 vCPU 共 35 组用例全部 PASS
  （含 14-A 默认回归、14-B 多线程 IRQ dmatest 3 轮、14-C polled/16 KiB、
  14-D 跨核 submit/IRQ 10 轮、14-E scenario 0–4 重放与并发 release/unbind、
  timeout-release 交接 3 轮及跨核 terminate）。
- **KDMA-15（调试内核验收）：PASS（拆分 profile）**。按指南允许的拆分方式，
  在独立构建树中分别完成：
  - `debug-kasan`：Generic KASAN + DEBUG_FS（无 lockdep/DMA_API_DEBUG）；
  - `debug-lockdep`：PROVE_LOCKING/lockdep + DEBUG_ATOMIC_SLEEP + DMA_API_DEBUG
    （无 KASAN）。
  两个 profile 各 39 组用例（15-A 13 组 R4 主用例 + 10 次可选 UART 复跑；
  15-B 2/4 vCPU 各 8 组），共 78 组；15-C validator 57 个正/负样本、旧目录安全
  负测 3/3、新验收脚本目录安全负测 3/3 全部 PASS。最终证据目录共 116 组用例全部
  PASS。
- **组合验证未完成**：`Generic KASAN + lockdep + DMA_API_DEBUG` 同内核组合在
  默认 256 MiB guest RAM 下无法稳定启动（见第 3 节根因分析）；按指南拆分后
  分别重放关键路径，组合未验证，明确记录为 NOT RUN。
- DMA provider 主路径未修改：`vcore_dma.c` SHA-256 保持
  `de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`；
  R5 单核基线文件哈希与 R1–R4 旧证据树哈希均未改变。源机 22/22 VCS/UVM
  结果仍单独保留，本轮未在目标机重跑。

## 1. 工作区、基线与最终证据

- 工作区：`<legacy-handoff-root>`
  （`$HOME/uvm-cosim/pi` 指向该目录）；未修改 `original/`、`target/`
  及 Codex `logs/codex-*` 日志。
- Linux 源码：`$LINUX_SRC`，基线 commit
  `d74658b96e25068f71203c4be3d2c2c827f8b10c`；kernel release
  `7.4.0-rc7-gd74658b96e25`（调试内核 `7.4.0-rc7-kdma15-gd74658b96e25`）。
- 工具链：`$HANDOFF_ROOT/.build/toolchain-aarch64`（用户态解包 GCC 11.4 /
  binutils 2.38）；需设置 `PATH` 与 `LD_LIBRARY_PATH`。
- R5 单核基线哈希（本轮操作前后一致，记录于
  `$RUN/R5-BASELINE-HASHES.log` 与 `BASELINE-ENV.txt`）：
  - release `.config`：`a9128242ce43b34e087095795e5995eba3a6af6e4bf2f1b97931a315f84c435a`
  - release Image：`335aac2a3f7dd7595f048026326d048510a7285073b478eef3ac4e6e83f4fd5f`
  - QEMU 10.2.4：`4b1a7d8ec056ff74ec60e3b20104ecfac3bd6b0d194f07c2e81721a0ad0616bc`
  - `Vdma_qemu_tb`：`a1646e7aa06d6d3e06fc4bc80b442213585a62d7fd77b334a8dcd716c1f05d31`
  - provider 源码：`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`
- 旧证据相对树哈希（本轮前后重新计算一致）：
  - `logs/pi-fix-2026-12-21`：`d6503d27dfd606770706542cc7563b4dc57ffdc4de90e5b14b697c73bac66f22`
  - `logs/pi-fix-r2-2026-12-21`：`bcecda6ef517c4ebd5a65a9eeab2fc9de4391fb2d434cd031b72a3f0b7fb0223`
  - `logs/pi-fix-r3-2026-12-21`：`b517b17acd0502b24e2ca3276fb9553df6deaaa8318ce5c1c8c708bd4140117a`
  - `logs/pi-fix-r4-2026-12-21`：`ca1632bac91297af56991c6b77d0970b974f7f807523474402d0011c4bbcf9f3`
- 本轮新增构建树：
  - `O_FULL=<legacy-handoff-root>/.build/linux-kdma15-E7cUgAOl`
    （组合 debug 尝试；失败现场保留）
  - `O_KASAN=<legacy-handoff-root>/.build/linux-kdma15-kasan-xenzEC4G`
  - `O_LOCK=<legacy-handoff-root>/.build/linux-kdma15-lock-crfF4tpC`
- 最终独立证据目录（本轮新建，含全部逐例日志与清单）：
  **`$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/`**
  - 116 个 `cases/<profile>-<N>cpu-<case>-r<n>/`；
  - `build/{release,debug-kasan,debug-lockdep}/`（Image 副本、config、System.map、
    module SHA/vermagic、vmlinux 路径与哈希、模块构建日志）；
  - `build/prep-*`（组合 debug 失败分析、52/48-bit 配置与启动日志、memblock
    调试日志、KASAN/LOCK 配置差异与构建日志、R5 基线）；
  - `dtb/`（1/2/4 vCPU 标准与 debug DTB、dts、SHA、说明）；
  - `source/driver/`、`source/tests/`（含 11 份 fixtures）；
  - `SUMMARY.md`、`commands.log`、`paths.txt`、
    `KDMA-14-15-SOURCE-DIFF.patch`、`EVIDENCE-MANIFEST.sha256`。
  - 清单哈希记录在目录外
    `$HOME/uvm-cosim/KDMA-14-15-MANIFEST-HASH.log`。
- 过程失败目录保留（不覆盖）：`pi-kdma14-15-20261221-final`、
  `...-final2`、`...-final3`；失败原因与修复见第 5 节。

## 2. KDMA-14：实现要点与验收结果

### 2.1 实现改动

1. **`run_linux_dma_test.sh`**：
   - 新增 `VCPUS=1|2|4`（默认 1），QEMU 使用
     `-accel tcg,thread=multi -smp "$VCPUS"`，仅传一次 `-smp`；
   - 新增 `PROFILE=release|debug-kasan|debug-lockdep`；release 保持
     `console=ttyAMA0 rdinit=/init panic=-1`；debug profile 增加
     `loglevel=7 earlycon=pl011,0x09000000`；`debug-kasan` 另加 `cma=0`；
   - 输出 `qemu.argv.txt` / `run-meta.txt`，向 validator 传
     `--profile/--expect-cpus/--expect-xcore-rounds/--require-snapshots`。
2. **`init.c`**：
   - 挂载 proc/sysfs/devtmpfs/debugfs 后，在加载任何模块前和测试结束后输出
     `[VCORE_LINUX_INIT] SNAP phase=before|after ...`：uname、CPU online 列表与
     计数、`kasan_symbols_present`、`/proc/lockdep_stats` 扫描得到的
     `lockdep_present/debug_locks/lockdep_bytes`、`/sys/kernel/debug/dma-api/*`
     的 `dma_debug_present/disabled/error_count/nr_total_entries/
     num_free_entries/min_free_entries/driver_filter`、vcore IRQ 编号及逐 CPU
     计数；
   - 保留错误退出、`latency_stats:`、PASS、`uart_drain`（stdout/`/dev/ttyAMA0`
     `tcdrain` + 150 ms 延迟）与 poweroff 顺序。
3. **`tests/vcore_dma_test.c`**：
   - 模块参数 `expected_cpus`、`xcore_rounds`；scenario 0–4 保留并记录
     `CONC_CPUS mode=.. cpus=.. target/actual remove/release`；并发线程绑定
     CPU0/1（仅 >1 CPU 时）；
   - **scenario 5（XCORE）**：两个 kthread 绑定不同 CPU（2 核时同一非 IRQ CPU），
     对同一通道并发提交 16 KiB MEMCPY（前后 64 B guard）；先完成首笔
     `tx_submit`+`issue_pending` 后放行第二笔，第二笔提交后检查
     `second_before_first_done`；每轮记录 submit/callback/cookie/status/data；
     IRQ 通过 `set_irq_affinity()`：先尝试写
     `/proc/irq/N/smp_affinity_list`（本内核返回 `-22`，记录
     `irq_aff_proc_rc=-22`），失败则调用 `irq_force_affinity()` 并读取
     `/proc/irq/N/effective_affinity_list` 校验；读取 `/proc/interrupts`
     vcore-dma 行前后增量，要求目标 CPU 增量 ≥1 且其他 CPU 增量为 0；
     2 核：submitters 同 CPU、IRQ 另一 CPU，逐轮交换（CPU0 submit/CPU1 IRQ ↔
     CPU1 submit/CPU0 IRQ）；4 核：submitters CPU0/1 逐轮交换角色、IRQ CPU2、
     `term_cpu=3` 留作独立终止场景；
   - **scenario 6（XTERM）**：一个 CPU 提交后确认 active，另一 CPU（4 核固定
     CPU3，2 核逐轮交换）执行 `dmaengine_terminate_sync()`；校验
     `active_confirmed=1`、`term_ret=0`、`barrier_delta=1`、旧回调
     `old_cb=0`、被取消 cookie=`DMA_ERROR`、立即复用缓冲拷贝并校验内容
     `reuse=ok`。
4. **`check_linux_log.py`**：
   - 新增 profile 选择（`release`、`debug`、`debug-kasan`、`debug-lockdep`；
     兼容 `kasan`/`lockdep` 别名）与 `--require-snapshots`；
   - 无条件校验 SMP 启动行（`smp: Brought up N CPUs`、
     `SMP: Total of N processors activated`、secondary boot 行数），并在
     快照存在时校验 before/after CPU online 数；
   - KASAN profile 强制 `KernelAddressSanitizer initialized (generic)`、
     `kasan_symbols_present=1`；lockdep/DMA profile 强制 lockdep 启动消息、
     `lockdep_present=1`、`debug_locks=1`、`lockdep_bytes>0`、
     `DMA-API: debugging enabled by kernel config`、`dma_debug_present=1`、
     `disabled in (N,0)`、`error_count=0`、`driver_filter=none` 与计数有效；
     并要求 `uname_release` 含 `-kdma15`；拆分 profile 同时拒绝另一检测器被
     误开启（如 KASAN profile 要求 `lockdep_present=0`/`dma_debug_present=0`）；
   - scenario 5/6 逐轮校验：实际 submit CPU 与目标一致、submit 与 IRQ/term
     CPU 不同、2 核角色互换与 4 核 CPU0/1→IRQ2/term3（XCORE）和 submit 0/1→
     term3（XTERM）、cookie 非零且跨轮唯一、callback=1、status、data、
     `second_before_first_done=1`、affinity method/rc 一致、IRQ target delta≥1
     且 other=0、XTERM barrier/old_cb/cookie/reuse/barrier 序号；
   - scenario 3：单核保持 R3 基线严格 `1 条 contention 且 start<contention<done`；
     多核因 `dma_release_channel()` 先 `device_synchronize()` 再
     `device_free_chan_resources()`（驱动内两次 synchronize）且 remove 也
     synchronize，允许 1..2 条 contention，要求每条紧邻唯一 barrier 窗口
     （±50 ms 邻接；barrier start count=1、done status=0x2、start<done 保持）；
   - FATAL 模式补全 hung task/RCU stall/soft lockup 等；普通 release profile
     不要求检测器未启用的证据（不会误报缺 KASAN）。
5. **验收入口**：新增 `tests/run_kdma14_15_acceptance.sh`，支持
   `--group/--profile/--only/--release-repeat/--release-xcore/--debug-xcore/
   --uart-repeat/--dtb-dir/--initramfs-dir` 与显式构建树/Image/DTB/initramfs
   环境覆盖；`set -euo pipefail`、先建私有 WORK 再创建 EVID、显式非空 EVID
   返回 2、每 profile 在私有源码副本重建外部模块、逐例将实际运行的
   Image/DTB/initrd/modules/init/QEMU/SIMV 哈希写入 `meta.txt`。新增
   `tests/test_kdma_script_safety.sh` 覆盖 invalid TMPDIR、unavailable
   EVID_BASE、nonempty EVID 三项负测。

### 2.2 KDMA-14 验收矩阵与实测

最终证据目录 release profile 共 **35/35 PASS**：

| ID | 拓扑 | 用例数 | 线程/轮次与传输量 | 结果 |
|---|---|---|---|---|
| 14-A | 1/2/4 vCPU | 3 | 每拓扑 1 线程 × 8 次 4 KiB；共 24 transfers | 3/3 PASS |
| 14-B | 2/4 vCPU | 6 | 2 核 3 轮×2 线程×16 次=96；4 核 3 轮×4 线程×16 次=192；共 288 transfers，18 thread-runs | 6/6 PASS |
| 14-C | 2/4 vCPU | 4 | polled 4 次 + 16 KiB 4 次，各拓扑；共 16 transfers | 4/4 PASS |
| 14-D | 2/4 vCPU | 2 | 每拓扑 scenario 5 × 10 轮 × 2 提交者；共 20 轮 / 40 requests / 40 IRQ | 2/2 PASS |
| 14-E | 2/4 vCPU | 20 | scenario 6 ×10 轮（2 拓扑，共 20 轮、20 canceled + 20 reuse）；scenario 0/1/2 各 1（6 例）；scenario 3 并发 release/unbind ×3 轮（6 例）；scenario 4 cleanup/timeout-release ×3 轮（6 例） | 20/20 PASS |
| **合计** | | **35** | | **35/35 PASS** |

关键跨核证据（均在 `final4/cases/<case>/uart.log`）：

- 1/2/4 vCPU 启动日志与 init 快照一致，例如 2 vCPU：
  `smp: Brought up 1 node, 2 CPUs`、`SMP: Total of 2 processors activated.`、
  `SNAP phase=before|after cpu_online=0-1 cpu_count=2`。
- 14-D 2 核（`release-2cpu-kdma14d-xcore-submit-irq-r1`）：
  - round 0：`submit_cpu0=0 submit_cpu1=0 irq_cpu=1 actual_submit0=0
    actual_submit1=0 cb_cpu0=1 cb_cpu1=1 cookie0=2 cookie1=3
    second_before_first_done=1 ... irq_aff_method=force irq_aff_proc_rc=-22
    irq_delta_target=2 irq_delta_other=0`；
  - round 1：角色交换为 submit CPU1、IRQ CPU0、`cb_cpu=0`、`cookie0=4
    cookie1=5`、target delta=2/other=0；10 轮均 PASS。
- 14-D 4 核（`release-4cpu-kdma14d-xcore-submit-irq-r1`）：
  - round 0：`submit_cpu0=0 submit_cpu1=1 irq_cpu=2 term_cpu=3
    cb_cpu0=2 cb_cpu1=2`，`irq_delta_target=2 irq_delta_other=0`；
  - round 1：`submit_cpu0=1 submit_cpu1=0 irq_cpu=2`（逐轮交换 submit 角色），
    target delta=2/other=0；10 轮均 PASS。
- 14-E XTERM 2 核/4 核各 10 轮：2 核逐轮交换 `submit_cpu/term_cpu`（0/1 ↔
  1/0）；4 核 submit CPU0/1 交替、term 固定 CPU3；每轮
  `active_confirmed=1 term_ret=0 barrier_delta=1 old_cb=0 cookie_status=DMA_ERROR
  reuse=ok`。
- 14-E scenario 3 并发 release/unbind：`CONC_CPUS mode=4 cpus=2/4
  target_remove=0 target_release=1 actual_remove=0 actual_release=1`；唯一
  barrier `start count=1`、`done status=00000002`；单核基线 1 条 contention，
  多核 1–2 条 contention 且紧邻 barrier 窗口（例如 final4 4 核一轮
  `start(1.673438) < contention(1.673542) < done(1.677748) < contention(1.678053)`；
  失败过程中曾出现 contention 紧邻 start 之前 20 µs 的合法调度，处理见 §5）。
- 14-E scenario 4 每轮覆盖 `concurrent pre-submit failure cleanup PASS`、
  `wait-timeout cancellation cleanup PASS`、`second-thread-create failure
  cleanup PASS`、`timeout-release handoff PASS`，`CONC_CPUS mode=5 ... actual
  CPU 0/1`。

## 3. KDMA-15：拆分调试内核构建与内存压力处置

### 3.1 组合调试内核失败根因（保留现场）

按指南先构造组合配置（`O_FULL`：Generic KASAN + PROVE_LOCKING +
DEBUG_ATOMIC_SLEEP + DMA_API_DEBUG + DEBUG_FS + DMATEST=m，LOCALVERSION=
`-kdma15`）。52-bit 与 48-bit VA 尝试均在同一位置失败（`prep-kasan-*.log`、
`prep-debug-*`、`prep-full-debug-memory-pressure-analysis.txt`）：

- 组合 debug kernel `Image` 文件 136 MiB、`image_size=0xa0f0000`（160 MiB）；
  KASAN 启动阶段从 memblock 分配约 52 MiB 影子页（13,342 × 4 KiB，见
  `prep-full-debug-52bit-nokaslr-memblock-debug.log`）。
- 256 MiB guest RAM 下 memblock 最大连续空闲仅剩 2 MiB 空洞
  `0x40000000..0x401fffff`；`stack_depot_early_init()` 在 KASAN 下将局部
  `entries` 设为 `1<<20`，`alloc_large_system_hash()` 因 16/8/4 MiB 分配失败
  逐次回退到 2 MiB（131072 entries），但调用方仅在局部 `entries==0` 时才
  回取 `stack_hash_mask+1`，于是 `init_stack_table(1<<20)` 写 16 MiB
  `INIT_LIST_HEAD` 覆盖了 `0x40200000` 起的 kernel Image，导致异常向量循环
  （`-d int` 显示 `_printk` 处 Undefined Instruction；QEMU monitor 显示
  Image 区间被自指 list_head 覆盖）。这是 Linux 7.4-rc7 stackdepot 在
  KASAN + 低内存分配回退时的内核缺陷，非 provider 缺陷。
- 结论：256 MiB 下不启动组合 debug，而是按指南允许的拆分方式构建两个独立
  profile；不修改 guest RAM 大小、DTB 内存范围、DPI_RAM/DMA 路由或 provider。

### 3.2 拆分 profile 配置与构建

1. **`O_KASAN`（profile `debug-kasan`）**：基于 release `.config`，
   `DEBUG_KERNEL`, `DEBUG_FS`, `KASAN`, `KASAN_GENERIC`, `KASAN_OUTLINE`,
   关 `KASAN_INLINE`, `DMATEST=m`, `LOCALVERSION=-kdma15`；olddefconfig 自动
   选中 `KASAN_STACK=y`、`KASAN_VMALLOC=y`、`STACKDEPOT_ALWAYS_INIT=y`、
   `SLUB_RCU_DEBUG=y`；未启用 PROVE_LOCKING/LOCKDEP/DMA_API_DEBUG
   （`prep-kasan-diffconfig`、`prep-kasan-kernel.config`）。`Image` 122 MiB，
   SHA-256 `c43c94c03c9a845a5c9ebdde5bba811cbe7d537067c49b75ba1422d487dae38c`；
   `vmlinux` SHA-256
   `7d5d928f6e86d9ecd945651d210b53cc5388d7c0e569b71a7ab3c752cc508584`
   （路径与哈希见 `build/debug-kasan/VMLINUX-PATH-SHA256.txt`）。
2. **`O_LOCK`（profile `debug-lockdep`）**：基于 release `.config`，
   `DEBUG_KERNEL`, `DEBUG_FS`, `PROVE_LOCKING`, `DEBUG_ATOMIC_SLEEP`,
   `DMA_API_DEBUG`, `DMATEST=m`, `LOCALVERSION=-kdma15`；olddefconfig 自动
   选中 `LOCKDEP/DEBUG_LOCK_ALLOC/DEBUG_SPINLOCK` 等，KASAN 关闭
   （`prep-lock-diffconfig`、`prep-lock-kernel.config`）。`Image` 59 MiB，
   SHA-256 `18cdbd29c4f81050178e93aba1073703915d0ade8e2132fd843c2deabcb2cdbe`；
   `vmlinux` SHA-256
   `7004627d51aa1dee3fe96e15697ee64d0d636bc0e3c0ff342fc6e91133969066`。
3. **KASAN-only 仍 OOM 的处置**：
   - KASAN-only `Image` 启动后在 initcall 阶段连续 OOM（`pci_ecam_create`
     ioremap 256 MiB ECAM、`physmap_flash_probe` ioremap FLASH 均触发
     `__kasan_populate_vmalloc` 影子分配；2 核时 `slab_late_init` 也 OOM，
     且 `panic=-1` 重启循环）。保留日志；
   - 为 256 MiB 下完成 KASAN 重放，debug KASAN 使用由同一 per-N DTB 派生、
     仅把 `/pcie@10000000` 与 `/flash@0` `status="disabled"` 的 debug DTB
     （`dtb/virt-N-debug.dtb`；CPU 拓扑、内存 `0x40000000/0x10000000`、
     vcore 节点 `0xe000000/0x10000`、interrupts `<0 48 4>`、PSCI 均不变）；
   - kernel cmdline 仅 debug profile 追加 `loglevel=7
     earlycon=pl011,0x09000000`，KASAN 再加 `cma=0`（关闭 32 MiB CMA 保留，
     释放给 normal zone；`Memory: ... cma-reserved` 归零后 2/4 vCPU 均稳定）。
   - release 与 debug-lockdep 使用标准 `dtb/virt-N.dtb` 和原始 release
     cmdline（lockdep profile 仅追加 loglevel/earlycon）；所有 1/2/4 DTB 均
     经 `validate_dtb()` 校验 CPU 数、PSCI、vcore compatible/reg/irq。
4. **模块**：每 profile 用对应 O 树在独立源码副本重新构建
   `vcore_dma.ko` / `vcore_dma_test.ko` / `vcore_irq_inject.ko`，并使用该 O
   树的 `dmatest.ko`；4 个模块 vermagic 均为
   `7.4.0-rc7-kdma15-gd74658b96e25 SMP preempt mod_unload aarch64`。
   交叉 `nm` 检查：`debug-kasan` 的 provider 与 test 模块各有 8 个
   `__asan_*` 引用，`debug-lockdep`/release 为 0；实际运行文件的 SHA-256 见
   证据 `build/<profile>/module-sha256.txt` 与每例 `meta.txt`。

## 4. KDMA-15 验收矩阵与检测器证据

最终证据目录 debug 两个 profile 共 **78/78 PASS**，15-C **3/3 PASS**：

| ID | 范围 | 用例/轮次 | 结果 |
|---|---|---|---|
| 15-A | 每个 profile 1 vCPU | 13 组 R4 主用例（default/polled/16k/2threads、r2-01 注入、scenario 0–4、selftest lostirq/hwdelay、invalid-window）+ 可选 10 次 UART 复跑 = 23/ profile | 23/23 KASAN；23/23 LOCK，均 PASS（共 46 例，含 20 次 UART 复跑） |
| 15-B | 每个 profile 2/4 vCPU | 每拓扑：14-B dmatest 1 轮、scenario 5/6 各 2 轮（14-D）、scenario 0–4 各 1 次 = 8/ 拓扑 ×2 拓扑=16/ profile | 16/16 KASAN；16/16 LOCK，均 PASS（共 32 例） |
| 15-C | 固定样本与路径安全 | validator 57 个正/负样本；旧 R3 safety 3 项；新 KDMA safety 3 项 | 3/3 证据组 PASS（validator 57/57） |
| **合计** | | | **81/81 PASS** |

检测器实测证据（所有 39 个每 profile 用例均通过 validator 检测器断言）：

- **Generic KASAN**：UART 含 `KernelAddressSanitizer initialized (generic)`；
  before/after 快照均 `kasan_symbols_present=1`；模块 `nm` 有 `__asan_*`
  引用；所有 KASAN 用例日志中无 `BUG: KASAN`、`KernelAddressSanitizer:`、
  `Oops/BUG/WARNING/panic` 等 fatal 标记。
- **lockdep + DEBUG_ATOMIC_SLEEP**：UART 含
  `Lock dependency validator: Copyright (c) 2006 Red Hat, Inc., Ingo Molnar`；
  before/after 快照均 `lockdep_present=1 debug_locks=1 lockdep_bytes=1651`
  （`/proc/lockdep_stats` 完整扫描至 `debug_locks`）；无锁反转/递归/
  sleeping function/BUG/WARNING/panic 标记。
- **DMA API debug**：UART 含 `DMA-API: preallocated 65536 debug entries` 与
  `DMA-API: debugging enabled by kernel config`；before/after 快照均
  `dma_debug_present=1 dma_api_disabled=N dma_error_count=0
  dma_driver_filter=none`；`nr_total_entries=65536`、`num_free_entries`/
  `min_free_entries` 均保留起止值且有效（例如 before 65536/65536，after
  65534/65532 等全局统计波动，validator 只校验有效且 error_count=0，不把
  全局空闲条目波动当作驱动泄漏）。
- **15-C 负例（16 个新增样本 40..55 + 原 41 个保留，共 57 个）**：覆盖 CPU 数不符、同 CPU
  冒充跨核、IRQ target delta 缺失、XTERM barrier 错、缺 KASAN 初始化、debug_locks
  变 0、DMA 调试 disabled、DMA error_count 增加、KASAN 尾部截断、release
  profile 不误报未启用 KASAN、`--require-snapshots` 缺快照、UART 交错仍可
  解析等；另新增脚本路径安全 3 项负测，全部符合预期。

KASAN/LOCK 的 15-A/15-B 均覆盖正常、错误 cookie、unmap、取消、解绑/重绑、
并发 drain、cleanup、跨核提交/IRQ、跨核终止与恢复路径；两个 profile 均保留
10 次可选 UART 复跑（本机测得 lockdep r8 出现内核 printk 与 init 写交错，
修补 validator 时间戳提取后 final4 全部 10/10 通过）。

## 5. 过程中失败与修复（均保留现场）

1. **组合 debug 启动失败**：见 §3.1；保留 `O_FULL`、`prep-*` 配置/日志/
   memblock 调试日志；按指南拆分 KASAN 与 lockdep+DMA API debug。
2. **KASAN 2/4 vCPU OOM**：保留 OOM 日志；采用 debug DTB 禁用未用 PCIe/FLASH
   节点 + `cma=0` + `loglevel=7/earlycon`；未改内存大小/范围/provider。
3. **selftest-hwdelay KASAN 首探成功**：debug 下首探在 1 ms 内完成；按 R4
   配置补回 `SV_ARGS` `TLUL_MEM_DELAY_CYCLES=1000`，首探超时失败、重试 20 s
   成功。
4. **validator 对 SMP scenario 3 的 contention 计数过严**：
   - 第一次全量 `...-final` 失败于 `release-2cpu-...-concurrent-release-r3`：
     多核下出现 2 条 `serialized behind active drain caller`（内核
     `dma_release_channel()` 先 `device_synchronize()` 再
     `device_free_chan_resources()`，加上 remove 的 synchronize；两个
     waiter 属合法竞争）。修改 validator：单核仍严格 1 条，SMP 允许 1..2
     条并保留唯一 barrier start/done、start<done、status=0x2；
   - `...-final2` 4 核 r1 出现 contention 在 barrier start 之前 20 µs（第二
     caller 在 holder 已持有 `sync_lock` 但尚未进入 barrier copy 时记录）；
     修改 validator：SMP contention 须位于唯一 barrier 窗口 ±50 ms 邻接范围
     （单核严格 start<contention<done 不变），保留 29/32 等负例拒绝。
5. **validator 对 UART 交错过严**：`...-final3` 的 lockdep r8 中
   `VCORE_DMA_SELFTEST: PASS` 行前缀与 `[VCORE_LINUX_INIT] finit_module ...`
   交错（同一物理行含两个输出），`line_ts` 原只匹配行首时间戳导致
   `pass_ts=None`。修改 `line_ts` 在行内任意位置查找 `[ 秒.微秒]` 时间戳，
   并增加回归样本 `55_interleaved_selftest_pass`；final4 复跑通过。
6. 所有失败目录（`pi-kdma14-15-20261221-final`、`final2`、`final3`）原样保留，
   最终交付为 `final4`。

## 6. 未覆盖项与限制

- **组合 debug 未验证**：`Generic KASAN + lockdep + DMA_API_DEBUG` 同内核未在
  256 MiB 下跑通（§3.1 已定位为 stackdepot 低内存回退与 KASAN 内存压力）；
  KASAN 与 lockdep/DMA API debug 已在拆分 profile 分别完整重放，但不能宣称
  三者组合同跑通过。
- KASAN profile 的 debug DTB 禁用了 `/pcie@10000000` 与 `/flash@0` 节点，并
  使用 `cma=0`；release 和 debug-lockdep 使用标准 DTB/原始内存配置。未改
  guest RAM 大小、内存基址、vcore MMIO 窗口、DMA range、DPI_RAM 路由。
- 源机 VCS/UVM 22/22 及 `vcore-sync-test`/`dma-vplan-smoke`/`dma-route-test`/
  perf 基线未在目标机重跑（目标机无 VCS/UVM 源码；源机旧证据未改）。
- `KDMA-14` 范围保持单设备单通道 MEMCPY/异步；未扩展 SG/IOMMU/多 AXI ID/
  多设备；`perf` 基线、多 QEMU 共享 shm 等仍为后续 backlog。
- `dmatest` polled 会内部 terminate_sync，未与并行提交混跑；所有测试为静态
  initramfs，无 shell/完整 Buildroot rootfs。

## 7. 复跑命令

### 7.1 构建两个拆分调试内核（目标机已有 O 树时可直接复用）

```bash
export HANDOFF_ROOT=<legacy-handoff-root>
H=$HANDOFF_ROOT
L=$LINUX_SRC
B=$H/.build/linux-build
TC=$H/.build/toolchain-aarch64
export PATH="$TC/usr/bin:/usr/bin:/bin:$PATH"
export LD_LIBRARY_PATH="$TC/usr/lib/x86_64-linux-gnu"

# KASAN profile
O_KASAN=$(mktemp -d "$H/.build/linux-kdma15-kasan-XXXXXXXX")
cp "$B/.config" "$O_KASAN/.config"
"$L/scripts/config" --file "$O_KASAN/.config" -e DEBUG_KERNEL -e DEBUG_FS \
  -e KASAN -e KASAN_GENERIC -e KASAN_OUTLINE -d KASAN_INLINE \
  -m DMATEST --set-str LOCALVERSION -kdma15
make -C "$L" O="$O_KASAN" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld olddefconfig
make -C "$L" O="$O_KASAN" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld -j20 Image
make -C "$L" O="$O_KASAN" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld modules_prepare
cp "$O_KASAN/vmlinux.symvers" "$O_KASAN/Module.symvers"
make -C "$L" O="$O_KASAN" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld -j20 drivers/dma/dmatest.ko

# LOCKDEP + DMA_API_DEBUG profile（用另一个新目录 O_LOCK）
O_LOCK=$(mktemp -d "$H/.build/linux-kdma15-lock-XXXXXXXX")
cp "$B/.config" "$O_LOCK/.config"
"$L/scripts/config" --file "$O_LOCK/.config" -e DEBUG_KERNEL -e DEBUG_FS \
  -e PROVE_LOCKING -e DEBUG_ATOMIC_SLEEP -e DMA_API_DEBUG -d KASAN \
  -m DMATEST --set-str LOCALVERSION -kdma15
# 同上 olddefconfig / Image / modules_prepare / cp symvers / dmatest.ko
```

### 7.2 运行 KDMA-14/15 全矩阵（默认新建唯一 EVID）

```bash
PREP_RUN=$HOME/uvm-cosim/logs/pi-kdma14-15-mnAtiaRW \
DEBUG_KASAN_O="$O_KASAN" KASAN_IMAGE="$O_KASAN/arch/arm64/boot/Image" \
DEBUG_LOCK_O="$O_LOCK" LOCK_IMAGE="$O_LOCK/arch/arm64/boot/Image" \
  "$H/uvm-qemu-cosim-full/linux-driver/tests/run_kdma14_15_acceptance.sh" \
  --group all --profile all --release-repeat 3 --release-xcore 10 \
  --debug-xcore 2 --uart-repeat 10
```

可选参数：`--profile release|kasan|lock`、`--group release|kdma15a|kdma15b|kdma15c`、
`--only REGEX`、`--dtb-dir DIR`、`--initramfs-dir DIR`、`--evid EMPTY_DIR`
（非空目录拒绝 rc=2）。

### 7.3 验证器与脚本安全自测

```bash
OUTDIR=/tmp/kdma-validator "$H/uvm-qemu-cosim-full/linux-driver/tests/test_log_validator.sh"   # 57 cases PASS
"$H/uvm-qemu-cosim-full/linux-driver/tests/test_script_safety.sh" /tmp/kdma-safety-old          # 3/3 PASS
"$H/uvm-qemu-cosim-full/linux-driver/tests/test_kdma_script_safety.sh" /tmp/kdma-safety-new     # 3/3 PASS
```

## 8. 交付物与清单

- 报告：本文件；包内副本
  `docs/kdma14-15-report.md`，证据说明
  `docs/kdma14-15-evidence.md`；外层副本
  `$HOME/uvm-cosim/KDMA-14-15-REPORT-2026-12-21.md`。
- 源码差异：`EVID/KDMA-14-15-SOURCE-DIFF.patch`（对比 R4/R5 基线 source 与本轮
  `vcore_dma.c`/`init.c`/`check_linux_log.py`/`run_linux_dma_test.sh`/
  `tests/` 的完整统一 diff；`vcore_dma.c` diff 为 0 行）。
- 逐例日志：`EVID/cases/<profile>-<N>cpu-<case>-r<round>/` 下保存
  `qemu.argv.txt`、`run-meta.txt`、`expected.txt`、`meta.txt`、`run.log`、
  `uart.log`、`sv.log`、`snapshots.txt`、`initramfs.txt`、
  `initramfs.cpio.gz`（实际运行 initrd 副本与 SHA-256）。
- 构建/配置/基线：`EVID/build/`、`EVID/dtb/`、`EVID/paths.txt`、
  `EVID/SUMMARY.md`、`EVID/commands.log`。
- SHA-256 清单：`EVID/EVIDENCE-MANIFEST.sha256`（相对路径，算法见
  `EVID/SUMMARY.md` / 证据说明；自检 `sha256sum -c --quiet`），清单文件本身
  的 SHA-256 记录在
  `$HOME/uvm-cosim/KDMA-14-15-MANIFEST-HASH.log`。
- 旧证据/基线哈希：`EVID/build/R5-BASELINE-HASHES.log`、
  `$HOME/uvm-cosim/KDMA-14-15-BASELINE-HASHES.log`。
