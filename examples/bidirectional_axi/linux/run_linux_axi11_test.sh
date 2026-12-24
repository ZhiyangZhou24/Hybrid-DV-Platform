#!/usr/bin/env bash
# LINUX-AXI11-01: build AXI-11 Linux assets (DTB/driver/rootfs/userspace test),
# boot real Linux + QEMU + Verilator bidir_axi_dma, validate DMA/MMIO/IRQ/
# error/timeout recovery and handshake counts.
# CORE-01: QEMU and SV share scripts/sim_supervisor.py bounded exit/cleanup.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$REPO_ROOT/sim/verilator_env.sh"

LINUX_BUILD="${LINUX_BUILD:-$BUILD_ROOT/linux-release}"
KERNEL_IMAGE="${KERNEL_IMAGE:-$LINUX_BUILD/arch/arm64/boot/Image}"
ASSET_DIR="${AXI11_ASSET_DIR:-$BUILD_ROOT/axi11-linux-assets}"
LOGDIR="${LOGDIR:-$ASSET_DIR/logs}"
QEMU_BIN="$(realpath "${QEMU_BIN:?QEMU_BIN unset}")"
TIMEOUT="${LINUX_AXI11_TIMEOUT:-120}"
PROFILE="${PROFILE:-release}"
KERNEL_APPEND="${KERNEL_APPEND:-console=ttyAMA0 rdinit=/init panic=-1}"
if [ "$PROFILE" != release ]; then
  KERNEL_APPEND="$KERNEL_APPEND loglevel=7 earlycon=pl011,0x09000000"
fi
case "$PROFILE" in
  debug-kasan|kasan) KERNEL_APPEND="$KERNEL_APPEND cma=0" ;;
esac
if [ -n "${KERNEL_APPEND_EXTRA:-}" ]; then
  KERNEL_APPEND="$KERNEL_APPEND $KERNEL_APPEND_EXTRA"
fi
mkdir -p "$LOGDIR" "$ASSET_DIR"

echo "[1/3] build assets"
if [ "${AXI11_SKIP_BUILD:-0}" != 1 ]; then
  "$HERE/build_assets.sh" > "$LOGDIR/build-assets.log" 2>&1 || {
    cat "$LOGDIR/build-assets.log" >&2; exit 1;
  }
  tail -20 "$LOGDIR/build-assets.log"
else
  echo "AXI11_SKIP_BUILD=1: reuse existing assets"
fi
DTB="${AXI11_DTB:-$ASSET_DIR/vcore-axi11.dtb}"
INITRAMFS="${AXI11_INITRAMFS:-$ASSET_DIR/initramfs-axi11.cpio.gz}"
[ -r "$DTB" ] && [ -r "$INITRAMFS" ] && [ -r "$KERNEL_IMAGE" ] || {
  echo "ERROR: missing Linux AXI-11 assets" >&2; exit 1; }
if [ -r "$ASSET_DIR/ASSETS-META.txt" ]; then
  cp "$ASSET_DIR/ASSETS-META.txt" "$ASSET_DIR/SHA256SUMS" "$LOGDIR/"
