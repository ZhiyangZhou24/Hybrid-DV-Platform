# AXI-18 / H01：多实例隔离（首版）

实现：`scripts/axi_instance.py`（配置生成 + 独占锁 + 清单清理）、`sim/tests/axi18_instance_holder.py`、`sim/tests/test_axi18_instance_isolation.py`、`sim/tests/axi18_real_multi_test.py`。入口：`make axi-instance-isolation-test`（配置/锁/身份/回滚/持久化会话身份/残留备份归属 73 项，不依赖 QEMU 资产）与 `make axi18-real-multi-test`（真实双 QEMU+SV/Verilator，17 项），均已纳入 `make axi-core-check`。

## 1. 实例配置（QEMU/SV 同一权威配置）

`InstanceConfig.build(name, root, dev_id, bridge, ram, socket, log_dir, ...)` 一次生成并校验：

- 唯一实例名：`[A-Za-z0-9][A-Za-z0-9_.-]{0,63}`，拒绝空名/路径穿越/空格；
- 独立资源路径（默认 `<root>/<name>/` 下）：`bridge.shm`、`ram.bin`、`bridge.sock`（真实 Unix domain socket）、`logs/qemu.log`、`logs/sv.log`、`logs/uart.log`、`instance.json`、manifest 临时/备份路径（`.a18-<hash>.tmp/.bak`）及 base/log 目录；**完整资源清单**均经规范化、互异/嵌套/别名校验，拒绝 `bridge==ram`、`bridge==qemu_log`、`bridge` 落在 `log_dir`、目录/文件碰撞等；socket 最终与 staging 路径长度均限制 <100；路径别名（symlink、`..` 相对路径、已有 hardlink 同 inode）均拒绝；
- 地址映射来自 `platform/address-map.json`（调用 `hdvsoc_platform.validate_map`）：记录 `address_map_sha256`、`ram_base=0x40000000/ram_size=0x10000000`、`proxy_base=0x0e000000/proxy_size=0x10000`；
- **同一配置导出 QEMU 与 SV 参数**：
  - `qemu_resource_args()`：`-object memory-backend-file,id=ram,size=...,mem-path=<ram>,share=on`、`-global axi-proxy.shm-path=<bridge>`；
  - `sv_plusargs()`：`+DPI_SHM=<bridge> +DPI_RAM=<ram> +DPI_RAM_BASE=... +DPI_RAM_SIZE=... +DPI_DEV=...`；
  - `to_env()`：`AXI18_*`、`DPI_SHM`、`DPI_RAM`、`DPI_RAM_BASE/SIZE` 等；
  - CLI：`python3 scripts/axi_instance.py generate --name NAME --root DIR [--json FILE] [--env FILE]` 可输出同一配置，供启动脚本逐步迁移使用。
- 清单 `instance.json` 记录配置、owned paths、pid、创建时间、QEMU/SV 参数、env、签名与锁标签。

## 2. 独占所有权（初始化前加锁、持有至进程退出）

- **统一全局锁命名空间（CORE-R3-01）**：所有实例（不论 `root` 在哪）共享同一个 per-user 全局锁目录 `$TMPDIR/hdvp-axi18-locks-<uid>`（不随实例 root 或实例级环境变化）。`initialize()` 在写入任何资源前获取并持有：
  - 全局实例名锁（同名跨 root 也拒绝）；
  - 完整资源清单（bridge、ram、socket、qemu/sv/uart 日志、manifest、manifest stage/backup、bridge/ram/socket/logs stage/backup、base_dir、log_dir）的规范化路径 hash 锁；
  - 已存在资源的 inode 锁（`dev:ino`，覆盖跨路径 hardlink 别名）；提交创建的新文件还会补取 inode 锁，冲突则回滚。
