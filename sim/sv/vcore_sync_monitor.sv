/*
 * vcore_sync_monitor.sv - SV/UVM transaction-pattern sync trigger.
 *
 * Listens to axi_item transactions published by dpi_bridge.sync_ap (write issue, read completion)
 * or by axi_monitor.ap (post-bus), matches address/data/strobe/master/attr
 * patterns, and triggers a named uvm_event for each matching pattern.
 *
 * Typical use (company-style vcore -> SV synchronization):
 *   env.sync_mon.add_pattern("start_dut", 1'b1,
 *                            32'hffff_fff0, 32'h0000_e000,
 *                            64'h0000_0000_ffff_ffff, 64'hdead_beef);
 *   // in a UVM test/component thread:
 *   env.sync_mon.wait_pattern("start_dut");
 *   // ... execute SV-world operation ...
 *
 * Pattern matching is performed on the QEMU axi-proxy offset (axi_item.addr),
 * not the full QEMU physical address (0x0e000000 + offset), because the SV
 * side receives the window-relative offset.
 */
`ifndef VCORE_SYNC_MONITOR_SV
`define VCORE_SYNC_MONITOR_SV

class vcore_sync_pattern extends uvm_object;
  `uvm_object_utils(vcore_sync_pattern)

  string     name;
  bit        is_write       = 1'b1;
  bit [31:0] addr_mask      = 32'hffff_ffff;
  bit [31:0] addr_val       = 32'h0;
  bit [63:0] data_mask      = 64'hffff_ffff_ffff_ffff;
  bit [63:0] data_val       = 64'h0;
  bit [7:0]  strb_mask      = 8'h00;
  bit [7:0]  strb_val       = 8'h00;
  bit [31:0] master_mask    = 32'h0;
  bit [31:0] master_val     = 32'h0;
  bit [31:0] attr_mask      = 32'h0;
  bit [31:0] attr_val       = 32'h0;

  function new(string name = "vcore_sync_pattern");
    super.new(name);
    this.name = name;
  endfunction
endclass

class vcore_sync_monitor extends uvm_component;
  `uvm_component_utils(vcore_sync_monitor)

  /* Connect from dpi_bridge.sync_ap (write issue, read completion) or axi_monitor.ap (post-bus). */
  uvm_analysis_imp #(axi_item, vcore_sync_monitor) txn_imp;

  vcore_sync_pattern patterns[$];
  uvm_event          events[string];
  int unsigned       match_count[string];
  axi_item           matched[$];

  function new(string name = "vcore_sync_monitor", uvm_component parent = null);
    super.new(name, parent);
    txn_imp = new("txn_imp", this);
  endfunction

  /*
   * Register a pattern.  Defaults: addr exact, data exact, strobe/master/attr
   * not checked.  Returns the created pattern object for optional tuning.
   */
  function vcore_sync_pattern add_pattern(
      string name, bit is_write,
      bit [31:0] addr_mask, bit [31:0] addr_val,
      bit [63:0] data_mask = 64'hffff_ffff_ffff_ffff,
      bit [63:0] data_val  = 64'h0,
      bit [7:0]  strb_mask = 8'h00,
      bit [7:0]  strb_val  = 8'h00,
      bit [31:0] master_mask = 32'h0,
      bit [31:0] master_val  = 32'h0,
      bit [31:0] attr_mask   = 32'h0,
      bit [31:0] attr_val    = 32'h0);
    vcore_sync_pattern p;

    p = new(name);
    p.name        = name;
    p.is_write    = is_write;
    p.addr_mask   = addr_mask;
    p.addr_val    = addr_val;
    p.data_mask   = data_mask;
    p.data_val    = data_val;
    p.strb_mask   = strb_mask;
    p.strb_val    = strb_val;
    p.master_mask = master_mask;
    p.master_val  = master_val;
    p.attr_mask   = attr_mask;
    p.attr_val    = attr_val;
    patterns.push_back(p);
    if (!events.exists(name)) begin
      uvm_event ev;
      ev = new(name);
      events[name] = ev;
    end
    return p;
  endfunction

  function uvm_event get_event(string name);
    uvm_event ev;
    if (!events.exists(name)) begin
      ev = new(name);
      events[name] = ev;
    end
    return events[name];
  endfunction

  function int unsigned get_match_count(string name);
    if (match_count.exists(name)) begin
      return match_count[name];
    end
    return 0;
  endfunction

  function void clear_matches();
    match_count.delete();
    matched.delete();
  endfunction

  /* Hook for subclasses/advanced users; called after event trigger. */
  virtual function void on_match(string pattern_name, axi_item t);
  endfunction

  function void write(axi_item t);
    bit [63:0] data;
    bit [7:0]  strb;
    vcore_sync_pattern p;
    uvm_event ev;

    if (t == null) begin
      return;
    end
    if (t.is_write) begin
      /* wdata_beats / wdata are lane-normalized (unshifted low bits) by the
       * driver/monitor; wstrb stays as the bus lane strobe. */
      if (t.wdata_beats.size() > 0) begin
        data = t.wdata_beats[0];
      end else begin
        data = t.wdata;
      end
      if (t.wstrb_beats.size() > 0) begin
        strb = t.wstrb_beats[0];
      end else begin
        strb = 8'hff;
      end
    end else begin
      /* Read data is only available after completion;
       * do not match pre-driver read requests with stale/zero data. */
      if (t.rdata_beats.size() == 0) begin
        return;
      end
      data = t.rdata_beats[0];
      strb = 8'h00;
    end

    foreach (patterns[i]) begin
      p = patterns[i];
      if (t.is_write !== p.is_write)
        continue;
      if ((t.addr & p.addr_mask) !== (p.addr_val & p.addr_mask))
        continue;
      if ((data & p.data_mask) !== (p.data_val & p.data_mask))
        continue;
      if ((strb & p.strb_mask) !== (p.strb_val & p.strb_mask))
        continue;
      if ((t.master_id & p.master_mask) !== (p.master_val & p.master_mask))
        continue;
      if ((t.attr & p.attr_mask) !== (p.attr_val & p.attr_mask))
        continue;

      if (!match_count.exists(p.name)) begin
        match_count[p.name] = 0;
      end
      match_count[p.name]++;
      matched.push_back(t);
      `uvm_info("VCORE_SYNC",
                $sformatf("pattern '%s' matched: wr=%0d addr=0x%08x data=0x%016x strb=0x%02x master=0x%08x attr=0x%08x",
                          p.name, t.is_write, t.addr, data, strb,
                          t.master_id, t.attr), UVM_LOW)
      ev = get_event(p.name);
      ev.trigger();
      on_match(p.name, t);
    end
  endfunction

  /* Blocking helper: wait until the named pattern triggers once. */
  task wait_pattern(string name);
    uvm_event ev;
    ev = get_event(name);
    ev.wait_trigger();
  endtask
endclass

`endif /* VCORE_SYNC_MONITOR_SV */
