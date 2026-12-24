/*
 * axi_bidir_dut.sv - test-only RTL DUT for AXI2-BIDIR-001.
 * Native AXI4 slave (forward CSR) + native AXI4 master (reverse descriptor
 * read). It accepts a forward START write, holds B, performs a real five-
 * channel AXI read of a guest-RAM descriptor through qemu_axi_slave, stores
 * result = desc[31:0]^desc[63:32], then completes the held forward B.
 */
module axi_bidir_dut #(
  parameter logic [63:0] DESC_ADDR = 64'h0000_0000_4000_0000,
  parameter int ID_WIDTH = 4
) (
  input  logic aclk,
  input  logic aresetn,
  // Forward AXI4 slave pins (from qemu_axi_master, 32-bit proxy offset)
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
  // Reverse AXI4 master pins (to qemu_axi_slave, 64-bit system physical)
  output logic [ID_WIDTH-1:0] rev_arid,
  output logic [63:0] rev_araddr,
  output logic [7:0] rev_arlen,
  output logic [2:0] rev_arsize,
  output logic [1:0] rev_arburst,
  output logic [2:0] rev_arprot,
  output logic [31:0] rev_armaster_id,
  output logic [31:0] rev_arattr,
  output logic rev_arvalid,
  input  logic rev_arready,
  input  logic [ID_WIDTH-1:0] rev_rid,
  input  logic [63:0] rev_rdata,
  input  logic [1:0] rev_rresp,
  input  logic rev_rlast,
  input  logic rev_rvalid,
  output logic rev_rready,
  output logic irq,
  output logic [31:0] result_value,
  output logic [31:0] reverse_read_count
);
  typedef enum logic [2:0] { D_IDLE, D_REV_AR, D_REV_R, D_FWD_B, D_FWD_R } dstate_t;
  dstate_t state;
  logic aw_v, w_v, ar_v;
  logic [ID_WIDTH-1:0] aw_id_q, ar_id_q, fwd_b_id_q;
  logic [31:0] aw_addr_q, ar_addr_q;
  logic [63:0] w_data_q;
  logic [7:0] w_strb_q;

  assign awready = aresetn && (state == D_IDLE) && !aw_v;
  assign wready  = aresetn && (state == D_IDLE) && !w_v;
  assign arready = aresetn && (state == D_IDLE) && !ar_v && !(aw_v && w_v);

  always_ff @(posedge aclk or negedge aresetn) begin
    logic [63:0] desc;
    if (!aresetn) begin
      state <= D_IDLE;
      aw_v <= 0; w_v <= 0; ar_v <= 0;
      aw_id_q <= '0; aw_addr_q <= 32'd0; w_data_q <= 64'd0; w_strb_q <= 8'd0;
      ar_id_q <= '0; ar_addr_q <= 32'd0; fwd_b_id_q <= '0;
      bid <= '0; bresp <= 2'b00; bvalid <= 1'b0;
      rid <= '0; rdata <= 64'd0; rresp <= 2'b00; rlast <= 1'b0; rvalid <= 1'b0;
      rev_arid <= '0; rev_araddr <= DESC_ADDR; rev_arlen <= 8'd0;
      rev_arsize <= 3'd3; rev_arburst <= 2'b01; rev_arprot <= 3'b011;
      rev_armaster_id <= 32'h5; rev_arattr <= 32'd0; rev_arvalid <= 1'b0;
      rev_rready <= 1'b0;
      irq <= 1'b0; result_value <= 32'd0; reverse_read_count <= 32'd0;
    end else begin
      // Channel captures (independent AW/W/AR).
      if (awvalid && awready) begin
        aw_v <= 1'b1; aw_id_q <= awid; aw_addr_q <= awaddr;
      end
      if (wvalid && wready) begin
        w_v <= 1'b1; w_data_q <= wdata; w_strb_q <= wstrb;
      end
      if (arvalid && arready) begin
        ar_v <= 1'b1; ar_id_q <= arid; ar_addr_q <= araddr;
      end

      case (state)
        D_IDLE: begin
          if (aw_v && w_v) begin
            aw_v <= 1'b0; w_v <= 1'b0;
            fwd_b_id_q <= aw_id_q;
            if (aw_addr_q == 32'h10 && w_data_q[0]) begin
              // Accept START but hold forward B until reverse read completes.
              rev_arid <= 4'h5;
              rev_araddr <= DESC_ADDR;
              rev_arlen <= 8'd0;
              rev_arsize <= 3'd3;
              rev_arburst <= 2'b01;
              rev_arprot <= 3'b011;
              rev_arvalid <= 1'b1;
              irq <= 1'b1;
              state <= D_REV_AR;
            end else begin
              bid <= aw_id_q; bresp <= 2'b10; bvalid <= 1'b1;
              state <= D_FWD_B;
            end
          end else if (ar_v) begin
            ar_v <= 1'b0;
            rid <= ar_id_q;
            rdata <= (64'(result_value) << (8 * ar_addr_q[2:0]));
            rresp <= 2'b00;
            rlast <= 1'b1;
            rvalid <= 1'b1;
            state <= D_FWD_R;
          end
        end

        D_REV_AR: begin
          if (rev_arvalid && rev_arready) begin
            rev_arvalid <= 1'b0;
            rev_rready <= 1'b1;
            state <= D_REV_R;
          end
        end

        D_REV_R: begin
          if (rev_rvalid && rev_rready) begin
            desc = rev_rdata;
            result_value <= desc[31:0] ^ desc[63:32];
            reverse_read_count <= reverse_read_count + 32'd1;
            rev_rready <= 1'b0;
            bid <= fwd_b_id_q;
            bresp <= (rev_rresp == 2'b00 && rev_rlast && rev_rid == 4'h5) ? 2'b00 : 2'b10;
            bvalid <= 1'b1;
            state <= D_FWD_B;
          end
        end

        D_FWD_B: begin
          if (bvalid && bready) begin
            bvalid <= 1'b0;
            irq <= 1'b0;
            state <= D_IDLE;
          end
        end

        D_FWD_R: begin
          if (rvalid && rready) begin
            rvalid <= 1'b0;
            rlast <= 1'b0;
            state <= D_IDLE;
          end
        end
        default: state <= D_IDLE;
      endcase
    end
  end
endmodule
