/*
 * ram_dpi.svh - DPI-C imports for the shared guest RAM (data plane).
 * Kept separate from cosim_dpi.svh so plain (non-UVM) SV modules/testbenches
 * can include only what they need.
 */
`ifndef RAM_DPI_SVH
`define RAM_DPI_SVH

import "DPI-C" function void     dpi_bridge_set_ram(input longint unsigned base,
                                                   input longint unsigned size);
import "DPI-C" function int      dpi_bridge_ram_map(input string path);
import "DPI-C" function longint unsigned dpi_bridge_ram_base();
import "DPI-C" function longint unsigned dpi_bridge_ram_size();
import "DPI-C" function int      dpi_bridge_ram_valid(input longint unsigned off,
                                                      input longint unsigned len);
import "DPI-C" function longint unsigned dpi_bridge_ram_read64(input longint unsigned off);
import "DPI-C" function int dpi_bridge_ram_load_file(input string path, input longint unsigned off);
import "DPI-C" function int dpi_bridge_ram_dump_file(input string path, input longint unsigned off, input longint unsigned len);
import "DPI-C" function void     dpi_bridge_ram_write64(input longint unsigned off,
                                                       input longint unsigned data,
                                                       input longint unsigned strb);
import "DPI-C" function int unsigned dpi_bridge_ram_read32(input longint unsigned off);
import "DPI-C" function void         dpi_bridge_ram_write32(input longint unsigned off,
                                                           input int unsigned data,
                                                           input int unsigned strb);
import "DPI-C" function int          dpi_bridge_ram_read_byte(input longint unsigned off);
import "DPI-C" function int          dpi_bridge_ram_write_byte(input longint unsigned off,
                                                              input int unsigned data);

`endif
