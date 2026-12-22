// Single-port 4 KiB SRAM. Both initiators issue one request at a time.
// CPU uses proxy offsets, DMA uses physical addresses.
module dma_sram (
  input logic clk_i, rst_ni,
  input tlul_pkg::tl_h2d_t cpu_req, dma_req,
  output tlul_pkg::tl_d2h_t cpu_rsp, dma_rsp,
  output tlul_pkg::tl_h2d_t csr_req, mem_req,
  input tlul_pkg::tl_d2h_t csr_rsp, mem_rsp
);
  import tlul_pkg::*;
  logic [31:0] mem [0:1023];
  logic cpu_hit, dma_hit, owner_cpu, take_cpu, take_dma;
  tl_h2d_t selected;
  tl_d2h_t raw, encoded;

  assign cpu_hit = cpu_req.a_address[31:12] == 20'h00001;
  assign dma_hit = dma_req.a_address[31:12] == 20'h0e001;
  assign take_cpu = cpu_req.a_valid && cpu_hit && !raw.d_valid;
  assign take_dma = mem_rsp.a_ready && dma_req.a_valid && dma_hit && !raw.d_valid && !take_cpu;
  assign selected = take_cpu ? cpu_req : dma_req;

  always_comb begin
    csr_req = cpu_req;
    csr_req.a_valid = cpu_req.a_valid && !cpu_hit;
    mem_req = dma_req;
    mem_req.a_valid = dma_req.a_valid && !dma_hit && !raw.d_valid && !take_cpu;
  end

  // Route D by registered owner, independent of the current A address.
  always_comb begin
    cpu_rsp = raw.d_valid && owner_cpu ? encoded : csr_rsp;
    cpu_rsp.a_ready = cpu_hit ? !raw.d_valid : csr_rsp.a_ready;
    dma_rsp = raw.d_valid && !owner_cpu ? encoded : mem_rsp;
    // Address-independent ready avoids feedback into the DMA request logic.
    dma_rsp.a_ready = mem_rsp.a_ready && !raw.d_valid && !take_cpu;
  end
  tlul_rsp_intg_gen #(.EnableRspIntgGen(1), .EnableDataIntgGen(1))
    u_intg (.tl_i(raw), .tl_o(encoded));

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      raw <= '0;
      owner_cpu <= 0;
    end else if (take_cpu || take_dma) begin
      owner_cpu <= take_cpu;
      raw.d_valid <= 1;
      raw.d_source <= selected.a_source;
      raw.d_size <= selected.a_size;
      raw.d_opcode <= selected.a_opcode == Get ? AccessAckData : AccessAck;
      raw.d_data <= selected.a_opcode == Get ? mem[selected.a_address[11:2]] : '0;
      if (selected.a_opcode inside {PutPartialData, PutFullData})
        for (int k = 0; k < 4; k++)
          if (selected.a_mask[k])
            mem[selected.a_address[11:2]][8*k +: 8] <= selected.a_data[8*k +: 8];
    end else if (owner_cpu ? cpu_req.d_ready : dma_req.d_ready) begin
      raw.d_valid <= 0;
    end
  end
endmodule
