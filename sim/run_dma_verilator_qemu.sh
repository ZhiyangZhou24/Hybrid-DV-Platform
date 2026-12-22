#!/usr/bin/env bash
# Full QEMU + OpenTitan DMA integration test using a Verilator-built
# non-UVM harness in place of simv (for environments without VCS).
#
#   guest/dma_test.elf configures the DMA over axi-proxy MMIO, performs a
#   256-byte memory-to-memory copy through tlul_mem_shared -> /dev/shm/uvm_ram,
#   waits for the dma_done IRQ (GICv3 SPI 48 / INTID 80), checks data.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
# Load standard workspace environment only when its logical workspace resolves
# to this physical package (MIG-R1-01 package isolation; explicit env wins).
pkgroot="$(cd "$HERE/.." && pwd -P)"
_uvm_workspace_env_loaded=0
_uvm_scan_dir="$HERE"
for _uvm_i in 1 2 3 4 5; do
  if [ -f "$_uvm_scan_dir/env.sh" ] && grep -q "UVM/QEMU co-simulation workspace environment" "$_uvm_scan_dir/env.sh" 2>/dev/null; then
    _uvm_cosim_real="$(readlink -f "$_uvm_scan_dir/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ -n "$_uvm_cosim_real" ] && [ "$_uvm_cosim_real" = "$pkgroot" ]; then
      # shellcheck disable=SC1090
      source "$_uvm_scan_dir/env.sh"
      _uvm_workspace_env_loaded=1
      break
    fi
  fi
  _uvm_scan_dir="$(dirname "$_uvm_scan_dir")"
done
if [ "$_uvm_workspace_env_loaded" = 1 ]; then
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded
else
  if [ -n "${UVM_ENV_ROOT:-}" ]; then
    _uvm_amb_cosim="$(readlink -f "$UVM_ENV_ROOT/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ "$_uvm_amb_cosim" != "$pkgroot" ]; then
      echo "ERROR: inherited workspace environment from $UVM_ENV_ROOT does not match this package ($pkgroot); start a clean shell or source this workspace's env.sh" >&2
      exit 1
    fi
  fi
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded _uvm_amb_cosim
fi
if [ -z "${OT_DIR:-}" ]; then
  if [ -d "$HERE/../../opentitan/hw/ip/dma" ]; then
    OT_DIR="$(cd "$HERE/../../opentitan" && pwd -P)"
  elif [ -d "$HERE/../../../opentitan/hw/ip/dma" ]; then
    OT_DIR="$(cd "$HERE/../../../opentitan" && pwd -P)"
  else
    OT_DIR="$(cd "$HERE/../../.." && pwd -P)/opentitan"
  fi
fi
if [ -z "${QEMU_BIN:-}" ]; then
  if [ -x "$HERE/../../qemu/build/qemu-system-aarch64" ]; then
    QEMU_BIN="$HERE/../../qemu/build/qemu-system-aarch64"
  else
    QEMU_BIN="$HERE/../../../worktrees/qemu-uvm/build/qemu-system-aarch64"
  fi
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
