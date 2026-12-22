/*
 * axi_if.sv - AXI4 interface used between the axi_master_agent (driving
 *             QEMU-originated register accesses) and the DUT's S_AXI port.
 *
 * Data bus is 64 bits (8 byte lanes); address is a byte offset inside the
 * device register window (QEMU's axi-proxy already subtracts the window base).
 */
interface axi_if(input logic aclk, input logic aresetn);

  /* Write address channel */
  logic [3:0]  awid;
  logic [31:0] awaddr;
  logic [7:0]  awlen;
  logic [2:0]  awsize;
  logic [1:0]  awburst;
  /* Requester identity / attributes (ABI v3 master_id/attr sideband).
   * awprot is standard AXI AxPROT: [0]=privileged(1=priv), [1]=non-secure, [2]=instr.
   */
  logic [2:0]  awprot;
  logic [31:0] awmaster_id;
  logic [31:0] awattr;
  logic        awvalid;
  logic        awready;

  /* Write data channel */
  logic [63:0] wdata;
  logic [7:0]  wstrb;
  logic        wlast;
  logic        wvalid;
  logic        wready;

  /* Write response channel */
  logic [3:0]  bid;
  logic [1:0]  bresp;
  logic        bvalid;
  logic        bready;

  /* Read address channel */
  logic [3:0]  arid;
  logic [31:0] araddr;
  logic [7:0]  arlen;
  logic [2:0]  arsize;
  logic [1:0]  arburst;
  logic [2:0]  arprot;
  logic [31:0] armaster_id;
  logic [31:0] arattr;
  logic        arvalid;
  logic        arready;

  /* Read data channel */
  logic [3:0]  rid;
  logic [63:0] rdata;
  logic [1:0]  rresp;
  logic        rlast;
  logic        rvalid;
  logic        rready;

  /* Master-driven outputs: idle by default */
  initial begin
    awid    = '0;
    awaddr  = '0;
    awlen   = '0;
    awsize  = '0;
    awburst = '0;
    awprot  = '0;
    awmaster_id = '0;
    awattr  = '0;
    awvalid = 1'b0;
    wdata   = '0;
    wstrb   = '0;
    wlast   = 1'b0;
    wvalid  = 1'b0;
    bready  = 1'b0;
    arid    = '0;
    araddr  = '0;
    arlen   = '0;
    arsize  = '0;
    arburst = '0;
    arprot  = '0;
    armaster_id = '0;
    arattr  = '0;
    arvalid = 1'b0;
    rready  = 1'b0;
  end

endinterface

interface irq_if;
  logic irq;
endinterface
