#!/usr/bin/env bash
# AXI-13 INCR burst regression (qemu_axi_slave + mock RAM, no QEMU/Linux).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi13-burst-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_burst_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  "$HERE/tests/axi_burst_tb.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_mock_backend.sv" -o "$WORK/axi_burst_tb" \
  > "$WORK/build.log" 2>&1 || { tail -120 "$WORK/build.log" >&2; exit 1; }
"$WORK/axi_burst_tb" > "$WORK/run.log" 2>&1 || {
  cat "$WORK/run.log" >&2; exit 1;
}
cat "$WORK/run.log"
grep -q 'AXI_BURST_TEST: PASS' "$WORK/run.log"
