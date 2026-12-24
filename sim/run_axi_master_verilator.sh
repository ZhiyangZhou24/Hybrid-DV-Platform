#!/usr/bin/env bash
# AXI2 AXI-04 master protocol + bridge integration regression.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-master-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi2_master_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi2_master_tb.sv" "$HERE/sv/qemu_axi_master.sv" \
  "$HERE/bridge/dpi_bridge.c" -o "$WORK/axi_master_tb" \
  > "$WORK/build.log" 2>&1 || { tail -80 "$WORK/build.log" >&2; exit 1; }
"$WORK/axi_master_tb" | tee "$WORK/run.log"
grep -q 'AXI_MASTER_TEST: PASS' "$WORK/run.log"
"$HERE/run_axi_master_bridge_verilator.sh"
"$HERE/run_axi_master_reset_verilator.sh"
echo "AXI_MASTER_TEST: PASS (protocol matrix + bridge integration + 17 reset scenarios)"
