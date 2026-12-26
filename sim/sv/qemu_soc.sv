/*
 * qemu_soc.sv - AXI-10 unified QEMU/SV bidirectional AXI SoC adapter.
 *
 * Encapsulates qemu_axi_master (forward M_AXI), qemu_axi_slave + non-blocking
 * axi_qemu_backend (reverse S_AXI) and the single DUT IRQ -> QEMU GIC bridge.
 * It is a pure RTL wrapper: transaction semantics remain in the Sprint 2
 * BFMs/backend, while integration wiring (M_AXI/S_AXI/IRQ/clock/reset) and
 * status observation are standardized.  Reset is asynchronous active-low and
 * resets all sub-blocks together; no transaction is accepted while aresetn=0.
 * In-flight transactions follow the Sprint 2 master/slave reset contracts
 * (master explicit cancel/abort/complete; slave reset + backend abort).
 */
`include "cosim_dpi.svh"

module qemu_soc #(
  parameter int M_ADDR_WIDTH = 32,
  parameter int S_ADDR_WIDTH = 64,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH = 4,
  parameter bit M_ADDR_MODE_SYSTEM_PHYSICAL = 1'b0,
  parameter logic [63:0] M_ADDR_BASE = 64'h0,
  parameter bit M_ADD_BASE_TO_BFM = 1'b0,
  parameter bit M_DEBUG_HANDLE = 1'b1,
  parameter logic [63:0] M_DEBUG_BASE = 64'hF000,
  parameter bit S_MMIO_ENABLE = 1'b0,
  parameter logic [31:0] S_TIMEOUT_CYCLES = 32'd0,
  parameter int DEV_ID = 0,
  /* AXI-19 multi-IRQ: default 1 line preserves legacy dev IRQ signal bit
   * (56 + DEV_ID).  For multiple lines, set IRQ_SIGNAL_BASE to the first
   * bridge signal index (contiguous line i -> base+i; 0..63). */
  parameter int IRQ_LINES = 1,
  parameter int IRQ_SIGNAL_BASE = -1
) (
  input  logic aclk,
  input  logic aresetn,
  input  logic enable,

  /* Forward M_AXI master port (QEMU CPU -> DUT slave). */
  output logic [ID_WIDTH-1:0]     m_awid,
  output logic [M_ADDR_WIDTH-1:0] m_awaddr,
  output logic [7:0]              m_awlen,
  output logic [2:0]              m_awsize,
  output logic [1:0]              m_awburst,
  output logic [2:0]              m_awprot,
  output logic [31:0]             m_awmaster_id,
  output logic [31:0]             m_awattr,
  output logic                    m_awvalid,
  input  logic                    m_awready,
  output logic [DATA_WIDTH-1:0]   m_wdata,
  output logic [7:0]              m_wstrb,
  output logic                    m_wlast,
  output logic                    m_wvalid,
  input  logic                    m_wready,
  input  logic [ID_WIDTH-1:0]     m_bid,
  input  logic [1:0]              m_bresp,
  input  logic                    m_bvalid,
  output logic                    m_bready,
  output logic [ID_WIDTH-1:0]     m_arid,
  output logic [M_ADDR_WIDTH-1:0] m_araddr,
  output logic [7:0]              m_arlen,
  output logic [2:0]              m_arsize,
  output logic [1:0]              m_arburst,
  output logic [2:0]              m_arprot,
  output logic [31:0]             m_armaster_id,
  output logic [31:0]             m_arattr,
  output logic                    m_arvalid,
  input  logic                    m_arready,
  input  logic [ID_WIDTH-1:0]     m_rid,
  input  logic [DATA_WIDTH-1:0]   m_rdata,
  input  logic [1:0]              m_rresp,
  input  logic                    m_rlast,
  input  logic                    m_rvalid,
  output logic                    m_rready,

  /* Reverse S_AXI slave port (DUT master -> QEMU RAM/authorized MMIO). */
  input  logic [ID_WIDTH-1:0]     s_awid,
  input  logic [S_ADDR_WIDTH-1:0] s_awaddr,
  input  logic [7:0]              s_awlen,
  input  logic [2:0]              s_awsize,
  input  logic [1:0]              s_awburst,
  input  logic [2:0]              s_awprot,
  input  logic [31:0]             s_awmaster_id,
  input  logic [31:0]             s_awattr,
  input  logic                    s_awvalid,
  output logic                    s_awready,
  input  logic [DATA_WIDTH-1:0]   s_wdata,
  input  logic [7:0]              s_wstrb,
  input  logic                    s_wlast,
  input  logic                    s_wvalid,
  output logic                    s_wready,
  output logic [ID_WIDTH-1:0]     s_bid,
  output logic [1:0]              s_bresp,
  output logic                    s_bvalid,
  input  logic                    s_bready,
  input  logic [ID_WIDTH-1:0]     s_arid,
  input  logic [S_ADDR_WIDTH-1:0] s_araddr,
  input  logic [7:0]              s_arlen,
  input  logic [2:0]              s_arsize,
  input  logic [1:0]              s_arburst,
  input  logic [2:0]              s_arprot,
  input  logic [31:0]             s_armaster_id,
  input  logic [31:0]             s_arattr,
  input  logic                    s_arvalid,
  output logic                    s_arready,
  output logic [ID_WIDTH-1:0]     s_rid,
  output logic [DATA_WIDTH-1:0]   s_rdata,
  output logic [1:0]              s_rresp,
  output logic                    s_rlast,
  output logic                    s_rvalid,
  input  logic                    s_rready,

  /* DUT IRQ inputs forwarded to QEMU GIC via DPI + synchronized levels.
   * Default IRQ_LINES=1 is a 1-bit vector and remains wire-compatible with
   * legacy single-IRQ .irq(dut_irq) / .irq_level(irq_level) connections. */
  input  logic [IRQ_LINES-1:0] irq,
  output logic [IRQ_LINES-1:0] irq_level,

  /* Observation/status outputs. */
  output logic                    finished,
  output logic [31:0]             finish_code,
  output logic [31:0]             txn_count,
  output logic [31:0]             error_count,
  output logic                    master_session_fault,
  output logic                    master_bridge_inflight,
  output logic                    master_reply_pending,
  output logic [31:0]             stale_response_count,
  output logic                    slave_fault,
  output logic [31:0]             write_done_count,
  output logic [31:0]             read_done_count,
  output logic [31:0]             backend_req_count,
  output logic [31:0]             slave_protocol_error_count
);
  initial begin
    if (!(M_ADDR_WIDTH == 32 || M_ADDR_WIDTH == 64))
      $fatal(1, "qemu_soc: unsupported M_ADDR_WIDTH=%0d (32/64)", M_ADDR_WIDTH);
    if (!(S_ADDR_WIDTH == 32 || S_ADDR_WIDTH == 64))
      $fatal(1, "qemu_soc: unsupported S_ADDR_WIDTH=%0d (32/64)", S_ADDR_WIDTH);
    if (DATA_WIDTH != 64)
      $fatal(1, "qemu_soc: unsupported DATA_WIDTH=%0d (only 64)", DATA_WIDTH);
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "qemu_soc: unsupported ID_WIDTH=%0d (1..8)", ID_WIDTH);
    if (!S_MMIO_ENABLE && S_TIMEOUT_CYCLES != 0)
      $display("qemu_soc: note S_TIMEOUT_CYCLES=%0d applies to reverse backend timeouts", S_TIMEOUT_CYCLES);
    if (!(IRQ_LINES >= 1 && IRQ_LINES <= 8))
      $fatal(1, "qemu_soc: unsupported IRQ_LINES=%0d (must be 1..8)", IRQ_LINES);
    if (IRQ_SIGNAL_BASE >= 0 && (IRQ_SIGNAL_BASE + IRQ_LINES > 64))
      $fatal(1, "qemu_soc: IRQ_SIGNAL_BASE=%0d + IRQ_LINES=%0d exceeds bridge signal matrix 64",
             IRQ_SIGNAL_BASE, IRQ_LINES);
    if (IRQ_SIGNAL_BASE < 0 && (56 + DEV_ID + IRQ_LINES > 64))
      $fatal(1, "qemu_soc: legacy IRQ base 56+DEV_ID=%0d + IRQ_LINES=%0d exceeds 64",
             56 + DEV_ID, IRQ_LINES);
  end

  logic m_busy_unused;
  logic be_req_valid, be_req_ready, be_req_write;
  logic [63:0] be_req_addr, be_req_wdata, be_rsp_rdata;
  logic [3:0] be_req_size;
  logic [7:0] be_req_wstrb;
  logic be_rsp_valid, be_rsp_ready, be_rsp_fault;
  logic [1:0] be_rsp_resp;

  qemu_axi_master #(
    .ADDR_WIDTH(M_ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH),
    .ADDR_MODE_SYSTEM_PHYSICAL(M_ADDR_MODE_SYSTEM_PHYSICAL),
    .ADDR_BASE(M_ADDR_BASE), .ADD_BASE_TO_BFM(M_ADD_BASE_TO_BFM),
    .DEBUG_HANDLE(M_DEBUG_HANDLE), .DEBUG_BASE(M_DEBUG_BASE),
    .DEV_ID(DEV_ID)
  ) u_master (
    .aclk(aclk), .aresetn(aresetn), .enable(enable),
    .finished(finished), .finish_code(finish_code),
    .txn_count(txn_count), .error_count(error_count),
    .awid(m_awid), .awaddr(m_awaddr), .awlen(m_awlen), .awsize(m_awsize),
    .awburst(m_awburst), .awprot(m_awprot), .awmaster_id(m_awmaster_id),
    .awattr(m_awattr), .awvalid(m_awvalid), .awready(m_awready),
    .wdata(m_wdata), .wstrb(m_wstrb), .wlast(m_wlast), .wvalid(m_wvalid),
    .wready(m_wready),
    .bid(m_bid), .bresp(m_bresp), .bvalid(m_bvalid), .bready(m_bready),
    .arid(m_arid), .araddr(m_araddr), .arlen(m_arlen), .arsize(m_arsize),
    .arburst(m_arburst), .arprot(m_arprot), .armaster_id(m_armaster_id),
    .arattr(m_arattr), .arvalid(m_arvalid), .arready(m_arready),
    .rid(m_rid), .rdata(m_rdata), .rresp(m_rresp), .rlast(m_rlast),
    .rvalid(m_rvalid), .rready(m_rready),
    .busy(m_busy_unused),
    .bridge_inflight(master_bridge_inflight),
    .reply_pending(master_reply_pending),
    .session_fault(master_session_fault),
    .stale_response_count(stale_response_count),
    .reset_cancel_count(), .reset_session_fault_count(), .reset_complete_count()
  );

  qemu_axi_slave #(
    .ADDR_WIDTH(S_ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH)
  ) u_slave (
    .aclk(aclk), .aresetn(aresetn),
    .awid(s_awid), .awaddr(s_awaddr), .awlen(s_awlen), .awsize(s_awsize),
    .awburst(s_awburst), .awprot(s_awprot), .awmaster_id(s_awmaster_id),
    .awattr(s_awattr), .awvalid(s_awvalid), .awready(s_awready),
    .wdata(s_wdata), .wstrb(s_wstrb), .wlast(s_wlast), .wvalid(s_wvalid),
    .wready(s_wready),
    .bid(s_bid), .bresp(s_bresp), .bvalid(s_bvalid), .bready(s_bready),
    .arid(s_arid), .araddr(s_araddr), .arlen(s_arlen), .arsize(s_arsize),
    .arburst(s_arburst), .arprot(s_arprot), .armaster_id(s_armaster_id),
    .arattr(s_arattr), .arvalid(s_arvalid), .arready(s_arready),
    .rid(s_rid), .rdata(s_rdata), .rresp(s_rresp), .rlast(s_rlast),
    .rvalid(s_rvalid), .rready(s_rready),
    .be_req_valid(be_req_valid), .be_req_ready(be_req_ready),
    .be_req_write(be_req_write), .be_req_addr(be_req_addr),
    .be_req_size(be_req_size), .be_req_wdata(be_req_wdata),
    .be_req_wstrb(be_req_wstrb),
    .be_rsp_valid(be_rsp_valid), .be_rsp_ready(be_rsp_ready),
    .be_rsp_rdata(be_rsp_rdata), .be_rsp_resp(be_rsp_resp),
    .be_rsp_fault(be_rsp_fault),
    .fault(slave_fault),
    .write_done_count(write_done_count),
    .read_done_count(read_done_count),
    .backend_req_count(backend_req_count),
    .protocol_error_count(slave_protocol_error_count)
  );

  axi_qemu_backend #(.DEV_ID(DEV_ID)) u_backend (
    .aclk(aclk), .aresetn(aresetn),
    .req_valid(be_req_valid), .req_ready(be_req_ready),
    .req_write(be_req_write), .req_addr(be_req_addr),
    .req_size(be_req_size), .req_wdata(be_req_wdata),
    .req_wstrb(be_req_wstrb),
    .rsp_valid(be_rsp_valid), .rsp_ready(be_rsp_ready),
    .rsp_rdata(be_rsp_rdata), .rsp_resp(be_rsp_resp),
    .rsp_fault(be_rsp_fault),
    .mmio_enable(S_MMIO_ENABLE),
    .timeout_cycles(S_TIMEOUT_CYCLES)
  );

  /* AXI-19 multi-IRQ: per-line 2-flop level sync to aclk, event/level pushed
   * to the bridge at line-specific signal index; reset clears all QEMU IRQ
   * lines owned by this qemu_soc instance.  Legacy IRQ_LINES=1/DEV_ID path
   * maps to bridge signal bit 56+DEV_ID for backward compatibility. */
  localparam int IRQ_SIG_BASE_EFF = (IRQ_SIGNAL_BASE >= 0) ? IRQ_SIGNAL_BASE
                                                           : (56 + DEV_ID);
  logic [IRQ_LINES-1:0] irq_meta_q, irq_q, irq_dpi_q;
  initial begin
    irq_meta_q = '0;
    irq_q = '0;
    irq_dpi_q = '0;
  end
  /* Plain always (not always_ff): the power-up initial block above also
   * initializes these regs, which VCS rejects for always_ff single-driver. */
  always @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      irq_meta_q <= '0;
      irq_q <= '0;
      for (int i = 0; i < IRQ_LINES; i++) begin
        if (irq_dpi_q[i]) begin
          dpi_bridge_set_irq_at(IRQ_SIG_BASE_EFF + i, 0);
          irq_dpi_q[i] <= 1'b0;
        end
      end
    end else begin
      irq_meta_q <= irq;
      irq_q <= irq_meta_q;
      for (int i = 0; i < IRQ_LINES; i++) begin
        if (irq_q[i] != irq_dpi_q[i]) begin
          dpi_bridge_set_irq_at(IRQ_SIG_BASE_EFF + i, irq_q[i] ? 1 : 0);
          irq_dpi_q[i] <= irq_q[i];
        end
      end
    end
  end
  assign irq_level = irq_q;
endmodule
