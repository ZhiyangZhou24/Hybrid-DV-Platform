/*
 * axi_multi_outstanding_manager.sv - AXI-14 multi-outstanding transaction
 * order/tag manager (R1 fixes INC-02/INC-08).
 *
 * Independent ownership metadata: seq, AXI ID, requester_id, port_id, write
 * channel (B vs R), addr/size/attr.  Per-channel (B/R) and per-ID FIFO order
 * selects the oldest occupied slot; cross-ID and B-vs-R responses may return
 * in any order while same-channel/same-ID responses remain ordered.
 *
 * Queue exhaustion applies backpressure via full/req_ready.  A restart pulse:
 *   - masks req_ready/rsp_ready that cycle (no false handshake);
 *   - cancels any pending output completion (out_valid);
 *   - increments generation and converts live outstanding slots into
 *     per-ID/channel stale tombstones;
 *   - blocks reuse of that ID+channel until late responses consume tombstones
 *     or downstream confirms flush via stale_drain_ack (stale_flush_count).
 * A non-last response (rsp_last=0) on the single-completion interface is a
 * protocol fault: it increments protocol_error_count and never retires its
 * matched slot.  Live-slot non-last sets sticky live protocol_fault until
 * reset/restart; stale-slot non-last retains the tombstone and sets a stale
 * fault isolated until explicit stale_drain_ack (downstream flush) or
 * reset/restart.  While either fault is set new requests are blocked; a live
 * protocol fault also ignores live completions (full isolation until
 * reset/restart), whereas a stale-only fault retains stale tombstones/ID
 * isolation but still delivers unrelated already-accepted live completions
 * (R3-04), preventing those slots from being stranded.
 */
