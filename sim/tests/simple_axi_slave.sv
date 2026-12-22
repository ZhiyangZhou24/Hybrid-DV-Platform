/*
 * simple_axi_slave.sv - behavioral AXI4 slave memory model with periodic
 *                       ready backpressure, used by L1 UVM tests.
 */
module simple_axi_slave #(
  parameter bit REQUIRE_WVALID_FOR_AWREADY = 1'b0,
  parameter int unsigned MEM_SIZE = 4096
) (
  input logic aclk,
  input logic aresetn,
  axi_if      s_axi
);
  logic [7:0] mem [0:MEM_SIZE-1];
  integer     k;

  initial begin
    for (k = 0; k < MEM_SIZE; k = k + 1)
      mem[k] = (k[7:0] ^ 8'h5a);
  end

  /* periodic ready backpressure: 1 stalled cycle out of 4 */
  integer cycle;
  wire ready_en = ((cycle % 4) != 0);

  logic        aw_active;
  logic [3:0]  aw_id_q;
  logic [31:0] aw_addr_q;
  logic [7:0]  aw_len_q;
  logic [2:0]  aw_size_q;
  logic [1:0]  aw_burst_q;
  logic [7:0]  w_beat_q;
  logic [31:0] w_addr_q;
  logic        aw_bad_q;
  logic        bvalid_q;
  logic [3:0]  bid_q;
  logic [1:0]  bresp_q;

  logic        ar_active;
  logic [3:0]  ar_id_q;
  logic [31:0] ar_addr_q;
  logic [7:0]  ar_len_q;
  logic [2:0]  ar_size_q;
  logic [1:0]  ar_burst_q;
  logic [7:0]  r_beat_q;
  logic        rvalid_q;
  logic [3:0]  rid_q;
  logic [63:0] rdata_q;
  logic [1:0]  rresp_q;
  logic        rlast_q;

  assign s_axi.awready = aresetn && !aw_active && !bvalid_q && ready_en &&
                         (!REQUIRE_WVALID_FOR_AWREADY || s_axi.wvalid);
  assign s_axi.wready  = aresetn && aw_active && !bvalid_q && ready_en;
  assign s_axi.bvalid  = bvalid_q;
  assign s_axi.bid     = bid_q;
  assign s_axi.bresp   = bresp_q;
  assign s_axi.arready = aresetn && !ar_active && !rvalid_q && ready_en;
  assign s_axi.rvalid  = rvalid_q;
  assign s_axi.rid     = rid_q;
  assign s_axi.rdata   = rdata_q;
  assign s_axi.rresp   = rresp_q;
  assign s_axi.rlast   = rlast_q;

  function automatic logic [31:0] calc_addr(
      input logic [31:0] start, input logic [2:0] size,
      input logic [1:0] burst, input logic [7:0] len,
      input integer beat);
    integer nbytes, block, off;
    nbytes = 1 << size;
    if (burst == 2'b00)
      calc_addr = start;
    else if (burst == 2'b10) begin
      block = nbytes * (len + 1);
      off = start % block;
      calc_addr = (start - off) + ((off + beat * nbytes) % block);
    end else
      calc_addr = start + beat * nbytes;
  endfunction

  function automatic logic [63:0] rdata_for(input logic [31:0] addr,
                                            input logic [2:0] size);
    logic [63:0] raw;
    integer nbytes, lane, j;
    raw = 64'd0;
    nbytes = 1 << size;
    lane = addr & 7;
    for (j = 0; j < nbytes; j = j + 1) begin
      if ((addr + j) < MEM_SIZE && (lane + j) < 8)
        raw[8*(lane+j) +: 8] = mem[addr + j];
    end
    rdata_for = raw;
  endfunction

  function automatic logic [1:0] rresp_for(input logic [31:0] addr,
                                           input logic [2:0] size);
    integer nbytes;
    nbytes = 1 << size;
    if ((addr + nbytes) > MEM_SIZE)
      rresp_for = 2'b10;
    else
      rresp_for = 2'b00;
  endfunction

  always @(posedge aclk or negedge aresetn) begin : slave_seq
    integer i, nbytes, base;
    logic [31:0] baddr;
    logic beat_bad;
    logic [31:0] na;

    if (!aresetn) begin
      cycle      <= 0;
      aw_active  <= 0; aw_id_q <= 0; aw_addr_q <= 0; aw_len_q <= 0;
      aw_size_q  <= 0; aw_burst_q <= 0; w_beat_q <= 0; w_addr_q <= 0;
      aw_bad_q   <= 0; bvalid_q <= 0; bid_q <= 0; bresp_q <= 0;
      ar_active  <= 0; ar_id_q <= 0; ar_addr_q <= 0; ar_len_q <= 0;
      ar_size_q  <= 0; ar_burst_q <= 0; r_beat_q <= 0; rvalid_q <= 0;
      rid_q      <= 0; rdata_q <= 0; rresp_q <= 0; rlast_q <= 0;
    end else begin
      cycle <= cycle + 1;

      if (bvalid_q && s_axi.bready)
        bvalid_q <= 0;

      if (s_axi.awvalid && s_axi.awready) begin
        aw_active  <= 1;
        aw_id_q    <= s_axi.awid;
        aw_addr_q  <= s_axi.awaddr;
        aw_len_q   <= s_axi.awlen;
        aw_size_q  <= s_axi.awsize;
        aw_burst_q <= s_axi.awburst;
        w_beat_q   <= 0;
        w_addr_q   <= s_axi.awaddr;
        aw_bad_q   <= ((s_axi.awaddr + (1 << s_axi.awsize)) > MEM_SIZE);
      end

      if (s_axi.wvalid && s_axi.wready) begin
        nbytes = 1 << aw_size_q;
        baddr  = w_addr_q & ~32'h7;
        for (i = 0; i < 8; i = i + 1) begin
          if (s_axi.wstrb[i] && ((baddr + i) < MEM_SIZE))
            mem[baddr + i] <= s_axi.wdata[8*i +: 8];
        end
        beat_bad = ((w_addr_q + nbytes) > MEM_SIZE);
        if (w_beat_q == aw_len_q) begin
          aw_active <= 0;
          bvalid_q  <= 1;
          bid_q     <= aw_id_q;
          bresp_q   <= (aw_bad_q || beat_bad ||
                        (s_axi.wlast !== 1'b1)) ? 2'b10 : 2'b00;
          w_beat_q  <= 0;
        end else begin
          if (beat_bad || (s_axi.wlast !== 1'b0))
            aw_bad_q <= 1;
          w_beat_q <= w_beat_q + 1;
          na = calc_addr(aw_addr_q, aw_size_q, aw_burst_q, aw_len_q,
                         w_beat_q + 1);
          w_addr_q <= na;
        end
      end

      if (s_axi.arvalid && s_axi.arready) begin
        ar_active  <= 1;
        ar_id_q    <= s_axi.arid;
        ar_addr_q  <= s_axi.araddr;
        ar_len_q   <= s_axi.arlen;
        ar_size_q  <= s_axi.arsize;
        ar_burst_q <= s_axi.arburst;
        r_beat_q   <= 0;
        rvalid_q   <= 1;
        rid_q      <= s_axi.arid;
        rdata_q    <= rdata_for(s_axi.araddr, s_axi.arsize);
        rresp_q    <= rresp_for(s_axi.araddr, s_axi.arsize);
        rlast_q    <= (s_axi.arlen == 0);
      end

      if (rvalid_q && s_axi.rready) begin
        if (rlast_q) begin
          rvalid_q <= 0;
          ar_active <= 0;
        end else begin
          r_beat_q <= r_beat_q + 1;
          na = calc_addr(ar_addr_q, ar_size_q, ar_burst_q, ar_len_q,
                         r_beat_q + 1);
          rid_q    <= ar_id_q;
          rdata_q  <= rdata_for(na, ar_size_q);
          rresp_q  <= rresp_for(na, ar_size_q);
          rlast_q  <= ((r_beat_q + 1) == ar_len_q);
        end
      end
    end
  end

endmodule
