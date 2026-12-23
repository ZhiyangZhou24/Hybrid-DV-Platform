#!/usr/bin/env bash
# Verilator-based validation of the DMA integration modules without VCS.
# Builds dma_dut_wrapper (axi2tlul_bridge + tlul_mem_shared + OpenTitan dma)
# with a non-UVM AXI BFM and checks a 64-byte memory-to-memory copy + IRQ.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
if [ -z "${OT_DIR:-}" ]; then
  OT_DIR="$REPO_ROOT/third_party/opentitan"
fi
BUILD_DIR="${BUILD_DIR:-${TMPDIR:-/tmp}/dma_verilator}"

if [ -z "${VERILATOR:-}" ]; then
  VERILATOR="$(command -v verilator 2>/dev/null || true)"
fi
if [ -z "${VERILATOR:-}" ]; then
  for p in "$REPO_ROOT/../deps/verilator-5.038/bin/verilator" \
           "$REPO_ROOT/deps/verilator-5.038/bin/verilator" \
           "$REPO_ROOT/.deps/verilator-5.038/bin/verilator"; do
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
