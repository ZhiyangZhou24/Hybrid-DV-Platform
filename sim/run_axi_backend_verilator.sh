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
cleanup() { rm -rf "$WORK"; }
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
  local d="$WORK/run-$tag"; mkdir -p "$d"
  local shm="$d/bridge"
  local qargs=(--qemu-cmd "$QEMU_BIN"
    --qemu-arg=-M --qemu-arg=virt,uvm-proxy=on,gic-version=3
    --qemu-arg=-cpu --qemu-arg=cortex-a57 --qemu-arg=-m --qemu-arg=256
    --qemu-arg=-S --qemu-arg=-display --qemu-arg=none
    --qemu-arg=-monitor --qemu-arg=none --qemu-arg=-nodefaults
    --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$shm"
    --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on)
  if [ "$qmmio" = 1 ]; then
    qargs+=(--qemu-arg=-global --qemu-arg=axi-proxy.reverse-mmio=on)
  fi
  set +e
  python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi-backend-$tag" \
    --sv-cmd "$WORK/axi_backend_qemu_tb" \
    --sv-arg="+DPI_SHM=$shm" --sv-arg="+MMIO_ENABLE=$mmio" \
    --sv-arg="+EXPECT_MMIO_ALLOWED=$allowed" \
    --sv-log "$d/tb.log" --sv-ready-marker "AXI_BACKEND_READY" --ready-timeout 10 \
    --qemu-log "$d/qemu.log" "${qargs[@]}" \
    --overall-timeout 30 --exit-grace 3 --sv-exit-action terminate-qemu \
    --qemu-exit-action wait-sv --drain-ms 100 --meta-file "$d/meta.json" --shm "$shm" \
    --require-text "$d/tb.log::AXI_BACKEND_QEMU: PASS mmio_enable=$mmio expect_allowed=$allowed" \
    > "$d/supervisor.log" 2>&1
  local rc=$?
  set -e
  cat "$d/supervisor.log"
  cat "$d/tb.log"
  if [ "$rc" != 0 ]; then
    echo "AXI_BACKEND_QEMU: FAIL case=$tag supervisor_rc=$rc" >&2
    cat "$d/meta.json" >&2 || true
    cat "$d/qemu.log" >&2 || true
    exit 1
  fi
  grep -q "AXI_BACKEND_QEMU: PASS mmio_enable=$mmio expect_allowed=$allowed" "$d/tb.log"
}
run_case off   0 0 0
run_case sv_on_qemu_off 1 0 0
run_case optin 1 1 1
echo "AXI_BACKEND_QEMU: PASS (disabled + QEMU-side denial + opt-in)"
