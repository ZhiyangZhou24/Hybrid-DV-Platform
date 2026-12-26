# ABI v4 opt-in 协议（AXI-12，R4 修复版）

日期：2026-12-26
实现：`shared/bridge_abi_v4.h`（头文件内联 API，C11 atomics，pthread 并发回归）
测试：`sim/tests/test_abi_v4.c`（`make abi-v4-test`，3758 checks）

## 1. 设计定位、兼容性与布局

ABI v4 是**独立共享内存文件上的 opt-in 协议**，不修改 `shared/bridge_abi.h`
的 v3 布局、`BridgeHeader` 大小或 v3 回归。默认平台仍走 ABI v3 全事务路径；
ABI v4 尚未接入 QEMU/DPI/`qemu_soc` 默认链路。

R4 修复保持现有共享内存布局/大小不变：

- `BridgeV4Header` = 27448B，`BridgeV4Payload` = 2336B，`BridgeV4Txn` = 96B，
  `BridgeV4Rsp` = 56B，`BridgeV4PayloadHandle` = 24B，`BridgeV4Event` = 48B。
- 描述符 `BridgeV4Txn` / `BridgeV4Rsp` 的原 `reserved` 32-bit 字段改名为
  `payload_lease`（偏移与大小不变），用于绑定 payload 租约/消费者交接令牌。
- payload 内 `owner`/`lease` 沿用原预留字段位置；payload `state` 使用高位
  所有权/锁标志，未锁定且由生产者持有的基础状态仍为精确 0..3。
- API 兼容性影响（仅 ABI v4 opt-in，未接入默认链路；ABI v3 零变化）：
  1. 带 payload 的 descriptor push 现在必须填写与 payload 匹配的
     `payload_lease`（分配 lease）；无 payload descriptor 必须保持
     `payload_slot=NO_PAYLOAD` 且 `payload_lease=0`。
  2. `bridge_v4_payload_release(h, handle, seq)` 语义收紧为**生产者入队前归还**；
     已入队或已被消费者 pop 的 payload 提前 release 返回
     `ERR_PAYLOAD_IN_USE=-18`，不会再被释放/复用。
  3. 新增消费者归还 API：`bridge_v4_payload_return(h, slot, gen, seq, token)`、
     `bridge_v4_payload_return_txn(h, &txn)`、`bridge_v4_payload_return_rsp(h, &rsp)`。
     pop 返回的 descriptor 中 `payload_lease` 为新的消费者交接令牌，消费者读取
     完成后必须用该 descriptor 调用 return。
  4. 分配租约上限从 32 位全空间收敛为
     `BRIDGE_V4_MAX_PAYLOAD_LEASE=0x7fffffff`：bit31 保留给消费者交接令牌
     （`BRIDGE_V4_PAYLOAD_TOKEN_BIT=0x80000000 | allocation_lease`），用于拒绝
     **未改写**生产者 descriptor 副本在 pop 后误用为归还参数（不是调用者身份
     认证；协作参与方禁止自行构造令牌，见 §1.1）；耗尽仍返回
     `ERR_LEASE_EXHAUSTED=-17` 并要求 restart 换代重置。
  5. 新增 `quiesce_restart` 兼容性说明：仍使用 `bridge_v4_restart(h,
     expected_generation, &new_gen)`。

## 1.1 可信进程协作模型（R5-01）

HDVP 当前假设 **QEMU、DPI/SV 桥接与测试/协调者属于同一可信协作域**，遵守单生产者/
单消费者队列约定、不任意改写共享控制字段、不伪造令牌。lease/token 机制的职责是：

- 管理 payload 生命周期（ALLOC/READY/QUEUED/CONSUMER/FREE）、确保旧 generation/
  旧 lease/旧句柄隔离、拒绝未 pop 提前释放、重复归还、同槽同 seq ABA 和**未改写
  生产者 descriptor 副本**的误用；
- **不承担恶意调用者的身份认证、权限隔离或防共享内存篡改**。本协议没有进程
  权限、capability、加密或调用者身份校验；任何能写共享内存参与方都可故意篡改
  控制字段。

协作契约明确禁止生产者自行构造/改写消费者令牌（例如给本地 descriptor 的
`payload_lease` 设置 bit31 或凭空调用 `payload_return`）；消费者负责在读取完成后
凭 pop 实际返回的原样 descriptor/token 显式归还一次。Codex R5 复现的
「生产者本地副本仅 `payload_lease |= bit31` 后调用 return 成功」属于**违反协作
契约的信任边界案例**：因为交接令牌由已知分配 lease 与固定高位构造，header 无法
证明调用者是否实际执行过 pop；该行为不是受支持的 API 用法，也不是安全隔离
缺陷，不在本轮通过认证/权限机制修复。R5 保留 R4 的正常路径与未改写副本/提前
release/重复 push/同 seq 新 lease 等误用负测，不新增加密或身份体系。

