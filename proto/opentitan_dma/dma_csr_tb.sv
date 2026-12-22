module dma_csr_tb;
  import tlul_pkg::*;
  import dma_pkg::*;

  logic clk;
  logic rst_n;
  logic [31:0] rdata;
  logic        rerr;

  initial clk = 1'b0;
  always #5 clk = ~clk;

  tl_h2d_t tl_i_raw;
  tl_h2d_t tl_i_gen;
  tl_d2h_t tl_d_o;

  tlul_cmd_intg_gen #(.EnableDataIntgGen(1)) u_intg_gen (
    .tl_i(tl_i_raw),
    .tl_o(tl_i_gen)
  );

  wire intr_done, intr_chunk, intr_err;
  prim_alert_pkg::alert_rx_t [dma_reg_pkg::NumAlerts-1:0] alert_rx;
  prim_alert_pkg::alert_tx_t [dma_reg_pkg::NumAlerts-1:0] alert_tx;
  assign alert_rx[0] = prim_alert_pkg::ALERT_RX_DEFAULT;

  dma dut (
    .clk_i                 (clk),
    .rst_ni                (rst_n),
    .scanmode_i            (prim_mubi_pkg::MuBi4False),
    .lsio_trigger_i        ('0),
    .intr_dma_done_o       (intr_done),
    .intr_dma_chunk_done_o (intr_chunk),
    .intr_dma_error_o      (intr_err),
    .alert_rx_i            (alert_rx),
    .alert_tx_o            (alert_tx),
    .racl_policies_i       (top_racl_pkg::RACL_POLICY_VEC_DEFAULT),
    .racl_error_o          (),
    .tl_d_i                (tl_i_gen),
    .tl_d_o                (tl_d_o),
    .ctn_tl_d2h_i          (tlul_pkg::TL_D2H_DEFAULT),
    .ctn_tl_h2d_o          (),
    .host_tl_h_i           (tlul_pkg::TL_D2H_DEFAULT),
    .host_tl_h_o           (),
    .sys_i                 (dma_pkg::SYS_RSP_DEFAULT),
    .sys_o                 ()
  );

  task automatic tl_read(input logic [31:0] addr, output logic [31:0] data, output logic err);
    @(negedge clk);
    tl_i_raw.a_valid   = 1'b1;
    tl_i_raw.a_opcode  = tlul_pkg::Get;
    tl_i_raw.a_param   = 3'd0;
    tl_i_raw.a_size    = 3'd2;
    tl_i_raw.a_source  = '0;
    tl_i_raw.a_address = addr;
    tl_i_raw.a_mask    = 4'hf;
    tl_i_raw.a_data    = 32'd0;
    tl_i_raw.d_ready   = 1'b1;
    @(posedge clk);
    while (!tl_d_o.a_ready) @(posedge clk);
    @(negedge clk);
    tl_i_raw.a_valid = 1'b0;
    @(posedge clk);
    while (!tl_d_o.d_valid) @(posedge clk);
    data = tl_d_o.d_data;
    err  = tl_d_o.d_error;
  endtask

  task automatic tl_write(input logic [31:0] addr, input logic [31:0] data, output logic err);
    @(negedge clk);
    tl_i_raw.a_valid   = 1'b1;
    tl_i_raw.a_opcode  = tlul_pkg::PutFullData;
    tl_i_raw.a_param   = 3'd0;
    tl_i_raw.a_size    = 3'd2;
    tl_i_raw.a_source  = '0;
    tl_i_raw.a_address = addr;
    tl_i_raw.a_mask    = 4'hf;
    tl_i_raw.a_data    = data;
    tl_i_raw.d_ready   = 1'b1;
    @(posedge clk);
    while (!tl_d_o.a_ready) @(posedge clk);
    @(negedge clk);
    tl_i_raw.a_valid = 1'b0;
    @(posedge clk);
    while (!tl_d_o.d_valid) @(posedge clk);
    err = tl_d_o.d_error;
  endtask

  initial begin
    tl_i_raw = '0;
    tl_i_raw.a_user.instr_type = prim_mubi_pkg::MuBi4False;
    tl_i_raw.d_ready = 1'b1;
    rst_n = 1'b0;
    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    repeat (3) @(posedge clk);

    tl_read(32'h40, rdata, rerr); // TRANSFER_WIDTH reset = 2
    $display("CSR 0x40 TRANSFER_WIDTH = 0x%08h err=%0b", rdata, rerr);
    tl_read(32'h20, rdata, rerr); // ADDR_SPACE_ID reset = 0x77
    $display("CSR 0x20 ADDR_SPACE_ID  = 0x%08h err=%0b", rdata, rerr);
    tl_write(32'h10, 32'h1234_5678, rerr); // SRC_ADDR_LO
    $display("write 0x10 err=%0b", rerr);
    tl_read(32'h10, rdata, rerr);
    $display("CSR 0x10 SRC_ADDR_LO   = 0x%08h err=%0b", rdata, rerr);
    if (rdata !== 32'h1234_5678) $display("MISMATCH");
    else $display("CSR TEST PASS");
    $finish;
  end
endmodule