- 锁获取顺序固定（name 优先，随后路径锁按 hash 排序、inode 锁排序），失败时释放已获取锁并抛 `InstanceConflict`，**不创建/清空/修改任何资源文件**；同名冲突、不同 root 或同 root 复用任一 bridge/RAM/socket/日志/manifest/临时/备份/路径别名均拒绝。
- 锁 FD 保持打开直到 `cleanup()`/进程退出；异常退出（SIGKILL/崩溃）由内核自动释放 flock，不需手工清 stale lock；正常 `cleanup()` 仅在核对当前文件身份后删除本实例 manifest 列出的最终资源文件（bridge/RAM/socket/已知日志/manifest/空目录），不删除全局锁文件，不触碰其他实例文件。
- **文件身份与会话校验（CORE-R4-02）**：每次 `initialize()` 生成唯一 `session_id`，并在提交前记录全部已安装资源（含 manifest/socket）的 `(dev, ino, 文件类型)` 身份；manifest 同时记录 `preexisting_identity`（备份旧文件身份）。在线 `cleanup()` 与离线 `cleanup_from_manifest()` 均在删除前逐个核对当前清单文件身份；离线清理在持有锁后重新读取 manifest 校验会话/身份未变。
  - 身份/会话不匹配（如路径被原子替换成另一个文件、hardlink/新 inode、manifest 被替换/篡改）时：**不删除任何文件**，保留 manifest 与全部资源，返回 `status=CONFLICT`（含 `conflicts`、`preserved`、`retryable=true`）；CLI 返回 3 并输出冲突。移除/恢复外来文件后可重试清理。
  - 旧 manifest 重放（同路径新实例已写入新 inode/session）同样按身份不匹配拒绝，不误删新实例文件。
- **持久化会话身份（CORE-R5-02）**：仅靠 `(dev, ino, mode)` 无法区分同 inode 被 unlink 后重建的新文件。现在初始化/提交前在每个受管常规文件（bridge/RAM/qemu/sv/uart 日志/manifest）上写入扩展属性 `user.hdvp_axi18_session = hdvp-axi18-v1:<session_id>:<role>`（随 inode 跨 rename 保留；正常写入/截断/guest RAM 访问不改变；unlink+重建即使复用同 inode 也会被内核清空）；在线/离线清理在身份匹配后还必须核对 xattr 精确相等，缺失/不可读/不匹配时返回 CONFLICT 并保留全部文件（fail closed）。Unix socket 不能设置 user xattr，故为每个已安装 socket 建立同 inode 的锁定硬链接所有权锚点 `.a18-<hash>.pin`：锚点存在使旧 inode 无法被回收复用（即使离线 unlink+重建也得到不同 inode），清理前核对锚点存在且与记录的 socket 身份一致；无旧锚点或所有权锚点不匹配时拒绝 preflight/返回冲突；旧实例异常退出留下的 stale socket+pin 在重启时允许安全备份/替换并在失败回滚时恢复，预存无关 pin 路径受保护拒绝。
- **残留备份归属校验（CORE-R6R7-01）**：仅当提交后备份删除失败（真实残留）时，才为备份 inode 建立同 inode 硬链接归属 pin `.a18-<hash>.bak.pin`（不设置/修改预存文件的内容或 user xattr；正常提交和提交前回滚路径完全不创建该 pin）。在线/离线清理要求 `.bak` 与其备份 pin 同时存在且身份都等于记录的 `preexisting_identity` 才允许删除；正常提交后 `.bak` 已删除再被重建的无关文件（即使复用同 inode）因缺少备份 pin 返回 CONFLICT（`backup_ownership_pin_missing`）并保留；真实残留被替换、pin 缺失或被替换均返回 CONFLICT 并保留；残留未变时两种清理模式均清理备份+pin 并可重试。
- **初始化事务、明确不可逆提交点与失败回滚（CORE-R3-03 + CORE-R4-01）**：`initialize()` 先做完整 preflight（已有文件类型/目录/父路径/预存临时路径保护并记录旧文件身份），再把新 bridge/RAM/socket/logs/manifest 全部写入锁定的 stage 临时路径；manifest 在 staging 末尾记录所有已安装资源身份（含自身 stage inode）与旧文件身份；提交时先把已有最终文件原子 rename 到锁定备份路径，再 rename stage→final，补取新 inode 锁，并逐个验证已安装身份。
  - **不可逆提交点**：在 `after_commit` 故障点通过、所有最终资源已安装且身份验证通过之后声明（`_commit_point_reached=True`）。此前任何失败完整回滚：仅恢复本次已备份的既有文件（原 inode/内容/类型），仅删除本次创建的最终文件/stage/backup/空目录；预存文件与预存目录绝不触碰；预存 stage/backup 路径 preflight 拒绝；失败均释放全部锁，可立即重试。
  - **提交点之后**删除旧备份失败**不再回滚**：保留全部新提交资源，旧备份仍在（不会出现新旧都消失的路径），残留记录到 `cfg.residual_backups()` / `status()["residual_backups"]`；`cleanup()`/离线清理在核对旧文件身份后重试删除残留备份。逐角色注入备份 unlink 失败测试验证 7 个最终资源均存在且为新内容、失败备份仍含旧原文、cleanup/retry 可清理。
  - 测试可设置 `cfg._fault_hook` 在 `preflight`、`dirs_ready`、`stage_*`、`before_commit`、`backup_*`、`install_*`、`lock_*`、`after_commit` 共 32 个阶段注入故障。