## 2. 核心结构与 payload 所有权生命周期（R4-01）

- 四套独立队列（depth=16、credit=16、独立 head/tail/pushes/pops）：
  `fwd_req_q`、`fwd_rsp_q`、`rev_req_q`、`rev_rsp_q`；请求/响应先取 credit，
  耗尽返回 `ERR_NO_CREDIT`，消费归还。
- 描述符：`BridgeV4Txn`（96B）、`BridgeV4Rsp`（56B），其中
  `payload_slot` + `payload_lease` 共同绑定具体 payload 分配。
- 事件环（64 项，48B/event）：`event_push` 必须传期望 generation；发布
  `event_tail` 前先更新 IRQ 摘要。

### 2.1 payload state 位定义

```text
bit31  LOCK_BIT        瞬态跨进程 slot spinlock
bit30  QUEUED_BIT      payload 所有权在 descriptor 队列中（READY|QUEUED）
bit29  CONSUMER_BIT    所有权已通过 pop 交接给消费者（READY|CONSUMER）
bits1..0 base state    FREE=0 / ALLOC=1 / READY=2 / RECLAIM=3
```

未锁定且未入队的生产者状态保持精确 `FREE/ALLOC/READY/RECLAIM`；`QUEUED` 与
`CONSUMER` 互斥并附着在 READY 上。`bridge_v4_payloads_free()`、quiesce ack 与
restart 只接受全部槽精确为 `FREE`。

### 2.2 生产者 → 队列 → 消费者 → 归还

1. **分配/提交（生产者）**：`payload_alloc(h, gen, beats, owner, &handle)`
   在 slot 锁内预占有界 lease（1..0x7fffffff），写 `owner/lease/gen/beats`；
   `payload_commit(h, &handle, seq)` 在 slot 锁内校验完整句柄后才写 seq 并
   发布 READY。此时 payload 由生产者持有；`payload_cancel` 仅可取消 ALLOC，
   `payload_release` 可在尚未入队时归还 READY 生产者 payload。
2. **入队（绑定 lease + 建立在途引用）**：`txn_push`/`rsp_push` 校验 descriptor
   静态字段，并对带 payload 的 descriptor 要求：
   - `payload_slot < PAYLOAD_SLOTS`、`payload_lease != 0`、bit31 为 0
     （必须是分配 lease，不能把消费者令牌当生产者租约）；
   - 在 slot 锁内校验当前 generation、payload 精确为生产者 `READY`、无
     `QUEUED/CONSUMER` 标记、`payload.generation==descriptor.generation`、
     `payload.lease==descriptor.payload_lease`、`payload.seq==descriptor.seq`；
     对**请求 descriptor**（`BridgeV4Txn` burst）还校验
     `payload.beats >= descriptor.len`（容量下限，不是精确拍数或响应拍数核对）；
     **响应 descriptor 没有 `len` 字段**，`rsp_push` 传入 len=0，不校验响应拍数/
     与原始请求的一致性（详见 §4.1）；
   - 校验通过后同一原子锁内把 state 转为 `READY|QUEUED`（在途引用），然后才
     取 credit/检查队列空间并发布 descriptor tail。
   - 若随后 credit 不足（`ERR_NO_CREDIT`）或队列满（`ERR_FULL`），执行
     `rollback_queued()`：slot 锁内将 `READY|QUEUED` 恢复为 `READY`，不修改
     payload 数据/owner/lease/seq，并归还已取 credit；失败调用返回原始错误码。
   - 同一 payload 同时只允许一个 descriptor 在途；入队后再次 push/提前
     release/cancel 返回 `ERR_PAYLOAD_IN_USE`，分配器跳过该槽，不能用相同
     generation/slot/seq 的不同 lease 绕过。
