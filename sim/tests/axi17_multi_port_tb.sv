/*
 * axi17_multi_port_tb.sv - AXI-17 multi-port router regression
 * (R1 fixes INC-03 same-source dual-target overwrite, INC-04 backpressure
 * request stability, INC-09 unmapped counter/port-width validation).
 */
`timescale 1ns/1ps
module axi17_multi_port_tb;
  logic aclk = 1'b0;
  logic aresetn = 1'b0;
  always #2 aclk = ~aclk;
  localparam int NP = 2, IW = 4, PW = 1;
  localparam logic [63:0] BASE0 = 64'h4000_0000;
  localparam logic [63:0] SIZE0 = 64'h0001_0000;
  localparam logic [63:0] BASE1 = 64'h4001_0000;
  localparam logic [63:0] SIZE1 = 64'h0001_0000;

  logic [NP-1:0] p_req_valid, p_req_ready, p_req_write;
  logic [NP-1:0][63:0] p_req_addr, p_req_wdata;
  logic [NP-1:0][3:0] p_req_size;
  logic [NP-1:0][7:0] p_req_wstrb;
  logic [NP-1:0][IW-1:0] p_req_id;
  logic [NP-1:0][31:0] p_req_requester_id;
  logic [NP-1:0] p_rsp_valid, p_rsp_ready;
  logic [NP-1:0][63:0] p_rsp_rdata;
  logic [NP-1:0][1:0] p_rsp_resp;
  logic [NP-1:0][IW-1:0] p_rsp_id;
  logic [NP-1:0][31:0] p_rsp_requester_id;
  logic [NP-1:0][PW-1:0] p_rsp_port_id;

  logic [1:0] t_req_valid, t_req_ready, t_req_write;
  logic [1:0][63:0] t_req_addr, t_req_wdata, t_rsp_rdata;
  logic [1:0][3:0] t_req_size;
  logic [1:0][7:0] t_req_wstrb;
  logic [1:0] t_rsp_valid, t_rsp_ready;
  logic [1:0][1:0] t_rsp_resp;
  logic [31:0] target_req_count0, target_req_count1, unmapped_count;

  axi_multi_port_router #(.NUM_PORTS(NP), .ID_WIDTH(IW), .PORT_WIDTH(PW),
                          .BASE0(BASE0), .SIZE0(SIZE0),
                          .BASE1(BASE1), .SIZE1(SIZE1)) dut (.*);

  localparam int MEM_SIZE = 65536;
  byte unsigned mem0 [0:MEM_SIZE-1];
  byte unsigned mem1 [0:MEM_SIZE-1];
  int delay0 = 0, delay1 = 0;
  logic [1:0] allow_t_ready = 2'b11;
  int errors = 0, checks = 0;
  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("AXI17_ERROR: %s", msg);
    end
  endtask

  logic [1:0] t_busy;
  logic [1:0][7:0] t_dly;
  logic [1:0][63:0] t_rsp_data_q;
  logic [1:0][1:0] t_rsp_resp_q;
  int t0_log_cnt = 0;
  int t0_log_owner [0:255];

  assign t_req_ready[0] = aresetn && !t_busy[0] && !t_rsp_valid[0] && allow_t_ready[0];
  assign t_req_ready[1] = aresetn && !t_busy[1] && !t_rsp_valid[1] && allow_t_ready[1];

  /* Target 0 model */
  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      t_busy[0] <= 0; t_dly[0] <= 0; t_rsp_valid[0] <= 0;
      t_rsp_rdata[0] <= 0; t_rsp_resp[0] <= 0;
      t_rsp_data_q[0] <= 0; t_rsp_resp_q[0] <= 0;
    end else begin
      if (t_rsp_valid[0] && t_rsp_ready[0]) begin
        t_rsp_valid[0] <= 0; t_busy[0] <= 0;
      end
      if (t_req_valid[0] && t_req_ready[0]) begin
        logic [63:0] off, rd;
        logic [1:0] rp;
        off = t_req_addr[0] - BASE0;
        rd = 0; rp = 2'b00;
        if (t_req_size[0] != 4'd8 || off + 8 > MEM_SIZE || off[2:0] != 0)
          rp = 2'b11;
        else if (t_req_write[0]) begin
          for (int i = 0; i < 8; i++) mem0[int'(off)+i] = t_req_wdata[0][8*i +: 8];
        end else begin
          for (int i = 0; i < 8; i++) rd[8*i +: 8] = mem0[int'(off)+i];
        end
        t_rsp_data_q[0] <= rd; t_rsp_resp_q[0] <= rp;
        t_busy[0] <= 1; t_dly[0] <= 8'(delay0);
        if (t0_log_cnt < 256) begin
          t0_log_owner[t0_log_cnt] = (off >= 64'h300) ? 1 : 0;
          t0_log_cnt++;
        end
        if (delay0 == 0) begin
          t_rsp_valid[0] <= 1; t_rsp_rdata[0] <= rd; t_rsp_resp[0] <= rp;
        end
      end else if (t_busy[0] && !t_rsp_valid[0] && t_dly[0] > 0) begin
        if (t_dly[0] == 8'd1) begin
          t_rsp_valid[0] <= 1; t_rsp_rdata[0] <= t_rsp_data_q[0];
          t_rsp_resp[0] <= t_rsp_resp_q[0]; t_dly[0] <= 0;
        end else t_dly[0] <= t_dly[0] - 8'd1;
      end
    end
  end
  /* Target 1 model */
  always_ff @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      t_busy[1] <= 0; t_dly[1] <= 0; t_rsp_valid[1] <= 0;
      t_rsp_rdata[1] <= 0; t_rsp_resp[1] <= 0;
      t_rsp_data_q[1] <= 0; t_rsp_resp_q[1] <= 0;
    end else begin
      if (t_rsp_valid[1] && t_rsp_ready[1]) begin
        t_rsp_valid[1] <= 0; t_busy[1] <= 0;
      end
      if (t_req_valid[1] && t_req_ready[1]) begin
        logic [63:0] off, rd;
        logic [1:0] rp;
        off = t_req_addr[1] - BASE1;
        rd = 0; rp = 2'b00;
        if (t_req_size[1] != 4'd8 || off + 8 > MEM_SIZE || off[2:0] != 0)
          rp = 2'b11;
        else if (t_req_write[1]) begin
          for (int i = 0; i < 8; i++) mem1[int'(off)+i] = t_req_wdata[1][8*i +: 8];
        end else begin
          for (int i = 0; i < 8; i++) rd[8*i +: 8] = mem1[int'(off)+i];
        end
        t_rsp_data_q[1] <= rd; t_rsp_resp_q[1] <= rp;
        t_busy[1] <= 1; t_dly[1] <= 8'(delay1);
        if (delay1 == 0) begin
          t_rsp_valid[1] <= 1; t_rsp_rdata[1] <= rd; t_rsp_resp[1] <= rp;
        end
      end else if (t_busy[1] && !t_rsp_valid[1] && t_dly[1] > 0) begin
        if (t_dly[1] == 8'd1) begin
          t_rsp_valid[1] <= 1; t_rsp_rdata[1] <= t_rsp_data_q[1];
          t_rsp_resp[1] <= t_rsp_resp_q[1]; t_dly[1] <= 0;
        end else t_dly[1] <= t_dly[1] - 8'd1;
      end
    end
  end

  task automatic init_inputs();
    p_req_valid = '0; p_req_write = '0; p_req_addr = '0; p_req_size = '0;
    p_req_wdata = '0; p_req_wstrb = '0; p_req_id = '0;
    p_req_requester_id = '0; p_rsp_ready = '0;
  endtask

  task automatic reset_all();
    @(negedge aclk); aresetn = 0; init_inputs();
    delay0 = 0; delay1 = 0; allow_t_ready = 2'b11; t0_log_cnt = 0;
    repeat (3) @(posedge aclk);
    @(negedge aclk); aresetn = 1;
    repeat (2) @(posedge aclk);
  endtask

  task automatic port_req(input int p, input logic wr, input logic [63:0] addr,
                          input logic [63:0] wd, input logic [3:0] id,
                          input logic [31:0] reqid, input bit hold_resp,
                          output logic [63:0] rd, output logic [1:0] resp);
    @(negedge aclk);
    p_req_valid[p] = 1; p_req_write[p] = wr; p_req_addr[p] = addr;
    p_req_size[p] = 4'd8; p_req_wdata[p] = wd; p_req_wstrb[p] = 8'hff;
    p_req_id[p] = id; p_req_requester_id[p] = reqid;
    do @(posedge aclk); while (!(p_req_valid[p] && p_req_ready[p]));
    @(negedge aclk); p_req_valid[p] = 0;
    wait (p_rsp_valid[p] === 1'b1);
    @(negedge aclk);
    rd = p_rsp_rdata[p]; resp = p_rsp_resp[p];
    check(p_rsp_id[p] == id && p_rsp_requester_id[p] == reqid &&
          p_rsp_port_id[p] == PW'(p),
          $sformatf("port %0d response ownership id/reqid/port", p));
    if (!hold_resp) begin
      p_rsp_ready[p] = 1;
      @(posedge aclk);
      @(negedge aclk); p_rsp_ready[p] = 0;
    end
  endtask

  task automatic port_req_sz(input int p, input logic wr, input logic [63:0] addr,
                             input logic [3:0] size, input logic [63:0] wd,
                             input logic [3:0] id, input logic [31:0] reqid,
                             input bit hold_resp, output logic [63:0] rd,
                             output logic [1:0] resp);
    @(negedge aclk);
    p_req_valid[p] = 1; p_req_write[p] = wr; p_req_addr[p] = addr;
    p_req_size[p] = size; p_req_wdata[p] = wd; p_req_wstrb[p] = 8'hff;
    p_req_id[p] = id; p_req_requester_id[p] = reqid;
    do @(posedge aclk); while (!(p_req_valid[p] && p_req_ready[p]));
    @(negedge aclk); p_req_valid[p] = 0;
    wait (p_rsp_valid[p] === 1'b1);
    @(negedge aclk);
    rd = p_rsp_rdata[p]; resp = p_rsp_resp[p];
    check(p_rsp_id[p] == id && p_rsp_requester_id[p] == reqid &&
          p_rsp_port_id[p] == PW'(p),
          $sformatf("port %0d sized response ownership id/reqid/port", p));
    if (!hold_resp) begin
      p_rsp_ready[p] = 1;
      @(posedge aclk);
      @(negedge aclk); p_rsp_ready[p] = 0;
    end
  endtask

  task automatic send_req_only(input int p, input logic wr, input logic [63:0] addr,
                               input logic [63:0] wd, input logic [3:0] id,
                               input logic [31:0] reqid);
    @(negedge aclk);
    p_req_valid[p] = 1; p_req_write[p] = wr; p_req_addr[p] = addr;
    p_req_size[p] = 4'd8; p_req_wdata[p] = wd; p_req_wstrb[p] = 8'hff;
    p_req_id[p] = id; p_req_requester_id[p] = reqid;
    do @(posedge aclk); while (!(p_req_valid[p] && p_req_ready[p]));
    @(negedge aclk); p_req_valid[p] = 0;
  endtask

  task automatic take_resp(input int p, input logic [63:0] exp_data,
                           input logic [1:0] exp_resp,
                           input logic [3:0] exp_id,
                           input logic [31:0] exp_reqid);
    wait (p_rsp_valid[p] === 1'b1);
    @(negedge aclk);
    check(p_rsp_rdata[p] == exp_data && p_rsp_resp[p] == exp_resp,
          $sformatf("port %0d response data/resp exp=%016x/%b got=%016x/%b",
                    p, exp_data, exp_resp, p_rsp_rdata[p], p_rsp_resp[p]));
    check(p_rsp_id[p] == exp_id && p_rsp_requester_id[p] == exp_reqid &&
          p_rsp_port_id[p] == PW'(p),
          $sformatf("port %0d response id/requester/port metadata", p));
    p_rsp_ready[p] = 1;
    @(posedge aclk);
    @(negedge aclk); p_rsp_ready[p] = 0;
  endtask

  initial begin
    logic [63:0] rd;
    logic [1:0] resp;
    init_inputs();
    reset_all();

    /* 1. Routing write/read to target0 and target1. */
    port_req(0, 1'b1, BASE0 + 64'h10, 64'h1111_2222_3333_4444, 4'h5,
             32'h1001, 1'b0, rd, resp);
    check(resp == 2'b00, "port0 write target0 OKAY");
    port_req(1, 1'b1, BASE1 + 64'h20, 64'h5555_6666_7777_8888, 4'h5,
             32'h2002, 1'b0, rd, resp);
    check(resp == 2'b00, "port1 write target1 OKAY");
    port_req(0, 1'b0, BASE0 + 64'h10, 64'd0, 4'h5, 32'h1001, 1'b0, rd, resp);
    check(resp == 2'b00 && rd == 64'h1111_2222_3333_4444,
          "port0 read target0 data");
    port_req(1, 1'b0, BASE1 + 64'h20, 64'd0, 4'h5, 32'h2002, 1'b0, rd, resp);
    check(resp == 2'b00 && rd == 64'h5555_6666_7777_8888,
          "port1 read target1 data");
    check(target_req_count0 == 2 && target_req_count1 == 2,
          "target request counters");

    /* 2. Same ID on both ports concurrently, different targets/data. */
    fork
      begin
        port_req(0, 1'b1, BASE0 + 64'h30, 64'haaaa_0000_0000_0001, 4'h7,
                 32'h3003, 1'b0, rd, resp);
        check(resp == 2'b00, "same-ID port0 write OKAY");
      end
      begin
        port_req(1, 1'b1, BASE1 + 64'h40, 64'hbbbb_0000_0000_0002, 4'h7,
                 32'h4004, 1'b0, rd, resp);
        check(resp == 2'b00, "same-ID port1 write OKAY");
      end
    join
    fork
      begin
        port_req(0, 1'b0, BASE0 + 64'h30, 64'd0, 4'h7, 32'h3003, 1'b0, rd, resp);
        check(resp == 2'b00 && rd == 64'haaaa_0000_0000_0001,
              "same-ID port0 read own data");
      end
      begin
        port_req(1, 1'b0, BASE1 + 64'h40, 64'd0, 4'h7, 32'h4004, 1'b0, rd, resp);
        check(resp == 2'b00 && rd == 64'hbbbb_0000_0000_0002,
              "same-ID port1 read own data");
      end
    join

    /* 3. Unmapped address -> local DECERR without target request. */
    begin
      logic [31:0] c0, c1;
      c0 = target_req_count0; c1 = target_req_count1;
      port_req(0, 1'b0, 64'h0e00_0000, 64'd0, 4'h3, 32'h9009, 1'b0, rd, resp);
      check(resp == 2'b11 && rd == 64'd0, "unmapped address DECERR");
      check(unmapped_count == 1 &&
            target_req_count0 == c0 && target_req_count1 == c1,
            "unmapped request not sent to any target");
    end

    /* 3b. R2-02: 64-bit address overflow / exclusive-end boundary decode. */
    reset_all();
    begin
      logic [31:0] c0, c1, u0;
      c0 = target_req_count0; c1 = target_req_count1; u0 = unmapped_count;
      /* 0xffffffffffffffff size=1: old code wrapped exclusive end to 0 and
       * matched target0. */
      @(negedge aclk);
      p_req_valid[0] = 1; p_req_write[0] = 0;
      p_req_addr[0] = 64'hffff_ffff_ffff_ffff; p_req_size[0] = 4'd1;
      p_req_wdata[0] = 64'd0; p_req_wstrb[0] = 8'hff;
      p_req_id[0] = 4'h3; p_req_requester_id[0] = 32'h9101;
      do @(posedge aclk); while (!(p_req_valid[0] && p_req_ready[0]));
      #1;
      check(t_req_valid == 2'b00, "R2-02 max-addr size1 no target valid");
      @(negedge aclk); p_req_valid[0] = 0;
      wait (p_rsp_valid[0] === 1'b1);
      @(negedge aclk);
      check(p_rsp_resp[0] == 2'b11 && p_rsp_rdata[0] == 64'd0,
            "R2-02 max-addr size1 local DECERR");
      check(unmapped_count == u0 + 1 && target_req_count0 == c0 &&
            target_req_count1 == c1 && t_req_valid == 2'b00,
            "R2-02 max-addr not forwarded/counted unmapped");
      p_rsp_ready[0] = 1; @(posedge aclk); @(negedge aclk); p_rsp_ready[0] = 0;

      /* 0xfffffffffffffff8 size=8: aligned exclusive end == 2^64. */
      u0 = unmapped_count; c0 = target_req_count0; c1 = target_req_count1;
      @(negedge aclk);
      p_req_valid[1] = 1; p_req_write[1] = 1;
      p_req_addr[1] = 64'hffff_ffff_ffff_fff8; p_req_size[1] = 4'd8;
      p_req_wdata[1] = 64'h1234; p_req_wstrb[1] = 8'hff;
      p_req_id[1] = 4'h4; p_req_requester_id[1] = 32'h9102;
      do @(posedge aclk); while (!(p_req_valid[1] && p_req_ready[1]));
      #1;
      check(t_req_valid == 2'b00, "R2-02 top-aligned size8 no target valid");
      @(negedge aclk); p_req_valid[1] = 0;
      wait (p_rsp_valid[1] === 1'b1);
      @(negedge aclk);
      check(p_rsp_resp[1] == 2'b11, "R2-02 top-aligned size8 local DECERR");
      check(unmapped_count == u0 + 1 && target_req_count0 == c0 &&
            target_req_count1 == c1 && t_req_valid == 2'b00,
            "R2-02 top-aligned not forwarded/count accurate");
      p_rsp_ready[1] = 1; @(posedge aclk); @(negedge aclk); p_rsp_ready[1] = 0;

      /* Exclusive end just past window and cross-boundary byte-size request. */
      u0 = unmapped_count; c0 = target_req_count0; c1 = target_req_count1;
      port_req_sz(0, 1'b0, BASE1 + SIZE1, 4'd1, 64'd0, 4'h5, 32'h9103,
                  1'b0, rd, resp);
      check(resp == 2'b11 && unmapped_count == u0 + 1 &&
            target_req_count0 == c0 && target_req_count1 == c1,
            "R2-02 window exclusive-end unmapped");
      u0 = unmapped_count; c0 = target_req_count0; c1 = target_req_count1;
      port_req_sz(0, 1'b0, BASE0 + SIZE0 - 64'd1, 4'd2, 64'd0, 4'h5, 32'h9104,
                  1'b0, rd, resp);
      check(resp == 2'b11 && unmapped_count == u0 + 1 &&
            target_req_count0 == c0 && target_req_count1 == c1,
            "R2-02 cross-window boundary unmapped");

      /* Legal last beat at BASE0+SIZE0-8,size=8 must reach target0 OKAY. */
      c0 = target_req_count0; u0 = unmapped_count;
      port_req_sz(0, 1'b1, BASE0 + SIZE0 - 64'd8, 4'd8, 64'hfeed_face_1234_5678,
                  4'h6, 32'h9105, 1'b0, rd, resp);
      check(resp == 2'b00 && target_req_count0 == c0 + 1 &&
            unmapped_count == u0, "R2-02 legal window last beat routes target0");
      port_req_sz(0, 1'b0, BASE0 + SIZE0 - 64'd8, 4'd8, 64'd0,
                  4'h6, 32'h9106, 1'b0, rd, resp);
      check(resp == 2'b00 && rd == 64'hfeed_face_1234_5678,
            "R2-02 legal window last beat data preserved");
    end

    /* 4. INC-03: same source cannot occupy two targets / overwrite result. */
    reset_all();
    delay0 = 4; delay1 = 0;
    send_req_only(0, 1'b1, BASE0 + 64'h50, 64'h1111_0000_0000_0050, 4'h1,
                  32'h5001);
    @(negedge aclk);
    check(p_req_ready[0] == 1'b0, "source busy blocks same-source second request");
    begin
      logic [31:0] c1;
      c1 = target_req_count1;
      p_req_valid[0] = 1; p_req_write[0] = 1; p_req_addr[0] = BASE1 + 64'h60;
      p_req_size[0] = 4'd8; p_req_wdata[0] = 64'h2222_0000_0000_0060;
      p_req_wstrb[0] = 8'hff; p_req_id[0] = 4'h2; p_req_requester_id[0] = 32'h5002;
      repeat (3) @(posedge aclk);
      check(p_req_ready[0] == 1'b0 && target_req_count1 == c1,
            "same-source second-target request not accepted/issued");
      @(negedge aclk); p_req_valid[0] = 0;
    end
    take_resp(0, 64'd0, 2'b00, 4'h1, 32'h5001);
    port_req(0, 1'b1, BASE1 + 64'h60, 64'h2222_0000_0000_0060, 4'h2,
             32'h5002, 1'b0, rd, resp);
    check(resp == 2'b00, "source second target works after first response consumed");

    /* Same-cycle responses from both targets to different ports. */
    reset_all();
    delay0 = 1; delay1 = 1;
    fork
      begin
        send_req_only(0, 1'b1, BASE0 + 64'h70, 64'h3030_0000_0000_0070, 4'h3,
                      32'h7001);
      end
      begin
        send_req_only(1, 1'b1, BASE1 + 64'h80, 64'h4040_0000_0000_0080, 4'h4,
                      32'h7002);
      end
    join
    take_resp(0, 64'd0, 2'b00, 4'h3, 32'h7001);
    take_resp(1, 64'd0, 2'b00, 4'h4, 32'h7002);
    check(target_req_count0 == 1 && target_req_count1 == 1,
          "both target responses delivered once without overwrite");

    /* Out-of-order cross-target returns: fast target1 completes before slow t0. */
    reset_all();
    delay0 = 6; delay1 = 0;
    fork
      begin
        send_req_only(0, 1'b0, BASE0 + 64'h90, 64'd0, 4'h5, 32'h9001);
      end
      begin
        send_req_only(1, 1'b0, BASE1 + 64'h90, 64'd0, 4'h6, 32'h9002);
      end
    join
    take_resp(1, 64'd0, 2'b00, 4'h6, 32'h9002);
    check(p_rsp_valid[0] == 1'b0, "slow target0 not yet complete while t1 done");
    take_resp(0, 64'd0, 2'b00, 4'h5, 32'h9001);

    /* 5. INC-04: target VALID/payload remains stable while t_req_ready=0. */
    reset_all();
    allow_t_ready[0] = 1'b0;
    send_req_only(1, 1'b1, BASE0 + 64'h100, 64'haaaa_0000_0000_0100, 4'h7,
                  32'h7101);
    wait (t_req_valid[0] === 1'b1);
    @(negedge aclk);
    begin
      logic [63:0] hold_addr, hold_wdata;
      logic [7:0] hold_wstrb;
      logic [3:0] hold_size;
      logic hold_write;
      hold_addr = t_req_addr[0]; hold_wdata = t_req_wdata[0];
      hold_wstrb = t_req_wstrb[0]; hold_size = t_req_size[0];
      hold_write = t_req_write[0];
      check(hold_addr == BASE0 + 64'h100 && hold_wdata == 64'haaaa_0000_0000_0100,
            "target0 initial grant is port1 payload");
      /* A later port0 request to same target must not change held VALID payload. */
      send_req_only(0, 1'b1, BASE0 + 64'h200, 64'hbbbb_0000_0000_0200, 4'h8,
                    32'h7102);
      repeat (4) begin
        @(posedge aclk);
        check(t_req_valid[0] === 1'b1 &&
              t_req_addr[0] === hold_addr && t_req_wdata[0] === hold_wdata &&
              t_req_wstrb[0] === hold_wstrb && t_req_size[0] === hold_size &&
              t_req_write[0] === hold_write,
              "target0 VALID/payload stable under backpressure");
      end
      allow_t_ready[0] = 1'b1;
      @(negedge aclk);
    end
    take_resp(1, 64'd0, 2'b00, 4'h7, 32'h7101);
    take_resp(0, 64'd0, 2'b00, 4'h8, 32'h7102);

    /* 6. INC-09: two same-cycle unmapped requests increment count by 2. */
    reset_all();
    begin
      logic [31:0] c0, c1;
      c0 = target_req_count0; c1 = target_req_count1;
      @(negedge aclk);
      p_req_valid = 2'b11;
      p_req_write = 2'b00; p_req_size = {2{4'd8}};
      p_req_addr[0] = 64'h0e00_0000;
      p_req_addr[1] = 64'h0e00_0008;
      p_req_id[0] = 4'h1; p_req_id[1] = 4'h2;
      p_req_requester_id[0] = 32'h11; p_req_requester_id[1] = 32'h22;
      @(posedge aclk);
      check(p_req_ready == 2'b11, "both ports ready for dual unmapped");
      @(negedge aclk); p_req_valid = 2'b00;
      wait (p_rsp_valid == 2'b11);
      @(negedge aclk);
      check(unmapped_count == 2 && target_req_count0 == c0 &&
            target_req_count1 == c1, "dual unmapped increments counter by 2");
      take_resp(0, 64'd0, 2'b11, 4'h1, 32'h11);
      take_resp(1, 64'd0, 2'b11, 4'h2, 32'h22);
    end

    /* 7. Round-robin fairness under sustained contention on target0. */
    reset_all();
    fork
      begin
        for (int i = 0; i < 8; i++) begin
          logic [63:0] r; logic [1:0] rp;
          port_req(0, 1'b1, BASE0 + 64'h200 + 64'((i % 8) * 8),
                   64'h1000_0000_0000_0000 + i, 4'(i), 32'h1100, 1'b0, r, rp);
          check(rp == 2'b00, "fairness port0 write OKAY");
        end
      end
      begin
        for (int i = 0; i < 8; i++) begin
          logic [63:0] r; logic [1:0] rp;
          port_req(1, 1'b1, BASE0 + 64'h300 + 64'((i % 8) * 8),
                   64'h2000_0000_0000_0000 + i, 4'(i), 32'h2200, 1'b0, r, rp);
          check(rp == 2'b00, "fairness port1 write OKAY");
        end
      end
    join
    check(target_req_count0 == 16, "fairness total target0 grants=16");
    begin
      int max_run, run;
      max_run = 0; run = 0;
      for (int i = 1; i < 16; i++) begin
        if (t0_log_owner[i] == t0_log_owner[i-1]) run++;
        else run = 0;
        if (run > max_run) max_run = run;
      end
      check(max_run <= 1,
            $sformatf("round-robin max consecutive same-port run=%0d (exp<=1)",
                      max_run));
    end

    /* 8. Slow-port isolation: port0 response backpressured does not block
     * port1 on other target or same freed target. */
    reset_all();
    send_req_only(0, 1'b1, BASE0 + 64'h80, 64'h0bad_f00d_0000_0001, 4'h1,
                  32'h5005);
    wait (p_rsp_valid[0] === 1'b1);
    @(negedge aclk);
    check(p_rsp_valid[0] == 1'b1 && p_rsp_ready[0] == 1'b0,
          "port0 response held without ready");
    p_req_valid[0] = 1; p_req_write[0] = 0; p_req_addr[0] = BASE0 + 64'h80;
    p_req_size[0] = 4'd8; p_req_id[0] = 4'h2; p_req_requester_id[0] = 32'h5006;
    @(posedge aclk);
    check(p_req_ready[0] == 1'b0, "slow port0 backpressures own new request");
    @(negedge aclk); p_req_valid[0] = 0;
    port_req(1, 1'b1, BASE1 + 64'h80, 64'hface_b00c_0000_0002, 4'h3,
             32'h6006, 1'b0, rd, resp);
    check(resp == 2'b00, "port1 target1 completes while port0 stalled");
    port_req(1, 1'b1, BASE0 + 64'h88, 64'hface_b00c_0000_0003, 4'h3,
             32'h6007, 1'b0, rd, resp);
    check(resp == 2'b00, "port1 target0 completes while port0 stalled");
    take_resp(0, 64'd0, 2'b00, 4'h1, 32'h5005);
    port_req(0, 1'b0, BASE0 + 64'h80, 64'd0, 4'h4, 32'h5008, 1'b0, rd, resp);
    check(resp == 2'b00 && rd == 64'h0bad_f00d_0000_0001,
          "port0 recovers after response consumption");

    /* 9. Slow target latency isolation. */
    reset_all();
    delay0 = 4; delay1 = 0;
    fork
      begin
        logic [63:0] r; logic [1:0] rp;
        port_req(0, 1'b1, BASE0 + 64'h100, 64'h1234_0000_0000_0001, 4'h1,
                 32'h7001, 1'b0, r, rp);
        check(rp == 2'b00, "slow target0 port0 write OKAY");
      end
      begin
        logic [63:0] r; logic [1:0] rp;
        port_req(1, 1'b1, BASE1 + 64'h100, 64'h5678_0000_0000_0002, 4'h1,
                 32'h7002, 1'b0, r, rp);
        check(rp == 2'b00, "fast target1 port1 write OKAY");
      end
    join
    port_req(0, 1'b0, BASE0 + 64'h100, 64'd0, 4'h2, 32'h7003, 1'b0, rd, resp);
    check(resp == 2'b00 && rd == 64'h1234_0000_0000_0001,
          "slow target0 content intact");
    port_req(1, 1'b0, BASE1 + 64'h100, 64'd0, 4'h2, 32'h7003, 1'b0, rd, resp);
    check(resp == 2'b00 && rd == 64'h5678_0000_0000_0002,
          "fast target1 content intact");

    if (errors) begin
      $display("AXI17_MULTI_PORT_TEST: FAIL errors=%0d checks=%0d", errors, checks);
      $fatal(1, "AXI-17 test failed");
    end
    $display("AXI17_MULTI_PORT_TEST: PASS checks=%0d target0_reqs=%0d target1_reqs=%0d unmapped=%0d",
             checks, target_req_count0, target_req_count1, unmapped_count);
    $finish;
  end
endmodule
