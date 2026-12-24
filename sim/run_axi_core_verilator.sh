#!/usr/bin/env bash
# CORE-02 qemu_soc integration matrix (no Linux assets needed):
# nested forward-wait/reverse-serve, reverse R/B backpressure, reverse queue
# busy rejection+recovery, forward reset/ID exhaustion/stale drop condition,
# reverse in-flight reset fault isolation, peer exit timeout/abort + restart.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-core-XXXXXX")"
PIDS=()
cleanup() { for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
            for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
            rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj-base"
select_verilator "$WORK" "$REPO_ROOT"
CC_BIN="${CC:-cc}"
SRC=("$HERE/tests/axi_soc_core_tb.sv" "$HERE/sv/qemu_soc.sv"
     "$HERE/sv/qemu_axi_master.sv" "$HERE/sv/qemu_axi_slave.sv"
     "$HERE/sv/axi_qemu_backend.sv" "$HERE/bridge/dpi_bridge.c")
build_tb() { # tag extra
  local tag="$1" extra="${2:-}"
  "$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
    --top-module axi_soc_core_tb --Mdir "$WORK/obj-$tag" $extra \
    -I"$HERE/sv" -I"$HERE/tests" \
    -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
    "${SRC[@]}" -o "$WORK/core_tb_$tag" > "$WORK/build-$tag.log" 2>&1 || {
      tail -100 "$WORK/build-$tag.log" >&2; exit 1; }
}
build_tb base
build_tb w1 "-GIDW=1"
build_tb timeout "-GCORE_TIMEOUT=4"
"$CC_BIN" -std=gnu11 -O2 -Wall -Wextra -I"$REPO_ROOT/shared" \
  "$HERE/tests/axi_core_peer.c" -o "$WORK/peer"

run_case() { # tag scenario peer_scenario
  local tag="$1" scen="$2" pscen="$3"
  local d="$WORK/run-$scen"; mkdir -p "$d/sync" "$d/logs"
  rm -f "$d/sync"/*
  stdbuf -oL "$WORK/core_tb_$tag" "+DPI_SHM=$d/shm" "+SYNC_DIR=$d/sync" \
    "+SCENARIO=$scen" > "$d/logs/tb.log" 2>&1 &
  local tb=$!; PIDS+=("$tb")
  for i in $(seq 1 300); do
    grep -q 'AXI_CORE_READY' "$d/logs/tb.log" 2>/dev/null && break
    kill -0 "$tb" 2>/dev/null || { cat "$d/logs/tb.log" >&2; return 1; }
    sleep 0.02
  done
  grep -q 'AXI_CORE_READY' "$d/logs/tb.log" || { cat "$d/logs/tb.log" >&2; return 1; }
  set +e
  timeout 15 "$WORK/peer" --scenario "$pscen" --sync-dir "$d/sync" "$d/shm" \
    > "$d/logs/peer.log" 2>&1
  local prc=$?
  wait "$tb"; local trc=$?
  set -e
  PIDS=()
  cat "$d/logs/peer.log"
  cat "$d/logs/tb.log"
  [ "$prc" = 0 ] && [ "$trc" = 0 ] || {
    echo "AXI_CORE: FAIL scenario=$scen peer_rc=$prc tb_rc=$trc" >&2; return 1; }
  grep -Fq "AXI_CORE_PEER:$pscen PASS" "$d/logs/peer.log" || {
    echo "AXI_CORE: FAIL missing peer PASS marker scenario=$scen" >&2; return 1; }
  grep -Fq "AXI_CORE:$pscen PASS" "$d/logs/tb.log" || {
    echo "AXI_CORE: FAIL missing tb PASS marker scenario=$scen" >&2; return 1; }
  echo "AXI_CORE_CASE: PASS scenario=$pscen"
}

# peer_exit needs clock-gate synchronization: TB freezes AXI clock after
# publishing request, peer exits naturally and prints exact marker, then gate
# is released so timeout/abort/fault can advance.
run_peer_exit() {
  local d="$WORK/run-peer_exit" gate
  mkdir -p "$d/sync" "$d/logs"; gate="$d/gate"
  stdbuf -oL "$WORK/core_tb_timeout" "+DPI_SHM=$d/shm" "+SYNC_DIR=$d/sync" \
    "+SCENARIO=5" "+GATE_FILE=$gate" > "$d/logs/tb.log" 2>&1 &
  local tb=$!; PIDS+=("$tb")
  for i in $(seq 1 300); do
    grep -q 'AXI_CORE_READY' "$d/logs/tb.log" 2>/dev/null && break
    kill -0 "$tb" 2>/dev/null || { cat "$d/logs/tb.log" >&2; return 1; }
    sleep 0.02
  done
  grep -q 'AXI_CORE_READY' "$d/logs/tb.log" || { cat "$d/logs/tb.log" >&2; return 1; }
  "$WORK/peer" --scenario peer_exit --sync-dir "$d/sync" --gate "$gate" "$d/shm" \
    > "$d/logs/peer.log" 2>&1 &
  local pp=$!; PIDS+=("$pp")
  local saw_gate=0
  for i in $(seq 1 500); do
    if grep -q 'AXI_CORE_WAIT_GATE brq=1' "$d/logs/tb.log" 2>/dev/null; then saw_gate=1; break; fi
    kill -0 "$tb" 2>/dev/null || break
    sleep 0.01
  done
  if [ "$saw_gate" != 1 ]; then
    echo "AXI_CORE: FAIL peer_exit missing WAIT_GATE marker" >&2
    cat "$d/logs/tb.log" >&2 || true
    return 1
  fi
  local steps=500
  while kill -0 "$pp" 2>/dev/null && [ "$steps" -gt 0 ]; do sleep 0.01; steps=$((steps-1)); done
  if kill -0 "$pp" 2>/dev/null; then
    echo "AXI_CORE: FAIL peer_exit peer still alive" >&2
    cat "$d/logs/peer.log" >&2 || true
    return 1
  fi
  local prc=0
  set +e; wait "$pp"; prc=$?; set -e
  PIDS=("$tb")
  if [ "$prc" != 0 ] || ! grep -qx 'AXI_CORE_PEER exit seq=1' "$d/logs/peer.log"; then
    echo "AXI_CORE: FAIL peer_exit peer_rc=$prc marker mismatch" >&2
    cat "$d/logs/peer.log" >&2 || true
    return 1
  fi
  : > "$gate"
  set +e; wait "$tb"; local trc=$?; set -e
  PIDS=()
  cat "$d/logs/peer.log"
  cat "$d/logs/tb.log"
  [ "$trc" = 0 ] || { echo "AXI_CORE: FAIL peer_exit tb_rc=$trc" >&2; return 1; }
  grep -Fq 'AXI_CORE:peer_exit PASS' "$d/logs/tb.log" || return 1
  echo "AXI_CORE_CASE: PASS scenario=peer_exit"
}

run_case base 0 nested
run_case base 1 backpressure
run_case base 2 queue_full
run_case w1   3 forward_reset
run_case base 4 reverse_reset
run_peer_exit
# Peer/QEMU restart after exit: fresh shm/session must pass nested again.
run_case base 0 nested

# CORE-03 reusable SV interface wiring example elaboration/port check.
"$VERILATOR" --lint-only --timing -Wno-fatal --top-module qemu_soc_if_example \
  -I"$HERE/sv" -I"$REPO_ROOT/examples/bidirectional_axi/rtl" \
  "$REPO_ROOT/examples/qemu_soc/standalone_sv/qemu_soc_if_example.sv" \
  "$REPO_ROOT/examples/bidirectional_axi/rtl/bidir_axi_dma.sv" \
  "$HERE/sv/qemu_soc_if.sv" "$HERE/sv/qemu_soc.sv" "$HERE/sv/qemu_axi_master.sv" \
  "$HERE/sv/qemu_axi_slave.sv" "$HERE/sv/axi_qemu_backend.sv" \
  > "$WORK/if_example_lint.log" 2>&1 || {
    tail -80 "$WORK/if_example_lint.log" >&2; exit 1; }
echo "AXI_SOC_IF_EXAMPLE: PASS (SV interface wiring example lint/elaboration)"
echo "AXI_CORE_TEST: PASS (nested, backpressure, queue_full, forward_reset/ID_EXHAUSTED/stale-drop, reverse_reset, peer_exit+restart, sv-if)"
