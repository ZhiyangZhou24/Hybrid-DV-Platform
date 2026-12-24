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

.PHONY: check check-full deps prepare-qemu qemu dma bridge-selftest validator l0 platform-check policy-consistency incremental-deps-test reverse-transport reverse-async reverse-async-qemu reverse-async-negatives axi-sprint1-check axi-interface-check axi-master-test axi-slave-test axi-backend-test axi-bidir-test axi-random-test axi-sprint2-check clean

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

clean:
	$(MAKE) -C sim clean