3. **出队（队列 → 消费者）**：`txn_pop`/`rsp_pop` 消费队列条目时要求带 payload
   的 descriptor 必须提供 `out` 指针（否则 `ERR_ARG`，不消费队列）。在 slot
   锁内校验 `READY|QUEUED`、generation、allocation lease、seq；校验通过后
   生成**新的消费者交接令牌** `token = bit31 | allocation_lease`，写入
   `payload.owner` 和输出 descriptor 的 `payload_lease`，并把状态转为
   `READY|CONSUMER`，随后推进队列 head/credit。在可信协作契约下（生产者不得
   伪造/改写令牌），生产者持有的**未改写**原始 descriptor 副本只有低 bit 的
   分配 lease，没有 pop 产生的消费者令牌，因此：
   - 提前 `payload_release` 返回 `ERR_PAYLOAD_IN_USE`；
   - 用未改写原始 descriptor 调用 `payload_return_txn/rsp` 返回
     `ERR_STALE_LEASE`；
   - 再次 push 同一 descriptor 返回 `ERR_PAYLOAD_IN_USE`；
   - 分配器始终跳过该槽，直到消费者显式归还，不存在 pop 后读取前的复用窗口。
   若生产者违反契约、主动在本地副本上设置 bit31 构造令牌，header 无法识别调用者
   身份（见 §1.1 与 R5-01 信任边界说明）；这不是受支持路径，也不宣称能防止恶意
   参与方。
4. **归还（消费者）**：消费者读取完 payload 后调用
   `payload_return_txn(&popped_txn)` / `payload_return_rsp(&popped_rsp)` 或
   `payload_return(h, slot, gen, seq, token)`。slot 锁内校验当前 generation、
   `READY|CONSUMER`、generation/seq、`payload.owner == token` 以及
   `payload.lease == (token & 0x7fffffff)`；通过后清 seq/beats/owner/lease，
   递增 `payload_release_count`，发布 FREE，槽可被下一次分配（新 lease）。
   在协作调用方不伪造 token 的前提下，重复归还、使用旧 token/旧 generation/
   旧句柄或对未 pop payload 归还均被拒绝
   （`ERR_STALE_LEASE`/`ERR_STALE_GEN`/`ERR_PAYLOAD`/`ERR_PAYLOAD_IN_USE`）。
   归还不会阻塞队列容量回收：pop 已归还 credit，但 payload 所有权仍由消费者
   保持到 return。生产者不得自行构造消费者 token 或越过消费者调用 return；
   消费完成后由消费者负责显式归还一次。

### 2.3 异常与 quiesce/restart 契约

- **未知/旧 generation**：push/pop/return/release 对旧 generation descriptor/
  句柄返回 `ERR_STALE_GEN`；stale 队列/事件 pop 丢弃并归还 credit。
- **入队失败回滚**：credit/full 失败后 payload 必须仍是精确 `READY` 生产者状态；
  可重新 push、继续 commit 之外的 producer release 或 cancel（仅 ALLOC）；测试
  覆盖 fwd/rev request/response 四队列 `ERR_NO_CREDIT` 与 `ERR_FULL` 回滚。
- **quiesce/restart**：`quiesce_begin` 后停止新生产者，消费者可在 QUIESCING
  期间 pop descriptor 并 return payload（return 允许 ACTIVE/QUIESCING）。`quiesce_ack`
  要求队列/事件全部为空且 payload 池全部精确 FREE，且 FINALIZING 阻止新的
  pop/return/alloc/push；因此任何 QUEUED 或 CONSUMER payload 都必须先完成
  pop + return（或生产者对未入队 payload 完成 release/cancel）才能 ack/restart。
  restart 仅在 QUIESCED+双 ack+所有资源空闲时成功，并重置队列、payload lease
  计数与 generation；旧 generation 的全部 descriptor/token/handle 均失效。
- **消费者异常/丢失 popped descriptor**：协议不提供绕过消费者令牌的强制释放；
  协作式 consumer 必须保留 pop 得到的 descriptor/token 并显式 return。若
  descriptor 丢失，该槽保持 CONSUMER，`payloads_free=false`，quiesce
  ack/restart 会被阻塞；此时需要会话级 reset/重建头。由于本协议不认证调用者，
  header 不能阻止违反契约的参与方伪造当前 token；该情形记录为信任边界，而非
  受支持的安全恢复路径。
- **单描述符独占**：同一 payload 不允许并发多个 descriptor 引用；若需要多个
  消费者/事务，必须分别 `payload_alloc` 独立租约。`payload_return` 释放时清除
  全部元数据；在协作调用方不改写/伪造令牌的前提下，旧 producer handle/
  descriptor 均无法复活。
- **测试钩子**：`BRIDGE_V4_TEST_HOOK` 为测试编译期宏（生产编译无 hook/字段），
  用于在 push 取得 QUEUED 后（point30/34）和 pop 交接后（point31）插入确定性
  线程屏障；不改变协议布局。

## 3. 协商、操作门与重启生命周期（INC-06 + R2-03/04 + R3-02/05）

