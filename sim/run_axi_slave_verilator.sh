#!/usr/bin/env bash
# AXI2 AXI-05 slave protocol regression (mock backend, Verilator).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-slave-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_slave_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_slave_tb.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_mock_backend.sv" -o "$WORK/axi_slave_tb" \
  > "$WORK/build.log" 2>&1 || { tail -80 "$WORK/build.log" >&2; exit 1; }
"$WORK/axi_slave_tb" | tee "$WORK/run.log"
grep -q 'AXI_SLAVE_TEST: PASS' "$WORK/run.log"
