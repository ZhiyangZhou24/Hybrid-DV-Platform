/*
 * axi_differential_tb.sv - AXI-16 differential verification harness (R1 fix
 * INC-07: independent actual-handshake transaction/order/IRQ monitors on each
 * path + negative mutation support).
 *
 * Runs identical seeded transactions against two independent AXI slaves:
 *   mock path  : qemu_axi_slave(ENABLE_BURST=1) + axi_mock_backend
 *   direct path: qemu_axi_slave(ENABLE_BURST=1) + axi_direct_ram_backend
 * Each path has its own always-on monitor that records actual B/R handshake
 * events (ID/resp/data/last), independently toggles a completion-derived IRQ
 * monitor (rise/fall/level) and builds a completion-order log.  The two logs
 * and IRQ counters are compared only at synchronization points / end.
 *
 * Backend IRQ pins do not exist in this transaction-level mock/direct pair:
 * IRQ here is a completion-derived observation channel; device IRQ semantics
 * are separately covered by AXI-19.  A separate unsynchronized raw-write phase
 * is diagnostic-only and makes no atomicity claim.
 */
`timescale 1ns/1ps
`include "cosim_dpi.svh"
module axi_differential_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int AW = 64, DW = 64, IW = 4;
  localparam logic [63:0] BASE = 64'h0000_0000_4000_0000;
  localparam int MEMB = 65536;

  /* Shared AXI input pins */
  logic [IW-1:0] awid, arid;
  logic [AW-1:0] awaddr, araddr;
  logic [7:0] awlen, arlen;
  logic [2:0] awsize, arsize, awprot, arprot;
  logic [1:0] awburst, arburst;
  logic [31:0] awmaster_id, awattr, armaster_id, arattr;
  logic awvalid, awready_m, awready_d;
  logic [DW-1:0] wdata;
  logic [7:0] wstrb;
  logic wlast, wvalid, wready_m, wready_d;
  logic bready;
  logic [IW-1:0] bid_m, bid_d;
  logic [1:0] bresp_m, bresp_d;
  logic bvalid_m, bvalid_d;
  logic arvalid, arready_m, arready_d;
  logic rready;
  logic [IW-1:0] rid_m, rid_d;
  logic [DW-1:0] rdata_m, rdata_d;
  logic [1:0] rresp_m, rresp_d;
  logic rlast_m, rlast_d, rvalid_m, rvalid_d;

  /* Backend transport */
  logic bv_m, br_m, bwr_m, bv_d, br_d, bwr_d;
  logic [63:0] ba_m, bw_m, bdrw_m, ba_d, bw_d, bdrw_d, brdata_m, brdata_d;
  logic [3:0] bsz_m, bsz_d;
  logic [7:0] bstrb_m, bstrb_d;
  logic brv_m, brs_m, brfault_m, brv_d, brs_d, brfault_d;
  logic [1:0] brresp_m, brresp_d;
  logic fault_m, fault_d;
  logic [31:0] wd_m, rd_m, brq_m, pec_m, wd_d, rd_d, brq_d, pec_d;

  logic enable_d, owner_valid_d;
  logic [1:0] owner_d, req_owner_d;
  logic barrier_req_d, barrier_ack_d, drain_req_d, cancel_req_d, drain_done_d;
  logic [31:0] direct_read_count, direct_write_count, denied_count, cancel_drain_count;
  logic force_slverr, force_fault;
  logic [7:0] resp_delay;

  qemu_axi_slave #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW),
                   .ENABLE_BURST(1'b1)) dut_mock (
    .aclk, .aresetn,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot,
    .awmaster_id, .awattr, .awvalid, .awready(awready_m),
    .wdata, .wstrb, .wlast, .wvalid, .wready(wready_m),
    .bid(bid_m), .bresp(bresp_m), .bvalid(bvalid_m), .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot,
    .armaster_id, .arattr, .arvalid, .arready(arready_m),
    .rid(rid_m), .rdata(rdata_m), .rresp(rresp_m), .rlast(rlast_m),
    .rvalid(rvalid_m), .rready,
    .be_req_valid(bv_m), .be_req_ready(br_m), .be_req_write(bwr_m),
    .be_req_addr(ba_m), .be_req_size(bsz_m), .be_req_wdata(bw_m),
    .be_req_wstrb(bstrb_m),
    .be_rsp_valid(brv_m), .be_rsp_ready(brs_m), .be_rsp_rdata(brdata_m),
    .be_rsp_resp(brresp_m), .be_rsp_fault(brfault_m),
    .fault(fault_m), .write_done_count(wd_m), .read_done_count(rd_m),
    .backend_req_count(brq_m), .protocol_error_count(pec_m)
  );
  axi_mock_backend #(.MEM_BYTES(MEMB), .BASE_ADDR(BASE)) backend_mock (
    .aclk, .aresetn,
    .req_valid(bv_m), .req_ready(br_m), .req_write(bwr_m), .req_addr(ba_m),
    .req_size(bsz_m), .req_wdata(bw_m), .req_wstrb(bstrb_m),
    .rsp_valid(brv_m), .rsp_ready(brs_m), .rsp_rdata(brdata_m),
    .rsp_resp(brresp_m), .rsp_fault(brfault_m),
    .force_fault(force_fault), .force_slverr(force_slverr),
    .resp_delay(resp_delay)
  );

  qemu_axi_slave #(.ADDR_WIDTH(AW), .DATA_WIDTH(DW), .ID_WIDTH(IW),
                   .ENABLE_BURST(1'b1)) dut_direct (
    .aclk, .aresetn,
    .awid, .awaddr, .awlen, .awsize, .awburst, .awprot,
    .awmaster_id, .awattr, .awvalid, .awready(awready_d),
    .wdata, .wstrb, .wlast, .wvalid, .wready(wready_d),
    .bid(bid_d), .bresp(bresp_d), .bvalid(bvalid_d), .bready,
    .arid, .araddr, .arlen, .arsize, .arburst, .arprot,
    .armaster_id, .arattr, .arvalid, .arready(arready_d),
    .rid(rid_d), .rdata(rdata_d), .rresp(rresp_d), .rlast(rlast_d),
    .rvalid(rvalid_d), .rready,
    .be_req_valid(bv_d), .be_req_ready(br_d), .be_req_write(bwr_d),
    .be_req_addr(ba_d), .be_req_size(bsz_d), .be_req_wdata(bw_d),
    .be_req_wstrb(bstrb_d),
    .be_rsp_valid(brv_d), .be_rsp_ready(brs_d), .be_rsp_rdata(brdata_d),
    .be_rsp_resp(brresp_d), .be_rsp_fault(brfault_d),
    .fault(fault_d), .write_done_count(wd_d), .read_done_count(rd_d),
    .backend_req_count(brq_d), .protocol_error_count(pec_d)
  );
  axi_direct_ram_backend backend_direct (
    .aclk, .aresetn,
    .req_valid(bv_d), .req_ready(br_d), .req_write(bwr_d), .req_addr(ba_d),
    .req_size(bsz_d), .req_wdata(bw_d), .req_wstrb(bstrb_d),
    .rsp_valid(brv_d), .rsp_ready(brs_d), .rsp_rdata(brdata_d),
    .rsp_resp(brresp_d), .rsp_fault(brfault_d),
    .enable(enable_d), .owner_valid(owner_valid_d), .owner(owner_d),
    .req_owner(req_owner_d), .barrier_req(barrier_req_d),
    .barrier_ack(barrier_ack_d), .drain_req(drain_req_d),
    .cancel_req(cancel_req_d), .drain_done(drain_done_d),
    .direct_read_count, .direct_write_count, .denied_count,
    .cancel_drain_count
  );

  int errors = 0, checks = 0;
  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("AXI16_ERROR: %s", msg);
    end
  endtask

  /* Independent per-path monitors: only actual handshakes/build IRQ state. */
  localparam int MAX_EV = 4096;
  logic [7:0]  log_kind_m [0:MAX_EV-1], log_kind_d [0:MAX_EV-1];
  logic [3:0]  log_id_m   [0:MAX_EV-1], log_id_d   [0:MAX_EV-1];
  logic [1:0]  log_resp_m [0:MAX_EV-1], log_resp_d [0:MAX_EV-1];
  logic [63:0] log_data_m [0:MAX_EV-1], log_data_d [0:MAX_EV-1];
  logic        log_last_m [0:MAX_EV-1], log_last_d [0:MAX_EV-1];
  int log_cnt_m, log_cnt_d;
  logic irq_level_m, irq_level_d;
  int irq_rise_m, irq_rise_d, irq_fall_m, irq_fall_d;
  string mutate_mode;
  int mut_applied;

  task automatic mut_record_irq_mock(output logic [7:0] k, output logic [3:0] id,
                                     output logic [1:0] rp, output logic [63:0] dat,
                                     output logic last);
    k = 0; id = 0; rp = 0; dat = 0; last = 0;
    if (mutate_mode == "drop_irq_m" && !mut_applied) begin
      mut_applied = 1;
      return;
    end
    irq_level_m = ~irq_level_m;
    if (irq_level_m) begin
      k = 8'd2; irq_rise_m++; dat = 64'd1;
    end else begin
      k = 8'd3; irq_fall_m++; dat = 64'd0;
    end
  endtask

  task automatic mut_record_irq_direct(output logic [7:0] k, output logic [3:0] id,
                                       output logic [1:0] rp, output logic [63:0] dat,
                                       output logic last);
    k = 0; id = 0; rp = 0; dat = 0; last = 0;
    irq_level_d = ~irq_level_d;
    if (irq_level_d) begin
      k = 8'd2; irq_rise_d++; dat = 64'd1;
    end else begin
      k = 8'd3; irq_fall_d++; dat = 64'd0;
    end
  endtask

  task automatic log_append_mock(input logic [7:0] k, input logic [3:0] id,
                                 input logic [1:0] rp, input logic [63:0] dat,
                                 input logic last);
    if (log_cnt_m < MAX_EV) begin
      log_kind_m[log_cnt_m] = k;
      log_id_m[log_cnt_m] = (mutate_mode == "wrong_id_m" && !mut_applied &&
                             (k == 8'd0 || k == 8'd1)) ? (id ^ 4'h1) : id;
      log_resp_m[log_cnt_m] = rp;
      log_data_m[log_cnt_m] = dat;
      log_last_m[log_cnt_m] = last;
      log_cnt_m++;
      if (mutate_mode == "wrong_id_m" && !mut_applied && (k == 8'd0 || k == 8'd1))
        mut_applied = 1;
    end
  endtask

  task automatic log_append_direct(input logic [7:0] k, input logic [3:0] id,
                                   input logic [1:0] rp, input logic [63:0] dat,
                                   input logic last);
    if (log_cnt_d < MAX_EV) begin
      log_kind_d[log_cnt_d] = k;
      log_id_d[log_cnt_d] = id;
      log_resp_d[log_cnt_d] = rp;
      log_data_d[log_cnt_d] = dat;
      log_last_d[log_cnt_d] = last;
      log_cnt_d++;
      if (mutate_mode == "swap_order_d" && !mut_applied && log_cnt_d >= 2 &&
          (k == 8'd0 || k == 8'd1)) begin
        logic [7:0] tk; logic [3:0] tid; logic [1:0] trp;
        logic [63:0] tdat; logic tlast;
        tk = log_kind_d[log_cnt_d-2]; tid = log_id_d[log_cnt_d-2];
        trp = log_resp_d[log_cnt_d-2]; tdat = log_data_d[log_cnt_d-2];
        tlast = log_last_d[log_cnt_d-2];
        log_kind_d[log_cnt_d-2] = log_kind_d[log_cnt_d-1];
        log_id_d[log_cnt_d-2] = log_id_d[log_cnt_d-1];
        log_resp_d[log_cnt_d-2] = log_resp_d[log_cnt_d-1];
        log_data_d[log_cnt_d-2] = log_data_d[log_cnt_d-1];
        log_last_d[log_cnt_d-2] = log_last_d[log_cnt_d-1];
        log_kind_d[log_cnt_d-1] = tk; log_id_d[log_cnt_d-1] = tid;
        log_resp_d[log_cnt_d-1] = trp; log_data_d[log_cnt_d-1] = tdat;
        log_last_d[log_cnt_d-1] = tlast;
        mut_applied = 1;
      end
    end
  endtask

  always @(posedge aclk or negedge aresetn) begin
    logic [7:0] k; logic [3:0] id; logic [1:0] rp;
    logic [63:0] dat; logic last;
    if (!aresetn) begin
      log_cnt_m = 0; log_cnt_d = 0;
      irq_level_m = 0; irq_level_d = 0;
      irq_rise_m = 0; irq_rise_d = 0;
      irq_fall_m = 0; irq_fall_d = 0;
    end else begin
      /* Mock path monitor. */
      if (bvalid_m && bready) begin
        log_append_mock(8'd0, bid_m, bresp_m, 64'd0, 1'b1);
        mut_record_irq_mock(k, id, rp, dat, last);
        if (k != 0) log_append_mock(k, id, rp, dat, last);
      end
      if (rvalid_m && rready) begin
        log_append_mock(8'd1, rid_m, rresp_m, rdata_m, rlast_m);
        if (rlast_m) begin
          mut_record_irq_mock(k, id, rp, dat, last);
          if (k != 0) log_append_mock(k, id, rp, dat, last);
        end
      end
      /* Direct path monitor. */
      if (bvalid_d && bready) begin
        log_append_direct(8'd0, bid_d, bresp_d, 64'd0, 1'b1);
        mut_record_irq_direct(k, id, rp, dat, last);
        if (k != 0) log_append_direct(k, id, rp, dat, last);
      end
      if (rvalid_d && rready) begin
        log_append_direct(8'd1, rid_d, rresp_d, rdata_d, rlast_d);
        if (rlast_d) begin
          mut_record_irq_direct(k, id, rp, dat, last);
          if (k != 0) log_append_direct(k, id, rp, dat, last);
        end
      end
    end
  end

  task automatic init_inputs();
    awid = 0; awaddr = 0; awlen = 0; awsize = 0; awburst = 2'b01; awprot = 0;
    awmaster_id = 0; awattr = 0; awvalid = 0;
    wdata = 0; wstrb = 0; wlast = 0; wvalid = 0; bready = 0;
    arid = 0; araddr = 0; arlen = 0; arsize = 0; arburst = 2'b01; arprot = 0;
    armaster_id = 32'h44; arattr = 32'h55; arvalid = 0; rready = 0;
  endtask

  string shm_path, ram_path;
  task automatic init_dpi_ram();
    if (!$value$plusargs("SHM=%s", shm_path)) $fatal(1, "missing +SHM");
    if (!$value$plusargs("RAM=%s", ram_path)) $fatal(1, "missing +RAM");
    if (dpi_bridge_attach(shm_path, 0) != 0) $fatal(1, "attach failed");
    dpi_bridge_set_ram(BASE, MEMB);
    if (dpi_bridge_ram_map(ram_path) != 0) $fatal(1, "ram map failed");
  endtask

  task automatic reset_all();
    @(negedge aclk); aresetn = 0; init_inputs();
    enable_d = 1; owner_valid_d = 1; owner_d = 2'd1; req_owner_d = 2'd1;
    barrier_req_d = 0; drain_req_d = 0; cancel_req_d = 0;
    force_slverr = 0; force_fault = 0; resp_delay = 0;
    mut_applied = 0;
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
  endtask

  task automatic send_aw(input logic [63:0] addr, input logic [2:0] szlog,
                         input logic [7:0] len, input logic [1:0] burst,
                         input logic [3:0] id);
    logic done_m, done_d;
    done_m = 0; done_d = 0;
    @(negedge aclk);
    awaddr = addr[AW-1:0]; awsize = szlog; awlen = len; awburst = burst;
    awid = id; awprot = 3'b011; awmaster_id = 32'h22; awattr = 32'h33;
    awvalid = 1;
    while (!(done_m && done_d)) begin
      @(posedge aclk);
      if (awvalid && awready_m) done_m = 1;
      if (awvalid && awready_d) done_d = 1;
      @(negedge aclk);
    end
    awvalid = 0;
  endtask

  task automatic send_w(input logic [63:0] d, input logic [7:0] s,
                        input logic last);
    logic done_m, done_d;
    done_m = 0; done_d = 0;
    @(negedge aclk);
    wdata = d; wstrb = s; wlast = last; wvalid = 1;
    while (!(done_m && done_d)) begin
      @(posedge aclk);
      if (wvalid && wready_m) done_m = 1;
      if (wvalid && wready_d) done_d = 1;
      @(negedge aclk);
    end
    wvalid = 0; wlast = 0;
  endtask

  task automatic wait_b_compare(input logic [3:0] exp_id,
                                output logic [1:0] resp_o);
    wait (bvalid_m === 1'b1 && bvalid_d === 1'b1);
    @(negedge aclk);
    check(bid_m == exp_id && bid_d == exp_id,
          $sformatf("BID compare exp=%0h m=%0h d=%0h", exp_id, bid_m, bid_d));
    check(bresp_m == bresp_d,
          $sformatf("BRESP compare m=%b d=%b", bresp_m, bresp_d));
    resp_o = bresp_m;
    bready = 1;
    @(posedge aclk);
    @(negedge aclk); bready = 0;
  endtask

  task automatic send_ar(input logic [63:0] addr, input logic [2:0] szlog,
                         input logic [7:0] len, input logic [1:0] burst,
                         input logic [3:0] id);
    logic done_m, done_d;
    done_m = 0; done_d = 0;
    @(negedge aclk);
    araddr = addr[AW-1:0]; arsize = szlog; arlen = len; arburst = burst;
    arid = id; arprot = 3'b011; armaster_id = 32'h44; arattr = 32'h55;
    arvalid = 1;
    while (!(done_m && done_d)) begin
      @(posedge aclk);
      if (arvalid && arready_m) done_m = 1;
      if (arvalid && arready_d) done_d = 1;
      @(negedge aclk);
    end
    arvalid = 0;
  endtask

  task automatic get_r_compare(input logic [3:0] exp_id, input logic exp_last,
                               output logic [63:0] data_o,
                               output logic [1:0] resp_o);
    wait (rvalid_m === 1'b1 && rvalid_d === 1'b1);
    @(negedge aclk);
    check(rid_m == exp_id && rid_d == exp_id, "RID compare");
    check(rresp_m == rresp_d,
          $sformatf("RRESP compare m=%b d=%b", rresp_m, rresp_d));
    check(rdata_m == rdata_d,
          $sformatf("RDATA compare m=%016x d=%016x", rdata_m, rdata_d));
    check(rlast_m == exp_last && rlast_d == exp_last, "RLAST compare");
    data_o = rdata_m; resp_o = rresp_m;
    rready = 1;
    @(posedge aclk);
    @(negedge aclk); rready = 0;
  endtask

  task automatic write_single(input logic [63:0] addr, input logic [3:0] bytes,
                              input logic [63:0] d, input logic [7:0] s,
                              input logic [3:0] id, output logic [1:0] resp);
    logic [2:0] sz;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_aw(addr, sz, 8'd0, 2'b01, id);
    send_w(d, s, 1'b1);
    wait_b_compare(id, resp);
  endtask

  task automatic read_single(input logic [63:0] addr, input logic [3:0] bytes,
                             input logic [3:0] id, output logic [63:0] d,
                             output logic [1:0] resp);
    logic [2:0] sz;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_ar(addr, sz, 8'd0, 2'b01, id);
    get_r_compare(id, 1'b1, d, resp);
  endtask

  logic [63:0] wd_arr [0:7];
  logic [7:0]  ws_arr [0:7];
  task automatic write_burst(input logic [63:0] addr, input logic [3:0] bytes,
                             input int beats, input logic [1:0] burst,
                             input logic [3:0] id, output logic [1:0] resp);
    logic [2:0] sz;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_aw(addr, sz, 8'(beats-1), burst, id);
    for (int i = 0; i < beats; i++)
      send_w(wd_arr[i], ws_arr[i], (i == beats-1));
    wait_b_compare(id, resp);
  endtask

  task automatic read_burst(input logic [63:0] addr, input logic [3:0] bytes,
                            input int beats, input logic [3:0] id,
                            output logic [63:0] first_data,
                            output logic [1:0] first_resp);
    logic [2:0] sz;
    logic [63:0] d;
    logic [1:0] r;
    sz = (bytes == 1) ? 3'd0 : (bytes == 2) ? 3'd1 : (bytes == 4) ? 3'd2 : 3'd3;
    send_ar(addr, sz, 8'(beats-1), 2'b01, id);
    for (int i = 0; i < beats; i++) begin
      get_r_compare(id, (i == beats-1), d, r);
      if (i == 0) begin first_data = d; first_resp = r; end
    end
  endtask

  int seed;
  int unsigned rng;
  function automatic int unsigned rnd();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 17);
    rng = rng ^ (rng << 5);
    return rng;
  endfunction

  task automatic compare_independent_monitors(input string phase);
    int mismatch = 0;
    if (log_cnt_m != log_cnt_d) begin
      mismatch++;
      $display("AXI16_MONITOR_MISMATCH %s log_cnt m=%0d d=%0d",
               phase, log_cnt_m, log_cnt_d);
    end
    for (int i = 0; i < log_cnt_m && i < log_cnt_d; i++) begin
      if (log_kind_m[i] != log_kind_d[i] ||
          log_id_m[i] != log_id_d[i] ||
          log_resp_m[i] != log_resp_d[i] ||
          log_data_m[i] != log_data_d[i] ||
          log_last_m[i] != log_last_d[i]) begin
        mismatch++;
        if (mismatch <= 4)
          $display("AXI16_MONITOR_MISMATCH %s idx=%0d m=(k%0d id%0h r%0d d%0h l%0d) d=(k%0d id%0h r%0d d%0h l%0d)",
                   phase, i, log_kind_m[i], log_id_m[i], log_resp_m[i],
                   log_data_m[i], log_last_m[i], log_kind_d[i], log_id_d[i],
                   log_resp_d[i], log_data_d[i], log_last_d[i]);
      end
    end
    if (irq_rise_m != irq_rise_d || irq_fall_m != irq_fall_d ||
        irq_level_m != irq_level_d) begin
      mismatch++;
      $display("AXI16_MONITOR_MISMATCH %s irq m(r=%0d f=%0d l=%0d) d(r=%0d f=%0d l=%0d)",
               phase, irq_rise_m, irq_fall_m, irq_level_m,
               irq_rise_d, irq_fall_d, irq_level_d);
    end
    check(mismatch == 0, $sformatf("independent monitor compare %s", phase));
  endtask

  initial begin
    logic [63:0] d;
    logic [1:0] resp;
    logic [63:0] first_d;
    logic [1:0] first_r;
    int txns;
    mutate_mode = "";
    void'($value$plusargs("MUTATE=%s", mutate_mode));
    init_dpi_ram();
    init_inputs();
    seed = 32'h16a5c0de;
    void'($value$plusargs("SEED=%d", seed));
    rng = seed;
    reset_all();

    /* Phase 1: synchronized seeded single-beat writes/reads and burst ops. */
    for (int i = 0; i < 24; i++) begin
      logic [3:0] szb;
      logic [63:0] addr;
      logic [63:0] data;
      logic [7:0] strb;
      szb = (i % 3 == 0) ? 4'd1 : (i % 3 == 1) ? 4'd4 : 4'd8;
      addr = BASE + 64'((i * 16) & 16'h03f0);
      data = {rnd(), rnd()};
      addr = addr & ~(64'(szb) - 64'd1);
      strb = ((8'd1 << szb) - 8'd1) << addr[2:0];
      if (i % 7 == 0) strb = 8'h00;
      write_single(addr, szb, data, strb, 4'(i), resp);
      check(resp == 2'b00, $sformatf("phase1 write %0d OKAY", i));
      read_single(addr, szb, 4'(i), d, resp);
      check(resp == 2'b00, $sformatf("phase1 read %0d OKAY", i));
    end
    wd_arr[0] = 64'h0000_0000_0000_0010; ws_arr[0] = 8'h0f;
    wd_arr[1] = 64'h0000_0011_0000_0000; ws_arr[1] = 8'hf0;
    wd_arr[2] = 64'h0000_0000_0000_0020; ws_arr[2] = 8'h0f;
    wd_arr[3] = 64'h0000_0033_0000_0000; ws_arr[3] = 8'hf0;
    write_burst(BASE + 64'h200, 4'd4, 4, 2'b01, 4'h1, resp);
    check(resp == 2'b00, "phase1 narrow burst write OKAY");
    read_burst(BASE + 64'h200, 4'd4, 4, 4'h2, first_d, first_r);
    check(first_r == 2'b00, "phase1 narrow burst read OKAY");
    compare_independent_monitors("phase1_sync");

    /* Phase 2: error-code comparison. */
    write_single(BASE + 64'h300, 4'd8, 64'hffff, 8'h0f, 4'h3, resp);
    check(resp == 2'b10, "phase2 sparse WSTRB SLVERR both");
    read_single(BASE + 64'h300, 4'd8, 4'h4, d, resp);
    check(resp == 2'b00 && d == 64'd0, "phase2 sparse write no side effect both");
    read_single(BASE + MEMB, 4'd8, 4'h5, d, resp);
    check(resp == 2'b11, "phase2 unmapped address DECERR both");
    for (int i = 0; i < 4; i++) begin
      wd_arr[i] = 64'hface_0000_0000_0000 | 64'(i);
      ws_arr[i] = 8'hff;
    end
    write_burst(BASE + 64'hff0, 4'd8, 4, 2'b01, 4'h6, resp);
    check(resp == 2'b10, "phase2 4KiB-crossing burst SLVERR both");
    read_single(BASE + 64'hff0, 4'd8, 4'h7, d, resp);
    check(resp == 2'b00 && d == 64'd0, "phase2 crossing burst no side effect both");

    /* Final byte-level comparison through both backends across region. */
    for (int off = 0; off < 64; off += 8) begin
      read_single(BASE + 64'(off), 4'd8, 4'h8, d, resp);
      check(resp == 2'b00, $sformatf("final compare read off=%0d", off));
    end
    for (int off = 0; off < 64; off++) begin
      int rb;
      rb = dpi_bridge_ram_read_byte(off);
      check(rb >= 0, "direct RAM DPI read byte valid");
    end
    @(negedge aclk);
    check(wd_m == wd_d && rd_m == rd_d && brq_m == brq_d && pec_m == pec_d,
          $sformatf("counter compare wd=%0d/%0d rd=%0d/%0d req=%0d/%0d pec=%0d/%0d",
                    wd_m, wd_d, rd_m, rd_d, brq_m, brq_d, pec_m, pec_d));
    check(fault_m == 0 && fault_d == 0, "both paths fault-free");
    compare_independent_monitors("final");

    /* Phase 3: unsynchronized raw concurrent write diagnostic (NOT a claim
     * of atomicity; excluded from differential pass/fail assertions). */
    begin
      byte unsigned diag_after [0:7];
      dpi_bridge_ram_write64(64'h400, 64'h1111_1111_1111_1111, 64'hff);
      fork
        begin
          for (int k = 0; k < 8; k++)
            void'(dpi_bridge_ram_write_byte(64'h400 + k, 8'haa));
        end
        begin
          for (int k = 0; k < 8; k++)
            void'(dpi_bridge_ram_write_byte(64'h400 + k, 8'h55));
        end
      join
      for (int k = 0; k < 8; k++)
        diag_after[k] = 8'(dpi_bridge_ram_read_byte(64'h400 + k));
      $display("AXI16_UNSYNCED_RACE_DIAG bytes=%02x%02x%02x%02x%02x%02x%02x%02x note=diagnostic_only_no_atomicity_claim",
               diag_after[0], diag_after[1], diag_after[2], diag_after[3],
               diag_after[4], diag_after[5], diag_after[6], diag_after[7]);
    end

    if (errors) begin
      if (mutate_mode != "")
        $display("AXI16_MUTATION_DETECTED mode=%s errors=%0d", mutate_mode, errors);
      $display("AXI16_DIFFERENTIAL_TEST: FAIL errors=%0d checks=%0d", errors, checks);
      $fatal(1, "AXI-16 differential test failed");
    end
    $display("AXI16_DIFFERENTIAL_TEST: PASS checks=%0d seed=%0d order_len=%0d irq_rises=%0d irq_falls=%0d final_level=%0d",
             checks, seed, log_cnt_m, irq_rise_m, irq_fall_m, irq_level_m);
    $finish;
  end
endmodule
