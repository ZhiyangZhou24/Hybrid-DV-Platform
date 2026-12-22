/*
 * dma_smoke_test.sv - UVM test for the OpenTitan DMA DUT (M5).
 * No UVM-side stimulus: all register transactions come from QEMU/guest
 * through the DPI bridge.  Keeps the simulation alive for the bridge.
 */
class dma_smoke_test extends uvm_test;
  `uvm_component_utils(dma_smoke_test)

  cosim_env env;

  function new(string name = "dma_smoke_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    env = cosim_env::type_id::create("env", this);
  endfunction

  task run_phase(uvm_phase phase);
    phase.raise_objection(this);
    `uvm_info("TEST", "dma_smoke_test: waiting for QEMU DMA CSR accesses ...", UVM_LOW)
    env.bridge.wait_finish();
    `uvm_info("TEST", "dma_smoke_test: finish seen, dropping objection", UVM_LOW)
    phase.drop_objection(this);
  endtask
endclass
