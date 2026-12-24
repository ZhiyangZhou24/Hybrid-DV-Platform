#!/usr/bin/env bash
# AXI2 Master/Bridge integration: qemu_axi_master + mock forward peer.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-master-bridge-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
build() { # tag add_base
  local tag="$1" add="$2"
  "$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
    --top-module axi_master_bridge_tb --Mdir "$WORK/obj-$tag" \
    -GTEST_ADD_BASE=$add "-GTEST_BASE=64'h0000000040000000" \
    -I"$HERE/sv" -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
    "$HERE/tests/axi_master_bridge_tb.sv" "$HERE/sv/qemu_axi_master.sv" \
    "$HERE/bridge/dpi_bridge.c" -o "$WORK/master_$tag" > "$WORK/build-$tag.log" 2>&1 || {
      tail -60 "$WORK/build-$tag.log" >&2; exit 1; }
  "${CC:-cc}" -std=gnu11 -O2 -Wall -Wextra -I"$REPO_ROOT/shared" \
    "$HERE/tests/axi_master_peer.c" -o "$WORK/peer"
  local shm="$WORK/bridge-$tag"
  stdbuf -oL "$WORK/master_$tag" "+DPI_SHM=$shm" > "$WORK/tb-$tag.log" 2>&1 &
  local tbpid=$!
  for i in $(seq 1 200); do
    grep -q 'AXI_MASTER_BRIDGE_READY' "$WORK/tb-$tag.log" 2>/dev/null && break
    kill -0 "$tbpid" 2>/dev/null || { cat "$WORK/tb-$tag.log" >&2; exit 1; }
    sleep 0.02
  done
  "$WORK/peer" "$shm" > "$WORK/peer-$tag.log" 2>&1 || {
    cat "$WORK/peer-$tag.log" >&2; cat "$WORK/tb-$tag.log" >&2; kill "$tbpid" 2>/dev/null || true; exit 1; }
  wait "$tbpid"
  cat "$WORK/peer-$tag.log"
  cat "$WORK/tb-$tag.log"
  grep -q 'AXI_MASTER_PEER: PASS' "$WORK/peer-$tag.log"
  grep -q "AXI_MASTER_BRIDGE_TB: PASS (add_base=$add " "$WORK/tb-$tag.log"
  grep -q 'VCORE_FINISH code=0' "$WORK/tb-$tag.log"
}
build offset 0
build base 1
echo "AXI_MASTER_BRIDGE: PASS (offset mode + base mode)"
