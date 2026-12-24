/*
 * axi_protocol_checker.sv - AXI4 protocol checker (SVA + procedural checks).
 *
 * Checks:
 *   - VALID/payload stability while waiting READY (AW/W/AR/B/R) via SVA
 *   - WLAST/RLAST beat count matches AxLEN
 *   - INCR/WRAP bursts do not cross a 4KiB boundary
 * error_count is the sum of SVA + procedural violations.
 */
module axi_protocol_checker (axi_if s_axi);

  integer sva_errors  = 0;
  integer proc_errors = 0;
  wire [31:0] error_count = sva_errors + proc_errors;

  integer w_len_q[$];      /* accepted AW lengths awaiting/completing W */
  logic   w_last_q[$];     /* W beats may arrive before AW */
  integer r_left[16][$];   /* beats after current beat, in order within each RID */

  task automatic flag_err(input string msg);
    proc_errors = proc_errors + 1;
    $display("AXI_PROTOCOL_ERROR: %s @ %0t", msg, $time);
  endtask

  task automatic check_4k(input string ch, input logic [63:0] addr,
                          input logic [2:0] size, input logic [1:0] burst,
                          input logic [7:0] len);
    longint unsigned nbytes, bytes, block, off;
    nbytes = 64'd1 << size;
    bytes = (longint'(len) + 1) * nbytes;
    if (burst == 2'b01) begin
      if ((64'(addr[11:0]) + bytes) > 64'd4096)
        flag_err($sformatf("%s INCR burst crosses 4K addr=0x%016x bytes=%0d",
                           ch, addr, bytes));
    end else if (burst == 2'b10) begin
      block = bytes;
      if (block == 0) block = nbytes;
      off = 64'(addr[11:0]) % block;
      if ((64'(addr[11:0]) - off + block) > 64'd4096)
        flag_err($sformatf("%s WRAP burst crosses 4K addr=0x%016x block=%0d",
                           ch, addr, block));
    end
  endtask

  /* ---- SVA: channel payload stability while waiting for ready ---- */
  property p_aw_stable;
    @(posedge s_axi.aclk) disable iff (!s_axi.aresetn)
      (s_axi.awvalid && !s_axi.awready) |=>
        (s_axi.awvalid && $stable(s_axi.awid) && $stable(s_axi.awaddr) &&
         $stable(s_axi.awlen) && $stable(s_axi.awsize) &&
         $stable(s_axi.awburst) && $stable(s_axi.awprot) &&
         $stable(s_axi.awmaster_id) && $stable(s_axi.awattr));
  endproperty
  a_aw_stable: assert property (p_aw_stable)
    else begin sva_errors = sva_errors + 1;
      $display("AXI_PROTOCOL_ERROR: AW unstable @ %0t", $time); end

  property p_w_stable;
    @(posedge s_axi.aclk) disable iff (!s_axi.aresetn)
      (s_axi.wvalid && !s_axi.wready) |=>
        (s_axi.wvalid && $stable(s_axi.wdata) && $stable(s_axi.wstrb) &&
         $stable(s_axi.wlast));
  endproperty
  a_w_stable: assert property (p_w_stable)
    else begin sva_errors = sva_errors + 1;
      $display("AXI_PROTOCOL_ERROR: W unstable @ %0t", $time); end

  property p_ar_stable;
    @(posedge s_axi.aclk) disable iff (!s_axi.aresetn)
      (s_axi.arvalid && !s_axi.arready) |=>
        (s_axi.arvalid && $stable(s_axi.arid) && $stable(s_axi.araddr) &&
         $stable(s_axi.arlen) && $stable(s_axi.arsize) &&
         $stable(s_axi.arburst) && $stable(s_axi.arprot) &&
         $stable(s_axi.armaster_id) && $stable(s_axi.arattr));
  endproperty
  a_ar_stable: assert property (p_ar_stable)
    else begin sva_errors = sva_errors + 1;
      $display("AXI_PROTOCOL_ERROR: AR unstable @ %0t", $time); end

  property p_b_stable;
    @(posedge s_axi.aclk) disable iff (!s_axi.aresetn)
      (s_axi.bvalid && !s_axi.bready) |=>
        (s_axi.bvalid && $stable(s_axi.bid) && $stable(s_axi.bresp));
  endproperty
  a_b_stable: assert property (p_b_stable)
    else begin sva_errors = sva_errors + 1;
      $display("AXI_PROTOCOL_ERROR: B unstable @ %0t", $time); end

  property p_r_stable;
    @(posedge s_axi.aclk) disable iff (!s_axi.aresetn)
      (s_axi.rvalid && !s_axi.rready) |=>
        (s_axi.rvalid && $stable(s_axi.rid) && $stable(s_axi.rdata) &&
         $stable(s_axi.rresp) && $stable(s_axi.rlast));
  endproperty
  a_r_stable: assert property (p_r_stable)
    else begin sva_errors = sva_errors + 1;
      $display("AXI_PROTOCOL_ERROR: R unstable @ %0t", $time); end

  /* ---- procedural: beat counts (WLAST/RLAST) and 4K rules ----
   * W beats may legally arrive before AW; queue both and pair them in order.
   * Read responses can be interleaved across IDs. Check each beat immediately. */
  always @(posedge s_axi.aclk or negedge s_axi.aresetn) begin : proto_proc
    if (!s_axi.aresetn) begin
      w_len_q.delete();
      w_last_q.delete();
      foreach (r_left[id]) r_left[id].delete();
    end else begin
      if (s_axi.awvalid && s_axi.awready) begin
        w_len_q.push_back(int'(s_axi.awlen));
        check_4k("AW", 64'(s_axi.awaddr), s_axi.awsize, s_axi.awburst, s_axi.awlen);
      end
      if (s_axi.wvalid && s_axi.wready)
        w_last_q.push_back(s_axi.wlast);
      while (w_len_q.size() > 0 && w_last_q.size() > 0) begin
        logic wl;
        wl = w_last_q.pop_front();
        if (wl !== (w_len_q[0] == 0))
          flag_err($sformatf("WLAST mismatch remaining=%0d wlast=%0b", w_len_q[0], wl));
        if (w_len_q[0] == 0)
          void'(w_len_q.pop_front());
        else
          w_len_q[0]--;
      end

      if (s_axi.arvalid && s_axi.arready) begin
        r_left[s_axi.arid].push_back(int'(s_axi.arlen));
        check_4k("AR", 64'(s_axi.araddr), s_axi.arsize, s_axi.arburst, s_axi.arlen);
      end
      if (s_axi.rvalid && s_axi.rready) begin
        int id;
        id = int'(s_axi.rid);
        if (r_left[id].size() == 0) begin
          flag_err($sformatf("R without matching AR rid=%0d", id));
        end else begin
          if (s_axi.rlast !== (r_left[id][0] == 0))
            flag_err($sformatf("RLAST mismatch rid=%0d remaining=%0d rlast=%0b",
                               id, r_left[id][0], s_axi.rlast));
          if (r_left[id][0] == 0)
            void'(r_left[id].pop_front());
          else
            r_left[id][0]--;
        end
      end
    end
  end

  final begin
    if (s_axi.aresetn) begin
      foreach (r_left[id])
        if (r_left[id].size() != 0)
          $error("AXI_PROTOCOL_ERROR: incomplete read rid=%0d", id);
      if (w_len_q.size() != 0 || w_last_q.size() != 0)
        $error("AXI_PROTOCOL_ERROR: incomplete write");
    end
  end
endmodule
