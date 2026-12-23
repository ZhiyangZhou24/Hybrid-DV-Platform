# Hybrid-DV-Platform top-level build and verification entry points.
# Source env.sh for a complete workspace environment (HDVP_WORKSPACE_ROOT,
# external deps/build, Linux images, toolchain).  The checked-in targets also
# work from a fresh clone for source/submodule/QEMU bring-up.
export OT_DIR ?= $(CURDIR)/third_party/opentitan
export QEMU_BIN ?= $(CURDIR)/build/qemu/build/qemu-system-aarch64
export UVM_CACHE_DIR ?= $(CURDIR)/build/cache

.PHONY: check check-full deps prepare-qemu qemu dma bridge-selftest validator l0 clean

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

clean:
	$(MAKE) -C sim clean
