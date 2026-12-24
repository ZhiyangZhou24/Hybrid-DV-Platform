# qemu_soc UVM 接线示例（VCS/UVM 环境）

`qemu_soc.sv` 是纯 SV 组件（无 UVM import/继承）。UVM 环境只负责把 `axi_if`/`irq_if` virtual interface 和配置绑定到 agent，不复制 BFM 协议实现。示例伪代码：

```systemverilog
// top_tb.sv
axi_if #(.ADDR_WIDTH(32), .DATA_WIDTH(64), .ID_WIDTH(4)) m_axi_if(.aclk, .aresetn);
axi_if #(.ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(4)) s_axi_if(.aclk, .aresetn);
irq_if irq_if_i();

qemu_soc #(
  .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .ID_WIDTH(4), .DEV_ID(0)
) u_soc (
  .aclk, .aresetn, .enable,
  .m_awid(m_axi_if.awid), .m_awaddr(m_axi_if.awaddr), /* ...所有 m_* 通道... */
  .s_awid(s_axi_if.awid), .s_awaddr(s_axi_if.awaddr), /* ...所有 s_* 通道... */
  .irq(irq_if_i.irq), .irq_level(/* optional */),
  .finished(), .finish_code(), .txn_count(), .error_count(),
  .master_session_fault(), .master_bridge_inflight(), .master_reply_pending(),
  .stale_response_count(), .slave_fault(), .write_done_count(),
  .read_done_count(), .backend_req_count(), .slave_protocol_error_count()
);

// UVM test / env: transaction protocol stays in qemu_soc, config only binds vifs.
uvm_config_db#(virtual axi_if #(32,64,4))::set(null, "*m_axi_agent*", "vif", m_axi_if);
uvm_config_db#(virtual axi_if #(64,64,4))::set(null, "*s_axi_agent*", "vif", s_axi_if);
uvm_config_db#(virtual irq_if)::set(null, "*", "irq_vif", irq_if_i);
```

规则：

1. 复位必须同时作用于 `qemu_soc`、UVM driver/monitor 与 DUT；复位期间不驱动新 `VALID`。
2. `qemu_axi_master` 的测试运行控制（`enable`/`finished`）由 top 或 sequence 控制，不放入 driver；DPI attach/ready/RAM map 由 testbench initial 完成。
3. 单 IRQ 接线沿用 `INTID_DUT=80`（SPI48）；IRQ 置位/清除由 DUT 负责，`qemu_soc` 仅同步并写 DPI。
4. 本机无 VCS/UVM 源码/license，UVM 编译和仿真标记 BLOCKED；可复跑入口与完整文件清单见 `docs/vcs-uvm-core-entry.md`、`sim/vcs/axi_core_vcs.f`、`sim/vcs/verify_vcs_axi_core.sh`、`sim/vcs/axi_soc_uvm_tb.sv`；Verilator 可运行等价非 UVM 集成见 `sim/tests/axi_soc_tb.sv` 与 `make axi-core-test`。
