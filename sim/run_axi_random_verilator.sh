#!/usr/bin/env bash
# AXI2-F reproducible random/stress regression (3 seeds, independent model).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-random-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_random_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_random_tb.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_mock_backend.sv" -o "$WORK/axi_random_tb" \
  > "$WORK/build.log" 2>&1 || { tail -80 "$WORK/build.log" >&2; exit 1; }
for seed in 1 305419896 123456789; do
  "$WORK/axi_random_tb" "+SEED=$seed" "+TXNS=250" > "$WORK/run-$seed.log" 2>&1 || {
    cat "$WORK/run-$seed.log" >&2; exit 1; }
  cat "$WORK/run-$seed.log"
  grep -q "AXI_RANDOM_TEST: PASS seed=$seed " "$WORK/run-$seed.log"
done
echo "AXI_RANDOM_TEST: PASS (3 reproducible seeds, 250 txns each, byte-model checked)"
