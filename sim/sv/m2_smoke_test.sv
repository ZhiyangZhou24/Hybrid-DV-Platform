/*
 * m2_smoke_test.sv - M2 smoke test: the test does not start any stimulus;
 * all register transactions come from QEMU through the DPI bridge.
 * It only keeps the simulation alive so the bridge can serve QEMU requests.
 */
class m2_smoke_test extends uvm_test;
  `uvm_component_utils(m2_smoke_test)

  cosim_env env;

  function new(string name = "m2_smoke_test", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    env = cosim_env::type_id::create("env", this);
  endfunction

  task run_phase(uvm_phase phase);
    phase.raise_objection(this);
    `uvm_info("TEST", "m2_smoke_test: waiting for QEMU register accesses ...", UVM_LOW)
    if ($test$plusargs("CHECK_GUEST_SYNC")) begin
      void'(env.sync_mon.add_pattern("read_data", 0, '1, 0, '1, 64'hdead_beef));
      void'(env.sync_mon.add_pattern("read_addr", 0, '1, 'h10, 0));
      void'(env.sync_mon.add_pattern("write", 1, '1, 'h10, '1, 64'h1122_3344));
    end
    env.bridge.wait_finish();
    if ($test$plusargs("CHECK_GUEST_SYNC")) begin
      if (env.sync_mon.get_match_count("read_data") != 1 ||
          env.sync_mon.get_match_count("read_addr") != 1 ||
          env.sync_mon.get_match_count("write") != 1) begin
        `uvm_error("TEST", "expected one data read, one address read and one write match")
      end else begin
        `uvm_info("TEST", "GUEST_SYNC_MATCH: PASS", UVM_LOW)
      end
    end
    `uvm_info("TEST", "m2_smoke_test: finish seen, dropping objection", UVM_LOW)
    phase.drop_objection(this);
  endtask
endclass
