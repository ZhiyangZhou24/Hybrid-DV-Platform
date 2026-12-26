# Hybrid-DV-Platform top-level build and verification entry points.
# Source env.sh for a complete workspace environment (HDVP_WORKSPACE_ROOT,
# external deps/build, Linux images, toolchain).  The checked-in targets also
# work from a fresh clone for source/submodule/QEMU bring-up.
export OT_DIR ?= $(CURDIR)/third_party/opentitan
export QEMU_BIN ?= $(CURDIR)/build/qemu/build/qemu-system-aarch64
export UVM_CACHE_DIR ?= $(CURDIR)/build/cache
export CC_A64 ?= clang
export LD_LLD ?= $(shell command -v ld.lld 2>/dev/null || echo ld.lld)
NEG_OUT ?=

.PHONY: check check-full deps prepare-qemu qemu dma bridge-selftest validator l0 platform-check policy-consistency incremental-deps-test reverse-transport reverse-async reverse-async-qemu reverse-async-negatives axi-sprint1-check axi-interface-check axi-master-test axi-slave-test axi-backend-test axi-bidir-test axi-random-test axi-sprint2-check axi-soc-test axi-example-test axi-concurrency-check axi-linux-test axi-sprint3-check axi-soc-mmio-test axi-core-test axi-core-process-test axi-vcs-test axi-vcs-negatives axi19-multi-irq-test axi-platform-multi-dut-test qemu-irq-race-test abi-v4-test axi13-burst-test axi14-multi-outstanding-test axi15-direct-ram-test axi16-differential-test axi17-multi-port-test axi12-17-check axi-core-check axi-linux-early-exit-test axi-instance-isolation-test axi18-real-multi-test clean

check:
	$(MAKE) -C sim bridge/test_bridge
	@set -eu; d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; sim/bridge/test_bridge --shm "$$d/bridge" --selftest
	@set -eu; d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; OUTDIR="$$d/validator" bash linux-driver/tests/test_log_validator.sh

check-full:
	./scripts/verify-workspace.sh --full

deps:
	git submodule update --init -- third_party/qemu third_party/opentitan

prepare-qemu:
	./scripts/prepare-qemu.sh

qemu: prepare-qemu
	cd build/qemu && ./configure --target-list=aarch64-softmmu --disable-docs --disable-werror --python=/usr/bin/python3
	ninja -C build/qemu/build qemu-system-aarch64

dma:
	$(MAKE) -C sim dma-sram-verilator-qemu

bridge-selftest:
	$(MAKE) -C sim bridge/test_bridge
	@set -eu; d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; sim/bridge/test_bridge --shm "$$d/bridge" --selftest

validator:
	@set -eu; d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; OUTDIR="$$d/validator" bash linux-driver/tests/test_log_validator.sh

l0:
	$(MAKE) -C sim bridge/test_bridge tests/test_abi_negative tests/test_abi_order \
		tests/test_bridge_restart tests/test_bridge_lifecycle tests/test_axi_proxy_mt \
		tests/signal_mock tests/smp_responder
	cd sim && python3 tests/run_tests.py --case ABI-SELFTEST-01 --case ABI-NEG-01 \
		--case ABI-ORDER-01 --case BRIDGE-RESTART-01 --case BRIDGE-LIFECYCLE-01 \
		--case SMOKE-CHECKS-01 --case AXI-PROXY-MT-01

platform-check:
	python3 scripts/gen-address-map.py --check
	python3 sim/tests/test_platform_address.py -v

# Formal dynamic Python/C/SV address-policy consistency (72 vectors) and
# incremental dependency rebuild proof for every binary using the map header.
policy-consistency:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	VERILATOR="$(abspath $(VERILATOR))" python3 sim/tests/policy_consistency.py

incremental-deps-test:
	./sim/tests/test_incremental_deps.sh

# VCS-independent reverse transport regression (HDVP-AXI Sprint 1 / AXI-06):
# always pass an absolute executable QEMU_BIN and fail immediately if absent.
reverse-transport:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(abspath $(QEMU_BIN)) (set QEMU_BIN or run make qemu)" >&2; exit 1; }
	$(MAKE) -C sim tests/test_reverse_transport tests/test_reverse_async
	QEMU_BIN="$(abspath $(QEMU_BIN))" ./sim/tests/test_reverse_transport
	QEMU_BIN="$(abspath $(QEMU_BIN))" ./sim/tests/test_reverse_async

reverse-async:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_reverse_async_verilator.sh

reverse-async-qemu:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	./sim/run_reverse_async_qemu.sh

reverse-async-negatives:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/tests/test_reverse_async_qemu_negatives.sh $(if $(NEG_OUT),$(NEG_OUT))

axi-sprint1-check: platform-check policy-consistency incremental-deps-test reverse-transport reverse-async reverse-async-qemu reverse-async-negatives

# Sprint 2 AXI-03/04/05/07/08 and AXI2 verification entry points.
axi-interface-check:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_interface_verilator.sh

axi-master-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_master_verilator.sh

axi-slave-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_slave_verilator.sh

axi-backend-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_backend_verilator.sh
	./sim/run_axi_backend_fault_verilator.sh

axi-bidir-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_bidir_verilator.sh

axi-random-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_random_verilator.sh

axi-sprint2-check: axi-interface-check axi-master-test axi-slave-test axi-backend-test axi-bidir-test axi-random-test

axi-soc-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi_soc_verilator.sh

axi-example-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./examples/bidirectional_axi/run_axi_dma_example_verilator.sh

