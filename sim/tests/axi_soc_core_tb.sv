/*
 * axi_soc_core_tb.sv - CORE-02 qemu_soc integration regression.
 *
 * Scenarios (+SCENARIO=):
 *   nested          forward START held while reverse S_AXI read completes;
 *                   peer verifies forward B is after reverse R; forward result
 *                   read, IRQ rise/fall, seq/direction/ID/handshake counts.
 *   backpressure    reverse RREADY and BREADY held low while forward reads
 *                   complete; validates stable B/R and single completion.
 *   queue_full      DPI async slot preoccupied (queue busy); qemu_soc reverse
 *                   request returns SLVERR without duplicating seq; after
 *                   release next request succeeds.
 *   forward_reset   ID_WIDTH=1 forward in-flight reset -> stale read ID; next
 *                   request safely ID_EXHAUSTED (no AXI AR); late old R is
 *                   dropped/retired only when downstream presents it; then
 *                   request succeeds.
 *   reverse_reset   reverse in-flight reset aborts DPI request; late response
 *                   isolated by sticky fault; next reverse request faults
 *                   without delivering old response (recovery requires new
 *                   bridge session).
 *   peer_exit       compiled with CORE_TIMEOUT>0; peer exits after receiving
 *                   reverse request; clock gate synchronizes peer exit then
 *                   timeout aborts/faults with no normal B/R.
 *
 * The testbench implements a programmable forward AXI slave on m_* and an
 * S_AXI master task driver on s_*; qemu_soc itself is unmodified production RTL.
 */
