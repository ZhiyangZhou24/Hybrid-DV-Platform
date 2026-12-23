# KDMA-14 / KDMA-15 证据索引与校验说明

2026-12-21 · 对应报告：`docs/kdma14-15-report.md`（外层
`$HOME/uvm-cosim/KDMA-14-15-REPORT-2026-12-21.md`）

## 1. 证据根

最终独立证据目录：

```
$HOME/uvm-cosim/logs/pi-kdma14-15-20261221-final4/
```

- `cases/`：116 个用例目录
  - KDMA-14 release：35 个
    - `release-{1,2,4}cpu-kdma14a-dmatest-default-r1`（3）
    - `release-{2,4}cpu-kdma14b-dmatest-irq-r{1,2,3}`（6）
    - `release-{2,4}cpu-kdma14c-dmatest-{polled,16k}-r1`（4）
    - `release-{2,4}cpu-kdma14d-xcore-submit-irq-r1`（2，10 轮/例）
    - `release-{2,4}cpu-kdma14e-xterm-terminate-r1`（2，10 轮/例）
    - `release-{2,4}cpu-kdma14e-provider-{0,1,2}-r1`（6）
    - `release-{2,4}cpu-kdma14e-concurrent-release-r{1,2,3}`（6）
    - `release-{2,4}cpu-kdma14e-failure-cleanup-r{1,2,3}`（6）
  - KDMA-15 debug-kasan：39 个（15-A 13 个主用例 + 10 次
    `kdma15a-r4-02-uart-repeat-r1..r10`；15-B 2/4 vCPU 各 8 个）
  - KDMA-15 debug-lockdep：39 个（同上）
  - KDMA-15-C：`kdma15c-validator-selftest`（validator 57 samples）、
    `kdma15c-script-safety-r4`（原 3 项）、`kdma15c-script-safety-kdma`
    （新脚本 3 项）
- 每个用例目录包含：
  - `expected.txt`：matrix/profile/vCPU/round/mode/scenario/injection/
    xcore-rounds/threads/预期描述；
  - `meta.txt`：exit_code、result、timestamp、实际运行 Image/DTB/initrd/
    init/modules/QEMU/SIMV 的路径或 SHA-256；
  - `run.log`：验收脚本输出（含 validator 完整 stdout/判定与 UART tail
    失败信息）；
  - `uart.log`、`sv.log`、`qemu.argv.txt`、`run-meta.txt`；
  - `snapshots.txt`：从 UART 提取的 before/after SNAP 行（CPU/IRQ/KASAN/
    lockdep/DMA-API/uname）；
  - `initramfs.txt`：initrd 内文件清单、大小、SHA-256 与参数内容；
  - `initramfs.cpio.gz`：实际运行 initrd 副本（按 SHA-256 校验）。
- `build/`：
  - `release/`、`debug-kasan/`、`debug-lockdep/`：各 profile 的 `Image` 副本、
    `.config`、`System.map`、`kernelrelease.txt`、`kernel-relevant.config`、
    `PROFILE.txt`、`VMLINUX-PATH-SHA256.txt`、`vmlinux.symvers`、模块构建日志、
    `module-sha256.txt`、`vermagic.txt`、`nm-asan-*.txt`、`MODULE-BUILD.txt`；
  - `prep-*`：组合 debug 尝试的失败分析（`prep-full-debug-memory-pressure-analysis.txt`、
    `prep-full-debug-52bit-nokaslr-memblock-debug.log`、`prep-debug-52bit.config`、
    `prep-debug-52bit-boot-hang.log`）、KASAN/LOCK 配置差异与构建日志、
    `prep-R5-BASELINE-HASHES.log`、`prep-BASELINE-ENV.txt`；
  - 顶层 `R5-BASELINE-HASHES.log`、`BASELINE-ENV.txt`、`init-build.log`、
    `init-sha256.txt`。
