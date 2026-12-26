/*
 * axi_multi_port_router.sv - AXI-17 multi-port transaction router/fabric
 * (R1 fixes INC-03 same-source dual-target overwrite, INC-04 VALID stability
 * under backpressure, INC-09 unmapped counter/port-width validation).
 *
 * - Address-window decode to two independent targets (overlap/zero rejected).
 * - Each source port owns at most one outstanding transaction from request
 *   acceptance until its response handshake; it cannot occupy two targets or
 *   reorder later same-ID requests ahead of an earlier request.
 * - Per-target round-robin arbitration; selected grant payload is latched and
 *   held stable until target request handshake even if another port arrives
 *   while t_req_ready=0.
 * - Response ownership tracks target active port + stored AXI ID/requester_id
 *   (B/R channel separated here as transaction-level request/response).
 * - Slow-port isolation: target is released once response is buffered for the
 *   stalled port; other ports continue on other or same freed target.
 * - unmapped_count aggregates multiple same-cycle unmapped accepts.
 */
module axi_multi_port_router #(
  parameter int NUM_PORTS = 2,
  parameter int ID_WIDTH = 4,
  parameter int PORT_WIDTH = 2,
  parameter logic [63:0] BASE0 = 64'h0000_0000_4000_0000,
  parameter logic [63:0] SIZE0 = 64'h0000_0000_0001_0000,
  parameter logic [63:0] BASE1 = 64'h0000_0000_4001_0000,
  parameter logic [63:0] SIZE1 = 64'h0000_0000_0001_0000
) (
  input logic aclk,
  input logic aresetn,

  /* Per-port request / response streams */
  input  logic [NUM_PORTS-1:0]                  p_req_valid,
  output logic [NUM_PORTS-1:0]                  p_req_ready,
  input  logic [NUM_PORTS-1:0]                  p_req_write,
  input  logic [NUM_PORTS-1:0][63:0]            p_req_addr,
  input  logic [NUM_PORTS-1:0][3:0]             p_req_size,
  input  logic [NUM_PORTS-1:0][63:0]            p_req_wdata,
  input  logic [NUM_PORTS-1:0][7:0]             p_req_wstrb,
  input  logic [NUM_PORTS-1:0][ID_WIDTH-1:0]    p_req_id,
  input  logic [NUM_PORTS-1:0][31:0]            p_req_requester_id,
  output logic [NUM_PORTS-1:0]                  p_rsp_valid,
  input  logic [NUM_PORTS-1:0]                  p_rsp_ready,
  output logic [NUM_PORTS-1:0][63:0]            p_rsp_rdata,
  output logic [NUM_PORTS-1:0][1:0]             p_rsp_resp,
  output logic [NUM_PORTS-1:0][ID_WIDTH-1:0]    p_rsp_id,
  output logic [NUM_PORTS-1:0][31:0]            p_rsp_requester_id,
  output logic [NUM_PORTS-1:0][PORT_WIDTH-1:0]  p_rsp_port_id,

  /* Two target ports (single outstanding per target) */
  output logic [1:0]                            t_req_valid,
  input  logic [1:0]                            t_req_ready,
  output logic [1:0]                            t_req_write,
  output logic [1:0][63:0]                      t_req_addr,
  output logic [1:0][3:0]                       t_req_size,
  output logic [1:0][63:0]                      t_req_wdata,
  output logic [1:0][7:0]                       t_req_wstrb,
  input  logic [1:0]                            t_rsp_valid,
  output logic [1:0]                            t_rsp_ready,
  input  logic [1:0][63:0]                      t_rsp_rdata,
  input  logic [1:0][1:0]                       t_rsp_resp,

  output logic [31:0]                           target_req_count0,
  output logic [31:0]                           target_req_count1,
  output logic [31:0]                           unmapped_count
);
  localparam logic [1:0] RESP_DECERR = 2'b11;
  localparam logic [64:0] ADDR_SPACE_END = {1'b1, 64'd0};

  function automatic logic [64:0] win_end(input logic [63:0] base,
                                          input logic [63:0] size);
    win_end = {1'b0, base} + {1'b0, size};
  endfunction

  logic [NUM_PORTS-1:0] p_pending, p_busy;
  logic [NUM_PORTS-1:0][63:0] p_addr_q;
  logic [NUM_PORTS-1:0][3:0] p_size_q;
  logic [NUM_PORTS-1:0][63:0] p_wdata_q;
  logic [NUM_PORTS-1:0][7:0] p_wstrb_q;
  logic [NUM_PORTS-1:0] p_write_q;
  logic [NUM_PORTS-1:0][ID_WIDTH-1:0] p_id_q;
  logic [NUM_PORTS-1:0][31:0] p_reqid_q;

  logic [1:0] t_busy;
  logic [1:0][PORT_WIDTH-1:0] t_owner;
  logic [1:0][ID_WIDTH-1:0] t_id;
  logic [1:0][31:0] t_reqid;
  int unsigned rr_ptr [0:1];

  /* Registered target request/grant (stable while t_req_valid && !ready). */
  logic [1:0] t_req_valid_q, t_req_write_q;
  logic [1:0][63:0] t_req_addr_q, t_req_wdata_q;
  logic [1:0][3:0] t_req_size_q;
  logic [1:0][7:0] t_req_wstrb_q;
  logic [1:0][PORT_WIDTH-1:0] t_grant_port_q;

  logic [1:0] sel_valid;
  logic [1:0][PORT_WIDTH-1:0] sel_port;

  function automatic int target_of(input logic [63:0] addr,
                                   input logic [3:0] size);
    logic [64:0] a65, endp65, b0, b1, e0, e1;
    if (size == 4'd0) begin
      target_of = 2;
    end else begin
      /* 65-bit arithmetic: addr+size must not wrap past 2^64.  Exclusive end
       * equal to 2^64 is representable and valid only when the window ends
       * there; default windows reject it as unmapped. */
      a65 = {1'b0, addr};
      endp65 = a65 + {61'd0, size};
      b0 = {1'b0, BASE0};
      b1 = {1'b0, BASE1};
      e0 = win_end(BASE0, SIZE0);
      e1 = win_end(BASE1, SIZE1);
      if (endp65 > ADDR_SPACE_END)
        target_of = 2;
      else if (a65 >= b0 && endp65 <= e0)
        target_of = 0;
      else if (a65 >= b1 && endp65 <= e1)
        target_of = 1;
      else
        target_of = 2;
    end
  endfunction

  initial begin
    if (NUM_PORTS < 1 || NUM_PORTS > 4)
      $fatal(1, "axi_multi_port_router: bad NUM_PORTS=%0d", NUM_PORTS);
    if (PORT_WIDTH < 1 || (1 << PORT_WIDTH) < NUM_PORTS)
      $fatal(1, "axi_multi_port_router: PORT_WIDTH=%0d cannot encode NUM_PORTS=%0d",
             PORT_WIDTH, NUM_PORTS);
    if (SIZE0 == 0 || SIZE1 == 0)
      $fatal(1, "axi_multi_port_router: zero target size");
    if (win_end(BASE0, SIZE0) > ADDR_SPACE_END ||
        win_end(BASE1, SIZE1) > ADDR_SPACE_END)
      $fatal(1, "axi_multi_port_router: target window wraps 64-bit space");
    if (win_end(BASE0, SIZE0) > {1'b0, BASE1} &&
        win_end(BASE1, SIZE1) > {1'b0, BASE0})
      $fatal(1, "axi_multi_port_router: overlapping target windows");
  end

  genvar gp;
  generate
    for (gp = 0; gp < NUM_PORTS; gp++) begin : g_port_ready
      assign p_req_ready[gp] = aresetn && !p_busy[gp] &&
                               !p_pending[gp] && !p_rsp_valid[gp];
      assign p_rsp_port_id[gp] = PORT_WIDTH'(gp);
    end
  endgenerate

  always_comb begin
    for (int t = 0; t < 2; t++) begin
      sel_valid[t] = 1'b0;
      sel_port[t] = '0;
      for (int k = 0; k < NUM_PORTS; k++) begin
        int cand;
        cand = (int'(rr_ptr[t]) + k) % NUM_PORTS;
        if (!sel_valid[t] && p_pending[cand] &&
            (target_of(p_addr_q[cand], p_size_q[cand]) == t)) begin
          sel_valid[t] = 1'b1;
          sel_port[t] = PORT_WIDTH'(cand);
        end
      end
    end
    for (int t = 0; t < 2; t++) begin
      t_rsp_ready[t] = aresetn && t_busy[t] && !p_rsp_valid[t_owner[t]];
    end
  end

  assign t_req_valid = t_req_valid_q;
  assign t_req_write = t_req_write_q;
  assign t_req_addr = t_req_addr_q;
  assign t_req_size = t_req_size_q;
  assign t_req_wdata = t_req_wdata_q;
  assign t_req_wstrb = t_req_wstrb_q;

  always_ff @(posedge aclk or negedge aresetn) begin
    int tg;
    int owner;
    logic [31:0] unmapped_inc;
    if (!aresetn) begin
      p_pending <= '0;
      p_busy <= '0;
      p_rsp_valid <= '0;
      p_rsp_rdata <= '0;
      p_rsp_resp <= '0;
      p_rsp_id <= '0;
      p_rsp_requester_id <= '0;
      p_addr_q <= '0; p_size_q <= '0; p_wdata_q <= '0; p_wstrb_q <= '0;
      p_write_q <= '0; p_id_q <= '0; p_reqid_q <= '0;
      t_busy <= 2'b00;
      t_owner <= '0; t_id <= '0; t_reqid <= '0;
      t_req_valid_q <= '0; t_req_write_q <= '0; t_req_addr_q <= '0;
      t_req_size_q <= '0; t_req_wdata_q <= '0; t_req_wstrb_q <= '0;
      t_grant_port_q <= '0;
      rr_ptr[0] <= 0; rr_ptr[1] <= 0;
      target_req_count0 <= 32'd0;
      target_req_count1 <= 32'd0;
      unmapped_count <= 32'd0;
    end else begin
      unmapped_inc = 0;

      /* Retire per-port responses and release the port for next request. */
      for (int p = 0; p < NUM_PORTS; p++) begin
        if (p_rsp_valid[p] && p_rsp_ready[p]) begin
          p_rsp_valid[p] <= 1'b0;
          p_busy[p] <= 1'b0;
        end
      end

      /* Accept new port requests (at most one busy transaction per source). */
      for (int p = 0; p < NUM_PORTS; p++) begin
        if (p_req_valid[p] && p_req_ready[p]) begin
          tg = target_of(p_req_addr[p], p_req_size[p]);
          p_addr_q[p] <= p_req_addr[p];
          p_size_q[p] <= p_req_size[p];
          p_wdata_q[p] <= p_req_wdata[p];
          p_wstrb_q[p] <= p_req_wstrb[p];
          p_write_q[p] <= p_req_write[p];
          p_id_q[p] <= p_req_id[p];
          p_reqid_q[p] <= p_req_requester_id[p];
          p_busy[p] <= 1'b1;
          if (tg == 2) begin
            unmapped_inc = unmapped_inc + 1;
            p_rsp_valid[p] <= 1'b1;
            p_rsp_rdata[p] <= 64'd0;
            p_rsp_resp[p] <= RESP_DECERR;
            p_rsp_id[p] <= p_req_id[p];
            p_rsp_requester_id[p] <= p_req_requester_id[p];
          end else begin
            p_pending[p] <= 1'b1;
          end
        end
      end
      if (unmapped_inc != 0)
        unmapped_count <= unmapped_count + unmapped_inc;

      /* Load a stable target grant when the target request slot is free. */
      for (int t = 0; t < 2; t++) begin
        if (!t_busy[t] && !t_req_valid_q[t] && sel_valid[t]) begin
          owner = int'(sel_port[t]);
          t_req_valid_q[t] <= 1'b1;
          t_grant_port_q[t] <= sel_port[t];
          t_req_write_q[t] <= p_write_q[owner];
          t_req_addr_q[t] <= p_addr_q[owner];
          t_req_size_q[t] <= p_size_q[owner];
          t_req_wdata_q[t] <= p_wdata_q[owner];
          t_req_wstrb_q[t] <= p_wstrb_q[owner];
          p_pending[owner] <= 1'b0;
        end
      end

      /* Target request handshake commits ownership metadata and advances RR. */
      for (int t = 0; t < 2; t++) begin
        if (t_req_valid_q[t] && t_req_ready[t]) begin
          owner = int'(t_grant_port_q[t]);
          t_req_valid_q[t] <= 1'b0;
          t_busy[t] <= 1'b1;
          t_owner[t] <= t_grant_port_q[t];
          t_id[t] <= p_id_q[owner];
          t_reqid[t] <= p_reqid_q[owner];
          rr_ptr[t] <= (owner + 1) % NUM_PORTS;
          if (t == 0)
            target_req_count0 <= target_req_count0 + 32'd1;
          else
            target_req_count1 <= target_req_count1 + 32'd1;
        end
      end

      /* Target completions route back to the stored owner port. */
      for (int t = 0; t < 2; t++) begin
        if (t_rsp_valid[t] && t_rsp_ready[t] && t_busy[t]) begin
          owner = int'(t_owner[t]);
          p_rsp_valid[owner] <= 1'b1;
          p_rsp_rdata[owner] <= t_rsp_rdata[t];
          p_rsp_resp[owner] <= t_rsp_resp[t];
          p_rsp_id[owner] <= t_id[t];
          p_rsp_requester_id[owner] <= t_reqid[t];
          t_busy[t] <= 1'b0;
        end
      end
    end
  end
endmodule
