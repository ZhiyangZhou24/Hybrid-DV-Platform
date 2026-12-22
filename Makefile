export OT_DIR ?= $(CURDIR)/third_party/opentitan
export QEMU_BIN ?= $(CURDIR)/build/qemu/build/qemu-system-aarch64
export UVM_CACHE_DIR ?= $(CURDIR)/build/cache
.PHONY: check deps prepare-qemu qemu dma
check:
	$(MAKE) -C sim bridge/test_bridge
	@set -eu; d=$$(mktemp -d); trap 'rm -rf "$$d"' EXIT; sim/bridge/test_bridge --shm "$$d/bridge" --selftest
	bash linux-driver/tests/test_log_validator.sh
deps:
	git submodule update --init -- third_party/qemu third_party/opentitan
prepare-qemu:
	./scripts/prepare-qemu.sh
qemu: prepare-qemu
	cd build/qemu && ./configure --target-list=aarch64-softmmu --disable-docs --disable-werror --python=/usr/bin/python3
	ninja -C build/qemu/build qemu-system-aarch64
dma:
	$(MAKE) -C sim dma-sram-verilator-qemu
