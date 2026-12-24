/* Control/observation virtual interface for CORE-04 UVM test. */
interface axi_core_ctrl_if(input logic aclk);
  logic        aresetn = 1'b0;
  logic        init_done = 1'b0;
  logic        irq_level;
  logic        finished;
  logic [31:0] finish_code;
  logic        master_session_fault;
  logic        slave_fault;
  logic [31:0] stale_response_count;
  int unsigned irq_rises;
  int unsigned irq_falls;
endinterface
