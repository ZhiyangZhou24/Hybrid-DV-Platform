#!/usr/bin/env bash
# Verilator-based validation of the DMA integration modules without VCS.
# Builds dma_dut_wrapper (axi2tlul_bridge + tlul_mem_shared + OpenTitan dma)
# with a non-UVM AXI BFM and checks a 64-byte memory-to-memory copy + IRQ.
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
BUILD_DIR="${BUILD_DIR:-${TMPDIR:-/tmp}/dma_verilator}"

if [ -z "${VERILATOR:-}" ]; then
  VERILATOR="$(command -v verilator 2>/dev/null || true)"
fi
if [ -z "${VERILATOR:-}" ]; then
  for p in "$HERE/../../deps/verilator-5.038/bin/verilator" \
           "$HERE/../../.deps/verilator-5.038/bin/verilator" \
           "$HERE/../../../deps/verilator-5.038/bin/verilator" \
           "$HERE/../../../.deps/verilator-5.038/bin/verilator"; do
    if [ -x "$p" ]; then VERILATOR="$p"; break; fi
  done
fi
if [ -z "${VERILATOR:-}" ] || [ ! -x "$VERILATOR" ]; then
  echo "ERROR: verilator not found (set VERILATOR=/path/to/verilator)" >&2
  exit 1
fi
if [ ! -f "$OT_DIR/hw/ip/dma/rtl/dma.sv" ]; then
  echo "ERROR: OT_DIR=$OT_DIR is not an OpenTitan checkout" >&2
  exit 1
fi

rm -f /dev/shm/uvm_ram /dev/shm/uvm_bridge_dma_vtest
truncate -s 1M /dev/shm/uvm_ram
rm -rf "$BUILD_DIR"

RTL_FILES="$(sed "s|^|$OT_DIR/|" "$HERE/../proto/opentitan_dma/rtl_files.txt")"

# shellcheck disable=SC2086
"$VERILATOR" --binary --timing -Wno-fatal --top-module dma_tb \
  -I"$HERE/sv" -I"$OT_DIR/hw/ip/prim/rtl" \
  -CFLAGS "-I$HERE/../shared -I$HERE/bridge" \
  +define+SYNTHESIS \
  $RTL_FILES "$HERE/sv/dma_tb_verilator.sv" "$HERE/bridge/dpi_bridge.c" \
  --Mdir "$BUILD_DIR" > "${BUILD_DIR}.build.log" 2>&1
"$BUILD_DIR/Vdma_tb" | tee "${BUILD_DIR}.run.log"
grep -q "DMA_TB: PASS" "${BUILD_DIR}.run.log"
echo "DMA VERILATOR TEST: PASS"
