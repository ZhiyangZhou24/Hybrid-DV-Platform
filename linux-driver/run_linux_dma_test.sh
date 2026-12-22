#!/usr/bin/env bash
# LINUX-DMA-01: boot Linux + custom DTB + vcore_dma.ko against the standalone
# Verilator OpenTitan DMA harness and QEMU virt (uvm-proxy), then run the
# strict log validator (DMA-08).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
# Load standard workspace environment only when its logical workspace resolves
# to this physical package (MIG-R1-01 package isolation; explicit env wins).
pkgroot="$(cd "$HERE/.." && pwd -P)"
_uvm_workspace_env_loaded=0
_uvm_scan_dir="$HERE"
for _uvm_i in 1 2 3 4 5; do
  if [ -f "$_uvm_scan_dir/env.sh" ] && grep -q "UVM/QEMU co-simulation workspace environment" "$_uvm_scan_dir/env.sh" 2>/dev/null; then
    _uvm_cosim_real="$(readlink -f "$_uvm_scan_dir/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ -n "$_uvm_cosim_real" ] && [ "$_uvm_cosim_real" = "$pkgroot" ]; then
      # shellcheck disable=SC1090
      source "$_uvm_scan_dir/env.sh"
      _uvm_workspace_env_loaded=1
      break
    fi
  fi
  _uvm_scan_dir="$(dirname "$_uvm_scan_dir")"
done
if [ "$_uvm_workspace_env_loaded" = 1 ]; then
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded
else
  if [ -n "${UVM_ENV_ROOT:-}" ]; then
    _uvm_amb_cosim="$(readlink -f "$UVM_ENV_ROOT/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ "$_uvm_amb_cosim" != "$pkgroot" ]; then
      echo "ERROR: inherited workspace environment from $UVM_ENV_ROOT does not match this package ($pkgroot); start a clean shell or source this workspace's env.sh" >&2
      exit 1
    fi
  fi
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded _uvm_amb_cosim
fi
HANDOFF_ROOT="${HANDOFF_ROOT:-$(cd "$HERE/../.." && pwd -P)}"
LINUX_BUILD="${LINUX_BUILD:-$HANDOFF_ROOT/.build/linux-build}"
LINUX_TEST_DIR="${LINUX_TEST_DIR:-$HANDOFF_ROOT/.build/linux-test}"
KERNEL_IMAGE="${KERNEL_IMAGE:-$LINUX_BUILD/arch/arm64/boot/Image}"
DTB="${DTB:-$LINUX_TEST_DIR/vcore.dtb}"
INITRAMFS="${INITRAMFS:-$LINUX_TEST_DIR/initramfs-linux.cpio.gz}"
QEMU="${QEMU_BIN:-$HANDOFF_ROOT/qemu/build/qemu-system-aarch64}"
if [ -z "${DMA_VERILATOR_SIMV:-}" ]; then
  if [ -n "${DMA_SIMV:-}" ]; then
    DMA_VERILATOR_SIMV="$DMA_SIMV"   # legacy explicit override for this entry
  elif [ -n "${UVM_CACHE_DIR:-}" ]; then
    DMA_VERILATOR_SIMV="$UVM_CACHE_DIR/qemu-sv-vcore/dma/Vdma_qemu_tb"
  else
    DMA_VERILATOR_SIMV="${XDG_CACHE_HOME:-$HOME/.cache}/qemu-sv-vcore/dma/Vdma_qemu_tb"
  fi
fi
export DMA_VERILATOR_SIMV
SIMV="${DMA_VERILATOR_SIMV}"
LOGDIR="${LOGDIR:-$LINUX_TEST_DIR}"
TIMEOUT="${LINUX_DMA_TIMEOUT:-90}"
CHECK_MODE="${CHECK_MODE:-dmatest}"
EXPECT_THREADS="${EXPECT_THREADS-dma0chan0-copy0:8}"
EXPECT_SCENARIO="${EXPECT_SCENARIO:-}"
EXPECT_INJECTION="${EXPECT_INJECTION:-}"
SV_ARGS="${SV_ARGS:-}"
QEMU_EXTRA_ARGS="${QEMU_EXTRA_ARGS:-}"
VCPUS="${VCPUS:-1}"
PROFILE="${PROFILE:-release}"
EXPECT_XCORE_ROUNDS="${EXPECT_XCORE_ROUNDS:-}"
case "$VCPUS" in
  1|2|4) ;;
  *) echo "ERROR: VCPUS must be 1, 2 or 4 (got '$VCPUS')" >&2; exit 1 ;;
esac

for f in "$KERNEL_IMAGE" "$DTB" "$INITRAMFS" "$QEMU" "$SIMV"; do
  [ -e "$f" ] || { echo "ERROR: missing $f" >&2; exit 1; }
done

