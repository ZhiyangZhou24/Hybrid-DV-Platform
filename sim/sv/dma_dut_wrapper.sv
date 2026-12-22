/*
 * dma_dut_wrapper.sv - OpenTitan DMA controller wrapped for the QEMU+UVM
 *                      co-simulation platform.
 *
 *   S_AXI (axi_if)  ->  axi2tlul_bridge  ->  dma.tl_d   (CSR, TL-UL)
 *   dma.host_tl_h_o ->  tlul_mem_shared  ->  /dev/shm/uvm_ram  (DMA memory)
 *   dma intr_dma_{done,chunk_done,error} -> OR -> irq
 *
 * Tie-offs: ctn_tl_h2d / sys ports unused (ASID reset default 0x77 = OT
 * internal for both src and dst); alerts/racl/lsio tied to defaults.
 */
`ifdef DMA_SRAM
`include "dma_sram.sv"
`endif
module dma_dut_wrapper (
  input  logic aclk,
  input  logic aresetn,
  axi_if       s_axi,
  output logic irq
);

  tlul_pkg::tl_h2d_t dma_tl_h2d;
  tlul_pkg::tl_d2h_t dma_tl_d2h;

  tlul_pkg::tl_h2d_t host_h2d;
  tlul_pkg::tl_d2h_t host_d2h;

  tlul_pkg::tl_h2d_t ctn_h2d_unused;
  dma_pkg::sys_req_t sys_req_unused;
  top_racl_pkg::racl_error_log_t racl_error_unused;

  logic intr_done;
  logic intr_chunk;
  logic intr_err;

  dma_pkg::lsio_trigger_t lsio_trigger;
  prim_alert_pkg::alert_rx_t [dma_reg_pkg::NumAlerts-1:0] alert_rx;
  prim_alert_pkg::alert_tx_t [dma_reg_pkg::NumAlerts-1:0] alert_tx;

  assign lsio_trigger = '0;
  assign irq = intr_done | intr_chunk | intr_err;

  generate
    for (genvar i = 0; i < dma_reg_pkg::NumAlerts; i++) begin : gen_alert_rx
      assign alert_rx[i] = prim_alert_pkg::ALERT_RX_DEFAULT;
    end
  endgenerate

  tlul_pkg::tl_h2d_t cpu_req, mem_req;
  tlul_pkg::tl_d2h_t cpu_rsp, mem_rsp;
`ifdef DMA_SRAM
  dma_sram u_sram (
    .clk_i(aclk), .rst_ni(aresetn),
    .cpu_req, .cpu_rsp, .mem_req, .mem_rsp,
    .csr_req(dma_tl_h2d), .csr_rsp(dma_tl_d2h),
    .dma_req(host_h2d), .dma_rsp(host_d2h)
  );
`else
  assign dma_tl_h2d = cpu_req;
  assign cpu_rsp = dma_tl_d2h;
  assign mem_req = host_h2d;
  assign host_d2h = mem_rsp;
`endif

  /* CSR bridge: AXI4 slave -> TL-UL host */
  axi2tlul_bridge #(
`ifdef DMA_SRAM
    .SRAM_WINDOW(1),
`endif
    .ADDR_LIMIT (512)   /* OpenTitan DMA CSR window 512B; reject mirrors */
  ) u_axi2tlul (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_axi   (s_axi),
    .tl_o    (cpu_req),
    .tl_i    (cpu_rsp)
  );

  /* DMA memory port responder: TL-UL slave -> shared RAM (DPI) */
  tlul_mem_shared u_mem_shared (
    .clk_i (aclk),
    .rst_ni(aresetn),
    .tl_i  (mem_req),
    .tl_o  (mem_rsp)
  );

  /* OpenTitan DMA controller (RTL from opentitan/hw/ip/dma) */
  dma u_dma (
    .clk_i                 (aclk),
    .rst_ni                (aresetn),
    .scanmode_i            (prim_mubi_pkg::MuBi4False),
    .lsio_trigger_i        (lsio_trigger),
    .intr_dma_done_o       (intr_done),
    .intr_dma_chunk_done_o (intr_chunk),
    .intr_dma_error_o      (intr_err),
    .alert_rx_i            (alert_rx),
    .alert_tx_o            (alert_tx),
    .racl_policies_i       (top_racl_pkg::RACL_POLICY_VEC_DEFAULT),
    .racl_error_o          (racl_error_unused),
    .tl_d_i                (dma_tl_h2d),
    .tl_d_o                (dma_tl_d2h),
    .ctn_tl_d2h_i          (tlul_pkg::TL_D2H_DEFAULT),
    .ctn_tl_h2d_o          (ctn_h2d_unused),
    .host_tl_h_i           (host_d2h),
    .host_tl_h_o           (host_h2d),
    .sys_i                 (dma_pkg::SYS_RSP_DEFAULT),
    .sys_o                 (sys_req_unused)
  );

endmodule
