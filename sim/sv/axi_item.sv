/*
 * axi_item.sv - transaction object for the AXI register port (S_AXI).
 *
 * One item = one AXI transfer (single-beat when len==0, or burst len+1 beats).
 *   size  : log2(bytes), i.e. 0=1B, 1=2B, 2=4B, 3=8B
 *   wdata : unshifted value in the low bits (single beat / default beat value)
 *   rdata : unshifted value in the low bits (single beat / beat 0 of burst)
 *   resp  : 0=OKAY, 1=EXOKAY, 2=SLVERR, 3=DECERR (AXI encoding)
 *   *_beats queues: optional per-beat data/strb/response for len>0 bursts.
 */
`include "vcore_mmio.svh"
class axi_item extends uvm_sequence_item;

  rand bit        is_write;
  rand bit [63:0] addr;
  rand bit [2:0]  size;
  rand bit [63:0] wdata;
  bit      [7:0]  len;
  bit      [3:0]  id;
  bit      [1:0]  burst;
  /* Requester identity / MemTxAttrs from QEMU bridge (ABI v3 master_id/attr):
   *   master_id[15:0] = requester_id (PCI BDF / platform master ID)
   *   attr            = bridge_attr_pack(...) bits (secure/user/memory/pid...)
   *   prot            = AXI AxPROT ({instr, ~secure, ~user}) */
  bit      [31:0] master_id;
  bit      [31:0] attr;
  bit      [2:0]  prot;

  bit      [63:0] rdata;
  bit      [1:0]  resp;

  /* Burst support: per-beat inputs/results (low bits = unshifted value;
   * driver shifts/extracts according to AXI byte-lane rules). */
  bit      [63:0] wdata_beats[$];
  bit      [7:0]  wstrb_beats[$];
  bit      [63:0] rdata_beats[$];
  bit      [1:0]  rresp_beats[$];

  `uvm_object_utils_begin(axi_item)
    `uvm_field_int(is_write, UVM_ALL_ON)
    `uvm_field_int(addr,     UVM_ALL_ON)
    `uvm_field_int(size,     UVM_ALL_ON)
    `uvm_field_int(wdata,    UVM_ALL_ON)
    `uvm_field_int(rdata,    UVM_ALL_ON)
    `uvm_field_int(resp,     UVM_ALL_ON)
    `uvm_field_int(master_id, UVM_ALL_ON)
    `uvm_field_int(attr,      UVM_ALL_ON)
    `uvm_field_int(prot,      UVM_ALL_ON)
  `uvm_object_utils_end

  function new(string name = "axi_item");
    super.new(name);
    len   = 8'd0;
    id    = 4'd0;
    burst = 2'b01;   // INCR
    master_id = 32'd0;
    attr  = 32'd0;
    prot  = 3'd0;
    resp  = 2'b00;
    rdata = 64'h0;
  endfunction

  /* Map ABI packed MemTxAttrs to AXI AxPROT:
   *   attr[0] = secure, attr[1] = user (1=unprivileged),
   *   attr[5] = unspecified (QEMU MemTxAttrs default).
   *   AxPROT[0] = 1 privileged = ~user
   *   AxPROT[1] = 1 non-secure = ~secure
   *   AxPROT[2] = 0 data access
   * For unspecified attributes use the documented safe default:
   * privileged, non-secure, data (3'b011). */
  static function automatic bit [2:0] attr_to_prot(bit [31:0] attr);
    return vcore_mmio::attr_to_prot(attr);
  endfunction

endclass