- 离线清理：`python3 scripts/axi_instance.py cleanup --manifest <instance.json>` 先非阻塞获取同一组全局锁（仍被活动实例持有则抛 `InstanceConflict`，CLI 返回 3 且不修改文件）；持锁后重新读取 manifest 并校验 session/身份，再核对每个当前资源身份；全部匹配才清理最终资源及身份匹配的残留备份，冲突时返回 `status=CONFLICT`/CLI 3 且保留所有文件作为重试依据。
- 重启：异常退出后同名/同路径重新 `initialize()` 获取锁后安全备份/替换 stale bridge/RAM/socket/logs/manifest 并写入新签名，其他并行实例不受影响。

## 3. 验证（`sim/tests/test_axi18_instance_isolation.py`，73 项 PASS）

1. 配置生成：两实例路径全不同、地址映射 hash/base/size 一致、QEMU/SV 参数来自同一 bridge/RAM、非法名/重复路径拒绝。
2. 并行两组不同数据签名实例：各自 bridge、RAM 前后 8B 签名、日志、真实 Unix socket 内容/类型与签名独立，均存活。
3. 同名冲突：第二初始化方（不同路径）被 `InstanceConflict` 拒绝，不创建新路径，活动实例文件 hash 不变且存活。
4. 同路径冲突：复用 bridge / RAM / socket / log_dir 均拒绝且不触碰活动实例。
5. 活动实例清理冲突：`cleanup --manifest` 返回 3/Conflict，不修改活动文件。
6. 并行清理：清理 B 只删除 B 资源，A 存活且文件 hash 不变。
7. 异常退出：SIGKILL C 后 A 数据/存活不受影响；`cleanup --manifest C` 在锁释放后成功且只清理 C。
8. 异常退出重启：SIGKILL 留下 stale bridge/RAM/socket 后同名重启成功，stale socket 重置、bridge/RAM 写入新签名且旧签名消失，A 不受影响；clean stop 后资源清理完整。
9. **CORE-R3-01 跨 root 冲突**：A 在 root1 活动时，B 在 root2 复用 A 的 bridge/RAM/socket/log_dir/qemu_log/manifest/manifest stage/bridge backup 全部被全局路径锁拒绝；同名跨 root 拒绝；A 文件 hash/存活不变；A 停止后同路径可重新初始化与清理；两 root 的 `lock_dir` 相同。
10. **CORE-R3-02 完整清单/别名**：B 复用 A 的 qemu/sv/uart 日志、manifest、manifest stage/backup、base/log 目录全部拒绝；13 类自身路径冲突（bridge=日志/manifest/临时/备份、log_dir=base/manifest、bridge 在 log_dir、bridge/ram/socket 相等）在 `build` 阶段拒绝；symlink/`..`/hardlink 自别名及活动实例 hardlink 别名拒绝；预存临时路径保护并拒绝；所有拒绝均未写资源且活动实例不变。
11. **CORE-R3-03 预存目录/sentinel**：bridge 同名目录+RAM sentinel 的初始化在 preflight 失败，目录/RAM sentinel 原样保留、无临时/日志/manifest 生成；移除目录后重试成功并清理。
12. **CORE-R3-03 分阶段故障注入**：对 32 个初始化阶段逐一注入异常；每例验证 7 个预存 sentinel（bridge/RAM/socket/logs/manifest）字节不变、无 stage/backup 残留、锁已释放、同一 config 重试成功并可清理。
13. **CORE-R4-01 备份清理失败**：逐个角色（7 角色）+ 全角色注入 `.bak` 删除失败：提交点后不回滚，全部最终资源仍为新安装内容、失败备份保留旧原文、无新旧双失路径；`residual_backups` 报告残留；cleanup 与重试初始化/离线清理成功。
14. **CORE-R4-02 在线/离线身份校验**：替换 bridge/manifest 后在线 `cleanup()` 与离线 `cleanup_from_manifest()` 均返回 CONFLICT、保留替换文件和其他资源/manifest；CLI 返回 3；移除外来替换后可重试清理。
15. **CORE-R4-02 清单重读/旧清单重放**：持锁后 manifest 被改写触发 `manifest_changed_after_lock` 冲突并保留资源，恢复后可清理；旧 manifest 重放针对新实例新 inode/session 返回 CONFLICT，新实例文件全部保留，随后用当前 manifest 正常清理。
16. **CORE-R5-02 正常写入与同 inode 重建**：RAM/bridge/日志正常运行时写入后在线/离线清理仍 CLEANED（不依赖 mtime/hash）；bridge/RAM/日志/manifest `unlink` 后立即重建（复用同 inode）在线与离线清理均返回 CONFLICT（`session_marker_missing`）并保留替换文件及其他资源/manifest/pin；移除外来替换后可重试清理成功（CLI 返回 3）。
17. **CORE-R5-02 socket 锚点/预存 pin/xattr 缺失 fail closed**：socket unlink+重建得到不同 inode（旧 inode 被 pin 锚定），cleanup CONFLICT 保留新 socket 与 pin，移除后可清理；预存无关 pin 路径 preflight 拒绝且原样保留，移除后重试成功；删除 RAM xattr 后 cleanup CONFLICT 保留全部文件（`session_marker_missing`），移除不可确认文件后离线清理完成。
18. **CORE-R6R7-01 残留备份归属**：正常提交后 `.bak` 路径重建无关文件（同 inode 复用）在线/离线 cleanup 均 CONFLICT（`backup_ownership_pin_missing`）并保留替换文件/manifest，移除后可重试清理；真实残留未变时在线/离线清理成功并删除 backup+pin（预存文件 user xattr 不变）；真实残留被替换（新旧 inode 因 pin 不同）在线/离线 CONFLICT 保留替换文件与 pin，移除后重试清理成功；残留 pin 缺失 CONFLICT 保留备份、恢复 pin 后清理成功；提交前故障回滚恢复预存文件且不改变其 user xattr、无 `.a18-*` 残留。
19. 启动脚本盘点静态检查：活动 AXI/QEMU 启动脚本无 `pkill`/`killall`，且使用 `mktemp` 唯一路径或共享 `sim_supervisor.py`。

