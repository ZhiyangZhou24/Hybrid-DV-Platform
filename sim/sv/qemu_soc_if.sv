/*
 * qemu_soc_if.sv - CORE-03 reusable SystemVerilog interface bundle for
 * qemu_soc flat ports.  qemu_soc keeps its flat RTL ports (no UVM/DPI contract
 * change); top-levels can instantiate this interface and wire it to qemu_soc,
 * a DUT, and optional UVM monitors/drivers via virtual interfaces.
 *
 * Directions are fixed by role:
 *   m_* : QEMU forward M_AXI master -> DUT AXI slave (32-bit proxy offset by
 *         default, or 64-bit system physical when configured);
 *   s_* : DUT reverse S_AXI master -> QEMU RAM/authorized MMIO backend
 *         (64-bit system physical byte addresses);
 *   irq : single DUT interrupt input; irq_level: synchronized observation.
 */
interface qemu_soc_if #(
  parameter int M_ADDR_WIDTH = 32,
  parameter int S_ADDR_WIDTH = 64,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH = 4
) (
  input logic aclk,
  input logic aresetn
);
  logic enable;
  logic irq, irq_level;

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
endinterface
