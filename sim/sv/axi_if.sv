/*
 * axi_if.sv - AXI4 interface used between the axi_master_agent (driving
 *             QEMU-originated register accesses) and the DUT's S_AXI port.
 *
 * Data bus is 64 bits (8 byte lanes); address is a byte offset inside the
 * device register window (QEMU's axi-proxy already subtracts the window base).
 */
interface axi_if #(
  parameter int ADDR_WIDTH = 32,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH   = 4
) (
  input logic aclk,
  input logic aresetn
);
  localparam int STRB_WIDTH = DATA_WIDTH / 8;

  /* Parameter support matrix (Sprint 2 AXI-03): 32/64-bit address,
   * 64-bit data, 1..8-bit ID. Unsupported combinations fail explicitly. */
  initial begin
    if (!(ADDR_WIDTH == 32 || ADDR_WIDTH == 64))
      $fatal(1, "axi_if: unsupported ADDR_WIDTH=%0d (supported 32/64)", ADDR_WIDTH);
    if (DATA_WIDTH != 64)
      $fatal(1, "axi_if: unsupported DATA_WIDTH=%0d (supported 64)", DATA_WIDTH);
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "axi_if: unsupported ID_WIDTH=%0d (supported 1..8)", ID_WIDTH);
  end

  /* Write address channel */
  logic [ID_WIDTH-1:0] awid;
  logic [ADDR_WIDTH-1:0] awaddr;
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
  logic [DATA_WIDTH-1:0] wdata;
  logic [STRB_WIDTH-1:0] wstrb;
  logic        wlast;
  logic        wvalid;
  logic        wready;

  /* Write response channel */
  logic [ID_WIDTH-1:0] bid;
  logic [1:0]  bresp;
  logic        bvalid;
  logic        bready;

  /* Read address channel */
  logic [ID_WIDTH-1:0] arid;
  logic [ADDR_WIDTH-1:0] araddr;
  logic [7:0]  arlen;
  logic [2:0]  arsize;
  logic [1:0]  arburst;
  logic [2:0]  arprot;
  logic [31:0] armaster_id;
  logic [31:0] arattr;
  logic        arvalid;
  logic        arready;

  /* Read data channel */
  logic [ID_WIDTH-1:0] rid;
  logic [DATA_WIDTH-1:0] rdata;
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

  /* Standard five-channel AXI4 subset plus QEMU debug sidebands
   * (awmaster_id/awattr, armaster_id/arattr are not standard AXI signals). */
  modport master (
    input  aclk, aresetn,
    output awid, awaddr, awlen, awsize, awburst, awprot,
           awmaster_id, awattr, awvalid,
    input  awready,
    output wdata, wstrb, wlast, wvalid,
    input  wready,
    input  bid, bresp, bvalid,
    output bready,
    output arid, araddr, arlen, arsize, arburst, arprot,
           armaster_id, arattr, arvalid,
    input  arready,
    input  rid, rdata, rresp, rlast, rvalid,
    output rready
  );
  modport slave (
    input  aclk, aresetn,
    input  awid, awaddr, awlen, awsize, awburst, awprot,
           awmaster_id, awattr, awvalid,
    output awready,
    input  wdata, wstrb, wlast, wvalid,
    output wready,
    output bid, bresp, bvalid,
    input  bready,
    input  arid, araddr, arlen, arsize, arburst, arprot,
           armaster_id, arattr, arvalid,
    output arready,
    output rid, rdata, rresp, rlast, rvalid,
    input  rready
  );
  modport monitor (
    input aclk, aresetn,
    input awid, awaddr, awlen, awsize, awburst, awprot,
          awmaster_id, awattr, awvalid, awready,
          wdata, wstrb, wlast, wvalid, wready,
          bid, bresp, bvalid, bready,
          arid, araddr, arlen, arsize, arburst, arprot,
          armaster_id, arattr, arvalid, arready,
          rid, rdata, rresp, rlast, rvalid, rready
  );

endinterface

interface irq_if;
  logic irq;
endinterface
