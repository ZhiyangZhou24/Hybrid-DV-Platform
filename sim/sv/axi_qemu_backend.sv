/*
 * axi_qemu_backend.sv - Sprint 2 AXI-07/08 QEMU_TRANSACTION_BACKEND.
 *
 * Maps the qemu_axi_slave backend transport onto the Sprint 1 non-blocking
 * reverse DPI API only (try_submit / poll_response / abort / status +
 * set_mmio).  No blocking dpi_bridge_reverse() call is used.  Address
 * permission is checked locally with the generated policy header and is
 * independently enforced by QEMU axi-proxy (axi-proxy.reverse-mmio property
 * and UARTIBRD whitelist).  Transport/session faults are reported separately
 * from normal AXI error responses via rsp_fault.
 */
`include "cosim_dpi.svh"
`include "hdvsoc_address_map.svh"

module axi_qemu_backend #(
  parameter int DEV_ID = 0
) (
  input  logic aclk,
  input  logic aresetn,
  input  logic req_valid,
  output logic req_ready,
  input  logic req_write,
  input  logic [63:0] req_addr,
  input  logic [3:0] req_size,
  input  logic [63:0] req_wdata,
  input  logic [7:0] req_wstrb,
  output logic rsp_valid,
  input  logic rsp_ready,
  output logic [63:0] rsp_rdata,
  output logic [1:0] rsp_resp,
  output logic rsp_fault,
  input  logic mmio_enable,        /* explicit opt-in; default off */
  input  logic [31:0] timeout_cycles /* 0 = no SV-side timeout */
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;
  localparam int DPI_REVERSE_OK = 0;
  localparam int DPI_REVERSE_BUSY = 1;
  localparam int DPI_REVERSE_ERR_FAULT = -1;
  localparam int DPI_REVERSE_ERR_ARG = -2;
  localparam int AXI_RESP_DECERR = 3;

  typedef enum logic [1:0] { B_IDLE, B_WAIT, B_RESP } bstate_t;
  bstate_t state;
  longint unsigned pending_seq;
  logic pending_seq_valid;
  logic [31:0] poll_count;
  logic [1:0] pending_resp;
  logic [63:0] pending_rdata;
  logic pending_fault;

  function automatic logic [7:0] full_mask(input logic [3:0] bytes);
    case (bytes)
      4'd1: full_mask = 8'h01;
      4'd2: full_mask = 8'h03;
      4'd4: full_mask = 8'h0f;
      4'd8: full_mask = 8'hff;
      default: full_mask = 8'h00;
    endcase
  endfunction

  assign req_ready = aresetn && (state == B_IDLE) && !rsp_valid;

  always_ff @(posedge aclk or negedge aresetn) begin
    int rc, prc;
    longint unsigned seq;
    longint unsigned rdata;
    int resp;
    logic [31:0] st;
    if (!aresetn) begin
      /* If reset occurs with a submitted async reverse request, abort it so
       * a late response cannot be mistaken for a post-reset transaction. */
      if (pending_seq_valid)
        rc = dpi_bridge_reverse_abort(pending_seq);
      state <= B_IDLE;
      pending_seq <= 0;
      pending_seq_valid <= 1'b0;
      poll_count <= 32'd0;
      pending_resp <= RESP_OKAY;
      pending_rdata <= 64'd0;
      pending_fault <= 1'b0;
      rsp_valid <= 1'b0;
      rsp_rdata <= 64'd0;
      rsp_resp <= RESP_OKAY;
      rsp_fault <= 1'b0;
    end else begin
      if (rsp_valid && rsp_ready) begin
        rsp_valid <= 1'b0;
        rsp_fault <= 1'b0;
        rsp_rdata <= 64'd0;
        rsp_resp <= RESP_OKAY;
      end
      case (state)
        B_IDLE: begin
          pending_seq_valid <= 1'b0;
          if (req_valid && req_ready) begin
            rc = DPI_REVERSE_OK;
            if (!((req_size == 4'd1) || (req_size == 4'd2) ||
                  (req_size == 4'd4) || (req_size == 4'd8)) ||
                ((req_addr & (64'(req_size) - 64'd1)) != 64'd0) ||
                (req_addr > (64'hffff_ffff_ffff_ffff - {60'd0, req_size} + 64'd1)) ||
                (req_write && (req_wstrb != full_mask(req_size)))) begin
              rsp_valid <= 1'b1;
              rsp_rdata <= 64'd0;
              rsp_resp  <= RESP_SLVERR;
              rsp_fault <= 1'b0;
              state <= B_RESP;
            end else if (!(
                hdvsoc_reverse_async_policy_allowed(req_addr, req_size) ||
                (mmio_enable && hdvsoc_reverse_mmio_policy_allowed(
                    req_addr, req_size, req_write, 1'b1)))) begin
              /* Unmapped/unauthorized/proxy reentry/MMIO disabled -> DECERR,
               * no reverse request published. */
              rsp_valid <= 1'b1;
              rsp_rdata <= 64'd0;
              rsp_resp  <= RESP_DECERR;
              rsp_fault <= 1'b0;
              state <= B_RESP;
            end else begin
              rc = dpi_bridge_reverse_set_mmio(mmio_enable ? 1 : 0);
              if (rc != DPI_REVERSE_OK) begin
                rsp_valid <= 1'b1;
                rsp_rdata <= 64'd0;
                rsp_resp  <= RESP_SLVERR;
                rsp_fault <= 1'b1;
                state <= B_RESP;
              end else begin
                rc = dpi_bridge_reverse_try_submit(req_addr, int'(req_size),
                                                   req_write ? 1 : 0,
                                                   req_wdata, seq);
                if (rc == DPI_REVERSE_OK && seq != 0) begin
                  pending_seq <= seq;
                  pending_seq_valid <= 1'b1;
                  poll_count <= 32'd0;
                  state <= B_WAIT;
                end else if (rc == AXI_RESP_DECERR) begin
                  rsp_valid <= 1'b1;
                  rsp_rdata <= 64'd0;
                  rsp_resp  <= RESP_DECERR;
                  rsp_fault <= 1'b0;
                  state <= B_RESP;
                end else if (rc == DPI_REVERSE_BUSY) begin
                  /* Never retry or duplicate; surface busy as SLVERR and keep
                   * the session healthy. */
                  rsp_valid <= 1'b1;
                  rsp_rdata <= 64'd0;
                  rsp_resp  <= RESP_SLVERR;
                  rsp_fault <= 1'b0;
                  state <= B_RESP;
                end else begin
                  /* ERR_FAULT / ERR_ARG / malformed acceptance -> fault. */
                  rsp_valid <= 1'b1;
                  rsp_rdata <= 64'd0;
                  rsp_resp  <= RESP_SLVERR;
                  rsp_fault <= 1'b1;
                  state <= B_RESP;
                end
              end
            end
          end
        end

        B_WAIT: begin
          if (timeout_cycles != 32'd0 && poll_count >= timeout_cycles) begin
            rc = dpi_bridge_reverse_abort(pending_seq);
            pending_seq_valid <= 1'b0;
            rsp_valid <= 1'b1;
            rsp_rdata <= 64'd0;
            rsp_resp  <= RESP_SLVERR;
            rsp_fault <= 1'b1;
            state <= B_RESP;
            $display("AXI_QEMU_BACKEND timeout seq=%0d cycles=%0d abort_rc=%0d",
                     pending_seq, poll_count, rc);
          end else begin
            poll_count <= poll_count + 32'd1;
            prc = dpi_bridge_reverse_poll_response(pending_seq, rdata, resp);
            if (prc == 1) begin
              pending_seq_valid <= 1'b0;
              if (!(resp == 0 || resp == 2 || resp == 3)) begin
                rsp_valid <= 1'b1;
                rsp_rdata <= 64'd0;
                rsp_resp  <= RESP_SLVERR;
                rsp_fault <= 1'b1;
                state <= B_RESP;
              end else begin
                rsp_valid <= 1'b1;
                rsp_rdata <= rdata;
                rsp_resp  <= resp[1:0];
                rsp_fault <= 1'b0;
                state <= B_RESP;
              end
            end else if (prc < 0) begin
              pending_seq_valid <= 1'b0;
              st = dpi_bridge_reverse_status();
              rsp_valid <= 1'b1;
              rsp_rdata <= 64'd0;
              rsp_resp  <= RESP_SLVERR;
              rsp_fault <= 1'b1;
              state <= B_RESP;
              $display("AXI_QEMU_BACKEND fault seq=%0d poll_rc=%0d status=0x%08x",
                       pending_seq, prc, st);
            end
            /* prc == 0: keep waiting; SV clock/IRQ/forward traffic continue. */
          end
        end

        B_RESP: begin
          if (rsp_valid && rsp_ready) begin
            state <= B_IDLE;
          end
        end

        default: state <= B_IDLE;
      endcase
    end
  end
endmodule
