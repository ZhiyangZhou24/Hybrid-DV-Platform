#!/usr/bin/env bash
# AXI-15 explicit direct shared-RAM backend regression (DPI RAM map, no QEMU/Linux).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi15-direct-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
truncate -s 64K "$WORK/ram.bin"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_direct_ram_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_direct_ram_tb.sv" "$HERE/sv/axi_direct_ram_backend.sv" \
  "$HERE/bridge/dpi_bridge.c" -o "$WORK/axi_direct_ram_tb" \
  > "$WORK/build.log" 2>&1 || { tail -120 "$WORK/build.log" >&2; exit 1; }
"$WORK/axi_direct_ram_tb" "+SHM=$WORK/bridge" "+RAM=$WORK/ram.bin" \
  > "$WORK/run.log" 2>&1 || { cat "$WORK/run.log" >&2; exit 1; }
cat "$WORK/run.log"
grep -q 'AXI15_DIRECT_RAM_TEST: PASS' "$WORK/run.log"
python3 - "$WORK/ram.bin" <<'PY'
import sys
b=open(sys.argv[1],'rb').read()
exp=bytes.fromhex('f0debc9a78563412') # 0x123456789abcdef0 little-endian at offset 0x80
assert b[0x80:0x88] == exp, (b[0x80:0x88].hex(), exp.hex())
print('AXI15_RAM_FILE_CHECK: PASS offset=0x80 data=0x123456789abcdef0')
PY