WORK="$(mktemp -d /dev/shm/uvm-linux-test.XXXXXX)"
SV_PID=""
cleanup() {
  if [ -n "$SV_PID" ]; then
    kill "$SV_PID" 2>/dev/null || true
    wait "$SV_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

RAM="$WORK/ram"
SHM="$WORK/bridge"
UART="$WORK/uart.log"
SVLOG="$WORK/sv.log"
truncate -s 256M "$RAM"

# shellcheck disable=SC2086
stdbuf -oL "$SIMV" +DPI_SHM="$SHM" +DPI_RAM="$RAM" \
  +DPI_RAM_BASE=40000000 +DPI_RAM_SIZE=10000000 $SV_ARGS >"$SVLOG" 2>&1 &
SV_PID=$!

for _ in $(seq 1 100); do
  if grep -q "bridge ready" "$SVLOG" 2>/dev/null; then break; fi
  kill -0 "$SV_PID" 2>/dev/null || { echo "ERROR: Verilator harness exited early" >&2; cat "$SVLOG" >&2; exit 1; }
  sleep 0.1
done
grep -q "bridge ready" "$SVLOG" || { echo "ERROR: Verilator harness not ready" >&2; cat "$SVLOG" >&2; exit 1; }

KERNEL_APPEND="console=ttyAMA0 rdinit=/init panic=-1"
if [ "$PROFILE" != "release" ]; then
  KERNEL_APPEND="$KERNEL_APPEND loglevel=7 earlycon=pl011,0x09000000"
fi
case "$PROFILE" in
  debug-kasan|kasan) KERNEL_APPEND="$KERNEL_APPEND cma=0" ;;
esac
if [ -n "${KERNEL_APPEND_EXTRA:-}" ]; then
  KERNEL_APPEND="$KERNEL_APPEND $KERNEL_APPEND_EXTRA"
fi
QEMU_CMD=("$QEMU"
  -M virt,uvm-proxy=on,gic-version=3,memory-backend=ram
  -object "memory-backend-file,id=ram,size=256M,mem-path=$RAM,share=on"
  -m 256 -cpu cortex-a57 -accel tcg,thread=multi -smp "$VCPUS"
  -kernel "$KERNEL_IMAGE" -initrd "$INITRAMFS" -dtb "$DTB"
  -append "$KERNEL_APPEND"
  -serial "file:$UART" -display none -monitor none
  -global "axi-proxy.shm-path=$SHM")
if [ -n "$QEMU_EXTRA_ARGS" ]; then
  # shellcheck disable=SC2206
  QEMU_CMD+=($QEMU_EXTRA_ARGS)
fi
printf '%q ' timeout "$TIMEOUT" "${QEMU_CMD[@]}" > "$WORK/qemu.argv"
set +e
timeout "$TIMEOUT" "${QEMU_CMD[@]}"
QRC=$?
set -e

mkdir -p "$LOGDIR"
cp "$UART" "$LOGDIR/uart.log"
cp "$SVLOG" "$LOGDIR/sv.log"
cp "$WORK/qemu.argv" "$LOGDIR/qemu.argv.txt"
printf 'VCPUS=%s\nPROFILE=%s\nKERNEL_IMAGE=%s\nDTB=%s\nINITRAMFS=%s\nSV_ARGS=%s\nEXPECT_THREADS=%s\nEXPECT_SCENARIO=%s\nEXPECT_INJECTION=%s\nEXPECT_XCORE_ROUNDS=%s\n' \
  "$VCPUS" "$PROFILE" "$KERNEL_IMAGE" "$DTB" "$INITRAMFS" "$SV_ARGS" "$EXPECT_THREADS" "$EXPECT_SCENARIO" "$EXPECT_INJECTION" "$EXPECT_XCORE_ROUNDS" > "$LOGDIR/run-meta.txt"

VAL_ARGS=(--mode "$CHECK_MODE" --profile "$PROFILE" --expect-cpus "$VCPUS" --require-snapshots)
if [ -n "$EXPECT_XCORE_ROUNDS" ]; then
  VAL_ARGS+=(--expect-xcore-rounds "$EXPECT_XCORE_ROUNDS")
fi
if [ -n "$EXPECT_SCENARIO" ]; then
  VAL_ARGS+=(--expect-scenario "$EXPECT_SCENARIO")
fi
if [ -n "$EXPECT_INJECTION" ]; then
  VAL_ARGS+=(--expect-injection "$EXPECT_INJECTION")
fi
if [ -n "$EXPECT_THREADS" ]; then
  IFS=',' read -ra THREADS <<< "$EXPECT_THREADS"
  for t in "${THREADS[@]}"; do
    [ -n "$t" ] && VAL_ARGS+=(--thread "$t")
  done
fi
set +e
python3 "$HERE/check_linux_log.py" "$UART" "${VAL_ARGS[@]}"
VRC=$?
set -e
if [ "$QRC" != "0" ] || [ "$VRC" != "0" ]; then
  echo "LINUX-DMA-01: FAIL (qemu_rc=$QRC validate_rc=$VRC)" >&2
  echo "=== UART tail ===" >&2
  tail -80 "$UART" >&2 || true
  echo "=== SV log ===" >&2
  cat "$SVLOG" >&2 || true
  exit 1
fi
echo "LINUX-DMA-01: PASS (qemu_rc=$QRC mode=$CHECK_MODE)"
grep -E "vcore-opentitan-dma|VCORE_DMA_SELFTEST|registered dmaengine|dmatest:|VCORE_DMA_TEST|VCORE_LINUX_INIT|latency_stats|irq ->" "$UART" "$SVLOG" | tail -80 || true
