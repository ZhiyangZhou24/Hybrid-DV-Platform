// CORE-04 VCS/UVM compile file list (paths relative to repository root).
// UVM source is prepended by the VCS command (see verify_vcs_axi_core.sh):
//   $VCS src/uvm_pkg.sv +incdir+$VCS/src +incdir+sim/sv +incdir+sim/tests
//   +incdir+sim/vcs -f sim/vcs/axi_core_vcs.f sim/bridge/dpi_bridge.c
+incdir+sim/sv
+incdir+sim/tests
+incdir+sim/vcs
sim/vcs/axi_core_ctrl_if.sv
sim/sv/qemu_soc_if.sv
sim/sv/qemu_axi_master.sv
sim/sv/qemu_axi_slave.sv
sim/sv/axi_qemu_backend.sv
sim/sv/qemu_soc.sv
sim/tests/axi_bidir_dut.sv
sim/vcs/axi_soc_uvm_tb.sv
