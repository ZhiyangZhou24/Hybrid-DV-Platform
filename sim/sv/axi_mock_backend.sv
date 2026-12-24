/*
 * axi_mock_backend.sv - Sprint 2 AXI-07 MOCK_BACKEND.
 * Pure-SV byte-addressed memory backend for protocol/random tests.
 * Implements the same flat request/response transport as axi_qemu_backend:
 *   - request handshake: req_valid && req_ready (one outstanding request)
 *   - response handshake: rsp_valid && rsp_ready; rsp_fault is separate from
 *     normal AXI bus responses (OKAY/SLVERR/DECERR)
 *   - req_wdata/req_wstrb are right-justified (low req_size bytes)
 */
module axi_mock_backend #(
  parameter int MEM_BYTES = 65536,
  parameter logic [63:0] BASE_ADDR = 64'h0000_0000_4000_0000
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
  /* Test controls */
  input  logic force_fault,
  input  logic force_slverr,
  input  logic [7:0] resp_delay
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;
  localparam logic [1:0] RESP_DECERR = 2'b11;

  byte unsigned mem [0:MEM_BYTES-1];
  logic busy_q;
  logic [7:0] delay_left;
  logic [1:0] pending_resp;
  logic [63:0] pending_rdata;
  logic pending_fault;

  assign req_ready = aresetn && !busy_q && !rsp_valid;

  initial begin
    for (int i = 0; i < MEM_BYTES; i++) mem[i] = 8'd0;
  end

  always_ff @(posedge aclk or negedge aresetn) begin
    longint unsigned off;
    logic [1:0] resp;
    logic [63:0] rdata;
    logic fault;
    logic [3:0] nbytes;
    if (!aresetn) begin
      busy_q       <= 1'b0;
      delay_left   <= 8'd0;
      pending_resp <= RESP_OKAY;
      pending_rdata <= 64'd0;
      pending_fault <= 1'b0;
      rsp_valid    <= 1'b0;
      rsp_rdata    <= 64'd0;
      rsp_resp     <= RESP_OKAY;
      rsp_fault    <= 1'b0;
    end else begin
      if (rsp_valid && rsp_ready) begin
        rsp_valid <= 1'b0;
        rsp_fault <= 1'b0;
      end

      if (!busy_q && !rsp_valid && req_valid && req_ready) begin
        resp = RESP_OKAY;
        rdata = 64'd0;
        fault = 1'b0;
        nbytes = req_size;
        off = (req_addr >= BASE_ADDR) ? (req_addr - BASE_ADDR) : 64'hffff_ffff_ffff_ffff;
        if (!((req_size == 4'd1) || (req_size == 4'd2) ||
              (req_size == 4'd4) || (req_size == 4'd8)) ||
            ((req_addr & (64'(req_size) - 64'd1)) != 64'd0) ||
            (req_addr > (64'hffff_ffff_ffff_ffff - {60'd0, req_size} + 64'd1)) ||
            (off > (MEM_BYTES - req_size))) begin
          resp = RESP_DECERR;
        end else if (req_write && (req_wstrb != ((8'd1 << req_size) - 8'd1))) begin
          resp = RESP_SLVERR;
        end else if (force_fault) begin
          fault = 1'b1;
          resp = RESP_SLVERR;
        end else if (force_slverr) begin
          resp = RESP_SLVERR;
        end else if (req_write) begin
          for (int i = 0; i < 8; i++)
            if (i < int'(req_size))
              mem[int'(off) + i] = req_wdata[8*i +: 8];
          resp = RESP_OKAY;
        end else begin
          for (int i = 0; i < 8; i++)
            if (i < int'(req_size))
              rdata[8*i +: 8] = mem[int'(off) + i];
          resp = RESP_OKAY;
        end
        pending_resp  <= resp;
        pending_rdata <= rdata;
        pending_fault <= fault;
        busy_q        <= 1'b1;
        if (resp_delay == 8'd0) begin
          rsp_valid     <= 1'b1;
          rsp_rdata     <= rdata;
          rsp_resp      <= resp;
          rsp_fault     <= fault;
          busy_q        <= 1'b0;
        end else begin
          delay_left <= resp_delay;
        end
      end else if (busy_q) begin
        if (delay_left <= 8'd1) begin
          rsp_valid     <= 1'b1;
          rsp_rdata     <= pending_rdata;
          rsp_resp      <= pending_resp;
          rsp_fault     <= pending_fault;
          busy_q        <= 1'b0;
          delay_left    <= 8'd0;
        end else begin
          delay_left <= delay_left - 8'd1;
        end
      end
    end
  end
endmodule
