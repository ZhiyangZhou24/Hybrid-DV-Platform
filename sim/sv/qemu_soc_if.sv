/*
 * qemu_soc_if.sv - reusable SystemVerilog interface bundle for qemu_soc.
 *
 * qemu_soc keeps its flat RTL ports; this interface groups the full M_AXI /
 * S_AXI / IRQ / status contract so a DUT can be connected by wiring the
 * interface signals only.  Directions are fixed by role:
 *   m_* : QEMU forward M_AXI master -> DUT AXI slave (32-bit proxy offset by
 *         default, or 64-bit system physical when configured);
 *   s_* : DUT reverse S_AXI master -> QEMU RAM/authorized MMIO backend
 *         (64-bit system physical byte addresses);
 *   irq[IRQ_LINES-1:0] : DUT interrupt inputs; irq_level: synchronized
 *         observation levels.  IRQ_SIGNAL_BASE (qemu_soc parameter) selects
 *         the contiguous bridge signal indices; default line0 is 56+DEV_ID.
 *
 * Modports: dut_side is the DUT view; qemu_side is the qemu_soc view.
 */
interface qemu_soc_if #(
  parameter int M_ADDR_WIDTH = 32,
  parameter int S_ADDR_WIDTH = 64,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH = 4,
  parameter int IRQ_LINES = 1
) (
  input logic aclk,
  input logic aresetn
);
  initial begin
    if (!(M_ADDR_WIDTH == 32 || M_ADDR_WIDTH == 64))
      $fatal(1, "qemu_soc_if: unsupported M_ADDR_WIDTH=%0d", M_ADDR_WIDTH);
    if (!(S_ADDR_WIDTH == 32 || S_ADDR_WIDTH == 64))
      $fatal(1, "qemu_soc_if: unsupported S_ADDR_WIDTH=%0d", S_ADDR_WIDTH);
    if (DATA_WIDTH != 64)
      $fatal(1, "qemu_soc_if: unsupported DATA_WIDTH=%0d", DATA_WIDTH);
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "qemu_soc_if: unsupported ID_WIDTH=%0d", ID_WIDTH);
    if (IRQ_LINES < 1 || IRQ_LINES > 8)
      $fatal(1, "qemu_soc_if: unsupported IRQ_LINES=%0d", IRQ_LINES);
  end

  logic enable;
  logic [IRQ_LINES-1:0] irq, irq_level;

  /* Forward M_AXI: qemu_soc outputs -> DUT slave inputs. */
  logic [ID_WIDTH-1:0]     m_awid;
  logic [M_ADDR_WIDTH-1:0] m_awaddr;
  logic [7:0]              m_awlen;
  logic [2:0]              m_awsize;
  logic [1:0]              m_awburst;
  logic [2:0]              m_awprot;
  logic [31:0]             m_awmaster_id, m_awattr;
  logic                    m_awvalid, m_awready;
  logic [DATA_WIDTH-1:0]   m_wdata;
  logic [7:0]              m_wstrb;
  logic                    m_wlast, m_wvalid, m_wready;
  logic [ID_WIDTH-1:0]     m_bid;
  logic [1:0]              m_bresp;
  logic                    m_bvalid, m_bready;
  logic [ID_WIDTH-1:0]     m_arid;
  logic [M_ADDR_WIDTH-1:0] m_araddr;
  logic [7:0]              m_arlen;
  logic [2:0]              m_arsize;
  logic [1:0]              m_arburst;
  logic [2:0]              m_arprot;
  logic [31:0]             m_armaster_id, m_arattr;
  logic                    m_arvalid, m_arready;
  logic [ID_WIDTH-1:0]     m_rid;
  logic [DATA_WIDTH-1:0]   m_rdata;
  logic [1:0]              m_rresp;
  logic                    m_rlast, m_rvalid, m_rready;

  /* Reverse S_AXI: DUT master outputs -> qemu_soc slave inputs. */
  logic [ID_WIDTH-1:0]     s_awid;
  logic [S_ADDR_WIDTH-1:0] s_awaddr;
  logic [7:0]              s_awlen;
  logic [2:0]              s_awsize;
  logic [1:0]              s_awburst;
  logic [2:0]              s_awprot;
  logic [31:0]             s_awmaster_id, s_awattr;
  logic                    s_awvalid, s_awready;
  logic [DATA_WIDTH-1:0]   s_wdata;
  logic [7:0]              s_wstrb;
  logic                    s_wlast, s_wvalid, s_wready;
  logic [ID_WIDTH-1:0]     s_bid;
  logic [1:0]              s_bresp;
  logic                    s_bvalid, s_bready;
  logic [ID_WIDTH-1:0]     s_arid;
  logic [S_ADDR_WIDTH-1:0] s_araddr;
  logic [7:0]              s_arlen;
  logic [2:0]              s_arsize;
  logic [1:0]              s_arburst;
  logic [2:0]              s_arprot;
  logic [31:0]             s_armaster_id, s_arattr;
  logic                    s_arvalid, s_arready;
  logic [ID_WIDTH-1:0]     s_rid;
  logic [DATA_WIDTH-1:0]   s_rdata;
  logic [1:0]              s_rresp;
  logic                    s_rlast, s_rvalid, s_rready;

  /* Status/observation outputs. */
  logic                    finished;
  logic [31:0]             finish_code, txn_count, error_count;
  logic                    master_session_fault, master_bridge_inflight, master_reply_pending;
  logic [31:0]             stale_response_count;
  logic                    slave_fault;
  logic [31:0]             write_done_count, read_done_count, backend_req_count;
  logic [31:0]             slave_protocol_error_count;

  modport dut_side (
    input  aclk, aresetn, enable,
    input  m_awid, m_awaddr, m_awlen, m_awsize, m_awburst, m_awprot,
           m_awmaster_id, m_awattr, m_awvalid,
    output m_awready,
    input  m_wdata, m_wstrb, m_wlast, m_wvalid,
    output m_wready,
    output m_bid, m_bresp, m_bvalid,
    input  m_bready,
    input  m_arid, m_araddr, m_arlen, m_arsize, m_arburst, m_arprot,
           m_armaster_id, m_arattr, m_arvalid,
    output m_arready,
    output m_rid, m_rdata, m_rresp, m_rlast, m_rvalid,
    input  m_rready,
    output s_awid, s_awaddr, s_awlen, s_awsize, s_awburst, s_awprot,
           s_awmaster_id, s_awattr, s_awvalid,
    input  s_awready,
    output s_wdata, s_wstrb, s_wlast, s_wvalid,
    input  s_wready,
    input  s_bid, s_bresp, s_bvalid,
    output s_bready,
    output s_arid, s_araddr, s_arlen, s_arsize, s_arburst, s_arprot,
           s_armaster_id, s_arattr, s_arvalid,
    input  s_arready,
    input  s_rid, s_rdata, s_rresp, s_rlast, s_rvalid,
    output s_rready,
    output irq,
    input  irq_level
  );

  modport qemu_side (
    input  aclk, aresetn, enable,
    output m_awid, m_awaddr, m_awlen, m_awsize, m_awburst, m_awprot,
           m_awmaster_id, m_awattr, m_awvalid,
    input  m_awready,
    output m_wdata, m_wstrb, m_wlast, m_wvalid,
    input  m_wready,
    input  m_bid, m_bresp, m_bvalid,
    output m_bready,
    output m_arid, m_araddr, m_arlen, m_arsize, m_arburst, m_arprot,
           m_armaster_id, m_arattr, m_arvalid,
    input  m_arready,
    input  m_rid, m_rdata, m_rresp, m_rlast, m_rvalid,
    output m_rready,
    input  s_awid, s_awaddr, s_awlen, s_awsize, s_awburst, s_awprot,
           s_awmaster_id, s_awattr, s_awvalid,
    output s_awready,
    input  s_wdata, s_wstrb, s_wlast, s_wvalid,
    output s_wready,
    output s_bid, s_bresp, s_bvalid,
    input  s_bready,
    input  s_arid, s_araddr, s_arlen, s_arsize, s_arburst, s_arprot,
           s_armaster_id, s_arattr, s_arvalid,
    output s_arready,
    output s_rid, s_rdata, s_rresp, s_rlast, s_rvalid,
    input  s_rready,
    input  irq,
    output irq_level
  );
endinterface
