#!/usr/bin/env bash
# Rebuild and run the minimal OpenTitan DMA feasibility prototypes (VCS).
# Usage: OT_DIR=/path/to/opentitan ./run_proto.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
if [ -z "${OT_DIR:-}" ]; then
  for _cand in "$HERE/../../../../opentitan" "$HERE/../../../opentitan" "$HERE/../../opentitan"; do
    if [ -f "$_cand/hw/ip/dma/rtl/dma.sv" ]; then
      OT_DIR="$(cd "$_cand" && pwd -P)"
      break
    fi
  done
  OT_DIR="${OT_DIR:-$HERE/../../../../opentitan}"
  unset _cand
fi
BUILD_DIR="${BUILD_DIR:-${TMPDIR:-/tmp}/opentitan_dma_proto}"

if [ ! -f "$OT_DIR/hw/ip/dma/rtl/dma.sv" ]; then
  echo "ERROR: OT_DIR does not look like an OpenTitan checkout: $OT_DIR" >&2
  exit 1
fi

mkdir -p "$BUILD_DIR"
sed "s|^|$OT_DIR/|" "$HERE/rtl_files.txt" > "$BUILD_DIR/rtl_files.f"
cd "$BUILD_DIR"

for tb in dma_csr_tb dma_copy_tb; do
  echo "=== building $tb ==="
  vcs -full64 -sverilog -assert svaext -timescale=1ns/1ps \
      +incdir+"$OT_DIR/hw/ip/prim/rtl" \
      -f rtl_files.f "$HERE/${tb}.sv" -top "$tb" -o "simv_${tb}" \
      > "${tb}_build.log" 2>&1
  echo "=== running $tb ==="
  "./simv_${tb}" | tee "${tb}_run.log"
done

grep -q "CSR TEST PASS" dma_csr_tb_run.log
grep -q "DMA COPY TEST PASS" dma_copy_tb_run.log
echo "OPEN-TITAN DMA PROTOTYPE: PASS"
