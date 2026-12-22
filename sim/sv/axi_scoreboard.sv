/*
 * axi_scoreboard.sv - minimal UVM scoreboard receiving monitor transactions.
 * Counts write/read items and flags non-OKAY responses; tests may also inspect
 * the recorded item queue.
 */
class axi_scoreboard extends uvm_scoreboard;
  `uvm_component_utils(axi_scoreboard)

  uvm_analysis_imp #(axi_item, axi_scoreboard) imp;
  int writes;
  int reads;
  int errors;
  axi_item items[$];

  function new(string name = "axi_scoreboard", uvm_component parent = null);
    super.new(name, parent);
    imp = new("imp", this);
  endfunction

  function void write(axi_item t);
    items.push_back(t);
    if (t.is_write) writes++;
    else reads++;
    if (t.resp != 2'b00)
      errors++;
  endfunction
endclass
