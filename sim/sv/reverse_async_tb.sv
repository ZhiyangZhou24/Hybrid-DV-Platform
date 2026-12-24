/* HDVP AXI-06 Verilator non-UVM harness: nested forward request + async reverse.
 *
 * The peer process models QEMU's vCPU/main loop: it sends a forward write
 * ("CPU START") and waits for its B response.  The harness holds that
 * response until an SV-initiated async reverse read completes, while the SV
 * clock, simulator time and IRQ update continue to progress. */
`include "cosim_dpi.svh"

module reverse_async_tb;
  logic aclk = 1'b0;
  always #2 aclk = ~aclk;

  bit ready = 1'b0;
  bit peer_active = 1'b0;
  bit mock_mode = 1'b0;
  int rc;

  initial begin : init
    string shm_path;
    mock_mode = $test$plusargs("REVERSE_ASYNC_MOCK");
    shm_path = "/dev/shm/uvm_bridge";
    void'($value$plusargs("DPI_SHM=%s", shm_path));
    if (dpi_bridge_attach(shm_path, 0) != 0)
      $fatal(1, "attach failed: %s", shm_path);
    if (dpi_bridge_reverse_enable() != 0)
      $fatal(1, "reverse slot unavailable");
    if (dpi_bridge_ready(0) != 0)
      $fatal(1, "bridge ready failed");
    ready = 1'b1;
    $display("REVERSE_ASYNC_READY");
  end

  initial begin : poll_loop
    int sz, len, wr, attr, master_id;
    int rev_rc, rev_resp, busy_rc;
    longint unsigned seq, addr, wd, strb, ts;
    longint unsigned rev_seq, rev_seq_busy, rev_data;
    bit forward_pending, rev_done, seen_start, nested_complete;
    int cycles_pending, pending_polls;

    wait (ready);
    forward_pending = 1'b0;
    rev_done = 1'b0;
    seen_start = 1'b0;
    nested_complete = 1'b0;
    cycles_pending = 0;
    pending_polls = 0;

    forever begin
      @(posedge aclk);
      if (!forward_pending) begin
        if (dpi_bridge_poll_txn(0, seq, addr, sz, len, wr, wd, strb,
                                attr, master_id, ts) != 0) begin
          if (wr != 0 && addr == 64'h0000_0000_0000_f004) begin
            if (!nested_complete)
              $fatal(1, "REVERSE_ASYNC_REJECT FINISH_EARLY addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (sz != 4 || len != 1 || wd != 64'h0 || strb != 64'hf0)
              $fatal(1, "REVERSE_ASYNC_REJECT FINISH_FIELDS addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            dpi_bridge_rsp_txn(0, seq, 0, 0);
            $display("VCORE_FINISH code=%0d", wd[31:0]);
            $finish;
          end else begin
            /* Strict START decode (S1-R1-01): exact write to offset 0x90,
             * 4-byte single beat, value 1, low-half WSTRB 0xf; no duplicate. */
            if (seen_start)
              $fatal(1, "REVERSE_ASYNC_REJECT START_DUPLICATE addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (wr != 1)
              $fatal(1, "REVERSE_ASYNC_REJECT START_DIR addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (addr != 64'h90)
              $fatal(1, "REVERSE_ASYNC_REJECT START_ADDR addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (sz != 4)
              $fatal(1, "REVERSE_ASYNC_REJECT START_SIZE addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (len != 1)
              $fatal(1, "REVERSE_ASYNC_REJECT START_LEN addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (wd != 64'h1)
              $fatal(1, "REVERSE_ASYNC_REJECT START_DATA addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            if (strb != 64'h0f)
              $fatal(1, "REVERSE_ASYNC_REJECT START_WSTRB addr=0x%0h wr=%0d size=%0d len=%0d data=0x%0h strb=0x%0h",
                     addr, wr, sz, len, wd, strb);
            seen_start = 1'b1;
            forward_pending = 1'b1;
            rev_seq = 0;
            rc = dpi_bridge_reverse_try_submit(64'h0000_0000_4000_0000, 8, 0, 0, rev_seq);
            if (rc != 0 || rev_seq == 0)
              $fatal(1, "reverse try_submit failed rc=%0d", rc);
            rev_seq_busy = 0;
            busy_rc = dpi_bridge_reverse_try_submit(64'h0000_0000_4000_0008, 4, 0, 0, rev_seq_busy);
            if (busy_rc != 1 || rev_seq_busy != 0)
              $fatal(1, "busy submit not rejected rc=%0d seq=%0d", busy_rc, rev_seq_busy);
            if (!(dpi_bridge_reverse_status() & 32'h2))
              $fatal(1, "pending status bit missing");
            $display("REVERSE_ASYNC_SUBMITTED seq=%0d", rev_seq);
          end
        end
      end else if (!rev_done) begin
        cycles_pending++;
        if (cycles_pending == 20) begin
          dpi_bridge_set_irq(0, 1);
          $display("REVERSE_ASYNC_IRQ_SET");
        end
        /* Keep IRQ high until the peer observes it (host scheduling is not
         * synchronized with Verilator execution). */
        dpi_bridge_set_sim_time(longint'(cycles_pending) * 4000);
        rev_rc = dpi_bridge_reverse_poll_response(rev_seq, rev_data, rev_resp);
        if (rev_rc < 0)
          $fatal(1, "REVERSE_ASYNC_REJECT POLL rc=%0d", rev_rc);
        if (rev_rc == 0) begin
          pending_polls++;
        end else begin
          rev_done = 1'b1;
          if (rev_resp != 0)
            $fatal(1, "REVERSE_ASYNC_REJECT REVERSE_RESP resp=%0d data=0x%0h", rev_resp, rev_data);
          if (rev_data != 64'h1122334455667788)
            $fatal(1, "REVERSE_ASYNC_REJECT REVERSE_DATA data=0x%0h expected=0x1122334455667788", rev_data);
          /* Forward B must be sent only after a valid reverse response. */
          dpi_bridge_set_irq(0, 0);
          dpi_bridge_rsp_txn(0, seq, rev_data, 0);
          nested_complete = 1'b1;
          $display("REVERSE_ASYNC_FORWARD_B PASS seq=%0d resp=0 data=0x%0h", seq, rev_data);
          $display("REVERSE_ASYNC_NESTED PASS cycles=%0d pending_polls=%0d data=0x%0h resp=%0d",
                   cycles_pending, pending_polls, rev_data, rev_resp);
          if (mock_mode) begin
            $finish;
          end else begin
            /* Real-QEMU mode: wait for the guest's debug finish write. */
            forward_pending = 1'b0;
            rev_done = 1'b0;
            cycles_pending = 0;
            pending_polls = 0;
          end
        end
      end
    end
  end

  /* Do not arm the virtual watchdog until the external peer has claimed
   * the reverse slot; host process launch latency is not RTL latency. */
  initial begin : wait_peer
    wait (ready);
    while (!(dpi_bridge_reverse_status() & 32'h1)) @(posedge aclk);
    peer_active = 1'b1;
  end

  initial begin : watchdog
    wait (peer_active);
    #200ms;
    $fatal(1, "REVERSE_ASYNC watchdog timeout");
  end
endmodule