- 协商成功先发布协商元数据再打开 `op_gate=ACTIVE`。
- **操作门 `op_gate`**：高 16 位 phase（`INIT/ACTIVE/QUIESCING/QUIESCED/
  RESTARTING/PREPARING/FINALIZING`），低 16 位活跃操作计数。生产者仅 ACTIVE；
  消费者/归还（pop、payload return/release/cancel、event_pop）可在
  ACTIVE/QUIESCING；PREPARING/FINALIZING/QUIESCED/RESTARTING 拒绝新操作。
- **R3-02 控制锁与代次绑定**：
  - `BridgeV4Header.control_lock`（原 `event_reserved` 偏移不变）串行化
    `quiesce_begin/quiesce_ack/restart`；`control_lock` 在 restart 调用
    `clear_state` 时保持不清除，init 初始化为 0。
  - `quiesce_begin(h, generation)`：control_lock 内 CAS ACTIVE→PREPARING
    （保留活跃计数），在独占 PREPARING 下重新校验 generation；失配时 CAS 回
    ACTIVE（保留实时活跃计数）并返回 `ERR_STALE_GEN`；成功才发布
    `quiesce_acks=0`/`quiesce_generation=gen` 并 CAS QUIESCING。
  - `quiesce_ack(h, generation, side)`：**只接受精确
    `BRIDGE_V4_SIDE_QEMU` 或 `BRIDGE_V4_SIDE_SV`**；`SIDE_ALL`/组合/0/未知位/
    零 generation 返回 `ERR_ARG`。控制锁内复核 current generation/
    quiesce_generation；延迟旧代 ack 返回 `ERR_STALE_GEN` 且不修改新会话。
    单侧 ack 需 count=0、队列/事件/payload 全空；双位齐全后先 CAS
    QUIESCING→FINALIZING 阻止新 drain 操作，复核资源后 CAS QUIESCED；复核失败
    返回 `ERR_NOT_DRAINED` 且 phase 保持 FINALIZING，任一侧 ack 重试继续最终
    转换。
  - `restart(h, expected_generation, &new_gen)`：控制锁内复核 current
    generation、QUIESCED、双 ack、quiesce_generation、count=0 与所有资源全空，
    CAS QUIESCED→RESTARTING；延迟旧代 restart 返回 `ERR_STALE_GEN`，并发
    restart 仅一个成功。generation/quiesce 字段统一原子读写，重启以 release
    发布 ACTIVE。
- 内存序 `RELAXED/ACQUIRE_RELEASE/SEQ_CST`；`bridge_v4_barrier` 生成
  `SYNC_BARRIER` 并 fence；线格式 little-endian。
- 错误码：`ERR_STALE_LEASE=-16`、`ERR_LEASE_EXHAUSTED=-17`、
  `ERR_PAYLOAD_IN_USE=-18`。

## 4. 描述符/句柄校验边界（R4-02 文档修正）

此前文档把 descriptor READY 校验描述为包含 owner/lease 检查，但旧实现只检查
slot/generation/seq/len。R4 后契约明确区分：

- **句柄操作**（commit/release/cancel）：在 slot 锁内校验完整
  `BridgeV4PayloadHandle{generation,slot,owner,lease}`（owner+lease+gen 身份）。
- **descriptor 生产入队**（txn_push/rsp_push）：校验 descriptor 的
  `slot/generation/seq/payload_lease/len`；`payload_lease` 必须等于分配 lease，
  并校验 payload 精确 READY 且无 QUEUED/CONSUMER 标记。
- **descriptor 消费者 pop**：校验队列条目 `READY|QUEUED` 与 descriptor 的
  `slot/generation/seq/payload_lease`，生成新的 high-bit 消费者交接令牌并覆盖
  popped descriptor 的 `payload_lease`。
- **消费者 return**：校验 popped descriptor 的
  `slot/generation/seq/payload_lease(token)` 与 `READY|CONSUMER` 以及
  `payload.owner == token` / `lease == token & 0x7fffffff`。
- **生产者释放**：仅允许无 QUEUED/CONSUMER 标记的 READY payload；与 owner/lease
  句柄身份同时校验。

### 4.1 请求/响应长度校验范围（R5-02）

- **请求方向（`BridgeV4Txn`）**：BURST 请求在 `txn_validate` 要求
  `len` 在 2..256 范围内且 `payload_lease != 0`；`txn_push` 传给
  `payload_acquire_queued(len=t->len)`，在 slot 锁内校验
  `payload.beats >= t->len`。这里 `payload.beats` 是分配时的容量（capacity），
  校验的是容量下限；协议不校验每拍实际数据是否填写、不校验 wstrb 内容，
  也不要求 `payload.beats == t->len`（容量大于 len 允许）。
