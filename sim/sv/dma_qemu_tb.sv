/*
 * dma_qemu_tb.sv - non-UVM Verilator harness that behaves like simv's
 * dpi_bridge.sv + axi_master_driver: polls QEMU requests over /dev/shm/uvm_bridge
 * and drives the DMA wrapper S_AXI; monitors IRQ and calls dpi_bridge_set_irq().
 */
`include "cosim_dpi.svh"
`include "vcore_mmio.svh"
`include "axi_if.sv"
`include "axi2tlul_bridge.sv"
`include "tlul_mem_shared.sv"
`include "dma_dut_wrapper.sv"

module dma_qemu_tb;
  localparam logic [63:0] RAM_BASE = 64'h4000_0000;
  localparam logic [63:0] RAM_SIZE = 64'h1000_0000; /* 256 MiB */

  logic aclk;
  logic aresetn;
  logic irq;

  initial aclk = 1'b0;
  always #2 aclk = ~aclk;

  axi_if s_axi_if(.aclk(aclk), .aresetn(aresetn));

  dma_dut_wrapper dut (
    .aclk    (aclk),
    .aresetn (aresetn),
    .s_axi   (s_axi_if),
    .irq     (irq)
  );

  bit ready;
  longint unsigned debug_base = 64'hf000;

  task automatic axi_write(input logic [31:0] addr, input int sz, attr, master_id,
                           input logic [63:0] data, input logic [7:0] strb,
                           output int resp);
    logic aw_done, w_done, b_done;

    @(negedge aclk);
    s_axi_if.awid    = master_id[3:0];
    s_axi_if.awprot  = vcore_mmio::attr_to_prot(attr);
    s_axi_if.awattr  = attr;
    s_axi_if.awmaster_id = master_id;
    s_axi_if.awaddr  = addr;
    s_axi_if.awlen   = 8'd0;
    s_axi_if.awsize  = 3'($clog2(sz));
    s_axi_if.awburst = 2'b01;
    s_axi_if.awvalid = 1'b1;
    s_axi_if.wdata   = data << (8 * addr[2:0]);
    s_axi_if.wstrb   = strb;
    s_axi_if.wlast   = 1'b1;
    s_axi_if.wvalid  = 1'b1;

    aw_done = 0; w_done = 0;
    while (!(aw_done && w_done)) begin
      @(posedge aclk);
      if (s_axi_if.awvalid && s_axi_if.awready) aw_done = 1;
      if (s_axi_if.wvalid  && s_axi_if.wready)  w_done  = 1;
      @(negedge aclk);
      if (aw_done) s_axi_if.awvalid = 1'b0;
      if (w_done)  s_axi_if.wvalid  = 1'b0;
    end

    b_done = 0;
    s_axi_if.bready = 1'b1;
    while (!b_done) begin
      @(posedge aclk);
      if (s_axi_if.bvalid && s_axi_if.bready) begin
        resp = int'(s_axi_if.bresp);
        b_done = 1;
      end
    end
    @(negedge aclk);
    s_axi_if.bready = 1'b0;
  endtask

  task automatic axi_read(input logic [31:0] addr, input int sz, attr, master_id,
                          output logic [63:0] data, output int resp);
    logic ar_done, r_done;
    logic [63:0] rdata;
    int unsigned lane;

    lane = addr & 7;
    @(negedge aclk);
    s_axi_if.arid    = master_id[3:0];
    s_axi_if.arprot  = vcore_mmio::attr_to_prot(attr);
    s_axi_if.arattr  = attr;
    s_axi_if.armaster_id = master_id;
    s_axi_if.araddr  = addr;
    s_axi_if.arlen   = 8'd0;
    s_axi_if.arsize  = 3'($clog2(sz));
    s_axi_if.arburst = 2'b01;
    s_axi_if.arvalid = 1'b1;
    s_axi_if.rready  = 1'b0;

    ar_done = 0;
    while (!ar_done) begin
      @(posedge aclk);
      if (s_axi_if.arvalid && s_axi_if.arready) ar_done = 1;
    end
    @(negedge aclk);
    s_axi_if.arvalid = 1'b0;

    r_done = 0;
    s_axi_if.rready = 1'b1;
    while (!r_done) begin
      @(posedge aclk);
      if (s_axi_if.rvalid && s_axi_if.rready) begin
        resp = int'(s_axi_if.rresp);
        rdata = s_axi_if.rdata;
        r_done = 1;
      end
    end
    @(negedge aclk);
    s_axi_if.rready = 1'b0;
    data = (rdata >> (8 * lane)) & (64'hffff_ffff_ffff_ffff >> (8 * (8 - sz)));
  endtask

  initial begin : init
    string shm_path, ram_path;
    longint unsigned mapped_size;
    shm_path = "/dev/shm/uvm_bridge";
    ram_path = "/dev/shm/uvm_ram";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    void'($value$plusargs("DPI_RAM=%s", ram_path));
    void'($value$plusargs("DPI_DEBUG_BASE=%h", debug_base));
    s_axi_if.awvalid = 1'b0;
    s_axi_if.wvalid  = 1'b0;
    s_axi_if.bready  = 1'b0;
    s_axi_if.arvalid = 1'b0;
    s_axi_if.rready  = 1'b0;

    if (dpi_bridge_attach(shm_path, 0) != 0)
      $fatal(1, "attach failed: %s", shm_path);
    if ($test$plusargs("VCORE_REVERSE")) begin
      if (dpi_bridge_reverse_enable() != 0) $fatal(1, "reverse slot unavailable");
    end
    if (!$value$plusargs("DPI_RAM_SIZE=%h", mapped_size)) mapped_size = RAM_SIZE;
    dpi_bridge_set_ram(RAM_BASE, mapped_size);
    if (dpi_bridge_ram_map(ram_path) != 0)
      $fatal(1, "ram_map failed: %s", ram_path);
    $display("[VR] ram mapped");

    aresetn = 1'b0;
    repeat (20) @(posedge aclk);
    aresetn = 1'b1;
    repeat (2) @(posedge aclk);
    dpi_bridge_quantum_control(0);
    if (dpi_bridge_ready(0) != 0) $fatal(1, "bridge ready failed");
    ready = 1;
    $display("[VR] bridge ready");
  end

  initial begin : poll_loop
    int sz, len, wr, attr, master_id, resp;
    longint unsigned seq, addr, wd, strb, ts, rd;
    longint unsigned txn_count;
    bit finish_req, trace_bus;
    txn_count = 0;
    trace_bus = $test$plusargs("DPI_TRACE");
    wait (ready);
    forever begin
      @(posedge aclk);
      if (dpi_bridge_poll_txn(0, seq, addr, sz, len, wr, wd, strb,
                               attr, master_id, ts) == 0) continue;
      txn_count++;
      if (!vcore_mmio::valid_beat(addr, sz, len)) begin
        dpi_bridge_rsp_txn(0, seq, 0, 3);
      end else if (vcore_mmio::debug_access(debug_base, addr, wd, $time,
                                            wr != 0, rd, finish_req)) begin
        dpi_bridge_rsp_txn(0, seq, rd, 0);
        if (finish_req) begin
          dpi_bridge_quantum_control(1);
          $display("VCORE_FINISH code=%0d txns=%0d sim_time=%0t",
                   int'(wd[31:0]), txn_count, $time);
          $finish;
        end
      end else if (addr[63:32] != 0) begin
        dpi_bridge_rsp_txn(0, seq, 0, 3);
      end else begin
        rd = 0;
        if (wr != 0)
          axi_write(addr[31:0], sz, attr, master_id, wd, strb[7:0], resp);
        else
          axi_read(addr[31:0], sz, attr, master_id, rd, resp);
        if (trace_bus)
          $display("t=%0t seq=%0d %s addr=0x%08x size=%0d wdata=0x%0h -> rdata=0x%0h resp=%0d",
                   $time, seq, wr != 0 ? "WR" : "RD", addr[31:0], sz, wd, rd, resp);
        dpi_bridge_rsp_txn(0, seq, rd, resp);
      end
    end
  end

  initial begin : irq_loop
    logic last;
    last = 1'b0;
    forever begin
      @(posedge aclk);
      // Both harnesses use 1ns/1ps. Keep publishing during AXI stalls.
      if (ready && aresetn !== 1'b1) dpi_bridge_quantum_control(2);
      if (dpi_bridge_observe_tick($time * 64'd1000) != 0)
        $fatal(1, "bridge quantum synchronization failed");
      if (irq !== last) begin
        last = irq;
        dpi_bridge_set_irq(0, last ? 1 : 0);
        $display("[VR] irq -> %0d", last);
      end
    end
  end
endmodule
