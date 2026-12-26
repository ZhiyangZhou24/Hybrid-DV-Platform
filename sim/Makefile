# Makefile for the simulator side (VCS + UVM) of the QEMU/UVM co-simulation
# bridge.  Run from the sim/ directory.
#   make            - build simv
#   make run        - build and run the M2 smoke test (waits for QEMU requests)
#   make clean

VCS     ?= vcs
SIMV    ?= simv
CFLAGS  ?= -std=gnu11 -O2 -I$(CURDIR)/../shared -I$(CURDIR)/bridge
# Generated address-policy header consumed by dpi_bridge.c (all C/DPI binaries).
HDVSOC_ADDR_MAP_H := ../shared/hdvsoc_address_map.h

SV_TOP  := sv/tb_top.sv
SV_SRCS := $(wildcard sv/*.sv sv/*.svh)
C_SRCS  := bridge/dpi_bridge.c
SIMV_DDR ?= simv_ddr
DDR_SRCS := sv/axi_if.sv sv/axi_slave_ddr.sv sv/ddr_tb.sv sv/cosim_dpi.svh sv/ram_dpi.svh

# OpenTitan DMA DUT integration (M5) - needs an OpenTitan checkout for hw/ip/dma
OT_DIR      ?= $(abspath $(CURDIR)/../third_party/opentitan)
OT_RTL_LIST := ../proto/opentitan_dma/rtl_files.txt
OT_INC      := $(OT_DIR)/hw/ip/prim/rtl
OT_RTL_FILES := $(addprefix $(OT_DIR)/,$(shell cat $(OT_RTL_LIST)))
SIMV_DMA    ?= simv_dma
DMA_SV      := sv/axi_if.sv sv/vcore_mmio.svh sv/axi_item.sv sv/axi_master_agent.sv sv/dpi_bridge.sv \
               sv/axi2tlul_bridge.sv sv/tlul_mem_shared.sv sv/dma_dut_wrapper.sv \
               sv/vcore_signal_if.sv sv/vcore_config.sv sv/vcore_sync_monitor.sv sv/uvm_env.sv sv/dma_smoke_test.sv sv/tb_dma_top.sv \
               sv/cosim_dpi.svh sv/ram_dpi.svh

# P1 bridge/DPI performance benchmark (no QEMU/RTL/UVM)
PERF_BRIDGE_DIR  := perf/workloads/perf_bridge
PERF_BRIDGE_SIMV ?= perf_bridge_simv
PERF_BRIDGE_DEP  := $(PERF_BRIDGE_DIR)/tb_perf_bridge.sv $(C_SRCS) \
                    bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H) \
                    sv/cosim_dpi.svh sv/ram_dpi.svh

# bare-metal AArch64 guest (uses clang + lld, no libc)
CC_A64  ?= clang
LD_LLD  ?= $(shell command -v ld.lld 2>/dev/null || { test -x $(CURDIR)/../../.deps/bin/ld.lld && echo $(CURDIR)/../../.deps/bin/ld.lld; } || echo ld.lld)
A64_CFLAGS ?= --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
              -fno-stack-protector -mgeneral-regs-only -I$(CURDIR)/../shared

PLUSARGS ?=

all: $(SIMV)

$(SIMV): $(SV_SRCS) $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(VCS) -full64 -sverilog -ntb_opts uvm -timescale=1ns/1ps -debug_pp \
		-CFLAGS "$(CFLAGS)" +incdir+sv $(SV_TOP) $(C_SRCS) -o $(SIMV)

run: $(SIMV)
	./$(SIMV) +UVM_TESTNAME=m2_smoke_test $(PLUSARGS)

# End-to-end M2 smoke test: starts simv + QEMU, exercises read/write/SLVERR/irq
smoke: $(SIMV)
	python3 m2_smoke.py

# AXI slave / DDR responder unit test binary (standalone, no UVM/QEMU)
$(SIMV_DDR): $(DDR_SRCS) $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(VCS) -full64 -sverilog -timescale=1ns/1ps -debug_pp -Mdir=csrc_ddr \
		-CFLAGS "$(CFLAGS)" +incdir+sv sv/ddr_tb.sv $(C_SRCS) -o $(SIMV_DDR)

# OpenTitan DMA DUT smoke test binary (UVM env + DMA RTL + bridges)
$(SIMV_DMA): $(DMA_SV) $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H) $(OT_RTL_LIST)
	@test -d "$(OT_DIR)/hw/ip/dma" || (echo "ERROR: OT_DIR=$(OT_DIR) is not an OpenTitan checkout"; exit 1)
	$(VCS) -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps -debug_pp -Mdir=csrc_dma \
		-CFLAGS "$(CFLAGS)" +incdir+sv +incdir+$(OT_INC) \
		$(OT_RTL_FILES) sv/tb_dma_top.sv $(C_SRCS) -o $(SIMV_DMA)

# AXI slave / DDR responder unit test (NEEDS /dev/shm/uvm_ram == 1MiB)
ddr-unit: $(SIMV_DDR)
	rm -f /dev/shm/uvm_ram /dev/shm/uvm_bridge_ddr
	truncate -s 1M /dev/shm/uvm_ram
	./$(SIMV_DDR) | tee /tmp/ddr_unit.log
	grep -q "DDR TEST: PASS" /tmp/ddr_unit.log

$(PERF_BRIDGE_SIMV): $(PERF_BRIDGE_DEP)
	$(VCS) -full64 -sverilog -timescale=1ns/1ps -debug_pp -Mdir=csrc_perf_bridge \
		-CFLAGS "$(CFLAGS)" +incdir+sv $(PERF_BRIDGE_DIR)/tb_perf_bridge.sv \
		$(C_SRCS) -o $(PERF_BRIDGE_SIMV)

perf/bridge_mock: $(PERF_BRIDGE_DIR)/bridge_mock.c bridge/mock_peer.h ../shared/bridge_abi.h
	$(CC) -std=gnu11 -O2 -Wall -Wextra -I$(CURDIR)/../shared -Ibridge -o $@ \
		$(PERF_BRIDGE_DIR)/bridge_mock.c

perf-bridge: $(PERF_BRIDGE_SIMV) perf/bridge_mock
	python3 perf/run_perf.py --case perf_bridge

perf-run:
	python3 perf/run_perf.py --case all

test-verilator-uvm:
	./run_uvm_verilator.sh

test-functional:
	python3 tests/run_tests.py

# Bridge ABI v3 C self-test (no VCS / no QEMU needed)
bridge-selftest: bridge/test_bridge
	./bridge/test_bridge --selftest

dpi-proto-check: $(SIMV)
	python3 check_dpi_protos.py

AXI_MASTER_SIMV ?= axi_master_simv
$(AXI_MASTER_SIMV): tests/axi_master_tb.sv tests/simple_axi_slave.sv sv/axi_if.sv sv/vcore_mmio.svh sv/axi_item.sv sv/axi_master_agent.sv sv/axi_protocol_checker.sv
	$(VCS) -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps -Mdir=csrc_axi_master \
		+incdir+sv +incdir+tests tests/axi_master_tb.sv -o $(AXI_MASTER_SIMV)

AXI_UVM_SIMV ?= axi_uvm_simv
$(AXI_UVM_SIMV): tests/axi_uvm_tb.sv tests/simple_axi_slave.sv sv/axi_if.sv sv/vcore_mmio.svh sv/axi_item.sv sv/axi_master_agent.sv sv/axi_monitor.sv sv/axi_scoreboard.sv sv/axi_protocol_checker.sv
	$(VCS) -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps -Mdir=csrc_axi_uvm \
		+incdir+sv +incdir+tests tests/axi_uvm_tb.sv -o $(AXI_UVM_SIMV)

AXI_AW_W_SIMV ?= axi_aw_w_simv
$(AXI_AW_W_SIMV): tests/axi_aw_w_tb.sv sv/axi_if.sv sv/vcore_mmio.svh sv/axi_item.sv sv/axi_master_agent.sv sv/axi_monitor.sv sv/axi_scoreboard.sv sv/axi_protocol_checker.sv
	$(VCS) -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps -Mdir=csrc_axi_aw_w \
		+incdir+sv tests/axi_aw_w_tb.sv -o $(AXI_AW_W_SIMV)

axi-aw-w-test: $(AXI_AW_W_SIMV)
	./$(AXI_AW_W_SIMV)

AXI_CHECKER_SIMV ?= axi_checker_simv
$(AXI_CHECKER_SIMV): tests/axi_checker_tb.sv sv/axi_if.sv sv/axi_protocol_checker.sv
	$(VCS) -full64 -sverilog -assert svaext -timescale=1ns/1ps -Mdir=csrc_axi_checker \
		+incdir+sv tests/axi_checker_tb.sv -o $(AXI_CHECKER_SIMV)

SIGNAL_SIMV ?= signal_simv
$(SIGNAL_SIMV): tests/signal_tb.sv sv/axi_if.sv sv/vcore_mmio.svh sv/axi_item.sv sv/axi_master_agent.sv sv/dpi_bridge.sv sv/vcore_signal_if.sv sv/vcore_config.sv sv/vcore_sync_monitor.sv sv/uvm_env.sv sv/cosim_dpi.svh sv/ram_dpi.svh $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h
	$(VCS) -full64 -sverilog -ntb_opts uvm -timescale=1ns/1ps -Mdir=csrc_signal \
		-CFLAGS "$(CFLAGS)" +incdir+sv tests/signal_tb.sv $(C_SRCS) -o $(SIGNAL_SIMV)

VCORE_SYNC_SIMV ?= vcore_sync_simv
$(VCORE_SYNC_SIMV): tests/vcore_sync_tb.sv tests/simple_axi_slave.sv sv/axi_if.sv sv/vcore_mmio.svh sv/axi_item.sv sv/axi_master_agent.sv sv/axi_monitor.sv sv/vcore_sync_monitor.sv
	$(VCS) -full64 -sverilog -ntb_opts uvm -timescale=1ns/1ps -Mdir=csrc_vcore_sync \
		+incdir+sv +incdir+tests tests/vcore_sync_tb.sv -o $(VCORE_SYNC_SIMV)

vcore-sync-test: $(VCORE_SYNC_SIMV)
	./$(VCORE_SYNC_SIMV)

tests/signal_mock: tests/signal_mock.c bridge/mock_peer.h ../shared/bridge_abi.h
	$(CC) -std=gnu11 -O2 -Wall -Wextra -I$(CURDIR)/../shared -Ibridge -o $@ tests/signal_mock.c

tests/test_bridge_restart: tests/test_bridge_restart.c ../shared/bridge_client.c ../shared/bridge_client.h ../shared/bridge_abi.h
	$(CC) -std=gnu11 -O2 -Wall -Wextra -pthread -I$(CURDIR)/../shared -o $@ tests/test_bridge_restart.c ../shared/bridge_client.c

tests/test_bridge_lifecycle: tests/test_bridge_lifecycle.c ../shared/bridge_client.c ../shared/bridge_client.h ../shared/bridge_abi.h bridge/dpi_bridge.c bridge/dpi_bridge.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -O2 -Wall -Wextra -pthread -I$(CURDIR)/../shared -Ibridge -o $@ \
		$< ../shared/bridge_client.c $(C_SRCS)

bridge-restart-test: tests/test_bridge_restart tests/test_bridge_lifecycle
	./tests/test_bridge_restart
	./tests/test_bridge_lifecycle

tests/test_abi_negative: tests/test_abi_negative.c bridge/dpi_bridge.c bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -O2 -Wall -Wextra -I$(CURDIR)/../shared -Ibridge -o $@ \
		tests/test_abi_negative.c $(C_SRCS)

tests/test_abi_v4: tests/test_abi_v4.c ../shared/bridge_abi_v4.h
	$(CC) -std=gnu11 -O2 -Wall -Wextra -Werror -pthread -I$(CURDIR)/../shared -o $@ \
		tests/test_abi_v4.c

tests/test_abi_order: tests/test_abi_order.c bridge/dpi_bridge.c bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -O2 -Wall -Wextra -I$(CURDIR)/../shared -Ibridge -o $@ \
		tests/test_abi_order.c $(C_SRCS)

abi-order-test: tests/test_abi_order
	./tests/test_abi_order

AXI_PROXY_MT_TEST ?= tests/test_axi_proxy_mt
$(AXI_PROXY_MT_TEST): tests/test_axi_proxy_mt.c ../shared/bridge_client.c ../shared/bridge_client.h ../shared/bridge_abi.h bridge/dpi_bridge.c bridge/dpi_bridge.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -O2 -Wall -Wextra -pthread -I$(CURDIR)/../shared -Ibridge -o $@ \
		tests/test_axi_proxy_mt.c ../shared/bridge_client.c $(C_SRCS)

axi-proxy-mt-test: $(AXI_PROXY_MT_TEST)
	./$(AXI_PROXY_MT_TEST)

# QEMU <-> /dev/shm/uvm_ram shared RAM consistency test (uses bridge/test_bridge)
bridge/test_bridge: bridge/test_bridge.c $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -O2 -Wall -Wextra -I$(CURDIR)/../shared -o $@ \
		bridge/test_bridge.c $(C_SRCS)

ddr-share: bridge/test_bridge
	python3 ddr_share_test.py

guest/guest.elf: guest/start.S guest/main.c guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start.o
	$(CC_A64) $(A64_CFLAGS) -c guest/main.c -o guest/main.o
	$(LD_LLD) -T guest/link.ld -o guest/guest.elf guest/start.o guest/main.o

guest/irq_test.elf: guest/start.S guest/vectors.S guest/irq_test.c guest/irq_support.h guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start_irq.o
	$(CC_A64) $(A64_CFLAGS) -c guest/vectors.S -o guest/vectors.o
	$(CC_A64) $(A64_CFLAGS) -c guest/irq_test.c -o guest/irq_test.o
	$(LD_LLD) -T guest/link.ld -o guest/irq_test.elf guest/start_irq.o guest/vectors.o guest/irq_test.o

guest/irq_edge.elf: guest/start.S guest/vectors.S guest/irq_test.c guest/irq_support.h guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start_edge.o
	$(CC_A64) $(A64_CFLAGS) -c guest/vectors.S -o guest/vectors_edge.o
	$(CC_A64) $(A64_CFLAGS) -DVCORE_IRQ_EDGE -c guest/irq_test.c -o guest/irq_edge.o
	$(LD_LLD) -T guest/link.ld -o guest/irq_edge.elf guest/start_edge.o guest/vectors_edge.o guest/irq_edge.o

guest/dma_test.elf: guest/start.S guest/vectors.S guest/dma_test.c guest/dma_csr.h guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start_dma.o
	$(CC_A64) $(A64_CFLAGS) -c guest/vectors.S -o guest/vectors_dma.o
	$(CC_A64) $(A64_CFLAGS) -c guest/dma_test.c -o guest/dma_test.o
	$(LD_LLD) -T guest/link.ld -o guest/dma_test.elf guest/start_dma.o guest/vectors_dma.o guest/dma_test.o

guest/dma_vplan_test.elf: guest/start.S guest/vectors.S guest/dma_vplan_test.c guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start_vplan.o
	$(CC_A64) $(A64_CFLAGS) -c guest/vectors.S -o guest/vectors_vplan.o
	$(CC_A64) $(A64_CFLAGS) -c guest/dma_vplan_test.c -o guest/dma_vplan_test.o
	$(LD_LLD) -T guest/link.ld -o guest/dma_vplan_test.elf guest/start_vplan.o guest/vectors_vplan.o guest/dma_vplan_test.o

PERF_MMIO_ITERS ?= 10000
PERF_DMA_ITERS ?= 4
PERF_DMA_SIZE ?= 4096
guest/perf_dma.elf: guest/start.S guest/vectors.S guest/perf_dma.c guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -DPERF_DMA_ITERS=$(PERF_DMA_ITERS) -DPERF_DMA_SIZE=$(PERF_DMA_SIZE) -c guest/start.S -o guest/start_perf_dma.o
	$(CC_A64) $(A64_CFLAGS) -DPERF_DMA_ITERS=$(PERF_DMA_ITERS) -DPERF_DMA_SIZE=$(PERF_DMA_SIZE) -c guest/vectors.S -o guest/vectors_perf_dma.o
	$(CC_A64) $(A64_CFLAGS) -DPERF_DMA_ITERS=$(PERF_DMA_ITERS) -DPERF_DMA_SIZE=$(PERF_DMA_SIZE) -c guest/perf_dma.c -o guest/perf_dma.o
	$(LD_LLD) -T guest/link.ld -o guest/perf_dma.elf guest/start_perf_dma.o guest/vectors_perf_dma.o guest/perf_dma.o

guest/perf_mmio.elf: guest/start.S guest/perf_mmio.c guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -DPERF_MMIO_ITERS=$(PERF_MMIO_ITERS) -c guest/start.S -o guest/start_perf_mmio.o
	$(CC_A64) $(A64_CFLAGS) -DPERF_MMIO_ITERS=$(PERF_MMIO_ITERS) -c guest/perf_mmio.c -o guest/perf_mmio.o
	$(LD_LLD) -T guest/link.ld -o guest/perf_mmio.elf guest/start_perf_mmio.o guest/perf_mmio.o

guest/smp_overlap.elf: guest/smp_overlap.S guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/smp_overlap.S -o guest/smp_overlap.o
	$(LD_LLD) -T guest/link.ld -o guest/smp_overlap.elf guest/smp_overlap.o

tests/smp_responder: tests/smp_responder.c bridge/dpi_bridge.c bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -O2 -Wall -Wextra -I$(CURDIR)/../shared -Ibridge -o $@ tests/smp_responder.c $(C_SRCS)

qemu-smp-overlap-test: guest/smp_overlap.elf tests/smp_responder
	python3 tests/qemu_smp_overlap_test.py

guest: guest/guest.elf guest/irq_test.elf guest/dma_test.elf guest/dma_vplan_test.elf guest/smp_overlap.elf

# Bare-metal guest smoke test: real CPU MMIO loads/stores through the bridge
guest-smoke: guest/guest.elf $(SIMV)
	python3 guest_smoke.py

# Bare-metal interrupt test: GICv3 SPI 48 (INTID 80) + delayed irq via WFI
irq-smoke: guest/irq_test.elf $(SIMV)
	python3 irq_smoke.py

# OpenTitan DMA DUT test: bare-metal guest runs DMA memory-to-memory copy + IRQ
dma-smoke: guest/dma_test.elf $(SIMV_DMA)
	python3 dma_smoke.py

# CPU-side vplan-aligned DMA suite on VCS/QEMU (same guest as Verilator target)
dma-vplan-smoke: guest/dma_vplan_test.elf $(SIMV_DMA)
	DMA_GUEST=$(CURDIR)/guest/dma_vplan_test.elf python3 dma_smoke.py

# DUT toggle-rate analysis: dump DUT-only VCD during dma-smoke and parse it
DMA_VCD ?= /tmp/dma_dut.vcd
DMA_TOGGLE_JSON ?= /tmp/dma_toggle_rate.json
dma-toggle-rate: guest/dma_test.elf $(SIMV_DMA)
	rm -f $(DMA_VCD) $(DMA_TOGGLE_JSON)
	DMA_SIMV_ARGS="+DUMP_VCD +VCD_FILE=$(DMA_VCD)" python3 dma_smoke.py
	python3 toggle_rate.py $(DMA_VCD) --clock aclk --json $(DMA_TOGGLE_JSON)

# Verilator-only validation of DMA integration modules (no VCS / no UVM)
dma-verilator:
	./run_dma_verilator.sh

# Check the actual AXI response for every out-of-window read and write.
dma-guard-verilator-qemu:
	./run_dma_verilator_qemu.sh --guard

# Full QEMU + guest + DMA wrapper test using a Verilator-built non-UVM harness
dma-verilator-qemu: guest/dma_test.elf
	GUEST=$(CURDIR)/guest/dma_test.elf ./run_dma_verilator_qemu.sh

# CPU-side vplan-aligned DMA cases (memory-mode Phase 1) on QEMU + Verilator
dma-vplan-verilator-qemu: guest/dma_vplan_test.elf
	GUEST=$(CURDIR)/guest/dma_vplan_test.elf ./run_dma_verilator_qemu.sh

clean:
	rm -rf csrc csrc_ddr csrc_dma csrc_perf_bridge csrc_axi_master csrc_axi_uvm csrc_axi_checker csrc_signal csrc_vcore_sync \
	       $(SIMV) $(SIMV).daidir $(SIMV_DDR) $(SIMV_DDR).daidir \
	       $(SIMV_DMA) $(SIMV_DMA).daidir $(PERF_BRIDGE_SIMV) $(PERF_BRIDGE_SIMV).daidir \
	       bridge/test_bridge tests/test_reverse_transport tests/test_reverse_async tests/test_abi_negative tests/test_bridge_restart tests/test_bridge_lifecycle \
	       perf/bridge_mock tests/test_abi_order tests/test_axi_proxy_mt tests/signal_mock tests/smp_responder $(SIGNAL_SIMV) $(SIGNAL_SIMV).daidir \
	       $(AXI_MASTER_SIMV) $(AXI_MASTER_SIMV).daidir $(AXI_UVM_SIMV) $(AXI_UVM_SIMV).daidir $(AXI_CHECKER_SIMV) $(AXI_CHECKER_SIMV).daidir $(VCORE_SYNC_SIMV) $(VCORE_SYNC_SIMV).daidir \
	       ucli.key vc_hdrs.h *.vpd *.vcd *.fsdb novas.* verdiLog simv.vdb *.diag \
	       guest/*.o guest/*.elf /dev/shm/uvm_ram /dev/shm/uvm_bridge*

.PHONY: all run smoke guest guest-smoke irq-smoke dma-smoke dma-verilator dma-verilator-qemu dma-guard-verilator-qemu dma-vplan-verilator-qemu bridge-restart-test dma-vplan-smoke dma-toggle-rate ddr-unit ddr-share bridge-selftest dpi-proto-check abi-order-test axi-proxy-mt-test vcore-sync-test perf-bridge perf-run test-functional test-verilator-uvm clean

.PHONY: quantum-faults
quantum-faults: guest/guest.elf guest/irq_edge.elf $(SIMV) bridge-restart-test
	python3 tests/test_quantum.py -v
	VCORE_SIMV=$(abspath $(SIMV)) python3 tests/test_quantum_faults.py -v
	VCORE_SIMV=$(abspath $(SIMV)) VCORE_IRQ_EDGE=1 VCORE_QUANTUM_NS=1000 python3 irq_smoke.py

guest/interval.elf: TIMING_FLAGS = -DINTERVAL_ONLY
guest/timing.elf: TIMING_FLAGS = -DVCORE_IRQ_EDGE
guest/interval.elf guest/timing.elf: guest/start.S guest/vectors.S guest/timing.c guest/irq_support.h guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o $@.start.o
	$(CC_A64) $(A64_CFLAGS) -c guest/vectors.S -o $@.vectors.o
	$(CC_A64) $(A64_CFLAGS) $(TIMING_FLAGS) -c guest/timing.c -o $@.o
	$(LD_LLD) -T guest/link.ld -o $@ $@.start.o $@.vectors.o $@.o

.PHONY: quantum-timing
quantum-timing: guest/interval.elf guest/timing.elf $(SIMV)
	python3 tests/test_timing_checks.py
	VCORE_SIMV=$(abspath $(SIMV)) python3 tests/run_timing.py $(TIMING_ARGS)

guest/reverse.elf: guest/start.S guest/reverse.c guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/reverse_start.o
	$(CC_A64) $(A64_CFLAGS) -c guest/reverse.c -o guest/reverse.o
	$(LD_LLD) -T guest/link.ld -o $@ guest/reverse_start.o guest/reverse.o

tests/test_reverse_transport: tests/test_reverse_transport.c tests/qemu_bin.h $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -Wall -Wextra -O2 -I../shared -Ibridge -o $@ $< $(C_SRCS)

tests/test_reverse_async: tests/test_reverse_async.c tests/qemu_bin.h $(C_SRCS) bridge/dpi_bridge.h ../shared/bridge_abi.h $(HDVSOC_ADDR_MAP_H)
	$(CC) -std=gnu11 -Wall -Wextra -O2 -I../shared -Ibridge -o $@ tests/test_reverse_async.c $(C_SRCS)

.PHONY: reverse-test
reverse-test: tests/test_reverse_transport guest/reverse.elf $(SIMV)
	./tests/test_reverse_transport
	VCORE_SIMV=$(abspath $(SIMV)) python3 tests/test_reverse.py -v

.PHONY: reverse-transport-test incremental-deps-test
incremental-deps-test:
	./tests/test_incremental_deps.sh

reverse-transport-test: tests/test_reverse_transport tests/test_reverse_async
	@test -n "$${QEMU_BIN:-}" && test -x "$$QEMU_BIN" || { echo "ERROR: set QEMU_BIN to an absolute executable path" >&2; exit 1; }
	QEMU_BIN="$$(realpath "$$QEMU_BIN")" ./tests/test_reverse_transport
	QEMU_BIN="$$(realpath "$$QEMU_BIN")" ./tests/test_reverse_async

guest/dma_route.elf: guest/start.S guest/dma_route.c guest/dma_csr.h guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start_route.o
	$(CC_A64) $(A64_CFLAGS) -c guest/dma_route.c -o guest/dma_route.o
	$(LD_LLD) -T guest/link.ld -o $@ guest/start_route.o guest/dma_route.o

.PHONY: dma-route-test dma-route-verilator
dma-route-test: guest/dma_route.elf $(SIMV_DMA)
	DMA_SIMV=$(abspath $(SIMV_DMA)) python3 tests/test_dma_route.py -v

dma-route-verilator: guest/dma_route.elf
	GUEST=$(CURDIR)/guest/dma_route.elf ./run_dma_verilator_qemu.sh --route

guest/dma_sram.elf: guest/start.S guest/vectors.S guest/dma_test.c guest/dma_csr.h guest/link.ld
	$(CC_A64) $(A64_CFLAGS) -c guest/start.S -o guest/start_sram.o
	$(CC_A64) $(A64_CFLAGS) -c guest/vectors.S -o guest/vectors_sram.o
	$(CC_A64) $(A64_CFLAGS) -DDMA_SRAM -c guest/dma_test.c -o guest/dma_sram.o
	$(LD_LLD) -T guest/link.ld -o $@ guest/start_sram.o guest/vectors_sram.o guest/dma_sram.o

.PHONY: dma-sram-verilator-qemu
dma-sram-verilator-qemu:
	./run_dma_verilator_qemu.sh --sram
