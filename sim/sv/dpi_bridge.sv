/*
 * dpi_bridge.sv - UVM component on the simulator side of the QEMU bridge.
 *
 * All DPI calls are SV -> C (import "DPI-C"); there is no export.
 *   - poll_loop: once per aclk, pop from the ABI v3 transaction ring via
 *     dpi_bridge_poll_txn(); drive AXI through axi_master_driver; respond
 *     via dpi_bridge_rsp_txn().
 *   - irq_loop: watch the DUT irq line, publish level changes.
 *   - signal_loop (optional): if a vcore_signal_if is bound in config_db,
 *     mirror its 64-bit sv_to_qemu/qemu_to_sv vectors through the signal
 *     matrix (one batched DPI call per clock when enabled).
 */

`include "cosim_dpi.svh"
`include "vcore_signal_if.sv"
`include "vcore_config.sv"

class dpi_bridge extends uvm_component;
  `uvm_component_utils(dpi_bridge)

  int               dev_id    = 0;
  string            shm_path  = "/dev/shm/uvm_bridge";
  string            ram_path  = "/dev/shm/uvm_ram";
  longint unsigned  ram_base  = 64'h0000_0000_4000_0000;
  longint unsigned  ram_size  = 0;
  virtual axi_if    vif;
  virtual irq_if    irq_vif;
  axi_master_driver drv;
  virtual vcore_signal_if sig_vif;
  bit               has_sig_vif = 1'b0;
  vcore_config      cfg;

  /* Debug/finish page (default offset 0xF000..0xF0FF in the proxy window).
   * Registers: +0x00 RO magic ('VCOR'), +0x04 WO finish code,
   *            +0x08 RO simulator time, +0x10 WO putchar. */
  longint unsigned  debug_base = 64'h0000_0000_0000_F000;
  bit               finished   = 1'b0;
  int               finish_code = 0;
  longint unsigned  txn_count  = 0;
  bit               quiet_log  = 1'b0;
  uvm_event         finish_ev;

  /* Pre-driver transaction stream for request observers.
   * Published after axi_item fields are populated and before AXI transfer. */
  uvm_analysis_port #(axi_item) txn_ap;
  // Exactly one event per transfer. Writes at issue, reads with returned data.
  uvm_analysis_port #(axi_item) sync_ap;

  function new(string name = "dpi_bridge", uvm_component parent = null);
    super.new(name, parent);
    txn_ap = new("txn_ap", this);
    sync_ap = new("sync_ap", this);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("DPI_BR", "s_axi_vif not set in config_db")
    if (!uvm_config_db#(virtual irq_if)::get(this, "", "irq_vif", irq_vif))
      `uvm_fatal("DPI_BR", "irq_vif not set in config_db")
    if (uvm_config_db#(vcore_config)::get(this, "", "vcore_config", cfg)) begin
      // caller-supplied config object takes precedence
    end else begin
      cfg = vcore_config::type_id::create("cfg");
      cfg.load_plusargs();
    end
    dev_id     = cfg.dev_id;
    shm_path   = cfg.shm_path;
    ram_path   = cfg.ram_path;
    ram_base   = cfg.ram_base;
    ram_size   = cfg.ram_size;
    debug_base = cfg.debug_base;
    quiet_log  = cfg.quiet_log;
    if (uvm_config_db#(virtual vcore_signal_if)::get(this, "", "signal_vif", sig_vif))
      has_sig_vif = 1'b1;
    finish_ev = new("finish_ev");
  endfunction

  /* Generic signal API for UVM/UVC consumers (no virtual interface needed). */
  function void drive_signals(longint unsigned levels);
    dpi_bridge_set_signal_mask(levels);
  endfunction

  function longint unsigned sample_signals();
    return dpi_bridge_get_signal_mask();
  endfunction

  function int unsigned signal_events(int idx);
    return dpi_bridge_get_signal_events(idx);
  endfunction

  function int load_ram_file(string path, longint unsigned off);
    return dpi_bridge_ram_load_file(path, off);
  endfunction

  function int dump_ram_file(string path, longint unsigned off,
                             longint unsigned len);
    return dpi_bridge_ram_dump_file(path, off, len);
  endfunction

  task wait_finish();
    if (!finished)
      finish_ev.wait_trigger();
  endtask

  task run_phase(uvm_phase phase);
    if (dpi_bridge_attach(shm_path, dev_id) != 0)
      `uvm_fatal("DPI_BR", $sformatf("attach failed for shm '%s'", shm_path))

    if ($test$plusargs("VCORE_REVERSE")) begin
      if (dpi_bridge_reverse_enable() != 0)
        `uvm_fatal("DPI_BR", "reverse slot unavailable")
    end

    if (ram_size != 0) begin
      dpi_bridge_set_ram(ram_base, ram_size);
      if (dpi_bridge_ram_map(ram_path) != 0)
        `uvm_warning("DPI_BR", $sformatf("ram_map failed for '%s' (size 0x%0h)",
                                         ram_path, ram_size))
      else
        `uvm_info("DPI_BR", $sformatf("ram mapped: %s base=0x%0h size=0x%0h",
                                      ram_path, ram_base, ram_size), UVM_LOW)
    end

    /* wait for DUT reset release before advertising readiness */
    wait (vif.aresetn === 1'b1);
    repeat (2) @(posedge vif.aclk);
    dpi_bridge_quantum_control(0);
    void'(dpi_bridge_ready(dev_id));
    `uvm_info("DPI_BR", $sformatf("bridge ready: shm=%s dev=%0d", shm_path, dev_id), UVM_LOW)

    fork
      poll_loop();
      irq_loop();
      begin
        if (has_sig_vif)
          signal_loop();
      end
    join
  endtask

  task poll_loop();
    longint unsigned seq;
    int     sz;
    int     len;
    int     is_write;
    int     attr;
    int     master_id;
    longint unsigned addr;
    longint unsigned wdata;
    longint unsigned wstrb;
    longint unsigned timestamp_ps;
    longint unsigned dbg_val;
    axi_item it;
    bit     finish_req;

    forever begin
      @(posedge vif.aclk);
      if (dpi_bridge_poll_txn(dev_id, seq, addr, sz, len, is_write,
                              wdata, wstrb, attr, master_id,
                              timestamp_ps) != 0) begin
        txn_count++;
        if (!vcore_mmio::valid_beat(addr, sz, len)) begin
          dpi_bridge_rsp_txn(dev_id, seq, 0, 3);
        end else if (vcore_mmio::debug_access(debug_base, addr, wdata, $time,
                                              is_write != 0, dbg_val, finish_req)) begin
          dpi_bridge_rsp_txn(dev_id, seq, dbg_val, 0);
          if (finish_req) begin
            dpi_bridge_quantum_control(1);
            finish_code = wdata[31:0];
            finished = 1'b1;
            $display("VCORE_FINISH code=%0d txns=%0d sim_time=%0t",
                     finish_code, txn_count, $time);
            finish_ev.trigger();
          end
        end else if (addr[63:32] != 0) begin
          dpi_bridge_rsp_txn(dev_id, seq, 0, 3);
        end else begin
          it = axi_item::type_id::create("it");
          it.is_write = (is_write != 0);
          it.addr     = addr[31:0];
          it.size     = $clog2(sz);
          it.len      = 8'd0; /* ABI v3 transaction payload is single-beat */
          it.burst    = 2'b01;
          it.id       = master_id[3:0];
          it.master_id = master_id;
          it.attr     = attr;
          /* AXI AxPROT: [0]=1 privileged (~user), [1]=1 non-secure (~secure),
           * [2]=instruction (0 for data). */
          it.prot     = axi_item::attr_to_prot(attr);
          it.wdata    = wdata;
          if (is_write != 0)
            it.wstrb_beats.push_back(wstrb[7:0]);
          txn_ap.write(it);
          if (it.is_write) sync_ap.write(it);
          drv.do_transfer(it);
          if (!it.is_write) sync_ap.write(it);
          if (!quiet_log)
            `uvm_info("DPI_BR",
                      $sformatf("t=%0t seq=%0d %s addr=0x%08x size=%0d wdata=0x%0h -> rdata=0x%0h resp=%0d",
                                $time, seq, it.is_write ? "WR" : "RD", it.addr, sz,
                                wdata, it.rdata, it.resp), UVM_LOW)
          dpi_bridge_rsp_txn(dev_id, seq, it.rdata, it.resp);
        end
      end
    end
  endtask

  task irq_loop();
    logic last_irq = 1'b0;

    forever begin
      @(posedge vif.aclk);
      // Both harnesses use 1ns/1ps. Keep publishing during AXI stalls.
      if (vif.aresetn !== 1'b1) dpi_bridge_quantum_control(2);
      if (dpi_bridge_observe_tick($time * 64'd1000) != 0)
        $fatal(1, "bridge quantum synchronization failed");
      if (irq_vif.irq !== last_irq) begin
        last_irq = irq_vif.irq;
        dpi_bridge_set_irq(dev_id, (last_irq === 1'b1) ? 1 : 0);
        `uvm_info("DPI_BR", $sformatf("t=%0t irq -> %0d", $time, last_irq), UVM_LOW)
      end
    end
  endtask

  task signal_loop();
    logic [63:0] last_sv = 64'd0;
    logic [63:0] generic;

    forever begin
      @(posedge vif.aclk);
      generic = sig_vif.sv_to_qemu & 64'h00ff_ffff_ffff_ffff;
      if (generic !== last_sv) begin
        last_sv = generic;
        dpi_bridge_set_signal_mask(generic);
      end
      sig_vif.qemu_to_sv <= dpi_bridge_get_signal_mask();
    end
  endtask

endclass
