/*
 * axi_master_agent.sv - AXI4 master driver for the DUT register port (S_AXI).
 *
 * Supports single-beat and burst transfers (INCR/FIXED/WRAP), narrow/aligned
 * accesses, byte strobes and response capture.  Data on the 64-bit bus follows
 * AXI byte-lane rules (lane = beat_addr[2:0]).  For bursts, optional per-beat
 * inputs are in t.wdata_beats / t.wstrb_beats and outputs in t.rdata_beats /
 * t.rresp_beats; single-beat behavior remains compatible with QEMU MMIO.
 */
class axi_master_driver extends uvm_component;
  `uvm_component_utils(axi_master_driver)

  virtual axi_if vif;

  function new(string name = "axi_master_driver", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db#(virtual axi_if)::get(this, "", "s_axi_vif", vif))
      `uvm_fatal("AXI_DRV", "s_axi_vif not set in config_db")
  endfunction

  /* Address of beat N per AXI4 INCR/FIXED/WRAP rules (64-bit safe). */
  function automatic longint unsigned beat_addr(axi_item t, int unsigned beat);
    longint unsigned nbytes, start, block, off;
    nbytes = 64'd1 << t.size;
    start  = t.addr;
    case (t.burst)
      2'b00: beat_addr = start;                       /* FIXED */
      2'b10: begin                                    /* WRAP */
        block = nbytes * (int'(t.len) + 1);
        if (block == 0) block = nbytes;
        off = start % block;
        beat_addr = (start - off) + ((off + beat * nbytes) % block);
      end
      default: beat_addr = start + beat * nbytes;     /* INCR */
    endcase
  endfunction

  task automatic do_transfer(axi_item t);
    longint unsigned nbytes, idx, max_beats, beats_left, off;
    int unsigned nbeats;
    axi_item sub;

    /* Legacy UVM driver is bound to the default 32-bit axi_if; never
     * silently truncate a 64-bit address. 64-bit paths use qemu_axi_master. */
    if (t.addr[63:32] != 32'd0)
      `uvm_fatal("AXI_DRV", $sformatf("64-bit address 0x%016x requires 64-bit interface/backend", t.addr))
    if (t.burst == 2'b01 && t.len > 0) begin
      nbytes = 64'd1 << t.size;
      nbeats = int'(t.len) + 1;
      if ((t.addr[11:0] + nbytes * nbeats) > 4096) begin
        /* AXI4 requires INCR bursts not to cross 4KiB boundaries: split. */
        t.rdata_beats.delete();
        t.rresp_beats.delete();
        t.resp = 2'b00;
        idx = 0;
        while (idx < nbeats) begin
          off = (t.addr + idx * nbytes) & 64'hfff;
          max_beats = (64'd4096 - off) / nbytes;
          if (max_beats == 0) max_beats = 1;
          beats_left = nbeats - idx;
          if (max_beats > beats_left) max_beats = beats_left;

          sub = new("split_sub");
          sub.is_write = t.is_write;
          sub.addr     = t.addr + idx * nbytes;
          sub.size     = t.size;
          sub.burst    = 2'b01;
          sub.id       = t.id;
          sub.len      = max_beats - 1;
          sub.prot     = t.prot;
          sub.master_id = t.master_id;
          sub.attr     = t.attr;
          sub.wdata    = t.wdata;
          for (int b = 0; b < max_beats; b++) begin
            if (t.wdata_beats.size() > idx + b)
              sub.wdata_beats.push_back(t.wdata_beats[idx + b]);
            else
              sub.wdata_beats.push_back(t.wdata);
            if (t.wstrb_beats.size() > idx + b)
              sub.wstrb_beats.push_back(t.wstrb_beats[idx + b]);
          end
          if (sub.is_write) do_write(sub);
          else              do_read(sub);
          if (sub.resp != 2'b00) t.resp = sub.resp;
          for (int b = 0; b < sub.rdata_beats.size(); b++) begin
            t.rdata_beats.push_back(sub.rdata_beats[b]);
            t.rresp_beats.push_back(sub.rresp_beats[b]);
          end
          if (idx == 0 && sub.rdata_beats.size() > 0)
            t.rdata = sub.rdata_beats[0];
          idx += max_beats;
        end
        return;
      end
    end
    if (t.is_write)
      do_write(t);
    else
      do_read(t);
  endtask

  task automatic drive_w_beat(axi_item t, int unsigned beat);
    longint unsigned addr_b, nbytes, lane;
    bit [7:0]    strb;
    bit [63:0]   raw_data, data_lane;

    addr_b  = beat_addr(t, beat);
    nbytes  = 1 << t.size;
    lane    = addr_b & 7;
    if (t.wstrb_beats.size() > beat)
      strb = t.wstrb_beats[beat];
    else
      strb = (((8'd1 << nbytes) - 8'd1) & 8'hff) << lane;
    if (t.wdata_beats.size() > beat)
      raw_data = t.wdata_beats[beat];
    else
      raw_data = t.wdata;
    data_lane = raw_data << (8 * lane);
    vif.wdata  <= data_lane;
    vif.wstrb  <= strb;
    vif.wlast  <= (beat == int'(t.len)) ? 1'b1 : 1'b0;
    vif.wvalid <= 1'b1;
  endtask

  task automatic do_write(axi_item t);
    int unsigned nbeats, beat;
    bit          aw_done, w_done;

    nbeats  = int'(t.len) + 1;
    aw_done = 1'b0;
    w_done  = 1'b0;
    beat    = 0;

    /* AXI4 allows AW and W channels to make progress independently; some
     * slaves wait for WVALID before AWREADY. Drive both concurrently. */
    @(posedge vif.aclk);
    vif.awid        <= t.id;
    vif.awaddr      <= t.addr;
    vif.awlen       <= t.len;
    vif.awsize      <= t.size;
    vif.awburst     <= t.burst;
    vif.awprot      <= t.prot;
    vif.awmaster_id <= t.master_id;
    vif.awattr      <= t.attr;
    vif.awvalid     <= 1'b1;
    drive_w_beat(t, 0);

    while (!(aw_done && w_done)) begin
      @(posedge vif.aclk);
      if (!aw_done && vif.awvalid && vif.awready) begin
        aw_done = 1'b1;
        vif.awvalid <= 1'b0;
      end
      if (!w_done && vif.wvalid && vif.wready) begin
        if (beat == nbeats - 1) begin
          w_done = 1'b1;
          vif.wvalid <= 1'b0;
          vif.wlast  <= 1'b0;
        end else begin
          beat++;
          drive_w_beat(t, beat);
        end
      end
    end

    /* B channel response */
    vif.bready <= 1'b1;
    do @(posedge vif.aclk); while (!(vif.bvalid && vif.bready));
    t.resp = vif.bresp;
    vif.bready <= 1'b0;
  endtask

  task automatic do_read(axi_item t);
    int unsigned nbeats, beat;
    longint unsigned nbytes, lane, addr_b;
    bit [63:0]   raw, mask, val;
    bit          last;
    bit [1:0]    resp;
    bit          done;

    nbeats = int'(t.len) + 1;

    /* AR channel handshake */
    @(posedge vif.aclk);
    vif.arid       <= t.id;
    vif.araddr     <= t.addr;
    vif.arlen      <= t.len;
    vif.arsize     <= t.size;
    vif.arburst    <= t.burst;
    vif.arprot     <= t.prot;
    vif.armaster_id <= t.master_id;
    vif.arattr     <= t.attr;
    vif.arvalid    <= 1'b1;
    done = 1'b0;
    while (!done) begin
      @(posedge vif.aclk);
      if (vif.arvalid && vif.arready) begin
        done = 1'b1;
        vif.arvalid <= 1'b0;
      end
    end

    t.rdata_beats.delete();
    t.rresp_beats.delete();
    t.resp = 2'b00;
    vif.rready <= 1'b1;
    for (beat = 0; beat < nbeats; beat++) begin
      do @(posedge vif.aclk); while (!(vif.rvalid && vif.rready));
      raw   = vif.rdata;
      resp  = vif.rresp;
      last  = vif.rlast;
      addr_b = beat_addr(t, beat);
      nbytes = 1 << t.size;
      lane   = addr_b & 7;
      if (nbytes >= 8)
        mask = 64'hffff_ffff_ffff_ffff;
      else
        mask = (64'd1 << (8 * nbytes)) - 64'd1;
      val = (raw >> (8 * lane)) & mask;
      t.rdata_beats.push_back(val);
      t.rresp_beats.push_back(resp);
      if (resp != 2'b00)
        t.resp = resp;
      if (beat == 0)
        t.rdata = val;
      if (last !== ((beat == nbeats - 1) ? 1'b1 : 1'b0)) begin
        `uvm_error("AXI_DRV",
          $sformatf("RLAST mismatch beat=%0d/%0d last=%0b", beat, nbeats, last))
      end
    end
    vif.rready <= 1'b0;
  endtask

endclass

class axi_master_agent extends uvm_agent;
  `uvm_component_utils(axi_master_agent)

  axi_master_driver drv;

  function new(string name = "axi_master_agent", uvm_component parent = null);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    drv = axi_master_driver::type_id::create("drv", this);
  endfunction
endclass
