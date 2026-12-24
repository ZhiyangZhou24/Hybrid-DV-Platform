#!/usr/bin/env bash
# AXI2 AXI-07/08 QEMU backend regression (real paused QEMU + Verilator)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-backend-XXXXXX")"
PIDS=()
cleanup() {
  for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null || true; done
  for p in "${PIDS[@]}"; do wait "$p" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
if [ -z "${QEMU_BIN:-}" ] || [ ! -x "$QEMU_BIN" ]; then
  echo "ERROR: QEMU_BIN not executable: ${QEMU_BIN:-unset}" >&2; exit 1
fi
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_backend_qemu_tb --Mdir "$WORK/obj" \
  -I"$HERE/sv" -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_backend_qemu_tb.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_qemu_backend.sv" "$HERE/bridge/dpi_bridge.c" \
  -o "$WORK/axi_backend_qemu_tb" > "$WORK/build.log" 2>&1 || {
    tail -80 "$WORK/build.log" >&2; exit 1; }

run_case() { # tag mmio_enable expect_allowed qemu_mmio
  local tag="$1" mmio="$2" allowed="$3" qmmio="$4"
  local shm="$WORK/bridge-$tag"
  stdbuf -oL "$WORK/axi_backend_qemu_tb" "+DPI_SHM=$shm" \
    "+MMIO_ENABLE=$mmio" "+EXPECT_MMIO_ALLOWED=$allowed" > "$WORK/tb-$tag.log" 2>&1 &
  local tbpid=$!
  PIDS+=("$tbpid")
  for i in $(seq 1 200); do
    grep -q 'AXI_BACKEND_READY' "$WORK/tb-$tag.log" 2>/dev/null && break
    kill -0 "$tbpid" 2>/dev/null || { cat "$WORK/tb-$tag.log" >&2; exit 1; }
    sleep 0.02
  done
  local qargs=(-M virt,uvm-proxy=on,gic-version=3 -cpu cortex-a57 -m 256 -S
    -display none -monitor none -nodefaults
    -global "axi-proxy.shm-path=$shm" -global axi-proxy.reverse=on)
  if [ "$qmmio" = 1 ]; then qargs+=(-global axi-proxy.reverse-mmio=on); fi
  "$QEMU_BIN" "${qargs[@]}" > "$WORK/qemu-$tag.log" 2>&1 &
  local qpid=$!
  PIDS+=("$qpid")
  wait "$tbpid"; local rc=$?
  kill "$qpid" 2>/dev/null || true
  wait "$qpid" 2>/dev/null || true
  cat "$WORK/tb-$tag.log"
  grep -q "AXI_BACKEND_QEMU: PASS mmio_enable=$mmio expect_allowed=$allowed" "$WORK/tb-$tag.log"
  return "$rc"
}
run_case off   0 0 0
run_case sv_on_qemu_off 1 0 0
run_case optin 1 1 1
echo "AXI_BACKEND_QEMU: PASS (disabled + QEMU-side denial + opt-in)"
