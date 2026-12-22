`ifndef VCORE_MMIO_SVH
`define VCORE_MMIO_SVH
/* Shared by the UVM driver and the standalone Verilator DMA harness. */
package vcore_mmio;
  function automatic bit [2:0] attr_to_prot(input bit [31:0] attr);
    // Unspecified = privileged non-secure data. Otherwise use ~secure, ~user.
    return attr[5] ? 3'b011 : {1'b0, ~attr[0], ~attr[1]};
  endfunction

  function automatic bit valid_beat(input longint unsigned addr, input int size, len);
    return len == 1 && (size inside {1, 2, 4, 8}) &&
           (addr & (longint'(size) - 1)) == 0;
  endfunction

  // Decode before narrowing an address to AXI. Return 1 for the entire page,
  // including reserved offsets. The caller must reply before publishing finish.
  function automatic bit debug_access(
      input longint unsigned base, addr, wdata, sim_time, input bit wr,
      output longint unsigned rdata, output bit finish_req);
    longint unsigned off;
    off = addr - base;
    rdata = 0;
    finish_req = 0;
    if (addr < base || off >= 64'h100) return 0;
    case (off)
      64'h00: if (!wr) rdata = 64'h5643_4f52;  // VCOR
      64'h04: finish_req = wr;
      64'h08: if (!wr) rdata = sim_time;
      64'h10: if (wr) $write("%c", wdata[7:0]);
      default: ;
    endcase
    return 1;
  endfunction
endpackage
`endif
