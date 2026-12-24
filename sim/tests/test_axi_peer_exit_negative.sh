#!/usr/bin/env bash
# Negative controls for S3-R2-01 synchronized peer_exit test.
# Builds an isolated temporary repository copy, mutates the peer_exit command
# line exactly as the reviewer control (plus missing-marker / long-lived /
# abnormal-return variants), and requires the regression script to FAIL.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
ROOT="$(cd "$REPO_ROOT/.." && pwd -P)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-peer-exit-neg-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/repo/sim" "$WORK/repo/scripts" "$WORK/repo/shared"
cp "$REPO_ROOT/env.sh" "$WORK/repo/env.sh"
cp -a "$REPO_ROOT/scripts/." "$WORK/repo/scripts/"
cp -a "$REPO_ROOT/shared/." "$WORK/repo/shared/"
cp -a "$REPO_ROOT/sim/sv" "$WORK/repo/sim/sv"
cp -a "$REPO_ROOT/sim/bridge" "$WORK/repo/sim/bridge"
mkdir -p "$WORK/repo/sim/tests"
cp "$REPO_ROOT/sim/tests/axi_backend_fault_tb.sv" "$WORK/repo/sim/tests/"
cp "$REPO_ROOT/sim/tests/axi_backend_peer.c" "$WORK/repo/sim/tests/"
cp "$REPO_ROOT/sim/verilator_env.sh" "$WORK/repo/sim/verilator_env.sh"
cp "$REPO_ROOT/sim/run_axi_backend_fault_verilator.sh" "$WORK/repo/sim/run_axi_backend_fault_verilator.sh"
chmod +x "$WORK/repo/sim/run_axi_backend_fault_verilator.sh"
run_negative() { # tag replacement
  local tag="$1"
  local repl="$2"
  local script="$WORK/repo/sim/run_$tag.sh"
  local log="$WORK/$tag.log"
  cp "$REPO_ROOT/sim/run_axi_backend_fault_verilator.sh" "$script"
  chmod +x "$script"
  sed -i "s|run_case peer_exit --exit-immediately 4|run_case peer_exit $repl 4|" "$script"
  grep -q "run_case peer_exit $repl 4" "$script"
  set +e
  env -i HOME="${HOME:-/root}" \
    PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HDVP_WORKSPACE_ROOT="$ROOT" \
    AXI_FAULT_ONLY=peer_exit PEER_EXIT_TIMEOUT_S=2 \
    bash "$script" > "$log" 2>&1
  local rc=$?
  set -e
  if [ "$rc" = 0 ]; then
    echo "AXI_PEER_EXIT_NEGATIVE: FAIL mutation '$repl' unexpectedly passed" >&2
    cat "$log" >&2
    exit 1
  fi
  echo "AXI_PEER_EXIT_NEGATIVE: PASS mutation '$repl' rejected rc=$rc"
}
run_negative no_response_marker --no-response
run_negative hold_long_lived --hold-request
run_negative nonzero_exit --exit-fail
run_negative missing_marker --exit-silent
echo "AXI_PEER_EXIT_NEGATIVE: PASS (4/4 negative controls rejected)"
