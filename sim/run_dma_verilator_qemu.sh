#!/usr/bin/env bash
# Full QEMU + OpenTitan DMA integration test using a Verilator-built
# non-UVM harness in place of simv (for environments without VCS).
#
#   guest/dma_test.elf configures the DMA over axi-proxy MMIO, performs a
#   256-byte memory-to-memory copy through tlul_mem_shared -> /dev/shm/uvm_ram,
#   waits for the dma_done IRQ (GICv3 SPI 48 / INTID 80), checks data.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
if [ -z "${OT_DIR:-}" ]; then
  OT_DIR="$REPO_ROOT/third_party/opentitan"
fi
if [ -z "${QEMU_BIN:-}" ]; then
  QEMU_BIN="$REPO_ROOT/build/qemu/build/qemu-system-aarch64"
fi
QEMU="${QEMU_BIN}"
GUEST="${GUEST:-$HERE/guest/dma_test.elf}"
if [ -n "${UVM_CACHE_DIR:-}" ]; then
  BUILD_DIR="${BUILD_DIR:-$UVM_CACHE_DIR/qemu-sv-vcore/dma}"
else
  BUILD_DIR="${BUILD_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/qemu-sv-vcore/dma}"
fi
extra_flags=()
if [[ "${1:-}" == --sram ]]; then
  extra_flags=(+define+DMA_SRAM)
  GUEST="$HERE/guest/dma_sram.elf"
  make -C "$HERE" guest/dma_sram.elf
  export DMA_SRAM_TEST=1
  BUILD_DIR="$BUILD_DIR-sram"
fi
source "$HERE/verilator_env.sh"
if [ ! -x "$QEMU" ]; then
  echo "ERROR: qemu binary not found: $QEMU (set QEMU_BIN=...)" >&2
  exit 1
fi
if [ ! -f "$OT_DIR/hw/ip/dma/rtl/dma.sv" ]; then
  echo "ERROR: OT_DIR=$OT_DIR is not an OpenTitan checkout" >&2
  exit 1
fi
if [ ! -f "$GUEST" ]; then
  ( cd "$HERE" && make guest/dma_test.elf )
fi

# Recheck source/header dependencies even if a previous model exists.
# Serialize builds in the same cache. Runtime files are unique per smoke run.
mkdir -p "$BUILD_DIR"
BUILD_DIR=$(realpath "$BUILD_DIR")
mapfile -t rtl < <(sed "s|^|$OT_DIR/|" "$HERE/../proto/opentitan_dma/rtl_files.txt")
(
  flock 9
  select_verilator "$BUILD_DIR" "$(realpath "$HERE/../..")"
  "$VERILATOR" --binary --timing --timescale 1ns/1ps -Wno-fatal --top-module dma_qemu_tb \
    -I"$HERE/sv" -I"$OT_DIR/hw/ip/prim/rtl" \
    -CFLAGS "-I$HERE/../shared -I$HERE/bridge" \
    +define+SYNTHESIS "${extra_flags[@]}" "${rtl[@]}" "$HERE/sv/dma_qemu_tb.sv" \
    "$HERE/bridge/dpi_bridge.c" --Mdir "$BUILD_DIR" > "$BUILD_DIR/build.log" 2>&1 || {
      tail -n 40 "$BUILD_DIR/build.log" >&2
      exit 1
    }
  python3 "$HERE/check_dpi_protos.py" "$BUILD_DIR/Vdma_qemu_tb__Dpi.h"
) 9>"$BUILD_DIR/build.lock"

export QEMU_BIN="$QEMU"
# Dedicated standalone-Verilator model path; explicitly provided user value
# wins (MIG-R1-02). Never relies on global DMA_SIMV from env.sh.
VERILATOR_MODEL="${DMA_VERILATOR_SIMV:-$BUILD_DIR/Vdma_qemu_tb}"
if [ ! -x "$VERILATOR_MODEL" ]; then
  echo "ERROR: standalone Verilator model not found/executable: $VERILATOR_MODEL" >&2
  exit 1
fi
if [[ "${1:-}" == --route ]]; then
  exec env -u DMA_SIMV DMA_STANDALONE=1 DMA_VERILATOR_SIMV="$VERILATOR_MODEL" \
    python3 "$HERE/tests/test_dma_route.py" -v
fi
if [[ "${1:-}" == --guard ]]; then
  exec python3 "$HERE/tests/dma_csr_guard_test.py" --verilator "$VERILATOR_MODEL"
fi
env -u DMA_SIMV DMA_VERILATOR_SIMV="$VERILATOR_MODEL" DMA_GUEST="$GUEST" \
  python3 "$HERE/dma_smoke.py" --verilator
echo "DMA VERILATOR QEMU TEST: PASS"
