#!/usr/bin/env bash
# LINUX-DMA-01: boot Linux + custom DTB + vcore_dma.ko against the standalone
# Verilator OpenTitan DMA harness and QEMU virt (uvm-proxy), then run the
# strict log validator (DMA-08).
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
# Refuse unsupported/invalid platform config before launching QEMU.
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" \
  --ram-base 0x40000000 --ram-size 0x10000000 >/dev/null
LINUX_BUILD="${LINUX_BUILD:-$BUILD_ROOT/linux-release}"
LINUX_TEST_DIR="${LINUX_TEST_DIR:-$BUILD_ROOT/initramfs}"
KERNEL_IMAGE="${KERNEL_IMAGE:-$LINUX_BUILD/arch/arm64/boot/Image}"
DTB="${DTB:-$LINUX_TEST_DIR/vcore.dtb}"
INITRAMFS="${INITRAMFS:-$LINUX_TEST_DIR/initramfs-linux.cpio.gz}"
QEMU="${QEMU_BIN:-$REPO_ROOT/build/qemu/build/qemu-system-aarch64}"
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
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

RAM="$WORK/ram"
SHM="$WORK/bridge"
UART="$WORK/uart.log"
SVLOG="$WORK/sv.log"
QEMULOG="$WORK/qemu.log"
META="$WORK/supervisor-meta.json"
truncate -s 256M "$RAM"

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
SV_EXTRA=(); [ -n "$SV_ARGS" ] && read -r -a SV_EXTRA <<< "$SV_ARGS"
QEMU_EXTRA=(); [ -n "$QEMU_EXTRA_ARGS" ] && read -r -a QEMU_EXTRA <<< "$QEMU_EXTRA_ARGS"
QEMU_CMD=("$QEMU"
  -M virt,uvm-proxy=on,gic-version=3,memory-backend=ram
  -object "memory-backend-file,id=ram,size=256M,mem-path=$RAM,share=on"
  -m 256 -cpu cortex-a57 -accel tcg,thread=multi -smp "$VCPUS"
  -kernel "$KERNEL_IMAGE" -initrd "$INITRAMFS" -dtb "$DTB"
  -append "$KERNEL_APPEND"
  -serial "file:$UART" -display none -monitor none
  -global "axi-proxy.shm-path=$SHM")
if [ "${#QEMU_EXTRA[@]}" -gt 0 ]; then QEMU_CMD+=("${QEMU_EXTRA[@]}"); fi
printf '%q ' timeout "$TIMEOUT" "${QEMU_CMD[@]}" > "$WORK/qemu.argv"
SUP_ARGS=(--name "linux-dma"
  --sv-cmd "$SIMV" --sv-log "$SVLOG"
  --sv-ready-marker "bridge ready" --ready-timeout 15)
for a in +DPI_SHM="$SHM" +DPI_RAM="$RAM" +DPI_RAM_BASE=40000000 +DPI_RAM_SIZE=10000000 "${SV_EXTRA[@]}"; do
  SUP_ARGS+=(--sv-arg="$a")
done
SUP_ARGS+=(--qemu-cmd "$QEMU" --qemu-log "$QEMULOG"
  --overall-timeout "$TIMEOUT" --exit-grace 3 --sv-exit-action wait
  --qemu-exit-action terminate-sv --drain-ms 100 --meta-file "$META" --shm "$SHM")
for ((i=0; i<${#QEMU_CMD[@]}; i++)); do
  [ "$i" = 0 ] && continue
  SUP_ARGS+=(--qemu-arg="${QEMU_CMD[$i]}")
done
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" "${SUP_ARGS[@]}" > "$WORK/supervisor.log" 2>&1
SUPRC=$?
set -e
readarray -t META_VALS < <(python3 - "$META" <<'PYM'
import json, sys
try: m = json.load(open(sys.argv[1]))
except Exception: m = {}
print(m.get("status", "FAIL"))
print(m.get("reason", "no_meta"))
print(m.get("qemu_rc", "None"))
print(m.get("sv_rc", "None"))
PYM
)
MSTATUS="${META_VALS[0]:-FAIL}"; MREASON="${META_VALS[1]:-no_meta}"
QRC="${META_VALS[2]:-1}"; SVRC="${META_VALS[3]:-None}"
if [ "$SUPRC" != 0 ] || [ "$MSTATUS" != PASS ] || [ "$QRC" != 0 ]; then
  QRC="${QRC:-1}"; [ "$QRC" = 0 ] && QRC=1
fi
cat "$WORK/supervisor.log"

mkdir -p "$LOGDIR"
cp "$UART" "$LOGDIR/uart.log" 2>/dev/null || true
cp "$SVLOG" "$LOGDIR/sv.log" 2>/dev/null || true
cp "$QEMULOG" "$LOGDIR/qemu.log" 2>/dev/null || true
cp "$WORK/supervisor.log" "$LOGDIR/supervisor.log" 2>/dev/null || true
cp "$META" "$LOGDIR/supervisor-meta.json" 2>/dev/null || true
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
printf 'QEMU_RC=%s SV_RC=%s REASON=%s\n' "$QRC" "$SVRC" "$MREASON" > "$LOGDIR/run-meta.txt"
echo "LINUX-DMA-01: PASS (qemu_rc=$QRC mode=$CHECK_MODE)"
grep -E "vcore-opentitan-dma|VCORE_DMA_SELFTEST|registered dmaengine|dmatest:|VCORE_DMA_TEST|VCORE_LINUX_INIT|latency_stats|irq ->" "$UART" "$SVLOG" | tail -80 || true
