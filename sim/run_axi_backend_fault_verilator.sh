#!/usr/bin/env bash
# AXI2 backend protocol-fault and timeout/abort regression (mock reverse peer)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-backend-fault-XXXXXX")"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
            for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
            rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_backend_fault_tb --Mdir "$WORK/obj" \
  -I"$HERE/sv" -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_backend_fault_tb.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_qemu_backend.sv" "$HERE/bridge/dpi_bridge.c" \
  -o "$WORK/axi_backend_fault_tb" > "$WORK/build.log" 2>&1 || {
    tail -80 "$WORK/build.log" >&2; exit 1; }
cc -std=gnu11 -O2 -Wall -Wextra -I"$REPO_ROOT/shared" \
  "$HERE/tests/axi_backend_peer.c" -o "$WORK/peer"
run_case() { # tag peer-arg timeout
  local tag="$1" parg="$2" tmo="$3"
  local shm="$WORK/bridge-$tag"
  stdbuf -oL "$WORK/axi_backend_fault_tb" "+DPI_SHM=$shm" \
    "+TIMEOUT_CYCLES=$tmo" > "$WORK/tb-$tag.log" 2>&1 &
  local tbpid=$!; PIDS+=("$tbpid")
  for i in $(seq 1 200); do
    grep -q 'AXI_BACKEND_FAULT_READY' "$WORK/tb-$tag.log" 2>/dev/null && break
    kill -0 "$tbpid" 2>/dev/null || { cat "$WORK/tb-$tag.log" >&2; exit 1; }
    sleep 0.02
  done
  "$WORK/peer" "$shm" $parg > "$WORK/peer-$tag.log" 2>&1 &
  local ppid=$!; PIDS+=("$ppid")
  wait "$tbpid"; local rc=$?
  kill "$ppid" 2>/dev/null || true
  wait "$ppid" 2>/dev/null || true
  cat "$WORK/peer-$tag.log" 2>/dev/null || true
  cat "$WORK/tb-$tag.log"
  grep -q "AXI_BACKEND_FAULT: PASS timeout_cycles=$tmo" "$WORK/tb-$tag.log"
  return "$rc"
}
run_case wrong_seq --wrong-seq 0
run_case timeout --no-response 8
echo "AXI_BACKEND_FAULT: PASS (wrong-seq fault + timeout/abort fault)"
