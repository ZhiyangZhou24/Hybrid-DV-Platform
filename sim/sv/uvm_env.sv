/*
 * uvm_env.sv - top-level UVM environment for the QEMU/UVM co-simulation
 *              bring-up platform.
 */
`include "vcore_sync_monitor.sv"

class cosim_env extends uvm_env;
  `uvm_component_utils(cosim_env)

  axi_master_agent   agent;
  dpi_bridge         bridge;
  vcore_sync_monitor sync_mon;

  function new(string name = "cosim_env", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    agent    = axi_master_agent::type_id::create("agent", this);
    bridge   = dpi_bridge::type_id::create("bridge", this);
    sync_mon = vcore_sync_monitor::type_id::create("sync_mon", this);
  endfunction

  function void connect_phase(uvm_phase phase);
    super.connect_phase(phase);
    bridge.drv = agent.drv;
    bridge.sync_ap.connect(sync_mon.txn_imp);
  endfunction
endclass
