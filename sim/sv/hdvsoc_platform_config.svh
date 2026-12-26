// Generated from platform config (hdvp-qemu-virt-gicv3-ns) by scripts/gen-address-map.py. Do not edit.
`ifndef HDVSOC_PLATFORM_CONFIG_SVH
`define HDVSOC_PLATFORM_CONFIG_SVH
localparam string HDVSOC_PLATFORM_PROFILE = "default";
localparam string HDVSOC_CPU_MODEL = "cortex-a57";
localparam int HDVSOC_CPU_COUNT = 1;
localparam int HDVSOC_RAM_SIZE_MIB = 256;
localparam int HDVSOC_AXI_M_ADDR_BITS = 32;
localparam int HDVSOC_AXI_S_ADDR_BITS = 64;
localparam int HDVSOC_AXI_DATA_BITS = 64;
localparam int HDVSOC_AXI_ID_BITS = 4;
localparam int HDVSOC_IRQ_COUNT = 1;
localparam int HDVSOC_IRQ_SIGNAL_BASE = 56;
localparam int HDVSOC_IRQ_EDGE_MASK = 0;
function automatic int hdvsoc_irq_spi(input int idx);
  case (idx)
    0: return 48;
    default: return -1;
  endcase
endfunction
function automatic int hdvsoc_irq_intid(input int idx);
  case (idx)
    0: return 80;
    default: return -1;
  endcase
endfunction
function automatic int hdvsoc_irq_signal(input int idx);
  if (idx < 0 || idx >= HDVSOC_IRQ_COUNT) return -1;
  return HDVSOC_IRQ_SIGNAL_BASE + idx;
endfunction
function automatic bit hdvsoc_irq_is_edge(input int idx);
  if (idx < 0 || idx >= HDVSOC_IRQ_COUNT) return 1'b0;
  return ((HDVSOC_IRQ_EDGE_MASK >> idx) & 1) != 0;
endfunction
`endif
