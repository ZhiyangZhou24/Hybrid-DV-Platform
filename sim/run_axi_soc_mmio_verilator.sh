#!/usr/bin/env bash
# CORE-03 qemu_soc reverse RAM + PL011 MMIO whitelist/reject regression with
# real paused QEMU: off, SV opt-in/QEMU denial, both opt-in.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-soc-mmio-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
if [ -z "${QEMU_BIN:-}" ] || [ ! -x "$(realpath "$QEMU_BIN")" ]; then
  echo "ERROR: QEMU_BIN not executable: ${QEMU_BIN:-unset}" >&2; exit 1
fi
QEMU_BIN="$(realpath "$QEMU_BIN")"
CONFIG="${AXI_PLATFORM_CONFIG:-$REPO_ROOT/platform/address-map.json}"
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" --config "$CONFIG" >/dev/null
mapfile -t PLAT_QARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" qemu-args)
build_tb() { # tag mmio_en
  local tag="$1" en="$2"
  "$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
    --top-module axi_soc_mmio_tb --Mdir "$WORK/obj-$tag" -GMMIO_EN="$en" \
    -I"$HERE/sv" -I"$HERE/tests" \
    -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
    "$HERE/tests/axi_soc_mmio_tb.sv" "$HERE/sv/qemu_soc.sv" \
    "$HERE/sv/qemu_axi_master.sv" "$HERE/sv/qemu_axi_slave.sv" \
    "$HERE/sv/axi_qemu_backend.sv" "$HERE/bridge/dpi_bridge.c" \
    -o "$WORK/mmio_tb_$tag" > "$WORK/build-$tag.log" 2>&1 || {
      tail -100 "$WORK/build-$tag.log" >&2; exit 1; }
}
build_tb off 0
build_tb on 1
run_case() { # tag tb_tag mmio_en allowed qemu_mmio
  local tag="$1" tb_tag="$2" en="$3" allowed="$4" qmmio="$5"
  local d="$WORK/run-$tag"; mkdir -p "$d/sync" "$d/logs"
  local shm="$d/shm"
  local qargs=(--qemu-cmd "$QEMU_BIN")
  local a
  for a in "${PLAT_QARGS[@]}"; do qargs+=("--qemu-arg=$a"); done
  qargs+=(--qemu-arg=-S --qemu-arg=-display --qemu-arg=none
    --qemu-arg=-monitor --qemu-arg=none --qemu-arg=-nodefaults
    --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$shm"
    --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on)
  if [ "$qmmio" = 1 ]; then
    qargs+=(--qemu-arg=-global --qemu-arg=axi-proxy.reverse-mmio=on)
  fi
  set +e
  python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi-soc-mmio-$tag" \
    --sv-cmd "$WORK/mmio_tb_$tb_tag" \
    --sv-arg="+DPI_SHM=$shm" --sv-arg="+EXPECT_ALLOWED=$allowed" \
    --sv-log "$d/logs/sv.log" --sv-ready-marker "AXI_SOC_MMIO_READY" \
    --ready-timeout 10 --qemu-log "$d/logs/qemu.log" \
    "${qargs[@]}" --overall-timeout 30 --exit-grace 3 \
    --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
    --meta-file "$d/logs/meta.json" --shm "$shm" \
    --require-text "$d/logs/sv.log::AXI_SOC_MMIO: PASS mmio_enable=$en expect_allowed=$allowed" \
    > "$d/logs/supervisor.log" 2>&1
  local rc=$?
  set -e
  cat "$d/logs/supervisor.log"
  cat "$d/logs/sv.log"
  if [ "$rc" != 0 ]; then
    echo "AXI_SOC_MMIO: FAIL case=$tag supervisor_rc=$rc" >&2
    cat "$d/logs/meta.json" >&2 || true
    cat "$d/logs/qemu.log" >&2 || true
    exit 1
  fi
  echo "AXI_SOC_MMIO_CASE: PASS $tag mmio_enable=$en expect_allowed=$allowed qemu_mmio=$qmmio"
}
run_case off off 0 0 0
run_case sv_on_qemu_off on 1 0 0
run_case optin on 1 1 1
echo "AXI_SOC_MMIO: PASS (disabled + QEMU-side denial + opt-in whitelist/readback)"