## 4. 启动/清理脚本盘点（H01）

| 启动脚本 | bridge/RAM 路径 | 日志/临时目录 | 退出/清理 |
|---|---|---|---|
| `examples/bidirectional_axi/linux/run_linux_axi11_test.sh` | `mktemp` 独立 `$WORK/bridge` | `mktemp` `$WORK` + `LOGDIR` | `sim_supervisor.py`（PGID 清扫，Linux wait/wait-sv）；资产目录只读 |
| `examples/bidirectional_axi/linux/test_linux_early_exit.sh` | 同上 + 独立 `WORK/early-logs` | 独立 `WORK` | 同上 + 负例验证 |
| `examples/bidirectional_axi/run_axi_dma_example_verilator.sh` | `mktemp` `$WORK/bridge-$mode` | `mktemp` `$WORK` | `sim_supervisor.py`（terminate-qemu） |
| `sim/run_axi_soc_verilator.sh` | `mktemp` `$WORK/bridge` | `mktemp` `$WORK` | `sim_supervisor.py`；真实 QEMU |
| `sim/run_axi_bidir_verilator.sh` | `mktemp` `$WORK/bridge` | `mktemp` `$WORK` | `sim_supervisor.py` |
| `sim/run_axi_backend_verilator.sh` | `mktemp` `$RUN/bridge` | `mktemp` `$WORK` | `sim_supervisor.py`（paused QEMU） |
| `sim/run_axi_soc_mmio_verilator.sh` | `mktemp` `$RUN/shm` | `mktemp` `$WORK` | `sim_supervisor.py`（paused QEMU） |
| `sim/run_reverse_async_qemu.sh` | `mktemp` `$WORK/bridge` | `mktemp` `$WORK` | `sim_supervisor.py` |
| `sim/run_axi_core_verilator.sh` | `mktemp` `$WORK/run-<scen>/shm` 每场景唯一 | `mktemp` `$WORK` | 仅清理本脚本记录的 PIDs + `$WORK` |
| `linux-driver/run_linux_dma_test.sh` | `/dev/shm/uvm-linux-test.XXXXXX/{ram,bridge}` | `mktemp` `/dev/shm/uvm-linux-test.*` + `LOGDIR` | `sim_supervisor.py`（terminate-sv）仅清理 `$WORK` |
| `sim/ddr_share_test.py` | `/dev/shm/vcore_ddr_share_{ram,bridge}_<pid>_<ns>` | `mkdtemp` | 仅 unlink 本实例 SHM/RAM 路径；`stop_process` 仅自有子进程 |
| `sim/run_dma_verilator_qemu.sh` / `sim/dma_smoke.py` | 各自唯一 `/dev/shm` 路径（既有测试） | 独立日志 | 保持原实现，回归对照 |

