# AXI-16 双后端差分验证（R1 修复版）

日期：2026-12-26
实现：`sim/tests/axi_differential_tb.sv` + `sim/run_axi16_differential_verilator.sh`
运行：`make axi16-differential-test`

## 1. 独立观测机制（INC-07）

两条独立路径（mock vs direct RAM）各自有 always-on monitor，只根据**实际 AXI
握手**记录：
- B 握手：BID/BRESP/last；
- R 每拍：RID/RRESP/RDATA/RLAST；
- 完成顺序事件日志（与逐笔实时响应检查互补）；
- 每路独立的 completion-derived IRQ 监视器：每个完成的 B 或 R-last 翻转本地 IRQ
  level 并计数 rise/fall、追加 IRQ 事件到同一日志。compare 仅在同步点/结束比较
  两侧日志与 IRQ 计数/最终 level，不再由测试激励同时构造相同顺序/IRQ 值。

> 边界说明：mock/direct 后端没有真实设备 IRQ 引脚，因此 AXI-16 比较的是
> 基于实际事务完成的独立 IRQ 观测通道；设备中断语义由 AXI-19 覆盖。

## 2. 负向变异与未同步竞争

- Runner 额外运行三种负向变异并断言 detector 必须拒绝（非零 +标记）：
  - `drop_irq_m`：mock monitor 丢弃一次 IRQ 事件；
  - `swap_order_d`：direct monitor 交换两笔完成顺序；
  - `wrong_id_m`：mock monitor 篡改一笔完成 ID。
- 正常两 seed（1、305419896）比较响应/数据/错误/最终字节/计数/完成顺序/IRQ；
  `AXI16_DIFFERENTIAL_TEST: PASS checks=341 order_len=129 irq_rises=32
  irq_falls=31 final_level=1`。
- Phase 3 未同步 raw 并发写仅输出 `AXI16_UNSYNCED_RACE_DIAG ... note=
  diagnostic_only_no_atomicity_claim`，不参与差分断言、不宣称原子性。
