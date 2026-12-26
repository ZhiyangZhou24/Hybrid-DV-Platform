/*
 * axi_direct_ram_backend.sv - AXI-15 explicit DIRECT_RAM_BACKEND.
 *
 * Only an explicitly authorized, mapped shared guest RAM range can take this
 * path.  MMIO addresses (including PL011 whitelist), proxy windows, unmapped
 * addresses, wrong CPU/DMA owner and disabled backend are rejected locally
 * with DECERR; MMIO always stays on axi_qemu_backend transaction path.
 *
 * H02 ownership/barrier/cancel/reuse contract implemented here:
 *   - owner_valid + owner(CPU=1/DMA=2) + req_owner: request must match the
 *     active owner, otherwise DECERR/no side effect;
 *   - barrier_req/barrier_ack: barrier is acknowledged only when no pending
 *     response exists; while held, new requests are blocked;
 *   - drain_req/drain_done: block new requests until idle; cancel_req drops a
 *     pending response (already-committed writes remain committed) and
 *     counts cancel_drain_count; after drain_done deassert/owner switch the
 *     range is reusable;
 *   - all accesses use DPI byte accessors on the explicitly mapped RAM.
 */
`include "ram_dpi.svh"
`include "hdvsoc_address_map.svh"

module axi_direct_ram_backend #(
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

  /* Explicit authorization and H02 ownership/barrier/cancel contract. */
  input  logic enable,
  input  logic owner_valid,
  input  logic [1:0] owner,       /* 0 free, 1 CPU, 2 DMA */
  input  logic [1:0] req_owner,
  input  logic barrier_req,
  output logic barrier_ack,
  input  logic drain_req,
  input  logic cancel_req,
  output logic drain_done,

  output logic [31:0] direct_read_count,
  output logic [31:0] direct_write_count,
  output logic [31:0] denied_count,
  output logic [31:0] cancel_drain_count
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;

  typedef enum logic {B_IDLE, B_RESP} bstate_t;
  bstate_t state;

  function automatic logic [7:0] full_mask(input logic [3:0] bytes);
    case (bytes)
      4'd1: full_mask = 8'h01;
      4'd2: full_mask = 8'h03;
      4'd4: full_mask = 8'h0f;
      4'd8: full_mask = 8'hff;
      default: full_mask = 8'h00;
    endcase
  endfunction

  function automatic logic direct_policy_ok(input logic [63:0] addr,
                                            input logic [3:0] size);
    logic [63:0] base;
    logic [63:0] off;
    base = dpi_bridge_ram_base();
    if (addr < base)
      direct_policy_ok = 1'b0;
    else if (addr > (64'hffff_ffff_ffff_ffff - {60'd0, size} + 64'd1))
      direct_policy_ok = 1'b0;
    else begin
      off = addr - base;
      direct_policy_ok = hdvsoc_reverse_async_policy_allowed(addr, size) &&
                         (dpi_bridge_ram_valid(off, size) != 0);
    end
  endfunction

  assign barrier_ack = aresetn && barrier_req && (state == B_IDLE) && !rsp_valid;
  assign drain_done  = aresetn && (state == B_IDLE) && !rsp_valid;
  assign req_ready   = aresetn && (state == B_IDLE) && !rsp_valid &&
                       !barrier_req && !drain_req && !cancel_req;

  always_ff @(posedge aclk or negedge aresetn) begin
    int rc;
    int bv;
    logic [63:0] off;
    logic [63:0] rdata_tmp;
    logic policy_ok;
    logic shape_ok;
    logic auth_ok;
    logic write_bad;
    logic read_bad;
    if (!aresetn) begin
      state <= B_IDLE;
      rsp_valid <= 1'b0;
      rsp_rdata <= 64'd0;
      rsp_resp <= RESP_OKAY;
      rsp_fault <= 1'b0;
      direct_read_count <= 32'd0;
      direct_write_count <= 32'd0;
      denied_count <= 32'd0;
      cancel_drain_count <= 32'd0;
    end else begin
      /* Cancel drops a pending response without pretending the access did
       * not happen; caller must perform H02 drain before ownership reuse. */
      if (cancel_req) begin
        if (rsp_valid || state != B_IDLE) begin
          rsp_valid <= 1'b0;
          state <= B_IDLE;
          cancel_drain_count <= cancel_drain_count + 32'd1;
          rsp_rdata <= 64'd0;
          rsp_resp <= RESP_OKAY;
          rsp_fault <= 1'b0;
        end
      end else if (state == B_RESP && rsp_valid && rsp_ready) begin
        rsp_valid <= 1'b0;
        state <= B_IDLE;
        rsp_rdata <= 64'd0;
        rsp_resp <= RESP_OKAY;
        rsp_fault <= 1'b0;
      end

      if (!cancel_req && req_valid && req_ready) begin
        auth_ok = enable && owner_valid && (owner == 2'd1 || owner == 2'd2) &&
                  (req_owner == owner);
        shape_ok = ((req_size == 4'd1) || (req_size == 4'd2) ||
                    (req_size == 4'd4) || (req_size == 4'd8)) &&
                   ((req_addr & (64'(req_size) - 64'd1)) == 64'd0) &&
                   (req_addr <= (64'hffff_ffff_ffff_ffff -
                                 {60'd0, req_size} + 64'd1));
        if (req_write && (req_wstrb != 8'd0) &&
            (req_wstrb != full_mask(req_size)))
          shape_ok = 1'b0;
        policy_ok = auth_ok && shape_ok &&
                    direct_policy_ok(req_addr, req_size);
        rsp_valid <= 1'b1;
        rsp_fault <= 1'b0;
        state <= B_RESP;
        if (!auth_ok) begin
          rsp_rdata <= 64'd0;
          rsp_resp <= RESP_DECERR;
          denied_count <= denied_count + 32'd1;
        end else if (!shape_ok) begin
          rsp_rdata <= 64'd0;
          rsp_resp <= RESP_SLVERR;
          denied_count <= denied_count + 32'd1;
        end else if (!policy_ok) begin
          rsp_rdata <= 64'd0;
          rsp_resp <= RESP_DECERR;
          denied_count <= denied_count + 32'd1;
        end else if (req_write) begin
          off = req_addr - dpi_bridge_ram_base();
          rsp_rdata <= 64'd0;
          if (req_wstrb != 8'd0) begin
            /* Preflight the whole access before writing any byte (INC-05). */
            if (dpi_bridge_ram_valid(off, req_size) == 0) begin
              rsp_resp <= RESP_DECERR;
              rsp_fault <= 1'b1;
              denied_count <= denied_count + 32'd1;
            end else begin
              write_bad = 1'b0;
              for (int i = 0; i < 8; i++) begin
                if (i < int'(req_size)) begin
                  rc = dpi_bridge_ram_write_byte(off + 64'(i),
                                                 int'((req_wdata >> (8*i)) & 64'hff));
                  if (rc != 0) write_bad = 1'b1;
                end
              end
              if (write_bad) begin
                rsp_resp <= RESP_DECERR;
                rsp_fault <= 1'b1;
                denied_count <= denied_count + 32'd1;
              end else begin
                rsp_resp <= RESP_OKAY;
                direct_write_count <= direct_write_count + 32'd1;
              end
            end
          end else begin
            rsp_resp <= RESP_OKAY;
          end
        end else begin
          off = req_addr - dpi_bridge_ram_base();
          rdata_tmp = 64'd0;
          read_bad = 1'b0;
          if (dpi_bridge_ram_valid(off, req_size) == 0) begin
            read_bad = 1'b1;
          end else begin
            for (int i = 0; i < 8; i++) begin
              if (i < int'(req_size)) begin
                bv = dpi_bridge_ram_read_byte(off + 64'(i));
                if (bv < 0) begin
                  read_bad = 1'b1;
                end else begin
                  rdata_tmp[8*i +: 8] = 8'(bv);
                end
              end
            end
          end
          if (read_bad) begin
            rsp_rdata <= 64'd0;
            rsp_resp <= RESP_DECERR;
            rsp_fault <= 1'b1;
            denied_count <= denied_count + 32'd1;
          end else begin
            rsp_rdata <= rdata_tmp;
            rsp_resp <= RESP_OKAY;
            direct_read_count <= direct_read_count + 32'd1;
          end
        end
      end
    end
  end
endmodule