说明：现有启动脚本已使用每实例唯一 `mktemp` 路径 + 共享 supervisor PGID 清理；AXI-18 新增 `axi_instance.py` 作为统一配置/独占锁/可审计 manifest 的新接口，后续新启动器应直接调用 `generate`/`to_env()`/`qemu_resource_args()`/`sv_plusargs()`，并在需要强制同名/同路径冲突拒绝时使用 `InstanceConfig.initialize()`。旧脚本保留兼容，不在本轮重写。

## 5. 真实多实例 QEMU + SV/Verilator 接入（`make axi18-real-multi-test`，17 项 PASS）

`sim/tests/axi18_real_multi_test.py`（已纳入 `make axi-core-check`）：

- 用 `InstanceConfig` 为每个实例分配独立全局锁/会话/manifest/bridge shm/RAM 文件/Unix socket/日志（qemu/sv/uart）；Verilator 构建一次共享二进制，各实例独立启动真实 QEMU（`memory-backend-file,mem-path=<RAM>,share=on`、`-global axi-proxy.shm-path=<bridge>`）与 `axi_soc_tb`，经 `sim_supervisor.py` 管理进程组；guest 以不同编译期描述符/期望 XOR/签名字符串区分。
- **在途事务双实例屏障（CORE-R5-01 修复，`+INFLIGHT_GATE=<file>`）**：`axi_soc_tb.sv` 在 DUT 已接受 forward START AW/W（forward B 未返回，`master_bridge_inflight=1`）且 DUT 反向 AR 已发起但**尚未握手**时（`rev_arvalid=1`）阻挡反向 AR 通道并输出 `AXI_SOC_INFLIGHT_READY` 屏障标记；host 必须等两个实例都到达屏障（各日志无 PASS/`VCORE_FINISH`/`AXI_SOC_BARRIER_DELTA`/`AXI_SOC_INFLIGHT_RELEASED`、无 guest PASS，屏障计数为 `fwd_aw=1 fwd_w=1 fwd_b=0 fwd_ar=0 fwd_r=0 rev_ar=0 rev_r=0 backend=0 bridge_inflight=1 result=0x00000000 finished=0`）后才通过创建 release 文件放行；放行后测试平台校验新增的 forward B/AR/R 完成、反向 AR/R 握手、IRQ rise/fall、结果和 `AXI_SOC_BARRIER_DELTA`，并拒绝屏障前的任何完成/PASS（`real_parallel_reject_prefinished_pass` 负向验证）。
- **并行正常**：两实例先同时在途屏障等待（双方 supervisor/QEMU/SV 存活），再同时放行；双方各自 PASS，SV 日志 barrier→release→FINISH→delta→PASS 顺序正确，计数从屏障的未完成状态各自新增 `d_fwd_b=1 d_fwd_ar=1 d_fwd_r=1 d_rev_ar=1 d_rev_r=1 d_irq_falls=1`、`result=0x33333333`/`0xCCCCCCCC`；UART 各有自己 `GUEST_AXI18_SIG` 且不串扰；RAM 偏移 0 各有对应 guest 描述符数据、文件/路径/inode 独立；supervisor 双方组清理完整、无残留进程；正常 cleanup 身份校验通过并删除各自文件。记录 `EVENT` 时间戳顺序与 `BARRIER_COUNTS`/`POST_RELEASE` 计数。
- **单实例异常退出/另一实例继续**：两实例均在途屏障等待（未完成 forward B + pending reverse AR，屏障计数如上，无 PASS/FINISH/guest 结果）→ 先确认双方存活及屏障状态，定位并 SIGKILL 失败实例 QEMU 子进程 → 等失败实例 supervisor 退出（非零 `reason=qemu_error`，QEMU/SV 组清理完整，全部 PID 已死，日志无 PASS/FINISH/guest PASS），**确认失败实例退出且未创建其门后才**放行成功实例；成功实例在放行后新增反向 AR/R 握手、forward B/AR/R 完成、IRQ rise/fall、结果校验、`VCORE_FINISH code=0`、guest PASS/签名；`real_abnormal_event_order` 校验 `barrier < kill <= failA_exit <= holdB_release < holdB_pass`。拒绝预先完成的 PASS（日志快照 + marker 顺序 + post-release helper）。模拟失败实例 owner 退出释放锁后，`cleanup_from_manifest` 身份校验通过仅清理失败实例文件，成功实例文件 hash 全部不变。
- **重启**：失败实例同名/同路径重新初始化（新 session/签名/guest 结果 `0xFFFFFFFF`）并运行 PASS；成功实例文件仍保持不变；最后两实例均正常 cleanup。
- 复跑：`source env.sh && make axi18-real-multi-test`。

## 6. 复跑

```bash
source env.sh
make axi-instance-isolation-test
make axi18-real-multi-test
make axi-core-check
```
