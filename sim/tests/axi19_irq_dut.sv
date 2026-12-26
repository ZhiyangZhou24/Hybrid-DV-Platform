/*
 * axi19_irq_dut.sv - small forward-AXI test DUT for AXI-19 real QEMU IRQ test.
 * Registers (proxy-offset byte addresses, 32-bit writes/reads):
 *   0x00 IRQ_SET   W1S: set selected IRQ output lines high
 *   0x04 IRQ_CLR   W1C: clear selected IRQ output lines
 *   0x08 IRQ_PULSE W1S: generate a bounded (~8 cycle) high pulse on lines
 *   0x0C IRQ_STATUS R: current line levels
 * All other accesses return SLVERR.  Uses single-outstanding simple AXI4 slave.
 */
module axi19_irq_dut #(
  parameter int ID_WIDTH = 4,
  parameter int IRQ_LINES = 1
) (
  input  logic aclk,
  input  logic aresetn,
  input  logic [ID_WIDTH-1:0] awid,
  input  logic [31:0] awaddr,
  input  logic [7:0] awlen,
  input  logic [2:0] awsize,
  input  logic [1:0] awburst,
  input  logic [2:0] awprot,
  input  logic [31:0] awmaster_id,
  input  logic [31:0] awattr,
  input  logic awvalid,
  output logic awready,
  input  logic [63:0] wdata,
  input  logic [7:0] wstrb,
  input  logic wlast,
  input  logic wvalid,
  output logic wready,
  output logic [ID_WIDTH-1:0] bid,
  output logic [1:0] bresp,
  output logic bvalid,
  input  logic bready,
  input  logic [ID_WIDTH-1:0] arid,
  input  logic [31:0] araddr,
  input  logic [7:0] arlen,
  input  logic [2:0] arsize,
  input  logic [1:0] arburst,
  input  logic [2:0] arprot,
  input  logic [31:0] armaster_id,
  input  logic [31:0] arattr,
  input  logic arvalid,
  output logic arready,
  output logic [ID_WIDTH-1:0] rid,
  output logic [63:0] rdata,
  output logic [1:0] rresp,
  output logic rlast,
  output logic rvalid,
  input  logic rready,
  output logic [IRQ_LINES-1:0] irq_lines
);
  localparam logic [1:0] RESP_OKAY   = 2'b00;
  localparam logic [1:0] RESP_SLVERR = 2'b10;

  logic aw_have, w_have, bvalid_q, rvalid_q;
  logic [ID_WIDTH-1:0] aw_id_q, ar_id_q;
  logic [31:0] aw_addr_q, ar_addr_q;
  logic [63:0] w_data_q;
  logic [7:0] w_strb_q;
  logic [31:0] wr_payload;
  logic [63:0] rdata_q;
  logic [1:0] rresp_q;
  logic [IRQ_LINES-1:0] line_q, pulse_q;
  logic [3:0] pulse_cnt_q;

  assign awready = aresetn && !aw_have && !bvalid_q;
  assign wready  = aresetn && !w_have && !bvalid_q;
  assign arready = aresetn && !rvalid_q;
  assign bvalid  = bvalid_q;
  assign bid     = aw_id_q;
  assign bresp   = RESP_OKAY;
  assign rvalid  = rvalid_q;
  assign rid     = ar_id_q;
  assign rdata   = rdata_q;
  assign rresp   = rresp_q;
  assign rlast   = 1'b1;
  assign irq_lines = line_q;

  always @(posedge aclk or negedge aresetn) begin
    if (!aresetn) begin
      aw_have <= 1'b0; w_have <= 1'b0; bvalid_q <= 1'b0; rvalid_q <= 1'b0;
      aw_id_q <= '0; aw_addr_q <= '0; w_data_q <= '0; w_strb_q <= '0;
      ar_id_q <= '0; ar_addr_q <= '0; rdata_q <= '0; rresp_q <= RESP_OKAY;
      line_q <= '0; pulse_q <= '0; pulse_cnt_q <= 4'd0;
    end else begin
      if (bvalid_q && bready) bvalid_q <= 1'b0;
      if (rvalid_q && rready) rvalid_q <= 1'b0;
      if (pulse_cnt_q != 4'd0) begin
        pulse_cnt_q <= pulse_cnt_q - 4'd1;
        if (pulse_cnt_q == 4'd1) line_q <= line_q & ~pulse_q;
      end
      if (awvalid && awready) begin
        aw_have <= 1'b1; aw_id_q <= awid; aw_addr_q <= awaddr;
      end
      if (wvalid && wready) begin
        w_have <= 1'b1; w_data_q <= wdata; w_strb_q <= wstrb;
      end
      if (arvalid && arready) begin
        ar_id_q <= arid; ar_addr_q <= araddr;
        case (araddr)
          32'h0c: begin
            rdata_q <= ({{(64-IRQ_LINES){1'b0}}, line_q} << (8 * araddr[2:0]));
            rresp_q <= RESP_OKAY;
          end
          default: begin rdata_q <= 64'd0; rresp_q <= RESP_SLVERR; end
        endcase
        rvalid_q <= 1'b1;
      end
      if (aw_have && w_have && !bvalid_q) begin
        aw_have <= 1'b0; w_have <= 1'b0;
        wr_payload = w_data_q >> (8 * aw_addr_q[2:0]);
        case (aw_addr_q)
          32'h00: line_q <= line_q | wr_payload[IRQ_LINES-1:0];
          32'h04: line_q <= line_q & ~wr_payload[IRQ_LINES-1:0];
          32'h08: begin
            line_q <= line_q | wr_payload[IRQ_LINES-1:0];
            pulse_q <= wr_payload[IRQ_LINES-1:0];
            pulse_cnt_q <= 4'd8;
          end
          default: ;
        endcase
        bvalid_q <= 1'b1;
      end
    end
  end
endmodule