axi-concurrency-check: axi-bidir-test axi-soc-test axi-master-test axi-backend-test axi-example-test reverse-transport reverse-async reverse-async-qemu
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	$(MAKE) -C sim qemu-smp-overlap-test
	./sim/tests/test_axi_peer_exit_negative.sh

axi-linux-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./examples/bidirectional_axi/linux/run_linux_axi11_test.sh

axi-sprint3-check: axi-soc-test axi-example-test axi-concurrency-check axi-linux-test

# CORE-01 real Linux guest early-poweroff negative (requires kernel assets;
# separate from axi-core-check so the default core regression stays asset-free).
axi-linux-early-exit-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(abspath $(QEMU_BIN))" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./examples/bidirectional_axi/linux/test_linux_early_exit.sh

# CORE-03 qemu_soc reverse RAM/MMIO whitelist+deny matrix on real paused QEMU.
axi-soc-mmio-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(abspath $(QEMU_BIN))" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi_soc_mmio_verilator.sh

# CORE-02 qemu_soc integration matrix (mock peer, no Linux assets).
axi-core-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi_core_verilator.sh

# AXI-19 multi-line IRQ bridge unit + real QEMU GICv3 integration (4 lines).
axi19-multi-irq-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_axi19_multi_irq_verilator.sh
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	./sim/run_axi19_real_irq_verilator.sh
	./sim/tests/test_axi19_parallel_isolation.sh
	python3 sim/tests/test_axi19_config_matrix.py
	QEMU_BIN="$(abspath $(QEMU_BIN))" python3 sim/tests/test_qemu_irq_race.py

# AXI-12..17 feature development tests (C header ABI v4 + Verilator BFMs).
abi-v4-test:
	$(MAKE) -C sim tests/test_abi_v4
	./sim/tests/test_abi_v4

axi13-burst-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi13_burst_verilator.sh

axi14-multi-outstanding-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi14_multi_outstanding_verilator.sh

axi15-direct-ram-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi15_direct_ram_verilator.sh

axi16-differential-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi16_differential_verilator.sh

axi17-multi-port-test:
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	./sim/run_axi17_multi_port_verilator.sh

axi12-17-check: abi-v4-test axi13-burst-test axi14-multi-outstanding-test \
	axi15-direct-ram-test axi16-differential-test axi17-multi-port-test

# PLAT-03: default observer=off, 2-vCPU concurrent MMIO vs IRQ timer/BH race.
qemu-irq-race-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(abspath $(QEMU_BIN))" >&2; exit 1; }
	QEMU_BIN="$(abspath $(QEMU_BIN))" python3 sim/tests/test_qemu_irq_race.py

# P0 standard multi-DUT entry: same qemu_soc/qemu_soc_if/launch flow,
# switching DUT wiring (soc/dma) and platform config (default/alt).
axi-platform-multi-dut-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(QEMU_BIN)" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(VERILATOR)" >&2; exit 1; }
	./sim/run_platform_multi_dut_verilator.sh soc
	./sim/run_platform_multi_dut_verilator.sh dma
	./sim/run_platform_multi_dut_verilator.sh soc platform/address-map-alt.json
	./sim/run_platform_multi_dut_verilator.sh dma platform/address-map-alt.json

# CORE-01 supervisor positive/negative lifecycle tests (fake pair, no assets).
axi-core-process-test:
	python3 sim/tests/test_sim_supervisor.py

# AXI-18/H01 multi-instance isolation and exclusive path ownership (no QEMU/Linux assets).
axi-instance-isolation-test:
	python3 sim/tests/test_axi18_instance_isolation.py

# AXI-18 real two-instance QEMU + SV/Verilator cosim integration.
axi18-real-multi-test:
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(abspath $(QEMU_BIN))" >&2; exit 1; }
	@test -x "$(abspath $(VERILATOR))" || { echo "ERROR: VERILATOR not executable: $(abspath $(VERILATOR))" >&2; exit 1; }
	@VERILATOR="$(abspath $(VERILATOR))" QEMU_BIN="$(abspath $(QEMU_BIN))" CC_A64="$(CC_A64)" LD_LLD="$(LD_LLD)" python3 sim/tests/axi18_real_multi_test.py

# CORE-04 VCS/UVM entry: BLOCKED with explicit pending list when VCS/UVM absent.
axi-vcs-test:
	./sim/vcs/verify_vcs_axi_core.sh

# CORE-04 VCS-07 negative validation using real VCS (missing marker/wrong seq/forced exit).
axi-vcs-negatives:
	./sim/vcs/test_vcs_axi_core_negatives.sh

# Platform-core regression: reusable Sprint2/concurrency dependencies plus
# process-exit negatives and qemu_soc core/MMIO tests.  Does not require Linux
# kernel/initramfs assets; Linux launch negative is axi-linux-early-exit-test.
axi-core-check: platform-check policy-consistency incremental-deps-test \
	axi-sprint2-check reverse-transport reverse-async reverse-async-qemu reverse-async-negatives \
	axi-soc-test axi-example-test axi-soc-mmio-test axi-core-test axi-core-process-test axi-instance-isolation-test axi18-real-multi-test axi-vcs-test axi19-multi-irq-test axi-platform-multi-dut-test axi12-17-check
	@test -x "$(abspath $(QEMU_BIN))" || { echo "ERROR: QEMU_BIN not executable: $(abspath $(QEMU_BIN))" >&2; exit 1; }
	$(MAKE) -C sim qemu-smp-overlap-test
	./sim/tests/test_axi_peer_exit_negative.sh

clean:
	$(MAKE) -C sim clean
