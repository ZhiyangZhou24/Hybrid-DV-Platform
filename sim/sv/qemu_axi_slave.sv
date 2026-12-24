/*
 * qemu_axi_slave.sv - Sprint 2 AXI-05/08 generic QEMU AXI4 Slave BFM.
 *
 * S_AXI slave pins drive a single-outstanding, clocked state machine:
 *   AW and W are captured independently into one-entry buffers (AW before W,
 *   W before AW, or same cycle); AR is buffered independently.  Read and
 *   write share the single backend/reverse slot through a round-robin
 *   arbiter (prefer_read toggles after each dispatched transaction).  Only a
 *   fully buffered write (AW+W) or a buffered AR is dispatched.
 *
 * Scope: AXI4 aligned single-beat subset, ADDR_WIDTH 32/64, DATA_WIDTH 64,
 * ID_WIDTH 1..8.  Narrow 1/2/4/8-byte transfers, full-width/zero WSTRB, and
 * explicit rejection of sparse WSTRB, unsupported bursts and WLAST/protocol
 * errors.  Backend transport/session faults set sticky fault and stop all
 * new transactions; normal bus errors return B/R responses and allow recovery.
 */
module qemu_axi_slave #(
  parameter int ADDR_WIDTH = 64,
  parameter int DATA_WIDTH = 64,
  parameter int ID_WIDTH   = 4
) (
  input  logic aclk,
  input  logic aresetn,

  /* S_AXI slave pins */
  input  logic [ID_WIDTH-1:0]   awid,
  input  logic [ADDR_WIDTH-1:0] awaddr,
  input  logic [7:0]            awlen,
  input  logic [2:0]            awsize,
  input  logic [1:0]            awburst,
  input  logic [2:0]            awprot,
  input  logic [31:0]           awmaster_id,
  input  logic [31:0]           awattr,
  input  logic                  awvalid,
  output logic                  awready,
  input  logic [DATA_WIDTH-1:0] wdata,
  input  logic [7:0]            wstrb,
  input  logic                  wlast,
  input  logic                  wvalid,
  output logic                  wready,
  output logic [ID_WIDTH-1:0]   bid,
  output logic [1:0]            bresp,
  output logic                  bvalid,
  input  logic                  bready,
  input  logic [ID_WIDTH-1:0]   arid,
  input  logic [ADDR_WIDTH-1:0] araddr,
  input  logic [7:0]            arlen,
  input  logic [2:0]            arsize,
  input  logic [1:0]            arburst,
  input  logic [2:0]            arprot,
  input  logic [31:0]           armaster_id,
  input  logic [31:0]           arattr,
  input  logic                  arvalid,
  output logic                  arready,
  output logic [ID_WIDTH-1:0]   rid,
  output logic [DATA_WIDTH-1:0] rdata,
  output logic [1:0]            rresp,
  output logic                  rlast,
  output logic                  rvalid,
  input  logic                  rready,

  /* Backend request/response transport */
  output logic                  be_req_valid,
  input  logic                  be_req_ready,
  output logic                  be_req_write,
  output logic [63:0]           be_req_addr,
  output logic [3:0]            be_req_size,
  output logic [63:0]           be_req_wdata,
  output logic [7:0]            be_req_wstrb,
  input  logic                  be_rsp_valid,
  output logic                  be_rsp_ready,
  input  logic [63:0]           be_rsp_rdata,
  input  logic [1:0]            be_rsp_resp,
  input  logic                  be_rsp_fault,

  output logic                  fault,
  output logic [31:0]           write_done_count,
  output logic [31:0]           read_done_count,
  output logic [31:0]           backend_req_count,
  output logic [31:0]           protocol_error_count
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;

  typedef enum logic [3:0] {
    S_IDLE,
    S_WR_SUBMIT,
    S_WR_RSP,
    S_B,
    S_RD_SUBMIT,
    S_RD_RSP,
    S_R,
    S_R_BURST,
    S_WR_DRAIN,
    S_FAULT
  } sstate_t;

  sstate_t state;

  /* Channel input buffers (one outstanding per direction). */
  logic aw_buf_valid_q, w_buf_valid_q, ar_buf_valid_q;
  logic [ID_WIDTH-1:0] aw_buf_id_q, ar_buf_id_q;
  logic [ADDR_WIDTH-1:0] aw_buf_addr_q, ar_buf_addr_q;
  logic [7:0] aw_buf_len_q, ar_buf_len_q;
  logic [2:0] aw_buf_size_q, ar_buf_size_q;
  logic [1:0] aw_buf_burst_q, ar_buf_burst_q;
  logic [2:0] aw_buf_prot_q, ar_buf_prot_q;
  logic [31:0] aw_buf_master_id_q, aw_buf_attr_q;
  logic [31:0] ar_buf_master_id_q, ar_buf_attr_q;
  logic [63:0] w_buf_data_q;
  logic [7:0]  w_buf_strb_q;
  logic        w_buf_last_q;

  /* Active transaction state. */
  logic wr_active_q, rd_active_q;
  logic prefer_read_q;
  logic [ID_WIDTH-1:0] wr_id_q, rd_id_q;
  logic [63:0] wr_addr_q, rd_addr_q;
  logic [3:0]  wr_bytes_q, rd_bytes_q;
  logic [2:0]  wr_lane_q, rd_lane_q;
  logic [8:0]  wr_drain_left_q, rd_beats_left_q;

  function automatic logic [2:0] axsize_of(input logic [3:0] bytes);
    case (bytes)
      4'd1: axsize_of = 3'd0;
      4'd2: axsize_of = 3'd1;
      4'd4: axsize_of = 3'd2;
      4'd8: axsize_of = 3'd3;
      default: axsize_of = 3'd0;
    endcase
  endfunction

  function automatic logic [3:0] bytes_of(input logic [2:0] axsize);
    case (axsize)
      3'd0: bytes_of = 4'd1;
      3'd1: bytes_of = 4'd2;
      3'd2: bytes_of = 4'd4;
      3'd3: bytes_of = 4'd8;
      default: bytes_of = 4'd0;
    endcase
  endfunction

  function automatic logic [7:0] mask_of(input logic [3:0] bytes);
    case (bytes)
      4'd1: mask_of = 8'h01;
      4'd2: mask_of = 8'h03;
      4'd4: mask_of = 8'h0f;
      4'd8: mask_of = 8'hff;
      default: mask_of = 8'h00;
    endcase
  endfunction

  function automatic logic [63:0] data_mask_of(input logic [3:0] bytes);
    if (bytes >= 4'd8) data_mask_of = 64'hffff_ffff_ffff_ffff;
    else               data_mask_of = (64'd1 << (8 * bytes)) - 64'd1;
  endfunction

  function automatic logic [7:0] lane_mask_of(input logic [3:0] bytes,
                                               input logic [2:0] lane);
    logic [7:0] m;
    m = mask_of(bytes);
    lane_mask_of = m << lane;
  endfunction

  function automatic logic [1:0] norm_resp(input logic [1:0] r);
    if (r == 2'b00 || r == 2'b10 || r == 2'b11) norm_resp = r;
    else norm_resp = RESP_SLVERR;
  endfunction

  assign awready = aresetn && !fault && !wr_active_q && !aw_buf_valid_q;
  assign wready  = aresetn && !fault &&
                   ((state == S_WR_DRAIN) ? 1'b1 : (!wr_active_q && !w_buf_valid_q));
  assign arready = aresetn && !fault && !rd_active_q && !ar_buf_valid_q;
  assign be_rsp_ready = aresetn &&
                        (state == S_WR_RSP || state == S_RD_RSP || state == S_FAULT);

  initial begin
    if (!(ADDR_WIDTH == 32 || ADDR_WIDTH == 64))
      $fatal(1, "qemu_axi_slave: unsupported ADDR_WIDTH=%0d", ADDR_WIDTH);
    if (DATA_WIDTH != 64)
      $fatal(1, "qemu_axi_slave: unsupported DATA_WIDTH=%0d (only 64)", DATA_WIDTH);
    if (ID_WIDTH < 1 || ID_WIDTH > 8)
      $fatal(1, "qemu_axi_slave: unsupported ID_WIDTH=%0d", ID_WIDTH);
  end

  always_ff @(posedge aclk or negedge aresetn) begin
    logic [63:0] addr64;
    logic [3:0]  bytes;
    logic [7:0]  legal_mask;
    logic [1:0]  err;
    logic        is_burst;
    logic        beat_last;
    if (!aresetn) begin
      state <= S_IDLE;
      aw_buf_valid_q <= 1'b0; w_buf_valid_q <= 1'b0; ar_buf_valid_q <= 1'b0;
      aw_buf_id_q <= '0; aw_buf_addr_q <= '0; aw_buf_len_q <= 8'd0;
      aw_buf_size_q <= 3'd0; aw_buf_burst_q <= 2'b01; aw_buf_prot_q <= 3'd0;
      aw_buf_master_id_q <= 32'd0; aw_buf_attr_q <= 32'd0;
      ar_buf_id_q <= '0; ar_buf_addr_q <= '0; ar_buf_len_q <= 8'd0;
      ar_buf_size_q <= 3'd0; ar_buf_burst_q <= 2'b01; ar_buf_prot_q <= 3'd0;
      ar_buf_master_id_q <= 32'd0; ar_buf_attr_q <= 32'd0;
      w_buf_data_q <= 64'd0; w_buf_strb_q <= 8'd0; w_buf_last_q <= 1'b0;
      wr_active_q <= 1'b0; rd_active_q <= 1'b0; prefer_read_q <= 1'b0;
      wr_id_q <= '0; rd_id_q <= '0; wr_addr_q <= 64'd0; rd_addr_q <= 64'd0;
      wr_bytes_q <= 4'd0; rd_bytes_q <= 4'd0; wr_lane_q <= 3'd0; rd_lane_q <= 3'd0;
      wr_drain_left_q <= 9'd0; rd_beats_left_q <= 9'd0;
      bid <= '0; bresp <= RESP_OKAY; bvalid <= 1'b0;
      rid <= '0; rdata <= 64'd0; rresp <= RESP_OKAY; rlast <= 1'b0; rvalid <= 1'b0;
      be_req_valid <= 1'b0; be_req_write <= 1'b0; be_req_addr <= 64'd0;
      be_req_size <= 4'd0; be_req_wdata <= 64'd0; be_req_wstrb <= 8'd0;
      fault <= 1'b0;
      write_done_count <= 32'd0; read_done_count <= 32'd0;
      backend_req_count <= 32'd0; protocol_error_count <= 32'd0;
    end else begin
      /* Independent channel input capture. */
      if (awvalid && awready) begin
        aw_buf_valid_q <= 1'b1;
        aw_buf_id_q <= awid;
        aw_buf_addr_q <= awaddr;
        aw_buf_len_q <= awlen;
        aw_buf_size_q <= awsize;
        aw_buf_burst_q <= awburst;
        aw_buf_prot_q <= awprot;
        aw_buf_master_id_q <= awmaster_id;
        aw_buf_attr_q <= awattr;
      end
      if (wvalid && wready && (state != S_WR_DRAIN)) begin
        w_buf_valid_q <= 1'b1;
        w_buf_data_q <= wdata;
        w_buf_strb_q <= wstrb;
        w_buf_last_q <= wlast;
      end
      if (arvalid && arready) begin
        ar_buf_valid_q <= 1'b1;
        ar_buf_id_q <= arid;
        ar_buf_addr_q <= araddr;
        ar_buf_len_q <= arlen;
        ar_buf_size_q <= arsize;
        ar_buf_burst_q <= arburst;
        ar_buf_prot_q <= arprot;
        ar_buf_master_id_q <= armaster_id;
        ar_buf_attr_q <= arattr;
      end

      case (state)
        S_IDLE: begin
          be_req_valid <= 1'b0;
          if (!wr_active_q && !rd_active_q) begin
            /* Arbitrate pending writes (AW+W buffered) and reads (AR buffered). */
            if (aw_buf_valid_q && w_buf_valid_q &&
                (!ar_buf_valid_q || !prefer_read_q)) begin
              wr_active_q <= 1'b1;
              aw_buf_valid_q <= 1'b0;
              w_buf_valid_q <= 1'b0;
              prefer_read_q <= 1'b1;
              wr_id_q <= aw_buf_id_q;
              wr_addr_q <= 64'(aw_buf_addr_q);
              is_burst = (aw_buf_len_q != 8'd0);
              err = 2'b00;
              bytes = bytes_of(aw_buf_size_q);
              addr64 = 64'(aw_buf_addr_q);
              if (bytes == 4'd0) begin
                err = RESP_DECERR; /* illegal AxSIZE */
              end else begin
                if (addr64[11:0] + {9'd0, bytes} > 13'd4096) err = RESP_SLVERR;
                if ((addr64 & (64'(bytes) - 64'd1)) != 64'd0) err = RESP_DECERR;
                if (addr64 > (64'hffff_ffff_ffff_ffff - {60'd0, bytes} + 64'd1))
                  err = RESP_DECERR;
                /* Single-beat legal AxBURST: FIXED(00) or INCR(01).
                 * WRAP(10) with AxLEN=0 and reserved(11) are illegal. */
                if (!(aw_buf_burst_q == 2'b00 || aw_buf_burst_q == 2'b01))
                  err = RESP_SLVERR;
              end
              if (is_burst) begin
                /* Unsupported write burst: never execute side effects; absorb
                 * W beats and return exactly one B SLVERR. */
                if (w_buf_last_q) begin
                  /* WLAST on first beat of a multi-beat burst. */
                  protocol_error_count <= protocol_error_count + 32'd1;
                  bid <= aw_buf_id_q;
                  bresp <= RESP_SLVERR;
                  bvalid <= 1'b1;
                  state <= S_B;
                end else begin
                  wr_bytes_q <= bytes;
                  wr_drain_left_q <= {1'b0, aw_buf_len_q};
                  state <= S_WR_DRAIN;
                end
              end else begin
                if (!w_buf_last_q) begin
                  if (err == 2'b00) err = RESP_SLVERR;
                  protocol_error_count <= protocol_error_count + 32'd1;
                end
                if (bytes != 4'd0) begin
                  legal_mask = lane_mask_of(bytes, addr64[2:0]);
                  if ((w_buf_strb_q != 8'd0) && (w_buf_strb_q != legal_mask))
                    if (err == 2'b00) err = RESP_SLVERR;
                end
                if (err != 2'b00) begin
                  bid <= aw_buf_id_q;
                  bresp <= err;
                  bvalid <= 1'b1;
                  state <= S_B;
                end else if (w_buf_strb_q == 8'd0) begin
                  /* Legal zero WSTRB: no side effect, complete OKAY without
                   * publishing any backend request. */
                  bid <= aw_buf_id_q;
                  bresp <= RESP_OKAY;
                  bvalid <= 1'b1;
                  state <= S_B;
                end else begin
                  be_req_valid <= 1'b1;
                  be_req_write <= 1'b1;
                  be_req_addr <= addr64;
                  be_req_size <= bytes;
                  be_req_wdata <= (w_buf_data_q >> (8 * addr64[2:0])) & data_mask_of(bytes);
                  be_req_wstrb <= mask_of(bytes); /* right-justified full width */
                  wr_bytes_q <= bytes;
                  wr_lane_q <= addr64[2:0];
                  state <= S_WR_SUBMIT;
                end
              end
            end else if (ar_buf_valid_q) begin
              rd_active_q <= 1'b1;
              ar_buf_valid_q <= 1'b0;
              prefer_read_q <= 1'b0;
              rd_id_q <= ar_buf_id_q;
              rd_addr_q <= 64'(ar_buf_addr_q);
              is_burst = (ar_buf_len_q != 8'd0);
              bytes = bytes_of(ar_buf_size_q);
              addr64 = 64'(ar_buf_addr_q);
              if (is_burst) begin
                /* Unsupported read burst: return AxLEN+1 SLVERR beats with
                 * RLAST on the final beat; never publish a backend request. */
                rd_beats_left_q <= {1'b0, ar_buf_len_q} + 9'd1;
                rid <= ar_buf_id_q;
                rdata <= 64'd0;
                rresp <= RESP_SLVERR;
                rlast <= 1'b0;
                rvalid <= 1'b1;
                state <= S_R_BURST;
              end else begin
                err = 2'b00;
                if (bytes == 4'd0) begin
                  err = RESP_DECERR;
                end else begin
                  if (addr64[11:0] + {9'd0, bytes} > 13'd4096) err = RESP_SLVERR;
                  if ((addr64 & (64'(bytes) - 64'd1)) != 64'd0) err = RESP_DECERR;
                  if (addr64 > (64'hffff_ffff_ffff_ffff - {60'd0, bytes} + 64'd1))
                    err = RESP_DECERR;
                  /* Single-beat legal AxBURST: FIXED(00) or INCR(01).
                   * WRAP(10) with AxLEN=0 and reserved(11) are illegal. */
                  if (!(ar_buf_burst_q == 2'b00 || ar_buf_burst_q == 2'b01))
                    err = RESP_SLVERR;
                end
                if (err != 2'b00) begin
                  rid <= ar_buf_id_q;
                  rdata <= 64'd0;
                  rresp <= err;
                  rlast <= 1'b1;
                  rvalid <= 1'b1;
                  state <= S_R;
                end else begin
                  be_req_valid <= 1'b1;
                  be_req_write <= 1'b0;
                  be_req_addr <= addr64;
                  be_req_size <= bytes;
                  be_req_wdata <= 64'd0;
                  be_req_wstrb <= 8'd0;
                  rd_bytes_q <= bytes;
                  rd_lane_q <= addr64[2:0];
                  state <= S_RD_SUBMIT;
                end
              end
            end
          end
        end

        S_WR_SUBMIT: begin
          if (be_req_valid && be_req_ready) begin
            be_req_valid <= 1'b0;
            backend_req_count <= backend_req_count + 32'd1;
            state <= S_WR_RSP;
          end
        end

        S_WR_RSP: begin
          if (be_rsp_valid && be_rsp_ready) begin
            if (be_rsp_fault) begin
              fault <= 1'b1;
              wr_active_q <= 1'b0;
              rd_active_q <= 1'b0;
              bvalid <= 1'b0;
              rvalid <= 1'b0;
              state <= S_FAULT;
            end else begin
              bid <= wr_id_q;
              bresp <= norm_resp(be_rsp_resp);
              bvalid <= 1'b1;
              state <= S_B;
            end
          end
        end

        S_B: begin
          if (bvalid && bready) begin
            bvalid <= 1'b0;
            wr_active_q <= 1'b0;
            write_done_count <= write_done_count + 32'd1;
            state <= S_IDLE;
          end
        end

        S_RD_SUBMIT: begin
          if (be_req_valid && be_req_ready) begin
            be_req_valid <= 1'b0;
            backend_req_count <= backend_req_count + 32'd1;
            state <= S_RD_RSP;
          end
        end

        S_RD_RSP: begin
          if (be_rsp_valid && be_rsp_ready) begin
            if (be_rsp_fault) begin
              fault <= 1'b1;
              wr_active_q <= 1'b0;
              rd_active_q <= 1'b0;
              bvalid <= 1'b0;
              rvalid <= 1'b0;
              state <= S_FAULT;
            end else begin
              rid <= rd_id_q;
              rdata <= ((be_rsp_rdata & data_mask_of(rd_bytes_q)) << (8 * rd_lane_q));
              rresp <= norm_resp(be_rsp_resp);
              rlast <= 1'b1;
              rvalid <= 1'b1;
              state <= S_R;
            end
          end
        end

        S_R: begin
          if (rvalid && rready) begin
            rvalid <= 1'b0;
            rd_active_q <= 1'b0;
            read_done_count <= read_done_count + 32'd1;
            state <= S_IDLE;
          end
        end

        S_R_BURST: begin
          if (rvalid && rready) begin
            if (rd_beats_left_q <= 9'd1) begin
              rvalid <= 1'b0;
              rlast <= 1'b0;
              rd_active_q <= 1'b0;
              read_done_count <= read_done_count + 32'd1;
              state <= S_IDLE;
            end else begin
              rd_beats_left_q <= rd_beats_left_q - 9'd1;
              rlast <= (rd_beats_left_q == 9'd2);
              /* rvalid/rdata/rresp/rid stay asserted for next beat; stable
               * while rready is low. */
            end
          end
        end

        S_WR_DRAIN: begin
          if (wvalid && wready) begin
            beat_last = (wr_drain_left_q <= 9'd1);
            if (beat_last || wlast) begin
              if (!(beat_last && wlast))
                protocol_error_count <= protocol_error_count + 32'd1;
              bid <= wr_id_q;
              bresp <= RESP_SLVERR;
              bvalid <= 1'b1;
              state <= S_B;
            end else begin
              wr_drain_left_q <= wr_drain_left_q - 9'd1;
            end
          end
        end

        S_FAULT: begin
          /* Sticky until reset; no new requests accepted. */
          bvalid <= 1'b0;
          rvalid <= 1'b0;
          be_req_valid <= 1'b0;
        end

        default: state <= S_IDLE;
      endcase
    end
  end
endmodule
