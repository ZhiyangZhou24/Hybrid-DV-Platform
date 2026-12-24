// Generated from platform/address-map.json by scripts/gen-address-map.py. Do not edit.
`ifndef HDVSOC_ADDRESS_MAP_SVH
`define HDVSOC_ADDRESS_MAP_SVH
localparam string HDVSOC_PLATFORM_NAME = "hdvp-qemu-virt-gicv3-ns";
localparam int HDVSOC_ABI_VERSION = 3;
localparam longint unsigned HDVSOC_PROXY_BASE = 64'h000000000e000000;
localparam longint unsigned HDVSOC_PROXY_SIZE = 64'h0000000000010000;
localparam int HDVSOC_PROXY_IRQ_SPI = 48;
localparam int HDVSOC_PROXY_INTID = 80;
localparam longint unsigned HDVSOC_DEBUG_BASE_OFFSET = 64'h000000000000f000;
localparam longint unsigned HDVSOC_DEBUG_SIZE = 64'h0000000000000100;
localparam longint unsigned HDVSOC_DEBUG_FINISH_OFFSET = 64'h0000000000000004;
localparam longint unsigned HDVSOC_RAM_BASE = 64'h0000000040000000;
localparam longint unsigned HDVSOC_RAM_SIZE = 64'h0000000010000000;
localparam longint unsigned HDVSOC_PL011_BASE = 64'h0000000009000000;
localparam longint unsigned HDVSOC_PL011_SIZE = 64'h0000000000001000;
localparam int HDVSOC_MAX_OUTSTANDING_PER_DIRECTION = 1;
localparam bit HDVSOC_FORWARD_ADDR_OFFSET = 1'b1;
localparam bit HDVSOC_FORWARD_ADD_BASE_TO_BFM = 1'b0;
localparam bit HDVSOC_REVERSE_ADDR_SYSTEM_PHYSICAL = 1'b1;
localparam bit HDVSOC_REVERSE_MMIO_DEFAULT = 1'b0;
localparam bit HDVSOC_DEBUG_PAGE_BEFORE_DUT = 1'b1;
localparam bit HDVSOC_REVERSE_ASYNC_ALLOWED_RAM_ONLY = 1'b1;
localparam bit HDVSOC_REVERSE_ASYNC_ALLOW_MMIO_DEFAULT = 1'b0;
function automatic bit hdvsoc_reverse_async_policy_allowed(
    input longint unsigned addr, input int size);
  longint unsigned end_addr;
  if (!(size == 1 || size == 2 || size == 4 || size == 8)) return 1'b0;
  if ((addr & (longint'(size) - 1)) != 0) return 1'b0;
  if (addr > 64'hffff_ffff_ffff_ffff - (longint'(size) - 1)) return 1'b0;
  end_addr = addr + longint'(size) - 1;
  if (addr <= HDVSOC_PROXY_BASE + HDVSOC_PROXY_SIZE - 1 &&
      end_addr >= HDVSOC_PROXY_BASE) return 1'b0;
  if (addr >= HDVSOC_RAM_BASE &&
      end_addr <= HDVSOC_RAM_BASE + HDVSOC_RAM_SIZE - 1) return 1'b1;
  return 1'b0;
endfunction
localparam longint unsigned HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE = 64'h0000000009000024;
localparam int HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE = 4;
function automatic bit hdvsoc_reverse_mmio_policy_allowed(
    input longint unsigned addr, input int size, input bit is_write,
    input bit mmio_enabled);
  if (!mmio_enabled) return 1'b0;
  if (size != HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE) return 1'b0;
  if (addr != HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE) return 1'b0;
  return 1'b1;
endfunction
`endif