- `dtb/`：`virt-{1,2,4}.dtb`、`virt-{1,2,4}-debug.dtb`、对应 `.dts`、
  `dtc-*.log`、`SHA256SUMS`、`README.txt`、节点状态文件。
  - debug DTB 仅将 `/pcie@10000000` 与 `/flash@0` 置 `status="disabled"`；
    CPU 数、PSCI、内存范围、vcore 节点均经脚本校验。
- `source/driver/`、`source/tests/`（含 11 份 fixtures）；最终源码与磁盘源码
  一致（本轮无后续代码改动）。
- `SUMMARY.md`（脚本生成的逐例表）、`commands.log`（构建与用例命令）、
  `paths.txt`（构建树/镜像/Prep 路径）、`KDMA-14-15-SOURCE-DIFF.patch`（R4/R5
  基线到本轮完整差异）。

## 2. 关键构建哈希（final4）

内核 `Image`（每个 EVID 内均保留副本）：

| profile | kernelrelease | Image SHA-256 | vmlinux SHA-256（路径见证据文件） |
|---|---|---|---|
| release | `7.4.0-rc7-gd74658b96e25` | `335aac2a3f7dd7595f048026326d048510a7285073b478eef3ac4e6e83f4fd5f` | `eefef03bc7eba65563df205b10ea9a48344e3052098205dd85315fec2077329c` |
| debug-kasan | `7.4.0-rc7-kdma15-gd74658b96e25` | `c43c94c03c9a845a5c9ebdde5bba811cbe7d537067c49b75ba1422d487dae38c` | `7d5d928f6e86d9ecd945651d210b53cc5388d7c0e569b71a7ab3c752cc508584` |
| debug-lockdep | `7.4.0-rc7-kdma15-gd74658b96e25` | `18cdbd29c4f81050178e93aba1073703915d0ade8e2132fd843c2deabcb2cdbe` | `7004627d51aa1dee3fe96e15697ee64d0d636bc0e3c0ff342fc6e91133969066` |

静态 init：`f97720f6ce041f1722329fbd9cfbf201990147fc4e1651737f91978bb3ffe3c3`。
QEMU：`4b1a7d8ec056ff74ec60e3b20104ecfac3bd6b0d194f07c2e81721a0ad0616bc`。
Vdma_qemu_tb：`a1646e7aa06d6d3e06fc4bc80b442213585a62d7fd77b334a8dcd716c1f05d31`。
provider 源码：`de967aa4ba9d78f9f0a55150288b6bf94d7e903857dda7d825c5492233fb724e`。

final4 模块 SHA-256（vermagic 均为
`7.4.0-rc7-kdma15-gd74658b96e25 SMP preempt mod_unload aarch64`；release 为
`7.4.0-rc7-gd74658b96e25 ...`）：

| profile | vcore_dma.ko | vcore_dma_test.ko | dmatest.ko | __asan refs provider |
|---|---|---|---|---|
| release | `f80b4ff84a9255235ea9818434032691701c5310219c8bdecff7b1b28b521bd4` | `76ce9b9e760187dac7f0760fff6b942ec1286d30e5e6fe056549636916a5d18e` | `2ab2d1f9926f29a70b8cd002845c6d523d476815ab4d5572d70e39b54628e056` | 0 |
| debug-kasan | `75486f3e947511780152478e11f93f7cd7b21c9da25b8726cd8d2378ec13db4b` | `289a60ebd540f330b1eec45ce0d3c89138337bb01957088a34208851ebb27375` | `f231975e145e9357ce693f5fd800953d1b7c37fe5095a116aefeef3c6220592d` | 8 |
| debug-lockdep | `48efd545c77f9f131d1999bdc0cb65741ea9e3c8bf7950d2f3f9d927cbda13b9` | `3e200f1edf6262e19e98f4c6fc74fa01993797052e9842f31a0dafbdb894a0a5` | `7a562c1e3d925f1801b9f8a8027979250a8d0b7c11aa878d859335f15ede812b` | 0 |