- **响应方向（`BridgeV4Rsp`）**：`BridgeV4Rsp` 没有 `len`/`beats` 字段；
  `rsp_push` 对 `payload_slot != NO_PAYLOAD` 校验 `payload_lease != 0`、slot 范围、
  以及 payload 的 READY/lease/generation/seq，但调用
  `payload_acquire_queued(..., len=0)`，因此**跳过拍数比较，不校验响应拍数，
  也不校验响应 `payload.beats` 是否等于原读请求 `len`**。pop/return 只检查
  所有权/绑定，不检查响应长度。
- **未实现能力的责任归属**：按原请求核对响应拍数/数据长度不属于目前 ABI v4
  header 实现，协议中也没有记录“原请求 len”的关联字段或短响应拒绝逻辑。
  该职责必须由更高层的事务/响应关联层（未来接入 ABI v4 的 QEMU/DPI/BFM 集成
  或调用方）在 pop 后读取响应 payload 时按原始请求的 len/期望拍数核对
  `payload.beats`/实际拍数并拒绝短响应或超长响应；当前未实现协议层短响应
  校验，也没有短响应负测以此为协议保证。后续实现如需要协议层强制保证，应在
  集成层或新协议修订中补充响应长度字段/校验与对应负测，并明确兼容性影响。
- 结论：R5 只修正文档描述使其与实现一致，不新增响应长度字段、不改变 ABI 布局
  或现有行为。

## 5. 验证

`make abi-v4-test`（3758 checks；R5 未改变测试或核心逻辑）覆盖：
- 全部 R1/R2/R3 回归：协商/四队列/信用/事件/控制锁/有限租约/槽锁 ABA/AXI-14
  独立；R3-03 边界测试改用 `BRIDGE_V4_MAX_PAYLOAD_LEASE=0x7fffffff`，顺序与
  8 线程并发耗尽仍精确无重复/无回绕；
- **R4-01 全所有权生命周期**（fwd/rev request 与 fwd/rev response 四队列循环）：
  入队后提前 release 返回 `ERR_PAYLOAD_IN_USE`、producer descriptor return 拒绝；
  pop 后 descriptor `payload_lease` 变为 `bit31|lease` 令牌、payload 状态
  `READY|CONSUMER`；pop 后读取前 producer release/duplicate push/分配复用全部
  拒绝、数据保持；consumer return 释放槽并清元数据；重复 return、旧 handle、
  旧 descriptor 副本全部拒绝；同 generation/slot/seq 新 lease 下旧 producer
  lease 返回 `ERR_STALE_LEASE`、旧消费 token 不能 push/return，新 descriptor 正常
  完成；
- **R4-01 入队失败回滚**：四队列分别填充到零 credit 后 burst push 返回
  `ERR_NO_CREDIT`，payload 保持精确 READY/data 不变、队列计数不变，pop 一个
  filler 后重试成功并完整 pop/return；request/response 额外覆盖
  `ERR_FULL` 分支回滚（credit 恢复、payload READY、producer release 可成功）；
- **R4-01 确定性屏障与并发**：push point30/34 停顿在 QUEUED 未发布 tail：
  pop 返回 EMPTY、release/return 被拒、分配器跳过；pop point31 停顿在
  CONSUMER/head 已推进：release/duplicate push/分配复用被拒、数据保持；256 轮
  producer/attacker 并发早期 release 从未成功（仅 IN_USE/STALE_LEASE），消费者
  读取数据一致并 return；
- **R4-01 quiesce/restart**：四队列逐一验证 queued/consumer payload 阻塞 ack 与
  restart，QUIESCING 中 pop+return 后双 ack/restart 成功；旧 handle/descriptor
  全部 STALE_GEN；新 generation 所有权生命周期正常；R4-02 文档描述与实现一致。

R5 说明：R5-01 以 §1.1 可信协作模型与令牌契约收敛，保留既有正常路径与未改写
副本/提前 release/重复 push/同 seq 新 lease 负测；独立信任边界探针
`R5_01_TRUST_BOUNDARY` 证实生产者主动改写本地副本 token 可绕过未改写检查，属于
协作契约违反，不属于受支持路径或安全认证保证。R5-02 明确响应长度校验未在 ABI
v4 实现，由未来更高层请求/响应关联层负责；未新增协议字段或短响应负测。
