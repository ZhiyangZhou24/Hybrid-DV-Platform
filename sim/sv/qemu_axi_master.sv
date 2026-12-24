/*
 * qemu_axi_master.sv - Sprint 2 AXI-03/04 QEMU forward AXI4 Master BFM.
 *
 * Two layers:
 *   axi_master_bfm  : reusable non-UVM, five-channel single-beat AXI4 master
 *                     (AW/W independent, B/AR/R backpressure, 32/64-bit addr,
 *                      narrow byte lanes, legal WSTRB, explicit error responses).
 *   qemu_axi_master : bridge transport adapter that polls ABI v3 BridgeTxn via
 *                     DPI, preserves debug/finish page precedence, performs
 *                     offset/system-physical address conversion, and converts
 *                     BridgeTxn <-> AXI request/response. It never retries.
 *
 * Scope: AXI4 aligned single-beat subset (AxLEN=0, 1/2/4/8-byte narrow),
 * DATA_WIDTH=64, ADDR_WIDTH=32 or 64, ID_WIDTH=1..8.
 */
`include "cosim_dpi.svh"
`include "vcore_mmio.svh"

module axi_master_bfm #(
  parameter int ADDR_WIDTH = 32,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH   = 4
) (
  input  logic aclk,
  input  logic aresetn,

  /* Generic request/response transport (separates transport from AXI pins). */
  input  logic                  req_valid,
  output logic                  req_ready,
  input  logic                  req_write,
  input  logic [63:0]           req_addr,
  input  logic [3:0]            req_size_bytes,
  input  logic [7:0]            req_len,
  input  logic [63:0]           req_wdata,
  input  logic [7:0]            req_wstrb,
  input  logic [ID_WIDTH-1:0]   req_id,
  input  logic [2:0]            req_prot,
  input  logic [31:0]           req_master_id,
  input  logic [31:0]           req_attr,
  output logic                  rsp_valid,
  input  logic                  rsp_ready,
  output logic [63:0]           rsp_rdata,
  output logic [1:0]            rsp_resp,
  output logic [ID_WIDTH-1:0]   rsp_id,

  /* AXI4 M_AXI master pins */
  output logic [ID_WIDTH-1:0]   awid,
  output logic [ADDR_WIDTH-1:0] awaddr,
  output logic [7:0]            awlen,
  output logic [2:0]            awsize,
  output logic [1:0]            awburst,
  output logic [2:0]            awprot,
  output logic [31:0]           awmaster_id,
  output logic [31:0]           awattr,
  output logic                  awvalid,
  input  logic                  awready,
  output logic [DATA_WIDTH-1:0] wdata,
  output logic [7:0]            wstrb,
  output logic                  wlast,
  output logic                  wvalid,
  input  logic                  wready,
  input  logic [ID_WIDTH-1:0]   bid,
  input  logic [1:0]            bresp,
  input  logic                  bvalid,
  output logic                  bready,
  output logic [ID_WIDTH-1:0]   arid,
  output logic [ADDR_WIDTH-1:0] araddr,
  output logic [7:0]            arlen,
  output logic [2:0]            arsize,
  output logic [1:0]            arburst,
  output logic [2:0]            arprot,
  output logic [31:0]           armaster_id,
  output logic [31:0]           arattr,
  output logic                  arvalid,
  input  logic                  arready,
  input  logic [ID_WIDTH-1:0]   rid,
  input  logic [DATA_WIDTH-1:0] rdata,
  input  logic [1:0]            rresp,
  input  logic                  rlast,
  input  logic                  rvalid,
  output logic                  rready,

  output logic                  busy,
  output logic                  protocol_error,
  output logic [31:0]           stale_response_count,

  /* Per-direction set of AXI IDs whose old responses are still pending.
   * Bit i means ID i has an outstanding stale response; BFM drops matching
   * B/R instead of letting it complete the current transaction. */
  input  logic [(1<<ID_WIDTH)-1:0] stale_read_ids,
  input  logic [(1<<ID_WIDTH)-1:0] stale_write_ids
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;

  typedef enum logic [2:0] {
    M_IDLE,
    M_WR_AW_W,
    M_WR_B,
    M_RD_AR,
    M_RD_R,
    M_RSP
  } mstate_t;

  mstate_t state;
  logic [ID_WIDTH-1:0] cur_id;
  logic [3:0]          cur_size;
  logic [2:0]          cur_lane;
  logic                aw_done_q, w_done_q;

  function automatic logic [2:0] axsize_of(input logic [3:0] bytes);
    case (bytes)
      4'd1: axsize_of = 3'd0;
      4'd2: axsize_of = 3'd1;
      4'd4: axsize_of = 3'd2;
      4'd8: axsize_of = 3'd3;
      default: axsize_of = 3'd0;
    endcase
  endfunction

  function automatic logic [63:0] size_mask(input logic [3:0] bytes);
    if (bytes >= 4'd8) size_mask = 64'hffff_ffff_ffff_ffff;
    else               size_mask = (64'd1 << (8 * bytes)) - 64'd1;
  endfunction

  function automatic logic [7:0] low_mask(input logic [3:0] bytes);
    case (bytes)
      4'd1: low_mask = 8'h01;
      4'd2: low_mask = 8'h03;
      4'd4: low_mask = 8'h0f;
      4'd8: low_mask = 8'hff;
      default: low_mask = 8'h00;
    endcase
  endfunction

  function automatic logic [1:0] norm_resp(input logic [1:0] r);
    if (r == 2'b00 || r == 2'b10 || r == 2'b11) norm_resp = r;
    else norm_resp = RESP_SLVERR; /* EXOKAY/reserved unsupported */
  endfunction

  assign req_ready = aresetn && (state == M_IDLE) && !rsp_valid &&
                     !bvalid && !rvalid;
  assign bready = aresetn && ((state == M_WR_B) ||
                 ((state == M_IDLE) && bvalid && !rsp_valid));
  assign rready = aresetn && ((state == M_RD_R) ||
                 ((state == M_IDLE) && rvalid && !rsp_valid));
  assign busy = (state != M_IDLE) || rsp_valid;

  initial begin
    if (!(ADDR_WIDTH == 32 || ADDR_WIDTH == 64))
      $fatal(1, "axi_master_bfm: unsupported ADDR_WIDTH=%0d", ADDR_WIDTH);
    if (DATA_WIDTH != 64)
      $fatal(1, "axi_master_bfm: unsupported DATA_WIDTH=%0d (only 64)", DATA_WIDTH);
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "axi_master_bfm: unsupported ID_WIDTH=%0d", ID_WIDTH);
  end

  always_ff @(posedge aclk or negedge aresetn) begin
    logic [63:0] eff_mask;
    logic [63:0] lane_shift;
    logic        addr_bad;
    logic        req_bad;
    logic        size_valid;
    logic [7:0]  wmask8;
    logic        aw_fire, w_fire;

    if (!aresetn) begin
      state          <= M_IDLE;
      cur_id         <= '0;
      cur_size       <= 4'd0;
      cur_lane       <= 3'd0;
      aw_done_q      <= 1'b0;
      w_done_q       <= 1'b0;
      rsp_valid      <= 1'b0;
      rsp_rdata      <= 64'd0;
      rsp_resp       <= RESP_OKAY;
      rsp_id         <= '0;
      protocol_error <= 1'b0;
      stale_response_count <= 32'd0;
      awid           <= '0;
      awaddr         <= '0;
      awlen          <= 8'd0;
      awsize         <= 3'd0;
      awburst        <= 2'b01;
      awprot         <= 3'd0;
      awmaster_id    <= 32'd0;
      awattr         <= 32'd0;
      awvalid        <= 1'b0;
      wdata          <= '0;
      wstrb          <= 8'd0;
      wlast          <= 1'b0;
      wvalid         <= 1'b0;
      arid           <= '0;
      araddr         <= '0;
      arlen          <= 8'd0;
      arsize         <= 3'd0;
      arburst        <= 2'b01;
      arprot         <= 3'd0;
      armaster_id    <= 32'd0;
      arattr         <= 32'd0;
      arvalid        <= 1'b0;
    end else begin
      case (state)
        M_IDLE: begin
          if (bvalid && bready) begin
            stale_response_count <= stale_response_count +
                                    ((rvalid && rready) ? 32'd2 : 32'd1);
            $display("AXI_MASTER_STALE_DROP B id=%0h", bid);
          end else if (rvalid && rready) begin
            stale_response_count <= stale_response_count + 32'd1;
            $display("AXI_MASTER_STALE_DROP R id=%0h", rid);
          end
          if (req_valid && req_ready) begin
            cur_id   <= req_id;
            cur_size <= req_size_bytes;
            cur_lane <= req_addr[2:0];
            aw_done_q <= 1'b0;
            w_done_q  <= 1'b0;
            size_valid = (req_size_bytes == 4'd1) || (req_size_bytes == 4'd2) ||
                         (req_size_bytes == 4'd4) || (req_size_bytes == 4'd8);
            addr_bad = ((ADDR_WIDTH == 32) && (req_addr[63:32] != 32'd0));
            if (size_valid) begin
              if (req_addr > (64'hffff_ffff_ffff_ffff - {60'd0, req_size_bytes} + 64'd1))
                addr_bad = 1'b1;
              if ((req_addr & (64'(req_size_bytes) - 64'd1)) != 64'd0)
                addr_bad = 1'b1;
            end
            req_bad = !size_valid || (req_len != 8'd0);
            wmask8 = low_mask(req_size_bytes) << req_addr[2:0];
            if (req_write && ((req_wstrb & ~wmask8) != 8'd0))
              req_bad = 1'b1;
            eff_mask = size_mask(req_size_bytes) << (8 * req_addr[2:0]);
            if (addr_bad) begin
              rsp_valid <= 1'b1;
              rsp_resp  <= RESP_DECERR;
              rsp_id    <= req_id;
              rsp_rdata <= 64'd0;
              state     <= M_RSP;
              $display("AXI_MASTER_REJECT addr_width addr=0x%016x width=%0d", req_addr, ADDR_WIDTH);
            end else if (req_bad) begin
              rsp_valid <= 1'b1;
              rsp_resp  <= RESP_SLVERR;
              rsp_id    <= req_id;
              rsp_rdata <= 64'd0;
              state     <= M_RSP;
              $display("AXI_MASTER_REJECT unsupported addr=0x%016x size=%0d len=%0d wstrb=0x%02x",
                       req_addr, req_size_bytes, req_len, req_wstrb);
            end else if (req_write) begin
              awid        <= req_id;
              awaddr      <= req_addr[ADDR_WIDTH-1:0];
              awlen       <= 8'd0;
              awsize      <= axsize_of(req_size_bytes);
              awburst     <= 2'b01;
              awprot      <= req_prot;
              awmaster_id <= req_master_id;
              awattr      <= req_attr;
              awvalid     <= 1'b1;
              lane_shift   = {56'd0, (req_wdata & size_mask(req_size_bytes))} << (8 * req_addr[2:0]);
              wdata       <= lane_shift[DATA_WIDTH-1:0];
              wstrb       <= req_wstrb;
              wlast       <= 1'b1;
              wvalid      <= 1'b1;
              state       <= M_WR_AW_W;
            end else begin
              arid        <= req_id;
              araddr      <= req_addr[ADDR_WIDTH-1:0];
              arlen       <= 8'd0;
              arsize      <= axsize_of(req_size_bytes);
              arburst     <= 2'b01;
              arprot      <= req_prot;
              armaster_id <= req_master_id;
              arattr      <= req_attr;
              arvalid     <= 1'b1;
              state       <= M_RD_AR;
            end
          end
        end

        M_WR_AW_W: begin
          aw_fire = awvalid && awready;
          w_fire  = wvalid && wready;
          if (aw_fire) begin awvalid <= 1'b0; aw_done_q <= 1'b1; end
          if (w_fire)  begin wvalid  <= 1'b0; w_done_q  <= 1'b1; end
          if ((aw_done_q || aw_fire) && (w_done_q || w_fire)) begin
            state  <= M_WR_B;
          end
        end

        M_WR_B: begin
          if (bvalid && bready) begin
            if (stale_write_ids[bid]) begin
              stale_response_count <= stale_response_count + 32'd1;
              $display("AXI_MASTER_STALE_DROP B active id=%0h", bid);
            end else begin
              rsp_valid <= 1'b1;
              rsp_id    <= bid;
              rsp_rdata <= 64'd0;
              if (bid != cur_id) begin
                rsp_resp       <= RESP_SLVERR;
                protocol_error <= 1'b1;
                $display("AXI_MASTER_PROTOCOL_ERROR BID mismatch exp=%0h got=%0h", cur_id, bid);
              end else begin
                rsp_resp <= norm_resp(bresp);
              end
              state <= M_RSP;
            end
          end
        end

        M_RD_AR: begin
          if (arvalid && arready) begin
            arvalid <= 1'b0;
            state   <= M_RD_R;
          end
        end

        M_RD_R: begin
          if (rvalid && rready) begin
            if (stale_read_ids[rid]) begin
              stale_response_count <= stale_response_count + 32'd1;
              $display("AXI_MASTER_STALE_DROP R active id=%0h", rid);
            end else begin
              rsp_valid <= 1'b1;
              rsp_id    <= rid;
              rsp_rdata <= (rdata >> (8 * cur_lane)) & size_mask(cur_size);
              if ((rid != cur_id) || !rlast) begin
                rsp_resp       <= RESP_SLVERR;
                protocol_error <= 1'b1;
                $display("AXI_MASTER_PROTOCOL_ERROR RID/RLAST mismatch exp=%0h got=%0h rlast=%0d",
                         cur_id, rid, rlast);
              end else begin
                rsp_resp <= norm_resp(rresp);
              end
              state <= M_RSP;
            end
          end
        end

        M_RSP: begin
          if (rsp_valid && rsp_ready) begin
            rsp_valid <= 1'b0;
            state     <= M_IDLE;
          end
        end

        default: state <= M_IDLE;
      endcase
    end
  end
endmodule


module qemu_axi_master #(
  parameter int ADDR_WIDTH = 32,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH   = 4,
  parameter bit ADDR_MODE_SYSTEM_PHYSICAL = 1'b0,
  parameter logic [63:0] ADDR_BASE = 64'h0,
  parameter bit ADD_BASE_TO_BFM = 1'b0,
  parameter bit DEBUG_HANDLE = 1'b1,
  parameter logic [63:0] DEBUG_BASE = 64'hF000,
  parameter int DEV_ID = 0
) (
  input  logic aclk,
  input  logic aresetn,
  input  logic enable,
  output logic finished,
  output logic [31:0] finish_code,
  output logic [31:0] txn_count,
  output logic [31:0] error_count,

  /* AXI4 M_AXI master pins */
  output logic [ID_WIDTH-1:0]   awid,
  output logic [ADDR_WIDTH-1:0] awaddr,
  output logic [7:0]            awlen,
  output logic [2:0]            awsize,
  output logic [1:0]            awburst,
  output logic [2:0]            awprot,
  output logic [31:0]           awmaster_id,
  output logic [31:0]           awattr,
  output logic                  awvalid,
  input  logic                  awready,
  output logic [DATA_WIDTH-1:0] wdata,
  output logic [7:0]            wstrb,
  output logic                  wlast,
  output logic                  wvalid,
  input  logic                  wready,
  input  logic [ID_WIDTH-1:0]   bid,
  input  logic [1:0]            bresp,
  input  logic                  bvalid,
  output logic                  bready,
  output logic [ID_WIDTH-1:0]   arid,
  output logic [ADDR_WIDTH-1:0] araddr,
  output logic [7:0]            arlen,
  output logic [2:0]            arsize,
  output logic [1:0]            arburst,
  output logic [2:0]            arprot,
  output logic [31:0]           armaster_id,
  output logic [31:0]           arattr,
  output logic                  arvalid,
  input  logic                  arready,
  input  logic [ID_WIDTH-1:0]   rid,
  input  logic [DATA_WIDTH-1:0] rdata,
  input  logic [1:0]            rresp,
  input  logic                  rlast,
  input  logic                  rvalid,
  output logic                  rready,
  output logic                  busy,
  output logic                  bridge_inflight,
  output logic                  reply_pending,
  output logic                  session_fault,
  output logic [31:0]           stale_response_count,
  output logic [31:0]           reset_cancel_count,
  output logic [31:0]           reset_session_fault_count,
  output logic [31:0]           reset_complete_count
);
  localparam logic [1:0] RESP_OKAY = 2'b00;
  localparam logic [1:0] RESP_DECERR = 2'b11;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam int NUM_IDS = (1 << ID_WIDTH);

  function automatic logic [63:0] size_mask_w(input logic [3:0] bytes);
    if (bytes >= 4'd8) size_mask_w = 64'hffff_ffff_ffff_ffff;
    else               size_mask_w = (64'd1 << (8 * bytes)) - 64'd1;
  endfunction

  function automatic logic [1:0] norm_resp_w(input logic [1:0] r);
    if (r == 2'b00 || r == 2'b10 || r == 2'b11) norm_resp_w = r;
    else norm_resp_w = RESP_SLVERR;
  endfunction

  logic core_req_valid, core_req_ready;
  logic core_req_write;
  logic [63:0] core_req_addr;
  logic [3:0] core_req_size;
  logic [7:0] core_req_len;
  logic [63:0] core_req_wdata;
  logic [7:0] core_req_wstrb;
  logic [ID_WIDTH-1:0] core_req_id;
  logic [2:0] core_req_prot;
  logic [31:0] core_req_master_id, core_req_attr;
  logic core_rsp_valid, core_rsp_ready;
  logic [63:0] core_rsp_rdata;
  logic [1:0] core_rsp_resp;
  logic [ID_WIDTH-1:0] core_rsp_id;
  logic core_busy, core_proto_err;
  logic [31:0] core_stale_count;

  typedef enum logic [1:0] { Q_IDLE, Q_SUBMIT, Q_WAIT_RSP, Q_REPLY } qstate_t;
  qstate_t qstate;
  longint unsigned cur_seq;
  longint unsigned cur_seq_q;
  logic bridge_inflight_q;
  logic axi_started_q;
  logic captured_valid_q;
  logic [63:0] reply_rdata_q;
  logic [1:0] reply_resp_q;
  logic session_fault_q;
  logic [31:0] reset_cancel_count_q;
  logic [31:0] reset_session_fault_count_q;
  logic [31:0] reset_complete_count_q;

  /* S2-R3-01: persistent per-direction stale ID sets + collision-free ID
   * allocator across consecutive abort resets. Masks are intentionally
   * preserved across aresetn so an old outstanding ID cannot be reused until
   * its stale response is observed and dropped (or IDs are exhausted and new
   * requests are safely rejected without AXI handshake). */
  logic [NUM_IDS-1:0] stale_read_ids_q;
  logic [NUM_IDS-1:0] stale_write_ids_q;
  logic [ID_WIDTH-1:0] cur_axi_id_q;
  logic [3:0] cur_lane_q;
  logic [3:0] cur_size_q;
  logic issued_write_q;

  initial begin
    session_fault_q = 1'b0;
    reset_cancel_count_q = 32'd0;
    reset_session_fault_count_q = 32'd0;
    reset_complete_count_q = 32'd0;
    stale_read_ids_q = '0;
    stale_write_ids_q = '0;
    cur_axi_id_q = '0;
    cur_lane_q = 4'd0;
    cur_size_q = 4'd0;
    issued_write_q = 1'b0;
  end

  axi_master_bfm #(
    .ADDR_WIDTH(ADDR_WIDTH), .DATA_WIDTH(DATA_WIDTH), .ID_WIDTH(ID_WIDTH)
  ) u_bfm (
    .aclk(aclk), .aresetn(aresetn),
    .req_valid(core_req_valid), .req_ready(core_req_ready),
    .req_write(core_req_write), .req_addr(core_req_addr),
    .req_size_bytes(core_req_size), .req_len(core_req_len),
    .req_wdata(core_req_wdata), .req_wstrb(core_req_wstrb),
    .req_id(core_req_id), .req_prot(core_req_prot),
    .req_master_id(core_req_master_id), .req_attr(core_req_attr),
    .rsp_valid(core_rsp_valid), .rsp_ready(core_rsp_ready),
    .rsp_rdata(core_rsp_rdata), .rsp_resp(core_rsp_resp), .rsp_id(core_rsp_id),
    .awid(awid), .awaddr(awaddr), .awlen(awlen), .awsize(awsize), .awburst(awburst),
    .awprot(awprot), .awmaster_id(awmaster_id), .awattr(awattr),
    .awvalid(awvalid), .awready(awready),
    .wdata(wdata), .wstrb(wstrb), .wlast(wlast), .wvalid(wvalid), .wready(wready),
    .bid(bid), .bresp(bresp), .bvalid(bvalid), .bready(bready),
    .arid(arid), .araddr(araddr), .arlen(arlen), .arsize(arsize), .arburst(arburst),
    .arprot(arprot), .armaster_id(armaster_id), .arattr(arattr),
    .arvalid(arvalid), .arready(arready),
    .rid(rid), .rdata(rdata), .rresp(rresp), .rlast(rlast), .rvalid(rvalid), .rready(rready),
    .busy(core_busy), .protocol_error(core_proto_err),
    .stale_response_count(core_stale_count),
    .stale_read_ids(stale_read_ids_q),
    .stale_write_ids(stale_write_ids_q)
  );
  assign core_rsp_ready = (qstate == Q_WAIT_RSP);
  assign busy = (qstate != Q_IDLE) || core_busy;
  assign bridge_inflight = bridge_inflight_q;
  assign reply_pending = (qstate == Q_REPLY);
  assign session_fault = session_fault_q;
  assign stale_response_count = core_stale_count;
  assign reset_cancel_count = reset_cancel_count_q;
  assign reset_session_fault_count = reset_session_fault_count_q;
  assign reset_complete_count = reset_complete_count_q;

  initial begin
    if (ADDR_MODE_SYSTEM_PHYSICAL && ADD_BASE_TO_BFM)
      $fatal(1, "qemu_axi_master: system-physical mode cannot also add a forward base");
  end

  /* Plain always (not always_ff): the power-up initial block above
   * initializes persistent/stale state that is also driven here; VCS enforces
   * always_ff single-driver and rejects the combination. */
  always @(posedge aclk or negedge aresetn) begin
    longint unsigned seq;
    longint unsigned addr, wdata_b, wstrb_b, ts;
    int sz, len, wr, attr, master_id;
    longint unsigned dbg_val, eff_addr;
    logic [64:0] sum;
    bit finish_req;
    logic [1:0] resp;
    logic [ID_WIDTH-1:0] axi_id_t;
    logic [ID_WIDTH-1:0] cand_id;
    logic [NUM_IDS-1:0] busy_ids;
    logic id_found;

    if (!aresetn) begin
      /* Explicit terminal action for a BridgeTxn already dequeued from the
       * forward ring. A reset never silently drops an upstream waiter and
       * never replays a possibly side-effecting request. */
      if (bridge_inflight_q) begin
        if (captured_valid_q) begin
          /* AXI response completed before reset: deliver the completed rsp. */
          dpi_bridge_rsp_txn(DEV_ID, cur_seq_q, reply_rdata_q, reply_resp_q);
          reset_complete_count_q <= reset_complete_count_q + 32'd1;
          $display("QEMU_AXI_MASTER_RESET_COMPLETE seq=%0d resp=%0d rdata=0x%0h",
                   cur_seq_q, reply_resp_q, reply_rdata_q);
        end else if (axi_started_q) begin
          /* AXI handshake happened; side effect is indeterminate. Abort the
           * upstream seq with SLVERR and mark sticky session fault. Mark the
           * issued AXI ID stale in the direction-scoped pending set so future
           * allocations avoid it until its late response is dropped. */
          dpi_bridge_rsp_txn(DEV_ID, cur_seq_q, 64'd0, RESP_SLVERR);
          reset_session_fault_count_q <= reset_session_fault_count_q + 32'd1;
          session_fault_q <= 1'b1;
          if (issued_write_q)
            stale_write_ids_q[cur_axi_id_q] <= 1'b1;
          else
            stale_read_ids_q[cur_axi_id_q] <= 1'b1;
          $display("QEMU_AXI_MASTER_SESSION_FAULT seq=%0d", cur_seq_q);
          $display("QEMU_AXI_MASTER_STALE_ADD %s id=%0h",
                   issued_write_q ? "W" : "R", cur_axi_id_q);
        end else begin
          /* Dequeued but no AXI handshake emitted: safe cancellation. */
          dpi_bridge_rsp_txn(DEV_ID, cur_seq_q, 64'd0, RESP_DECERR);
          reset_cancel_count_q <= reset_cancel_count_q + 32'd1;
          $display("QEMU_AXI_MASTER_RESET_CANCEL seq=%0d", cur_seq_q);
        end
      end
      qstate <= Q_IDLE;
      cur_seq <= 0;
      cur_seq_q <= 0;
      cur_axi_id_q <= '0;
      cur_lane_q <= 4'd0;
      cur_size_q <= 4'd0;
      issued_write_q <= 1'b0;
      bridge_inflight_q <= 1'b0;
      axi_started_q <= 1'b0;
      captured_valid_q <= 1'b0;
      reply_rdata_q <= 64'd0;
      reply_resp_q <= RESP_OKAY;
      core_req_valid <= 1'b0;
      core_req_write <= 1'b0;
      core_req_addr <= 64'd0;
      core_req_size <= 4'd0;
      core_req_len <= 8'd0;
      core_req_wdata <= 64'd0;
      core_req_wstrb <= 8'd0;
      core_req_id <= '0;
      core_req_prot <= 3'd0;
      core_req_master_id <= 32'd0;
      core_req_attr <= 32'd0;
      finished <= 1'b0;
      finish_code <= 32'd0;
      txn_count <= 32'd0;
      error_count <= 32'd0;
    end else begin
      /* Retire a stale ID mask bit when its matching old B/R response is
       * accepted and dropped by the core (idle drain or active wait state). */
      if (bvalid && bready && stale_write_ids_q[bid]) begin
        stale_write_ids_q[bid] <= 1'b0;
        $display("QEMU_AXI_MASTER_STALE_RETIRE B id=%0h", bid);
      end
      if (rvalid && rready && stale_read_ids_q[rid]) begin
        stale_read_ids_q[rid] <= 1'b0;
        $display("QEMU_AXI_MASTER_STALE_RETIRE R id=%0h", rid);
      end
      if (bridge_inflight_q &&
          ((awvalid && awready) || (wvalid && wready) || (arvalid && arready)))
        axi_started_q <= 1'b1;
      /* Capture the actual B/R response at the same posedge as the AXI
       * handshake (first falling-edge reset must not downgrade a completed
       * response into abort/SLVERR). Any response whose ID is in the stale
       * set is dropped by the core and must not be captured. */
      if (bridge_inflight_q && (qstate == Q_WAIT_RSP) && !captured_valid_q) begin
        if (bvalid && bready) begin
          if (!stale_write_ids_q[bid]) begin
            reply_rdata_q <= 64'd0;
            reply_resp_q <= (bid != cur_axi_id_q) ? RESP_SLVERR : norm_resp_w(bresp);
            captured_valid_q <= 1'b1;
          end
        end else if (rvalid && rready) begin
          if (!stale_read_ids_q[rid]) begin
            reply_rdata_q <= (rdata >> (8 * cur_lane_q)) & size_mask_w(cur_size_q);
            reply_resp_q <= ((rid != cur_axi_id_q) || !rlast) ? RESP_SLVERR : norm_resp_w(rresp);
            captured_valid_q <= 1'b1;
          end
        end
      end
      case (qstate)
        Q_IDLE: begin
          core_req_valid <= 1'b0;
          if (finished) begin
            /* Hold finished state; no new bridge requests until reset/new run. */
          end else if (enable) begin
            if (dpi_bridge_poll_txn(DEV_ID, seq, addr, sz, len, wr,
                                    wdata_b, wstrb_b, attr, master_id, ts) != 0) begin
              txn_count <= txn_count + 32'd1;
              if (!vcore_mmio::valid_beat(addr, sz, len)) begin
                dpi_bridge_rsp_txn(DEV_ID, seq, 0, RESP_DECERR);
                error_count <= error_count + 32'd1;
              end else if (DEBUG_HANDLE &&
                           vcore_mmio::debug_access(DEBUG_BASE, addr, wdata_b, $time,
                                                    wr != 0, dbg_val, finish_req)) begin
                dpi_bridge_rsp_txn(DEV_ID, seq, dbg_val, RESP_OKAY);
                if (finish_req) begin
                  dpi_bridge_quantum_control(1);
                  finish_code <= wdata_b[31:0];
                  finished <= 1'b1;
                  $display("VCORE_FINISH code=%0d txns=%0d sim_time=%0t",
                           wdata_b[31:0], txn_count + 32'd1, $time);
                end
              end else begin
                sum = {1'b0, addr} + (ADD_BASE_TO_BFM ? {1'b0, ADDR_BASE} : 65'd0);
                eff_addr = sum[63:0];
                if (sum[64] ||
                    ((ADDR_WIDTH == 32) && (eff_addr[63:32] != 32'd0))) begin
                  dpi_bridge_rsp_txn(DEV_ID, seq, 0, RESP_DECERR);
                  error_count <= error_count + 32'd1;
                  $display("QEMU_AXI_MASTER_REJECT addr=0x%016x mode_sys=%0d base=0x%016x width=%0d",
                           addr, ADDR_MODE_SYSTEM_PHYSICAL, ADDR_BASE, ADDR_WIDTH);
                end else begin
                  /* Allocate a free AXI ID for this direction, preferring
                   * master_id low bits but avoiding every ID whose old
                   * response is still pending in the per-direction stale
                   * mask. If all IDs are busy, reject locally without
                   * issuing any AXI request (no reuse). */
                  busy_ids = (wr != 0) ? stale_write_ids_q : stale_read_ids_q;
                  id_found = 1'b0;
                  axi_id_t = master_id[ID_WIDTH-1:0];
                  for (int k = 0; k < NUM_IDS; k++) begin
                    cand_id = master_id[ID_WIDTH-1:0] + ID_WIDTH'(k);
                    if (!id_found && !busy_ids[cand_id]) begin
                      id_found = 1'b1;
                      axi_id_t = cand_id;
                    end
                  end
                  if (!id_found) begin
                    dpi_bridge_rsp_txn(DEV_ID, seq, 64'd0, RESP_SLVERR);
                    error_count <= error_count + 32'd1;
                    $display("QEMU_AXI_MASTER_ID_EXHAUSTED seq=%0d dir=%s ids=%0d master_id=0x%0h",
                             seq, (wr != 0) ? "W" : "R", NUM_IDS, master_id);
                  end else begin
                    cur_seq <= seq;
                    cur_axi_id_q <= axi_id_t;
                    cur_lane_q <= eff_addr[2:0];
                    cur_size_q <= sz[3:0];
                    issued_write_q <= (wr != 0);
                    core_req_write <= (wr != 0);
                    core_req_addr <= eff_addr;
                    core_req_size <= sz[3:0];
                    core_req_len <= 8'd0;
                    core_req_wdata <= wdata_b;
                    core_req_wstrb <= wstrb_b[7:0];
                    core_req_id <= axi_id_t;
                    core_req_prot <= vcore_mmio::attr_to_prot(attr[31:0]);
                    core_req_master_id <= master_id[31:0];
                    core_req_attr <= attr[31:0];
                    core_req_valid <= 1'b1;
                    bridge_inflight_q <= 1'b1;
                    cur_seq_q <= seq;
                    axi_started_q <= 1'b0;
                    captured_valid_q <= 1'b0;
                    session_fault_q <= 1'b0; /* new session begins */
                    qstate <= Q_SUBMIT;
                  end
                end
              end
            end
          end
        end

        Q_SUBMIT: begin
          if (core_req_valid && core_req_ready) begin
            core_req_valid <= 1'b0;
            qstate <= Q_WAIT_RSP;
          end
        end

        Q_WAIT_RSP: begin
          if (core_rsp_valid && core_rsp_ready) begin
            reply_rdata_q <= core_rsp_rdata;
            reply_resp_q <= core_rsp_resp;
            captured_valid_q <= 1'b1;
            qstate <= Q_REPLY;
          end
        end

        Q_REPLY: begin
          /* Completion was captured from AXI; send BridgeRsp once. If reset
           * interrupts before this point the reset branch completes with the
           * captured response instead of cancelling. */
          dpi_bridge_rsp_txn(DEV_ID, cur_seq_q, reply_rdata_q, reply_resp_q);
          if (reply_resp_q != RESP_OKAY) error_count <= error_count + 32'd1;
          bridge_inflight_q <= 1'b0;
          captured_valid_q <= 1'b0;
          axi_started_q <= 1'b0;
          qstate <= Q_IDLE;
        end

        default: qstate <= Q_IDLE;
      endcase
    end
  end
endmodule
