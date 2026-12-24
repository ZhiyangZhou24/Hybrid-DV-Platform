/*
 * axi_monitor.sv - UVM monitor for the AXI4 master interface.
 * Reconstructs single-beat/burst write/read transactions, normalizes
 * data per AXI byte lane, supports W beats arriving before AW, publishes via
 * analysis_port and samples functional coverage.
 */
class axi_monitor extends uvm_monitor;
  `uvm_component_utils(axi_monitor)

  virtual axi_if vif;
  uvm_analysis_port #(axi_item) ap;

  axi_item cur_wr;
  axi_item cur_rd;
  bit      wr_active;
  bit      rd_active;
  int      wr_beat;
  int      rd_beat;
  int      sample_count;

  /* W beats observed before the corresponding AW handshake. */
  bit [63:0] early_w_data[$];
  bit [7:0]  early_w_strb[$];

  covergroup axi_cg with function sample(bit [3:0] is_write, bit [2:0] size,
                                         bit [1:0] burst, bit [7:0] len,
                                         bit [1:0] resp);
    option.per_instance = 1;
    cp_write: coverpoint is_write { bins rd = {0}; bins wr = {1}; }
    cp_size:  coverpoint size     { bins b1 = {0}; bins b2 = {1};
                                    bins b4 = {2}; bins b8 = {3}; }
    cp_burst: coverpoint burst    { bins fixed = {0}; bins incr = {1};
                                    bins wrap = {2}; }
    cp_len:   coverpoint len      { bins single = {0}; bins burst = {[1:255]}; }
    cp_resp:  coverpoint resp     { bins okay = {0}; bins err = {[1:3]}; }
  endgroup

  function new(string name = "axi_monitor", uvm_component parent = null);
    super.new(name, parent);
    ap = new("ap", this);
    axi_cg = new();
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("AXI_MON", "s_axi_vif not set")
  endfunction

  function automatic longint unsigned mon_beat_addr(axi_item t, int unsigned beat);
    longint unsigned nbytes, start, block, off;
    nbytes = 64'd1 << t.size;
    start  = t.addr;
    case (t.burst)
      2'b00: mon_beat_addr = start;
      2'b10: begin
        block = nbytes * (int'(t.len) + 1);
        if (block == 0) block = nbytes;
        off = start % block;
        mon_beat_addr = (start - off) + ((off + beat * nbytes) % block);
      end
      default: mon_beat_addr = start + beat * nbytes;
    endcase
  endfunction

  function automatic bit [63:0] normalize_rdata(axi_item t, int unsigned beat,
                                                bit [63:0] raw);
    longint unsigned nbytes, lane;
    bit [63:0] mask;
    bit [63:0] raw_shifted;
    longint unsigned addr_b;
    addr_b = mon_beat_addr(t, beat);
    nbytes = 1 << t.size;
    lane   = addr_b & 7;
    raw_shifted = raw; /* function-local copy avoids width truncation issues */
    if (nbytes >= 8)
      mask = 64'hffff_ffff_ffff_ffff;
    else
      mask = (64'd1 << (8 * nbytes)) - 64'd1;
    return (raw_shifted >> (8 * lane)) & mask;
  endfunction

  task push_w_beat(axi_item t, int unsigned beat, bit [63:0] raw,
                   bit [7:0] strb);
    bit [63:0] norm;
    norm = normalize_rdata(t, beat, raw);
    if (beat == 0) t.wdata = norm;
    t.wdata_beats.push_back(norm);
    t.wstrb_beats.push_back(strb);
  endtask

  task emit(axi_item t);
    sample_count++;
    ap.write(t);
    axi_cg.sample(t.is_write, t.size, t.burst, t.len, t.resp);
  endtask

  task run_phase(uvm_phase phase);
    cur_wr = null; cur_rd = null;
    wr_active = 0; rd_active = 0;
    wr_beat = 0; rd_beat = 0;
    sample_count = 0;
    forever begin
      @(posedge vif.aclk);
      if (!vif.aresetn) begin
        cur_wr = null; cur_rd = null; wr_active = 0; rd_active = 0;
        wr_beat = 0; rd_beat = 0;
        early_w_data.delete(); early_w_strb.delete();
      end else begin
        if (vif.awvalid && vif.awready) begin
          cur_wr = axi_item::type_id::create("mon_wr");
          cur_wr.is_write = 1;
          cur_wr.id    = vif.awid;
          cur_wr.addr  = 64'(vif.awaddr);
          cur_wr.len   = vif.awlen;
          cur_wr.size  = vif.awsize;
          cur_wr.burst = vif.awburst;
          cur_wr.prot  = vif.awprot;
          cur_wr.master_id = vif.awmaster_id;
          cur_wr.attr  = vif.awattr;
          wr_active    = 1;
          wr_beat      = 0;
          /* Drain W beats that arrived before AW. */
          while (early_w_data.size() > 0) begin
            bit [63:0] d = early_w_data.pop_front();
            bit [7:0]  s = early_w_strb.pop_front();
            push_w_beat(cur_wr, wr_beat, d, s);
            wr_beat++;
          end
        end
        if (vif.wvalid && vif.wready) begin
          if (wr_active) begin
            push_w_beat(cur_wr, wr_beat, vif.wdata, vif.wstrb);
            wr_beat++;
          end else begin
            early_w_data.push_back(vif.wdata);
            early_w_strb.push_back(vif.wstrb);
          end
        end
        if (vif.bvalid && vif.bready && wr_active) begin
          cur_wr.resp = vif.bresp;
          emit(cur_wr);
          wr_active = 0;
          wr_beat = 0;
          cur_wr = null;
        end
        if (vif.arvalid && vif.arready) begin
          cur_rd = axi_item::type_id::create("mon_rd");
          cur_rd.is_write = 0;
          cur_rd.id    = vif.arid;
          cur_rd.addr  = 64'(vif.araddr);
          cur_rd.len   = vif.arlen;
          cur_rd.size  = vif.arsize;
          cur_rd.burst = vif.arburst;
          cur_rd.prot  = vif.arprot;
          cur_rd.master_id = vif.armaster_id;
          cur_rd.attr  = vif.arattr;
          cur_rd.resp  = 0;
          rd_active    = 1;
          rd_beat      = 0;
        end
        if (vif.rvalid && vif.rready && rd_active) begin
          bit [63:0] norm;
          norm = normalize_rdata(cur_rd, rd_beat, vif.rdata);
          if (rd_beat == 0)
            cur_rd.rdata = norm;
          cur_rd.rdata_beats.push_back(norm);
          cur_rd.rresp_beats.push_back(vif.rresp);
          if (vif.rresp != 0)
            cur_rd.resp = vif.rresp;
          rd_beat++;
          if (vif.rlast) begin
            emit(cur_rd);
            rd_active = 0;
            rd_beat = 0;
            cur_rd = null;
          end
        end
      end
    end
  endtask
endclass
