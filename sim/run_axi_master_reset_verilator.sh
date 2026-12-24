#!/usr/bin/env bash
# S2-R1-01/S2-R2/S2-R3 Bridge wrapper reset scenarios (17 cases, mock C forward peer).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-master-reset-XXXXXX")"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
            for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
            rm -rf "$WORK"; }
trap cleanup EXIT
select_verilator "$WORK" "$REPO_ROOT"
build_tb() { # tag idw
  local tag="$1" idw="$2"
  mkdir -p "$WORK/obj-$tag"
  "$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
    --top-module axi_master_reset_tb --Mdir "$WORK/obj-$tag" -GIDW="$idw" -I"$HERE/sv" \
    -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
    "$HERE/tests/axi_master_reset_tb.sv" "$HERE/sv/qemu_axi_master.sv" \
    "$HERE/bridge/dpi_bridge.c" -o "$WORK/reset_tb_$tag" > "$WORK/build-$tag.log" 2>&1 || {
      tail -100 "$WORK/build-$tag.log" >&2; exit 1; }
}
build_tb w4 4
build_tb w1 1
cc -std=gnu11 -O2 -Wall -Wextra -I"$REPO_ROOT/shared" \
  "$HERE/tests/axi_master_reset_peer.c" -o "$WORK/reset_peer"
run_scenario() { # tag n
  local tag="$1" n="$2" shm="$WORK/bridge-$n"
  stdbuf -oL timeout 20 "$WORK/reset_tb_$tag" "+DPI_SHM=$shm" "+SCENARIO=$n" \
    > "$WORK/tb-$n.log" 2>&1 &
  local tbpid=$!; PIDS+=("$tbpid")
  for i in $(seq 1 300); do
    grep -q 'AXI_MASTER_RESET_READY' "$WORK/tb-$n.log" 2>/dev/null && break
    kill -0 "$tbpid" 2>/dev/null || { cat "$WORK/tb-$n.log" >&2; exit 1; }
    sleep 0.02
  done
  local prc=0 trc=0
  set +e
  timeout 10 "$WORK/reset_peer" --scenario "$n" "$shm" > "$WORK/peer-$n.log" 2>&1
  prc=$?
  wait "$tbpid"; trc=$?
  set -e
  PIDS=()
  cat "$WORK/peer-$n.log"
  cat "$WORK/tb-$n.log"
  if [ "$prc" != 0 ] || [ "$trc" != 0 ] ||
     ! grep -q "AXI_MASTER_RESET_PEER: PASS scenario=$n" "$WORK/peer-$n.log" ||
     ! grep -q "AXI_MASTER_RESET_TB: PASS scenario=$n " "$WORK/tb-$n.log"; then
    echo "AXI_MASTER_RESET: FAIL scenario=$n peer_rc=$prc tb_rc=$trc" >&2
    exit 1
  fi
  echo "AXI_MASTER_RESET: PASS scenario=$n"
}
for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do run_scenario w4 "$n"; done
for n in 16 17; do run_scenario w1 "$n"; done
echo "AXI_MASTER_RESET: PASS (17/17 reset/cancel/complete/session-fault/late/new-session/edge/same-id-overlap/cross-master/stale-set/exhaustion-wrap)"
