`ifndef VCORE_CONFIG_SV
`define VCORE_CONFIG_SV
/*
 * vcore_config.sv - configuration object for a qemu_vcore/dpi_bridge instance.
 * Supports loading defaults from plusargs or override via uvm_config_db.
 */
class vcore_config extends uvm_object;
  `uvm_object_utils(vcore_config)

  int               dev_id     = 0;
  string            shm_path   = "/dev/shm/uvm_bridge";
  string            ram_path   = "/dev/shm/uvm_ram";
  longint unsigned  ram_base   = 64'h0000_0000_4000_0000;
  longint unsigned  ram_size   = 0;
  longint unsigned  debug_base = 64'h0000_0000_0000_F000;
  bit               quiet_log  = 1'b0;

  function new(string name = "vcore_config");
    super.new(name);
  endfunction

  function void load_plusargs();
    void'($value$plusargs("DPI_DEV=%d", dev_id));
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    void'($value$plusargs("DPI_RAM=%s", ram_path));
    void'($value$plusargs("DPI_RAM_BASE=%h", ram_base));
    void'($value$plusargs("DPI_RAM_SIZE=%h", ram_size));
    void'($value$plusargs("DPI_DEBUG_BASE=%h", debug_base));
    if ($test$plusargs("DPI_QUIET"))
      quiet_log = 1'b1;
  endfunction
endclass
`endif
