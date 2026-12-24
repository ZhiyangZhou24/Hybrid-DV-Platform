#!/usr/bin/env bash
# AXI2/AXI-09 backend protocol-fault, timeout/abort and peer-exit regression.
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
  local shm="$WORK/bridge-$tag" gate="" wait_peer_s="${PEER_EXIT_TIMEOUT_S:-5}"
  if [ "$tag" = peer_exit ]; then gate="$WORK/gate-$tag"; rm -f "$gate"; fi
  local tbargs=("+DPI_SHM=$shm" "+TIMEOUT_CYCLES=$tmo")
  [ -n "$gate" ] && tbargs+=("+GATE_FILE=$gate")
  stdbuf -oL timeout 30 "$WORK/axi_backend_fault_tb" "${tbargs[@]}" \
    > "$WORK/tb-$tag.log" 2>&1 &
  local tbpid=$!; PIDS+=("$tbpid")
  for i in $(seq 1 300); do
    grep -q 'AXI_BACKEND_FAULT_READY' "$WORK/tb-$tag.log" 2>/dev/null && break
    kill -0 "$tbpid" 2>/dev/null || { cat "$WORK/tb-$tag.log" >&2; return 1; }
    sleep 0.02
  done
  grep -q 'AXI_BACKEND_FAULT_READY' "$WORK/tb-$tag.log" || { cat "$WORK/tb-$tag.log" >&2; return 1; }
  "$WORK/peer" "$shm" $parg > "$WORK/peer-$tag.log" 2>&1 &
  local ppid=$!
  PIDS+=("$ppid")
  if [ "$tag" = peer_exit ]; then
    # 1) Wait until TB has observed backend request published and frozen its
    #    AXI clock before timeout_cycles can advance.
    local saw_gate=0
    for i in $(seq 1 500); do
      if grep -q 'AXI_BACKEND_FAULT_WAIT_GATE brq=1' "$WORK/tb-$tag.log" 2>/dev/null; then
        saw_gate=1; break
      fi
      if ! kill -0 "$tbpid" 2>/dev/null; then break; fi
      sleep 0.01
    done
    if [ "$saw_gate" != 1 ]; then
      echo "AXI_BACKEND_FAULT: FAIL peer_exit missing WAIT_GATE marker" >&2
      kill "$ppid" "$tbpid" 2>/dev/null || true
      wait "$ppid" 2>/dev/null || true; wait "$tbpid" 2>/dev/null || true
      PIDS=(); return 1
    fi
    # 2) Peer must receive the request, exit naturally with status 0 within
    #    a bounded interval BEFORE the timeout gate is released.
    local steps=$((wait_peer_s * 100))
    while kill -0 "$ppid" 2>/dev/null && [ "$steps" -gt 0 ]; do
      sleep 0.01; steps=$((steps - 1))
    done
    if kill -0 "$ppid" 2>/dev/null; then
      echo "AXI_BACKEND_FAULT: FAIL peer_exit peer still alive after ${wait_peer_s}s" >&2
      cat "$WORK/peer-$tag.log" >&2 || true
      kill "$ppid" "$tbpid" 2>/dev/null || true
      wait "$ppid" 2>/dev/null || true; wait "$tbpid" 2>/dev/null || true
      PIDS=(); return 1
    fi
    local prc=0
    set +e
    wait "$ppid"; prc=$?
    set -e
    if [ "$prc" != 0 ]; then
      echo "AXI_BACKEND_FAULT: FAIL peer_exit natural exit status=$prc" >&2
      cat "$WORK/peer-$tag.log" >&2 || true
      kill "$tbpid" 2>/dev/null || true; wait "$tbpid" 2>/dev/null || true
      PIDS=(); return 1
    fi
    if ! grep -qx 'AXI_BACKEND_PEER exit_immediately seq=1' "$WORK/peer-$tag.log"; then
      echo "AXI_BACKEND_FAULT: FAIL peer_exit missing exact request-received marker seq=1" >&2
      cat "$WORK/peer-$tag.log" >&2 || true
      kill "$tbpid" 2>/dev/null || true; wait "$tbpid" 2>/dev/null || true
      PIDS=(); return 1
    fi
    PIDS=("$tbpid")
    # 3) Only now release TB to advance timeout cycles and abort/fault.
    : > "$gate"
  fi
  set +e
  wait "$tbpid"; local rc=$?
  set -e
  if [ "$tag" != peer_exit ]; then
    kill "$ppid" 2>/dev/null || true
    wait "$ppid" 2>/dev/null || true
  fi
  PIDS=()
  cat "$WORK/peer-$tag.log" 2>/dev/null || true
  cat "$WORK/tb-$tag.log"
  grep -q "AXI_BACKEND_FAULT: PASS timeout_cycles=$tmo cycles=" "$WORK/tb-$tag.log" || return 1
  if [ "$tag" = peer_exit ]; then
    grep -q 'AXI_BACKEND_FAULT_WAIT_GATE brq=1' "$WORK/tb-$tag.log" || return 1
    grep -q 'AXI_QEMU_BACKEND timeout seq=1 cycles=4 abort_rc=0' "$WORK/tb-$tag.log" || return 1
    grep -qx 'AXI_BACKEND_PEER exit_immediately seq=1' "$WORK/peer-$tag.log" || return 1
  fi
  return "$rc"
}
if [ -z "${AXI_FAULT_ONLY:-}" ] || [ "$AXI_FAULT_ONLY" = wrong_seq ]; then
  run_case wrong_seq --wrong-seq 0
fi
if [ -z "${AXI_FAULT_ONLY:-}" ] || [ "$AXI_FAULT_ONLY" = timeout ]; then
  run_case timeout --no-response 8
fi
if [ -z "${AXI_FAULT_ONLY:-}" ] || [ "$AXI_FAULT_ONLY" = peer_exit ]; then
  run_case peer_exit --exit-immediately 4
fi
echo "AXI_BACKEND_FAULT: PASS (wrong-seq fault + timeout/abort fault + peer immediate exit synchronized)"