`timescale 1ns/1ps
`include "cosim_dpi.svh"
module axi_soc_core_tb;
  parameter int IDW = 4;
  parameter logic [31:0] CORE_TIMEOUT = 32'd0;
  localparam int AW = 64;
  localparam int DW = 64;
  localparam logic [63:0] RAM = 64'h0000_0000_4000_0000;

  logic aclk = 1'b0;
  logic clk_gate = 1'b0;
  always begin
    #2;
    if (!clk_gate) aclk = ~aclk;
  end
  logic aresetn = 1'b0;
  logic enable = 1'b0;

  // Forward M_AXI wires (qemu_soc master -> TB forward slave)
  logic [IDW-1:0] f_awid, f_bid, f_arid, f_rid;
  logic [31:0] f_awaddr, f_araddr, f_awmaster_id, f_awattr, f_armaster_id, f_arattr;
  logic [7:0] f_awlen, f_arlen;
  logic [2:0] f_awsize, f_arsize, f_awprot, f_arprot;
  logic [1:0] f_awburst, f_arburst, f_bresp, f_rresp;
  logic f_awvalid, f_awready, f_wvalid, f_wready, f_wlast, f_bvalid, f_bready;
  logic f_arvalid, f_arready, f_rvalid, f_rready, f_rlast;
  logic [63:0] f_wdata, f_rdata;
  logic [7:0] f_wstrb;

  // Reverse S_AXI wires (TB S_AXI master -> qemu_soc slave)
  logic [IDW-1:0] s_awid, s_bid, s_arid, s_rid;
  logic [63:0] s_awaddr, s_araddr, s_wdata, s_rdata;
  logic [7:0] s_awlen, s_arlen, s_wstrb;
  logic [2:0] s_awsize, s_arsize, s_awprot, s_arprot;
  logic [1:0] s_awburst, s_arburst, s_bresp, s_rresp;
  logic [31:0] s_awmaster_id, s_awattr, s_armaster_id, s_arattr;
  logic s_awvalid, s_awready, s_wvalid, s_wready, s_wlast, s_bvalid, s_bready;
  logic s_arvalid, s_arready, s_rvalid, s_rready, s_rlast;

  logic dut_irq, irq_level;
  logic finished, finish_done;
  logic [31:0] finish_code, txn_count, error_count;
  logic master_session_fault, master_bridge_inflight, master_reply_pending;
  logic [31:0] stale_response_count;
  logic slave_fault;
  logic [31:0] slv_wd, slv_rd, slv_brq, slv_pec;

  qemu_soc #(
    .M_ADDR_WIDTH(32), .S_ADDR_WIDTH(64), .DATA_WIDTH(64), .ID_WIDTH(IDW),
    .M_ADDR_MODE_SYSTEM_PHYSICAL(1'b0), .M_ADDR_BASE(64'h0),
    .M_ADD_BASE_TO_BFM(1'b0), .M_DEBUG_HANDLE(1'b1),
    .M_DEBUG_BASE(64'hF000), .S_MMIO_ENABLE(1'b0),
    .S_TIMEOUT_CYCLES(CORE_TIMEOUT), .DEV_ID(0)
  ) soc (
    .aclk, .aresetn, .enable,
    .m_awid(f_awid), .m_awaddr(f_awaddr), .m_awlen(f_awlen), .m_awsize(f_awsize),
    .m_awburst(f_awburst), .m_awprot(f_awprot), .m_awmaster_id(f_awmaster_id),
    .m_awattr(f_awattr), .m_awvalid(f_awvalid), .m_awready(f_awready),
    .m_wdata(f_wdata), .m_wstrb(f_wstrb), .m_wlast(f_wlast), .m_wvalid(f_wvalid),
    .m_wready(f_wready),
    .m_bid(f_bid), .m_bresp(f_bresp), .m_bvalid(f_bvalid), .m_bready(f_bready),
    .m_arid(f_arid), .m_araddr(f_araddr), .m_arlen(f_arlen), .m_arsize(f_arsize),
    .m_arburst(f_arburst), .m_arprot(f_arprot), .m_armaster_id(f_armaster_id),
    .m_arattr(f_arattr), .m_arvalid(f_arvalid), .m_arready(f_arready),
    .m_rid(f_rid), .m_rdata(f_rdata), .m_rresp(f_rresp), .m_rlast(f_rlast),
    .m_rvalid(f_rvalid), .m_rready(f_rready),
    .s_awid(s_awid), .s_awaddr(s_awaddr), .s_awlen(s_awlen), .s_awsize(s_awsize),
    .s_awburst(s_awburst), .s_awprot(s_awprot), .s_awmaster_id(s_awmaster_id),
    .s_awattr(s_awattr), .s_awvalid(s_awvalid), .s_awready(s_awready),
    .s_wdata(s_wdata), .s_wstrb(s_wstrb), .s_wlast(s_wlast), .s_wvalid(s_wvalid),
    .s_wready(s_wready),
    .s_bid(s_bid), .s_bresp(s_bresp), .s_bvalid(s_bvalid), .s_bready(s_bready),
    .s_arid(s_arid), .s_araddr(s_araddr), .s_arlen(s_arlen), .s_arsize(s_arsize),
    .s_arburst(s_arburst), .s_arprot(s_arprot), .s_armaster_id(s_armaster_id),
    .s_arattr(s_arattr), .s_arvalid(s_arvalid), .s_arready(s_arready),
    .s_rid(s_rid), .s_rdata(s_rdata), .s_rresp(s_rresp), .s_rlast(s_rlast),
    .s_rvalid(s_rvalid), .s_rready(s_rready),
    .irq(dut_irq), .irq_level(irq_level),
    .finished(finished), .finish_code(finish_code),
    .txn_count(txn_count), .error_count(error_count),
    .master_session_fault(master_session_fault),
    .master_bridge_inflight(master_bridge_inflight),
    .master_reply_pending(master_reply_pending),
    .stale_response_count(stale_response_count),
    .slave_fault(slave_fault),
    .write_done_count(slv_wd), .read_done_count(slv_rd),
    .backend_req_count(slv_brq), .slave_protocol_error_count(slv_pec)
  );

  // ---------------- forward AXI slave (TB side of m_*) ----------------
  logic m_awready, m_wready, m_bvalid, m_arready, m_rvalid, m_rlast;
  logic [IDW-1:0] m_bid, m_rid;
  logic [1:0] m_bresp, m_rresp;
  logic [63:0] m_rdata;
  assign f_awready = m_awready;
  assign f_wready  = m_wready;
  assign f_bvalid  = m_bvalid;
  assign f_bid     = m_bid;
  assign f_bresp   = m_bresp;
  assign f_arready = m_arready;
  assign f_rvalid  = m_rvalid;
  assign f_rid     = m_rid;
  assign f_rdata   = m_rdata;
  assign f_rresp   = m_rresp;
  assign f_rlast   = m_rlast;
  logic f_aw_v, f_w_v, f_ar_v;
  logic [IDW-1:0] f_awid_q, f_arid_q;
  logic [31:0] f_awaddr_q, f_araddr_q;
  logic [63:0] f_wdata_q;
  logic [7:0] f_wstrb_q;
  logic m_bvalid_q, m_rvalid_q, m_rlast_q;
  logic [IDW-1:0] m_bid_q, m_rid_q;
  logic [1:0] m_bresp_q, m_rresp_q;
  logic [63:0] m_rdata_q;

  int scen; // 0 nested, 1 backpressure, 2 queue_full, 3 forward_reset, 4 reverse_reset, 5 peer_exit
  logic fwd_start_seen;
  logic release_fwd_b;
  logic [31:0] nested_result;
  logic allow_auto_fwd_read;
  logic old_r_inject_active;
  logic old_r_req_toggle;
  logic old_r_done_toggle;
  logic [IDW-1:0] old_r_req_id;
  logic [IDW-1:0] old_r_id_q;

  int fwd_aw_hs, fwd_w_hs, fwd_b_hs, fwd_ar_hs, fwd_r_hs;
  longint unsigned cyc, last_fwd_r_cyc;
  int rev_ar_hs, rev_r_hs, rev_aw_hs, rev_w_hs, rev_b_hs;
  longint unsigned bp_release1_cyc, bp_release2_cyc;
  longint unsigned last_rev_r_hold_cyc;

  int irq_rises, irq_falls;
  logic last_irq;
  always_ff @(posedge aclk) begin
    cyc <= cyc + 1;
    if (f_awvalid && m_awready) fwd_aw_hs <= fwd_aw_hs + 1;
    if (f_wvalid && m_wready) fwd_w_hs <= fwd_w_hs + 1;
    if (m_bvalid && f_bready) fwd_b_hs <= fwd_b_hs + 1;
    if (f_arvalid && m_arready) fwd_ar_hs <= fwd_ar_hs + 1;
    if (m_rvalid && f_rready) begin
      fwd_r_hs <= fwd_r_hs + 1;
      last_fwd_r_cyc <= cyc;
    end
    if (irq_level !== last_irq) begin
      last_irq <= irq_level;
      if (irq_level) irq_rises <= irq_rises + 1;
      else irq_falls <= irq_falls + 1;
    end
  end

  function automatic logic [63:0] fwd_read_data(input logic [31:0] addr);
    logic [31:0] word;
    logic [63:0] val8;
    begin
      word = 32'd0; val8 = 64'd0;
      if (addr == 32'h14) word = nested_result;
      else if (addr == 32'h34) word = 32'hcafebabe;
      else if (addr == 32'h20 || addr == 32'h24 || addr == 32'h28) val8 = 64'h55aa55aa55aa55aa;
      else val8 = 64'h0;
      if (val8 != 64'd0 && (addr == 32'h20 || addr == 32'h24 || addr == 32'h28))
        fwd_read_data = val8;
      else
        fwd_read_data = 64'(word) << (8 * addr[2:0]);
    end
  endfunction

  assign m_awready = aresetn && !f_aw_v && !m_bvalid_q && !old_r_inject_active;
  assign m_wready  = aresetn && !f_w_v && !m_bvalid_q;
  assign m_arready = aresetn && !f_ar_v && !m_rvalid_q && !old_r_inject_active;

  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      f_aw_v <= 1'b0; f_w_v <= 1'b0; f_ar_v <= 1'b0;
      m_bvalid_q <= 1'b0; m_rvalid_q <= 1'b0; m_rlast_q <= 1'b0;
      m_bid_q <= '0; m_bresp_q <= 2'b00;
      m_rid_q <= '0; m_rdata_q <= 64'd0; m_rresp_q <= 2'b00;
      fwd_start_seen <= 1'b0;
      old_r_inject_active <= 1'b0;
      old_r_done_toggle <= 1'b0;
      old_r_id_q <= '0;
    end else begin
      if (m_bvalid_q && f_bready) begin
        m_bvalid_q <= 1'b0;
        f_aw_v <= 1'b0; f_w_v <= 1'b0;
      end
      if (m_rvalid_q && f_rready) begin
        m_rvalid_q <= 1'b0; m_rlast_q <= 1'b0;
        if (old_r_inject_active) begin
          old_r_inject_active <= 1'b0;
          old_r_done_toggle <= old_r_req_toggle;
        end
      end
      if (f_awvalid && m_awready) begin
        f_aw_v <= 1'b1; f_awid_q <= f_awid; f_awaddr_q <= f_awaddr;
      end
      if (f_wvalid && m_wready) begin
        f_w_v <= 1'b1; f_wdata_q <= f_wdata; f_wstrb_q <= f_wstrb;
      end
      if (f_arvalid && m_arready) begin
        f_ar_v <= 1'b1; f_arid_q <= f_arid; f_araddr_q <= f_araddr;
      end
      if (f_aw_v && f_w_v && !m_bvalid_q && !old_r_inject_active) begin
        if (scen == 0 && !release_fwd_b) begin
          fwd_start_seen <= 1'b1;
        end else begin
          m_bvalid_q <= 1'b1;
          m_bid_q <= f_awid_q;
          m_bresp_q <= 2'b00;
        end
      end
      if (f_ar_v && !m_rvalid_q && !old_r_inject_active) begin
        if (!(scen == 3 && !allow_auto_fwd_read)) begin
          m_rvalid_q <= 1'b1;
          m_rid_q <= f_arid_q;
          m_rdata_q <= fwd_read_data(f_araddr_q);
          m_rresp_q <= 2'b00;
          m_rlast_q <= 1'b1;
          f_ar_v <= 1'b0;
        end
      end
      if (!old_r_inject_active && (old_r_req_toggle != old_r_done_toggle) &&
          !m_rvalid_q) begin
        old_r_inject_active <= 1'b1;
        old_r_id_q <= old_r_req_id;
        m_rvalid_q <= 1'b1;
        m_rid_q <= old_r_req_id;
        m_rdata_q <= 64'hdeadbeefcafebabe;
        m_rresp_q <= 2'b00;
        m_rlast_q <= 1'b1;
      end
    end
  end
  assign m_bvalid = m_bvalid_q;
  assign m_bid = m_bid_q;
  assign m_bresp = m_bresp_q;
  assign m_rvalid = m_rvalid_q;
  assign m_rlast = m_rlast_q;
  assign m_rid = m_rid_q;
  assign m_rdata = m_rdata_q;
  assign m_rresp = m_rresp_q;

  // S_AXI idle defaults
  task automatic init_s_axi();
    s_awid = '0; s_awaddr = 64'd0; s_awlen = 8'd0; s_awsize = 3'd3;
    s_awburst = 2'b01; s_awprot = 3'b011; s_awmaster_id = 32'd0; s_awattr = 32'd0;
    s_awvalid = 1'b0;
    s_wdata = 64'd0; s_wstrb = 8'd0; s_wlast = 1'b0; s_wvalid = 1'b0;
    s_bready = 1'b0;
    s_arid = '0; s_araddr = 64'd0; s_arlen = 8'd0; s_arsize = 3'd3;
    s_arburst = 2'b01; s_arprot = 3'b011; s_armaster_id = 32'd0; s_arattr = 32'd0;
    s_arvalid = 1'b0;
    s_rready = 1'b0;
  endtask

  int errors = 0;
  task automatic check(input bit cond, input string msg);
    if (!cond) begin errors++; $display("AXI_CORE_ERROR: %s", msg); end
  endtask

  string sync_dir;
  function automatic bit file_exists(input string path);
    int fd;
    fd = $fopen(path, "r");
    if (fd != 0) begin $fclose(fd); return 1'b1; end
    return 1'b0;
  endfunction
  task automatic write_sync(input string name);
    int fd;
    string path;
    path = $sformatf("%s/%s", sync_dir, name);
    fd = $fopen(path, "w");
    if (fd == 0) $fatal(1, "cannot write sync file %s", path);
    $fwrite(fd, "1\n");
    $fclose(fd);
  endtask
  task automatic wait_sync(input string name, input int max_cycles, output bit found);
    string path;
    int n;
    path = $sformatf("%s/%s", sync_dir, name);
    found = 1'b0;
    for (n = 0; n < max_cycles; n++) begin
      if (file_exists(path)) begin found = 1'b1; break; end
      @(posedge aclk);
    end
  endtask

  function automatic logic [2:0] axsize(input logic [3:0] bytes);
    case (bytes)
      4'd1: axsize = 3'd0;
      4'd2: axsize = 3'd1;
      4'd4: axsize = 3'd2;
      default: axsize = 3'd3;
    endcase
  endfunction

  task automatic send_ar(input logic [63:0] addr, input logic [3:0] bytes,
                         input logic [IDW-1:0] id);
    @(negedge aclk);
    s_arid = id; s_araddr = addr; s_arlen = 8'd0; s_arsize = axsize(bytes);
    s_arburst = 2'b01; s_arprot = 3'b011; s_arvalid = 1'b1;
    do @(posedge aclk); while (!(s_arvalid && s_arready));
    rev_ar_hs++;
    @(negedge aclk); s_arvalid = 1'b0;
  endtask

  task automatic s_axi_rd(input logic [63:0] addr, input logic [3:0] bytes,
                          input logic [IDW-1:0] id, input int hold_cycles,
                          output logic [63:0] raw, output logic [1:0] resp);
    logic [63:0] hold_raw;
    logic [IDW-1:0] hold_id;
    logic [1:0] hold_resp;
    logic hold_last;
    int n;
    send_ar(addr, bytes, id);
    wait (s_rvalid === 1'b1);
    if (hold_cycles > 0) begin
      @(negedge aclk);
      hold_raw = s_rdata; hold_id = s_rid; hold_resp = s_rresp; hold_last = s_rlast;
      for (n = 0; n < hold_cycles; n++) begin
        check(s_rvalid === 1'b1 && s_rdata === hold_raw && s_rid === hold_id &&
              s_rresp === hold_resp && s_rlast === hold_last,
              "reverse R stable during RREADY backpressure");
        @(posedge aclk);
        if (s_rvalid !== 1'b1) break;
      end
      bp_release1_cyc = cyc;
    end
    @(negedge aclk);
    s_rready = 1'b1;
    do @(posedge aclk); while (!(s_rvalid && s_rready));
    raw = s_rdata; resp = s_rresp;
    check(s_rid == id && s_rlast === 1'b1, "reverse R ID/RLAST");
    rev_r_hs++;
    @(negedge aclk); s_rready = 1'b0;
  endtask

  task automatic send_aw_w(input logic [63:0] addr, input logic [3:0] bytes,
                           input logic [63:0] data, input logic [7:0] strb,
                           input logic [IDW-1:0] id);
    logic aw_done, w_done;
    aw_done = 0; w_done = 0;
    @(negedge aclk);
    s_awid = id; s_awaddr = addr; s_awlen = 8'd0; s_awsize = axsize(bytes);
    s_awburst = 2'b01; s_awprot = 3'b011;
    s_wdata = data << (8 * addr[2:0]); s_wstrb = strb; s_wlast = 1'b1;
    s_awvalid = 1'b1; s_wvalid = 1'b1;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (s_awvalid && s_awready) begin aw_done = 1; rev_aw_hs++; end
      if (s_wvalid && s_wready) begin w_done = 1; rev_w_hs++; end
      @(negedge aclk);
      if (aw_done) s_awvalid = 1'b0;
      if (w_done) s_wvalid = 1'b0;
    end
  endtask

  task automatic s_axi_wr(input logic [63:0] addr, input logic [3:0] bytes,
                          input logic [63:0] data, input logic [7:0] strb,
                          input logic [IDW-1:0] id, input int hold_cycles,
                          output logic [1:0] resp);
    logic [IDW-1:0] hold_id;
    logic [1:0] hold_resp;
    int n;
    send_aw_w(addr, bytes, data, strb, id);
    wait (s_bvalid === 1'b1);
    if (hold_cycles > 0) begin
      @(negedge aclk);
      hold_id = s_bid; hold_resp = s_bresp;
      for (n = 0; n < hold_cycles; n++) begin
        check(s_bvalid === 1'b1 && s_bid === hold_id && s_bresp === hold_resp,
              "reverse B stable during BREADY backpressure");
        @(posedge aclk);
        if (s_bvalid !== 1'b1) break;
      end
      bp_release2_cyc = cyc;
    end
    @(negedge aclk);
    s_bready = 1'b1;
    do @(posedge aclk); while (!(s_bvalid && s_bready));
    resp = s_bresp;
    check(s_bid == id, "reverse B ID");
    rev_b_hs++;
    @(negedge aclk); s_bready = 1'b0;
  endtask

  task automatic pulse_reset(input int cycles);
    @(negedge aclk);
    aresetn = 1'b0;
    repeat (cycles) @(posedge aclk);
    @(negedge aclk);
    aresetn = 1'b1;
    repeat (2) @(posedge aclk);
  endtask

  // ---------------- scenario main ----------------
  initial begin : main_proc
    string shm_path, gate_file;
    int ret, i;
    logic [63:0] raw;
    logic [1:0] resp;
    bit found;
    logic [IDW-1:0] captured_old_id, old_id0, old_id1;
    longint unsigned direct_seq, direct_data;
    int direct_resp, prc;

    shm_path = "/dev/shm/uvm_bridge";
    sync_dir = "/tmp";
    gate_file = "";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    void'($value$plusargs("SYNC_DIR=%s", sync_dir));
    void'($value$plusargs("GATE_FILE=%s", gate_file));
    ret = $value$plusargs("SCENARIO=%d", scen); if (ret == 0) scen = 0;
    errors = 0; cyc = 0; last_fwd_r_cyc = 0;
    fwd_aw_hs = 0; fwd_w_hs = 0; fwd_b_hs = 0; fwd_ar_hs = 0; fwd_r_hs = 0;
    rev_ar_hs = 0; rev_r_hs = 0; rev_aw_hs = 0; rev_w_hs = 0; rev_b_hs = 0;
    irq_rises = 0; irq_falls = 0; last_irq = 0;
    fwd_start_seen = 0; release_fwd_b = 0; nested_result = 0;
    allow_auto_fwd_read = 0; old_r_req_toggle = 0; old_r_req_id = '0;
    dut_irq = 0; enable = 0;
    init_s_axi();

    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse enable failed");
    dpi_bridge_set_ram(32'h4000_0000, 32'h1000_0000);
    repeat (4) @(posedge aclk);
    @(negedge aclk); aresetn = 1'b1;
    repeat (2) @(posedge aclk);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "ready failed");
    enable = 1'b1;
    $display("AXI_CORE_READY scenario=%0d idw=%0d timeout=%0d", scen, IDW, CORE_TIMEOUT);
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    repeat (2) @(posedge aclk);

    if (scen == 0) begin
      // Nested: peer forward START -> reverse read -> forward B -> result read.
      wait (fwd_start_seen === 1'b1);
      check(fwd_aw_hs == 1 && fwd_w_hs == 1 && fwd_b_hs == 0,
            "nested forward START held before B");
      s_axi_rd(RAM, 8, IDW'(5), 0, raw, resp);
      check(resp == 2'b00 && raw == 64'h123456789abcdef0, "nested reverse read data/OKAY");
      nested_result = raw[31:0] ^ raw[63:32];
      dut_irq = 1'b1;
      release_fwd_b = 1'b1;
      wait (fwd_b_hs == 1);
      dut_irq = 1'b0;
      wait (fwd_ar_hs == 1 && fwd_r_hs == 1);
      repeat (4) @(posedge aclk);
      check(fwd_aw_hs == 1 && fwd_w_hs == 1 && fwd_b_hs == 1 &&
            fwd_ar_hs == 1 && fwd_r_hs == 1,
            $sformatf("nested forward handshakes aw=%0d w=%0d b=%0d ar=%0d r=%0d",
                      fwd_aw_hs, fwd_w_hs, fwd_b_hs, fwd_ar_hs, fwd_r_hs));
      check(rev_ar_hs == 1 && rev_r_hs == 1, "nested reverse AR/R exactly once");
      check(slv_brq == 1 && slv_rd == 1 && slv_wd == 0,
            $sformatf("nested backend=%0d rd=%0d wd=%0d", slv_brq, slv_rd, slv_wd));
      check(irq_rises >= 1 && irq_falls >= 1, "nested IRQ rise/fall");
      check(!slave_fault && !master_session_fault && stale_response_count == 0 &&
            slv_pec == 0, "nested no fault/stale/protocol error");
      if (errors == 0)
        $display("AXI_CORE:nested PASS cycles=%0d fwd_aw=%0d fwd_b=%0d rev_ar=%0d rev_r=%0d backend=%0d irq=%0d/%0d",
                 cyc, fwd_aw_hs, fwd_b_hs, rev_ar_hs, rev_r_hs, slv_brq,
                 irq_rises, irq_falls);
      else
        $display("AXI_CORE:nested FAIL errors=%0d", errors);
    end else if (scen == 1) begin
      // Backpressure: reverse R/B held while forward reads complete.
      s_axi_rd(RAM, 8, IDW'(6), 30000, raw, resp);
      check(resp == 2'b00 && raw == 64'h1122334455667788, "bp reverse R data/OKAY");
      wait (fwd_r_hs == 1);
      check(last_fwd_r_cyc < bp_release1_cyc,
            $sformatf("bp forward read completed during R hold fwd=%0d release=%0d",
                      last_fwd_r_cyc, bp_release1_cyc));
      s_axi_wr(RAM + 64'h20, 8, 64'hdeadbeefcafebabe, 8'hff, IDW'(7), 30000, resp);
      check(resp == 2'b00, "bp reverse B OKAY");
      wait (fwd_r_hs == 2);
      check(last_fwd_r_cyc < bp_release2_cyc,
            $sformatf("bp forward read completed during B hold fwd=%0d release=%0d",
                      last_fwd_r_cyc, bp_release2_cyc));
      repeat (4) @(posedge aclk);
      check(rev_ar_hs == 1 && rev_r_hs == 1 && rev_aw_hs == 1 && rev_w_hs == 1 && rev_b_hs == 1,
            $sformatf("bp reverse handshakes ar=%0d r=%0d aw=%0d w=%0d b=%0d",
                      rev_ar_hs, rev_r_hs, rev_aw_hs, rev_w_hs, rev_b_hs));
      check(fwd_ar_hs == 2 && fwd_r_hs == 2, "bp two forward reads completed");
      check(slv_brq == 2 && slv_rd == 1 && slv_wd == 1,
            $sformatf("bp backend=%0d rd=%0d wd=%0d", slv_brq, slv_rd, slv_wd));
      check(!slave_fault && !master_session_fault && stale_response_count == 0 &&
            slv_pec == 0, "bp no fault/stale/protocol error");
      if (errors == 0)
        $display("AXI_CORE:backpressure PASS cycles=%0d fwd_ar=%0d fwd_r=%0d rev_ar=%0d rev_aw=%0d backend=%0d",
                 cyc, fwd_ar_hs, fwd_r_hs, rev_ar_hs, rev_aw_hs, slv_brq);
      else
        $display("AXI_CORE:backpressure FAIL errors=%0d", errors);
    end else if (scen == 2) begin
      // Queue full/busy: preoccupy DPI async slot, qemu_soc must get SLVERR
      // without publishing a second seq; after release next request succeeds.
      direct_seq = 0;
      if (dpi_bridge_reverse_try_submit(RAM, 8, 0, 0, direct_seq) != 0 ||
          direct_seq != 1)
        $fatal(1, "queue_full direct submit failed seq=%0d", direct_seq);
      s_axi_rd(RAM + 64'h10, 8, IDW'(3), 0, raw, resp);
      check(resp == 2'b10, $sformatf("queue_full busy -> SLVERR got=%0d", resp));
      prc = 0;
      for (i = 0; i < 2000000; i++) begin
        prc = dpi_bridge_reverse_poll_response(direct_seq, direct_data, direct_resp);
        if (prc == 1) break;
        @(posedge aclk);
      end
      check(prc == 1 && direct_resp == 0 && direct_data == 64'hfeedfacecafebeef,
            $sformatf("queue_full direct response prc=%0d resp=%0d data=0x%0h",
                      prc, direct_resp, direct_data));
      s_axi_rd(RAM + 64'h10, 8, IDW'(4), 0, raw, resp);
      check(resp == 2'b00 && raw == 64'h123456789abcdef0,
            "queue_full recovery read OKAY/data");
      repeat (4) @(posedge aclk);
      check(slv_brq == 2 && slv_rd == 2 && slv_wd == 0,
            $sformatf("queue_full backend=%0d rd=%0d wd=%0d", slv_brq, slv_rd, slv_wd));
      check(!slave_fault && !master_session_fault && stale_response_count == 0 &&
            slv_pec == 0, "queue_full no fault/stale/protocol error");
      if (errors == 0)
        $display("AXI_CORE:queue_full PASS cycles=%0d backend=%0d rd=%0d direct_seq=%0d",
                 cyc, slv_brq, slv_rd, direct_seq);
      else
        $display("AXI_CORE:queue_full FAIL errors=%0d", errors);
    end else if (scen == 3) begin
      // Forward in-flight reset + ID exhaustion + late response drop/recovery.
      wait (fwd_ar_hs == 1 && f_ar_v === 1'b1);
      captured_old_id = f_arid_q; old_id0 = captured_old_id;
      check(fwd_aw_hs == 0 && fwd_ar_hs == 1 && fwd_r_hs == 0,
            "forward_reset first AR in flight");
      pulse_reset(4);
      // Second same-master_id request allocates the other ID (IDW=1 has 2 IDs).
      wait (fwd_ar_hs == 2 && f_ar_v === 1'b1);
      old_id1 = f_arid_q;
      pulse_reset(4);
      wait_sync("exhausted_done", 2000000, found);
      check(found, "forward_reset peer saw ID_EXHAUSTED seq3");
      // Downstream presents both stale old responses; BFM drops/retires each.
      old_r_req_id = old_id0;
      old_r_req_toggle = ~old_r_req_toggle;
      wait (old_r_done_toggle == old_r_req_toggle);
      old_r_req_id = old_id1;
      old_r_req_toggle = ~old_r_req_toggle;
      wait (old_r_done_toggle == old_r_req_toggle);
      repeat (2) @(posedge aclk);
      write_sync("old_r_dropped");
      allow_auto_fwd_read = 1'b1;
      wait (fwd_ar_hs == 3 && fwd_r_hs == 3);
      wait_sync("seq4_done", 2000000, found);
      check(found, "forward_reset peer saw seq4 OKAY");
      repeat (4) @(posedge aclk);
      check(fwd_ar_hs == 3, $sformatf("forward_reset AR handshakes=%0d (seq3 rejected locally)", fwd_ar_hs));
      check(fwd_r_hs == 3, $sformatf("forward_reset R handshakes=%0d (2 old drops + seq4)", fwd_r_hs));
      check(stale_response_count == 2,
            $sformatf("forward_reset stale_response_count=%0d", stale_response_count));
      check(!master_session_fault, "forward_reset session healthy after stale retire/new session");
      check(!slave_fault && slv_pec == 0, "forward_reset no slave fault/protocol error");
      if (errors == 0)
        $display("AXI_CORE:forward_reset PASS cycles=%0d ar_hs=%0d r_hs=%0d stale=%0d",
                 cyc, fwd_ar_hs, fwd_r_hs, stale_response_count);
      else
        $display("AXI_CORE:forward_reset FAIL errors=%0d", errors);
    end else if (scen == 4) begin
      // Reverse in-flight reset: abort old request, isolate late response.
      send_ar(RAM, 8, IDW'(2));
      wait (slv_brq == 1);
      wait_sync("rev_req", 2000000, found);
      check(found, "reverse_reset peer received request");
      pulse_reset(4);
      check((dpi_bridge_reverse_status() & 32'h4) != 0,
            "reverse_reset DPI session faulted after abort");
      write_sync("reset_done");
      wait_sync("late_sent", 2000000, found);
      check(found, "reverse_reset peer sent late response");
      // New reverse request must fault without delivering the old response.
      @(negedge aclk);
      s_arid = IDW'(3); s_araddr = RAM + 64'h8; s_arlen = 8'd0; s_arsize = 3'd3;
      s_arburst = 2'b01; s_arprot = 3'b011; s_arvalid = 1'b1;
      do @(posedge aclk); while (!(s_arvalid && s_arready));
      rev_ar_hs++;
      @(negedge aclk); s_arvalid = 1'b0;
      for (i = 0; i < 1000 && !slave_fault; i++) @(posedge aclk);
      repeat (4) @(posedge aclk);
      check(slave_fault === 1'b1, "reverse_reset new request hits sticky slave fault");
      check(s_rvalid === 1'b0 && s_bvalid === 1'b0,
            "reverse_reset no normal R/B delivered");
      check(slv_rd == 0 && slv_wd == 0, "reverse_reset old response not counted/completed");
      check(slv_brq == 1, $sformatf("reverse_reset backend request count=%0d", slv_brq));
      check((dpi_bridge_reverse_status() & 32'h4) != 0, "reverse_reset DPI fault sticky");
      if (errors == 0)
        $display("AXI_CORE:reverse_reset PASS cycles=%0d backend=%0d rd=%0d slave_fault=%0d",
                 cyc, slv_brq, slv_rd, slave_fault);
      else
        $display("AXI_CORE:reverse_reset FAIL errors=%0d", errors);
    end else if (scen == 5) begin
      // Peer exit during reverse request; timeout_cycles advances only after
      // the external harness confirms peer received request and exited.
      send_ar(RAM, 8, IDW'(1));
      wait (slv_brq == 1);
      @(negedge aclk);
      clk_gate = 1'b1;
      $display("AXI_CORE_WAIT_GATE brq=%0d", slv_brq);
      while (!file_exists(gate_file)) #10000;
      clk_gate = 1'b0;
      wait (slave_fault === 1'b1);
      repeat (4) @(posedge aclk);
      check(s_rvalid === 1'b0 && s_bvalid === 1'b0, "peer_exit no normal R/B");
      check(slv_rd == 0 && slv_wd == 0, "peer_exit no completion counted");
      check(slv_brq == 1, "peer_exit backend request submitted once");
      if (errors == 0)
        $display("AXI_CORE:peer_exit PASS cycles=%0d backend=%0d slave_fault=%0d timeout=%0d",
                 cyc, slv_brq, slave_fault, CORE_TIMEOUT);
      else
        $display("AXI_CORE:peer_exit FAIL errors=%0d", errors);
    end else begin
      $fatal(1, "unknown SCENARIO=%0d", scen);
    end
    $finish;
  end
  initial begin
    // Watchdog: peer_exit waits on gate file; arm timeout only after release.
    if (CORE_TIMEOUT != 0) wait (clk_gate === 1'b0 && aresetn === 1'b1);
    #20ms;
    $fatal(1, "AXI_CORE watchdog timeout scenario=%0d", scen);
  end
endmodule