module axi_multi_outstanding_manager #(
  parameter int ID_WIDTH = 4,
  parameter int PORT_WIDTH = 2,
  parameter int MAX_OUTSTANDING = 8
) (
  input  logic aclk,
  input  logic aresetn,

  /* Request intake */
  input  logic                  req_valid,
  output logic                  req_ready,
  input  logic [63:0]           req_seq,
  input  logic [ID_WIDTH-1:0]   req_id,
  input  logic [31:0]           req_requester_id,
  input  logic [PORT_WIDTH-1:0] req_port,
  input  logic                  req_write,
  input  logic [63:0]           req_addr,
  input  logic [3:0]            req_size,
  input  logic [31:0]           req_attr,

  /* AXI B/R completion input: ID + channel (1=write/B, 0=read/R) */
  input  logic                  rsp_valid,
  output logic                  rsp_ready,
  input  logic [ID_WIDTH-1:0]   rsp_id,
  input  logic                  rsp_write,
  input  logic [1:0]            rsp_resp,
  input  logic [63:0]           rsp_rdata,
  input  logic                  rsp_last,

  /* Ordered completion output with original ownership metadata */
  output logic                  out_valid,
  input  logic                  out_ready,
  output logic [63:0]           out_seq,
  output logic [ID_WIDTH-1:0]   out_id,
  output logic [31:0]           out_requester_id,
  output logic [PORT_WIDTH-1:0] out_port,
  output logic                  out_write,
  output logic [63:0]           out_addr,
  output logic [3:0]            out_size,
  output logic [31:0]           out_attr,
  output logic [1:0]            out_resp,
  output logic [63:0]           out_rdata,
  output logic [63:0]           out_generation,

  /* Restart / downstream flush / status */
  input  logic                  restart,
  input  logic                  stale_drain_ack,
  output logic [63:0]           generation,
  output logic [31:0]           outstanding_count,
  output logic [31:0]           stale_count,
  output logic [31:0]           completed_count,
  output logic [31:0]           stale_drop_count,
  output logic [31:0]           stale_flush_count,
  output logic [31:0]           protocol_error_count,
  output logic                  protocol_fault,
  output logic                  full
);
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  logic                 slot_valid [0:MAX_OUTSTANDING-1];
  logic                 slot_stale [0:MAX_OUTSTANDING-1];
  logic [63:0]          slot_seq [0:MAX_OUTSTANDING-1];
  logic [ID_WIDTH-1:0]  slot_id [0:MAX_OUTSTANDING-1];
  logic [31:0]          slot_reqid [0:MAX_OUTSTANDING-1];
  logic [PORT_WIDTH-1:0] slot_port [0:MAX_OUTSTANDING-1];
  logic                 slot_write [0:MAX_OUTSTANDING-1];
  logic [63:0]          slot_addr [0:MAX_OUTSTANDING-1];
  logic [3:0]           slot_size [0:MAX_OUTSTANDING-1];
  logic [31:0]          slot_attr [0:MAX_OUTSTANDING-1];
  logic [63:0]          slot_order [0:MAX_OUTSTANDING-1];
  logic [63:0]          order_next_q;
  logic [63:0]          generation_q;
  logic [31:0]          completed_q, stale_drop_q, stale_flush_q, proto_err_q;
  logic [31:0]          restart_count_q;
  logic                 protocol_fault_q;
  logic                 stale_protocol_fault_q;
  logic                 protocol_fault_any;

  int used_count, stale_used_count;
  logic req_id_blocked;

  always_comb begin
    used_count = 0;
    stale_used_count = 0;
    req_id_blocked = 1'b0;
    for (int i = 0; i < MAX_OUTSTANDING; i++) begin
      if (slot_valid[i]) used_count++;
      if (slot_valid[i] && slot_stale[i]) stale_used_count++;
      if (slot_valid[i] && slot_stale[i] &&
          (slot_id[i] == req_id) && (slot_write[i] == req_write))
        req_id_blocked = 1'b1;
    end
  end

  assign full = (used_count >= MAX_OUTSTANDING);
  assign outstanding_count = 32'(used_count);
  assign stale_count = 32'(stale_used_count);
  assign generation = generation_q;
  assign completed_count = completed_q;
  assign stale_drop_count = stale_drop_q;
  assign stale_flush_count = stale_flush_q;
  assign protocol_error_count = proto_err_q;
  assign protocol_fault_any = protocol_fault_q || stale_protocol_fault_q;
  assign protocol_fault = protocol_fault_any;

  /* No handshake is allowed in the restart cycle.  Reject/block reuse of an
   * ID+channel that still has a stale tombstone; other IDs/channels proceed.
   * A request is not accepted in the same cycle as a completion consumption. */
  assign req_ready = aresetn && !restart && !protocol_fault_any &&
                     !full && !req_id_blocked && !(rsp_valid && rsp_ready);
  assign rsp_ready = aresetn && !restart && !stale_drain_ack &&
                     !(out_valid && !out_ready);

  initial begin
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "axi_multi_outstanding_manager: bad ID_WIDTH=%0d", ID_WIDTH);
    if (MAX_OUTSTANDING < 1 || MAX_OUTSTANDING > 32)
      $fatal(1, "axi_multi_outstanding_manager: bad MAX_OUTSTANDING=%0d",
             MAX_OUTSTANDING);
  end

  always_ff @(posedge aclk or negedge aresetn) begin
    int match_i;
    int free_i;
    logic [63:0] oldest;
    logic found;
    logic [31:0] flushed;
    if (!aresetn) begin
      generation_q <= 64'd1;
      order_next_q <= 64'd0;
      completed_q <= 32'd0;
      stale_drop_q <= 32'd0;
      stale_flush_q <= 32'd0;
      proto_err_q <= 32'd0;
      restart_count_q <= 32'd0;
      protocol_fault_q <= 1'b0;
      stale_protocol_fault_q <= 1'b0;
      out_valid <= 1'b0;
      out_seq <= 64'd0;
      out_id <= '0;
      out_requester_id <= 32'd0;
      out_port <= '0;
      out_write <= 1'b0;
      out_addr <= 64'd0;
      out_size <= 4'd0;
      out_attr <= 32'd0;
      out_resp <= 2'b00;
      out_rdata <= 64'd0;
      out_generation <= 64'd1;
      for (int i = 0; i < MAX_OUTSTANDING; i++) begin
        slot_valid[i] <= 1'b0;
        slot_stale[i] <= 1'b0;
        slot_seq[i] <= 64'd0;
        slot_id[i] <= '0;
        slot_reqid[i] <= 32'd0;
        slot_port[i] <= '0;
        slot_write[i] <= 1'b0;
        slot_addr[i] <= 64'd0;
        slot_size[i] <= 4'd0;
        slot_attr[i] <= 32'd0;
        slot_order[i] <= 64'd0;
      end
    end else begin
      if (out_valid && out_ready)
        out_valid <= 1'b0;

      if (restart) begin
        /* Same-cycle req/rsp handshakes were masked combinationally.
         * Cancel pending output, advance generation, and convert all live
         * slots into tombstones.  Sticky protocol fault is cleared only by
         * this explicit restart boundary. */
        generation_q <= generation_q + 64'd1;
        restart_count_q <= restart_count_q + 32'd1;
        out_valid <= 1'b0;
        protocol_fault_q <= 1'b0;
        stale_protocol_fault_q <= 1'b0;
        for (int i = 0; i < MAX_OUTSTANDING; i++) begin
          if (slot_valid[i] && !slot_stale[i])
            slot_stale[i] <= 1'b1;
        end
      end else begin
        /* Downstream reset/flush confirmation: release all stale tombstones
         * without waiting for late responses that will never arrive. */
        if (stale_drain_ack) begin
          flushed = 32'd0;
          for (int i = 0; i < MAX_OUTSTANDING; i++) begin
            if (slot_valid[i] && slot_stale[i]) begin
              slot_valid[i] <= 1'b0;
              slot_stale[i] <= 1'b0;
              flushed = flushed + 32'd1;
            end
          end
          stale_flush_q <= stale_flush_q + flushed;
          /* Downstream confirms the old response stream is flushed/never
           * arriving; clear stale-stream protocol fault.  Live protocol fault
           * still requires explicit restart/reset. */
          stale_protocol_fault_q <= 1'b0;
        end

        if (rsp_valid && rsp_ready) begin
          match_i = -1;
          oldest = 64'hffff_ffff_ffff_ffff;
          found = 1'b0;
          for (int i = 0; i < MAX_OUTSTANDING; i++) begin
            if (slot_valid[i] && (slot_id[i] == rsp_id) &&
                (slot_write[i] == rsp_write) &&
                (!found || slot_order[i] <= oldest)) begin
              oldest = slot_order[i];
              match_i = i;
              found = 1'b1;
            end
          end
          if (match_i < 0) begin
            stale_drop_q <= stale_drop_q + 32'd1;
            $display("AXI_MULTI_OUTSTANDING orphan response id=%0h ch=%0d dropped",
                     rsp_id, rsp_write);
          end else if (slot_stale[match_i]) begin
            if (!rsp_last) begin
              /* A non-last beat of an old-generation response must not free
               * its tombstone: a trailing beat could otherwise match a newer
               * same-ID request.  Keep isolation and record the fault; recover
               * via stale_drain_ack or reset/restart. */
              proto_err_q <= proto_err_q + 32'd1;
              stale_protocol_fault_q <= 1'b1;
              $display("AXI_MULTI_OUTSTANDING STALE_PROTOCOL_FAULT non-last stale response id=%0h ch=%0d slot=%0d retained",
                       rsp_id, rsp_write, match_i);
            end else begin
              slot_valid[match_i] <= 1'b0;
              slot_stale[match_i] <= 1'b0;
              stale_drop_q <= stale_drop_q + 32'd1;
              $display("AXI_MULTI_OUTSTANDING stale response id=%0h ch=%0d dropped",
                       rsp_id, rsp_write);
            end
          end else if (protocol_fault_q) begin
            /* Live non-last isolation: consume/drop without retiring any slot
             * or emitting a possibly misattributed result until reset/restart.
             * A stale-only fault does not suppress unrelated live completions
             * (they cannot share ID+channel with a retained stale tombstone). */
            $display("AXI_MULTI_OUTSTANDING faulted response id=%0h ch=%0d ignored",
                     rsp_id, rsp_write);
          end else if (!rsp_last) begin
            /* Non-last response on single-completion interface is a protocol
             * fault; keep slot pending and isolate until restart/reset. */
            proto_err_q <= proto_err_q + 32'd1;
            protocol_fault_q <= 1'b1;
            $display("AXI_MULTI_OUTSTANDING PROTOCOL_FAULT non-last response id=%0h ch=%0d slot=%0d",
                     rsp_id, rsp_write, match_i);
          end else begin
            out_valid <= 1'b1;
            out_seq <= slot_seq[match_i];
            out_id <= slot_id[match_i];
            out_requester_id <= slot_reqid[match_i];
            out_port <= slot_port[match_i];
            out_write <= slot_write[match_i];
            out_addr <= slot_addr[match_i];
            out_size <= slot_size[match_i];
            out_attr <= slot_attr[match_i];
            out_resp <= (rsp_resp == 2'b00 || rsp_resp == 2'b10 ||
                         rsp_resp == 2'b11) ? rsp_resp : RESP_SLVERR;
            out_rdata <= rsp_rdata;
            out_generation <= generation_q;
            slot_valid[match_i] <= 1'b0;
            slot_stale[match_i] <= 1'b0;
            completed_q <= completed_q + 32'd1;
          end
        end

        if (req_valid && req_ready) begin
          free_i = -1;
          for (int i = 0; i < MAX_OUTSTANDING; i++) begin
            if (!slot_valid[i] && free_i < 0)
              free_i = i;
          end
          if (free_i >= 0) begin
            slot_valid[free_i] <= 1'b1;
            slot_stale[free_i] <= 1'b0;
            slot_seq[free_i] <= req_seq;
            slot_id[free_i] <= req_id;
            slot_reqid[free_i] <= req_requester_id;
            slot_port[free_i] <= req_port;
            slot_write[free_i] <= req_write;
            slot_addr[free_i] <= req_addr;
            slot_size[free_i] <= req_size;
            slot_attr[free_i] <= req_attr;
            slot_order[free_i] <= order_next_q;
            order_next_q <= order_next_q + 64'd1;
          end
        end
      end
    end
  end
endmodule