每个模块还保存 `vcore_irq_inject.ko` 哈希于 `module-sha256.txt`；每例实际运行的
文件哈希见 `meta.txt`。4 个模块均按每 profile 的独立 O 树、独立源码副本重新
构建；未将 release 模块装入 debug 内核。

## 3. 检测器证据定位

- KASAN：
  - 构建配置 `build/debug-kasan/kernel.config` / `prep-kasan-diffconfig`；
  - 模块插桩 `build/debug-kasan/nm-asan-vcore_dma.ko.txt`、
    `nm-asan-vcore_dma_test.ko.txt`（8 引用）；
  - 启动行 `KernelAddressSanitizer initialized (generic)` 见各 KASAN 用例
    `uart.log`；快照 `kasan_symbols_present=1` 见每例 `snapshots.txt`；
  - validator 对 39 例逐例检查无 `BUG: KASAN`/panic/Oops 等 fatal。
- lockdep/DMA-API：
  - 配置 `build/debug-lockdep/kernel.config` / `prep-lock-diffconfig`；
  - 每例 `snapshots.txt` 的 before/after：
    `lockdep_present=1 debug_locks=1 lockdep_bytes=1651`；
    `dma_debug_present=1 dma_api_disabled=N dma_error_count=0
    dma_driver_filter=none` 与 `nr_total_entries`/`num_free_entries`/
    `min_free_entries` 起止值；
  - 启动行 `Lock dependency validator: Copyright ...`、`DMA-API: preallocated
    65536 debug entries`、`DMA-API: debugging enabled by kernel config` 见
    `uart.log`。
- 15-C：
  - `cases/kdma15c-validator-selftest/samples/summary.log`（57 cases：
    原 41 + 新 16 含 40..55）；
  - `cases/kdma15c-script-safety-r4/run.log`、
    `cases/kdma15c-script-safety-kdma/run.log`（各 3/3 PASS）。

## 4. 失败现场与过程记录

- `logs/pi-kdma14-15-20261221-final/`：首次全量，失败
  `release-2cpu-kdma14e-concurrent-release-r3`（SMP 2 条 contention vs
  validator 旧严格 1 条）。
- `logs/pi-kdma14-15-20261221-final2/`：第二次全量，失败
  `release-4cpu-kdma14e-concurrent-release-r1`（contention 在 barrier start
  前 20 µs，validator 旧窗口要求）。
- `logs/pi-kdma14-15-20261221-final3/`：第三次全量，失败
  `debug-lockdep-1cpu-kdma15a-r4-02-uart-repeat-r8`（init 输出与 selftest
  PASS printk 同物理行，`line_ts` 旧实现只匹配行首导致 `pass_ts=None`）。
- `logs/pi-kdma14-15-mnAtiaRW/`：prep 目录，保存组合 debug 失败分析
  （`build/full-debug-memory-pressure-analysis.txt`、memblock 调试日志）与
  KASAN/LOCK 构建日志。
- 以上目录均未覆盖；`final4` 为全部修复后的最终通过证据。

## 5. 哈希、基线与清单自检

- 基线哈希记录：`build/R5-BASELINE-HASHES.log`、
  `$HOME/uvm-cosim/KDMA-14-15-BASELINE-HASHES.log`；
  旧四轮证据树哈希与本轮开始前一致（见报告 §1）。
- 规则：最终 manifest 采用相对路径：
  ```bash
  (cd "$EVID" && find . -type f ! -path ./EVIDENCE-MANIFEST.sha256 -print0 |
      LC_ALL=C sort -z | xargs -0 sha256sum > EVIDENCE-MANIFEST.sha256
   sha256sum -c --quiet EVIDENCE-MANIFEST.sha256)
  ```
- `EVIDENCE-MANIFEST.sha256` 本身 SHA-256 写入目录外
  `$HOME/uvm-cosim/KDMA-14-15-MANIFEST-HASH.log`；不要把清单/哈希
  写回已封存证据目录后再改文件。