fi

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi11-linux-XXXXXX")"
SUP_PID=""
cleanup() {
  # Supervisor owns only its own QEMU/SV process groups; on interrupt forward
  # TERM so it performs bounded child cleanup, then remove only this workdir.
  if [ -n "$SUP_PID" ] && kill -0 "$SUP_PID" 2>/dev/null; then
    kill -TERM "$SUP_PID" 2>/dev/null || true
    wait "$SUP_PID" 2>/dev/null || true
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" \
  --ram-base 0x40000000 --ram-size 0x10000000 >/dev/null
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module bidir_axi_linux_tb --Mdir "$WORK/obj" \
  -I"$REPO_ROOT/sim/sv" -I"$HERE/../tb" \
  -CFLAGS "-I$REPO_ROOT/shared -I$REPO_ROOT/sim/bridge -O2" \
  "$HERE/../tb/bidir_axi_linux_tb.sv" "$HERE/../rtl/bidir_axi_dma.sv" \
  "$REPO_ROOT/sim/sv/qemu_soc.sv" "$REPO_ROOT/sim/sv/qemu_axi_master.sv" \
  "$REPO_ROOT/sim/sv/qemu_axi_slave.sv" "$REPO_ROOT/sim/sv/axi_qemu_backend.sv" \
  "$REPO_ROOT/sim/bridge/dpi_bridge.c" -o "$WORK/linux_tb" \
  > "$LOGDIR/verilator-build.log" 2>&1 || {
    tail -120 "$LOGDIR/verilator-build.log" >&2; exit 1; }

SHM="$WORK/bridge"; UART="$LOGDIR/uart.log"; SVLOG="$LOGDIR/sv.log"
QEMU_LOG="$LOGDIR/qemu.log"; META="$LOGDIR/supervisor-meta.json"
: > "$UART"
printf '%q ' timeout "$TIMEOUT" "$QEMU_BIN" \
  -M virt,uvm-proxy=on,gic-version=3 -cpu cortex-a57 -accel tcg,thread=multi -smp 1 -m 256 \
  -kernel "$KERNEL_IMAGE" -initrd "$INITRAMFS" -dtb "$DTB" -append "$KERNEL_APPEND" \
  -serial "file:$UART" -display none -monitor none \
  -global "axi-proxy.shm-path=$SHM" -global axi-proxy.reverse=on \
  > "$LOGDIR/qemu.argv.txt"
# CORE-01 bounded lifecycle: both sides must exit naturally (Linux guest
# poweroff + SV VCORE_FINISH). Early guest poweroff without FINISH leaves SV
# hanging and returns bounded FAIL with both rc/reason/logs recorded.
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" \
  --name "linux-axi11" \
  --sv-cmd "$WORK/linux_tb" --sv-arg="+DPI_SHM=$SHM" --sv-log "$SVLOG" \
  --sv-ready-marker "AXI_LINUX_TB_READY" --ready-timeout 30 \
  --qemu-cmd "$QEMU_BIN" \
  --qemu-arg="-M" --qemu-arg="virt,uvm-proxy=on,gic-version=3" \
  --qemu-arg="-cpu" --qemu-arg="cortex-a57" \
  --qemu-arg="-accel" --qemu-arg="tcg,thread=multi" \
  --qemu-arg="-smp" --qemu-arg="1" --qemu-arg="-m" --qemu-arg="256" \
  --qemu-arg="-kernel" --qemu-arg="$KERNEL_IMAGE" \
  --qemu-arg="-initrd" --qemu-arg="$INITRAMFS" \
  --qemu-arg="-dtb" --qemu-arg="$DTB" \
  --qemu-arg="-append" --qemu-arg="$KERNEL_APPEND" \
  --qemu-arg="-serial" --qemu-arg="file:$UART" \
  --qemu-arg="-display" --qemu-arg="none" \
  --qemu-arg="-monitor" --qemu-arg="none" \
  --qemu-arg="-global" --qemu-arg="axi-proxy.shm-path=$SHM" \
  --qemu-arg="-global" --qemu-arg="axi-proxy.reverse=on" \
  --qemu-log "$QEMU_LOG" \
  --overall-timeout "$TIMEOUT" --exit-grace "${AXI11_EXIT_GRACE:-5}" \
  --sv-exit-action wait --qemu-exit-action wait-sv --drain-ms 200 --shm "$SHM" \
  --meta-file "$META" \
  --require-text "$SVLOG::VCORE_FINISH code=0" \
  --require-text "$SVLOG::AXI_LINUX_TB: PASS" \
  > "$LOGDIR/supervisor.log" 2>&1
SUPRC=$?
set -e
readarray -t META_VALS < <(python3 - "$META" <<'PYMETA'
import json, sys
try:
    m = json.load(open(sys.argv[1]))
except Exception:
    m = {}
print(m.get("status", "FAIL"))
print(m.get("reason", "no_meta"))
print(m.get("qemu_rc_desc", "missing"))
print(m.get("sv_rc_desc", "missing"))
print(m.get("qemu_rc", "None"))
print(m.get("sv_rc", "None"))
PYMETA
)
META_STATUS="${META_VALS[0]:-FAIL}"; META_REASON="${META_VALS[1]:-no_meta}"
QRC_DESC="${META_VALS[2]:-missing}"; SRC_DESC="${META_VALS[3]:-missing}"
QRC="${META_VALS[4]:-None}"; SRC="${META_VALS[5]:-None}"
cat "$UART" 2>/dev/null || true
cat "$SVLOG" 2>/dev/null || true
if [ "$SUPRC" != 0 ] || [ "$META_STATUS" != PASS ]; then
  echo "LINUX-AXI11-01: FAIL supervisor_rc=$SUPRC reason=$META_REASON qemu_rc=$QRC_DESC sv_rc=$SRC_DESC" >&2
  cat "$LOGDIR/supervisor.log" >&2 || true
  cat "$META" >&2 || true
  cat "$QEMU_LOG" >&2 || true
  exit 1
fi
fail=0
must() { if ! grep -Fq -- "$1" "$2"; then echo "LINUX-AXI11-01: FAIL missing '$1' in $2" >&2; fail=1; fi; }
must '[AXI11_LINUX_INIT] start' "$UART"
must '[AXI11_LINUX_INIT] driver_bound=1 dev_ready=1' "$UART"
must 'bidir-axi-dma e000000.bidir_axi_dma: probe' "$UART"
must 'AXI11_LINUX_MMIO_PASS' "$UART"
must 'AXI11_LINUX_MMIO_GUARD_PASS' "$UART"
must 'AXI11_LINUX_DMA_PASS len=32' "$UART"
must 'AXI11_LINUX_DMA_PASS len=256' "$UART"
must 'AXI11_LINUX_DMA_ALL_PASS' "$UART"
must 'AXI11_LINUX_ERROR_PASS' "$UART"
must 'AXI11_LINUX_ERROR_RECOVER_PASS' "$UART"
must 'AXI11_LINUX_TIMEOUT_PASS' "$UART"
must 'AXI11_LINUX_TIMEOUT_RECOVER_PASS' "$UART"
must 'AXI11_LINUX_FINISH_PASS' "$UART"
must 'AXI11_LINUX_SIGNAL_PASS' "$UART"
must 'AXI11_LINUX_SIGNAL_RECOVER_PASS' "$UART"
must 'AXI11_LINUX_BUSY_TIMEOUT_PASS' "$UART"
must 'AXI11_LINUX_BUSY_REJECT_PASS' "$UART"
must 'AXI11_LINUX_MMIO_FAULT_REJECT_PASS' "$UART"
must 'AXI11_LINUX_MMIO_START_REJECT_PASS' "$UART"
must 'AXI11_LINUX_BUSY_RECOVER_PASS' "$UART"
must 'AXI11_LINUX_LATE_IRQ_RECOVER_PASS' "$UART"
must 'AXI11_LINUX_UNBIND_FD_PASS' "$UART"
must 'AXI11_LINUX_REBIND_PASS' "$UART"
must 'AXI11_LINUX_UNBIND_INFLIGHT_PASS' "$UART"
must 'AXI11_LINUX_UNBIND_INFLIGHT_REBIND_PASS' "$UART"
must 'AXI11_LINUX_ALL_PASS' "$UART"
must '[AXI11_LINUX_INIT] test exit=0 PASS' "$UART"
must '[AXI11_LINUX_INIT] PASS' "$UART"
must 'uart_drain' "$UART"
must 'before irq_line=' "$UART"
must 'after irq_line=' "$UART"
must 'DMA timeout synced len=32' "$UART"
must 'DMA timeout fault len=32 qret=-16 status=0x3 busy_after=1' "$UART"
must 'recovered stale DMA fault after idle+late-IRQ sync' "$UART"
must 'remove: removing=1 active=1 fault=0' "$UART"
must 'remove: hardware idle, resources released' "$UART"
must 'AXI_LINUX_TB: PASS' "$SVLOG"
must 'VCORE_FINISH code=0' "$SVLOG"
if grep -q 'AXI11_LINUX_FAIL\|AXI11_LINUX_INIT\] RESULT: FAIL\|AXI_LINUX_TB: FAIL' "$UART" "$SVLOG"; then
  echo "LINUX-AXI11-01: FAIL explicit failure marker present" >&2
  fail=1
fi
if grep -Eq 'BUG: KASAN|Kernel panic|WARNING: possible circular locking|DEBUG_LOCKS_WARN_ON|list_del corruption|refcount_t: underflow|use-after-free' "$UART"; then
  echo "LINUX-AXI11-01: FAIL kernel sanitizer/lockdep error present" >&2
  fail=1
fi
if [ "$fail" != 0 ]; then exit 1; fi
printf 'QEMU_RC=%s SV_RC=%s QEMU_RC_DESC=%s SV_RC_DESC=%s REASON=%s\n' \
  "$QRC" "$SRC" "$QRC_DESC" "$SRC_DESC" "$META_REASON" > "$LOGDIR/run-meta.txt"
echo "LINUX-AXI11-01: PASS (QEMU Linux guest -> bidir_axi_dma driver/userspace: MMIO, DMA 32B/256B, error, timeout, IRQ)"
