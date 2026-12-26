#!/usr/bin/env bash
# HDVP AXI-06 real-QEMU + Verilator nested test: bare-metal guest writes a
# descriptor to system RAM and issues a forward START write; the SV harness
# holds the forward B response while its non-blocking reverse read of the
# descriptor completes, advancing SV clock/IRQ, then completes B. Guest then
# writes the SV debug finish page.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
# Refuse unsupported/invalid platform config before building or launching QEMU.
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" \
  --ram-base 0x40000000 --ram-size 0x10000000 >/dev/null
source "$HERE/verilator_env.sh"
CC_A64="${CC_A64:-clang}"
LD_LLD="${LD_LLD:-ld.lld}"
resolve_exec() { # name/path
  local x="$1"
  case "$x" in
    */*) printf '%s\n' "$x" ;;
    *) command -v "$x" 2>/dev/null || printf '%s\n' "$x" ;;
  esac
}
for x in "$QEMU_BIN" "$CC_A64" "$LD_LLD"; do
  r="$(resolve_exec "$x")"
  [ -x "$r" ] || { echo "ERROR: required executable not found: $x" >&2; exit 1; }
done
CC_A64="$(resolve_exec "$CC_A64")"
LD_LLD="$(resolve_exec "$LD_LLD")"
QEMU_BIN="$(realpath "$QEMU_BIN")"
GUEST_SRC="$HERE/guest/reverse_async.c"
while [ $# -gt 0 ]; do
  case "$1" in
    --guest-src) GUEST_SRC="${2:?missing value}"; shift 2 ;;
    -h|--help) echo "Usage: $0 [--guest-src PATH]"; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done
[ -r "$GUEST_SRC" ] || { echo "ERROR: guest source unreadable: $GUEST_SRC" >&2; exit 1; }
GUEST_SRC="$(realpath "$GUEST_SRC")"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-rev-async-qemu-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal -Wno-BLKANDNBLK --timescale 1ns/1ps \
  --top-module reverse_async_tb --Mdir "$WORK/obj" \
  -I"$HERE/sv" -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/sv/reverse_async_tb.sv" "$HERE/bridge/dpi_bridge.c" -o "$WORK/reverse_async_tb" \
  > "$WORK/verilator_build.log" 2>&1 || { tail -40 "$WORK/verilator_build.log" >&2; exit 1; }
python3 "$HERE/check_dpi_protos.py" "$WORK/obj/Vreverse_async_tb__Dpi.h" > "$WORK/dpi_proto.log"
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/start.S" -o "$WORK/start.o"
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$GUEST_SRC" -o "$WORK/reverse_async.o"
"$LD_LLD" -T "$HERE/guest/link.ld" -o "$WORK/reverse_async.elf" "$WORK/start.o" "$WORK/reverse_async.o"
SHM="$WORK/bridge"
UART="$WORK/uart.log"
META="$WORK/supervisor-meta.json"
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "reverse-async-qemu" \
  --sv-cmd "$WORK/reverse_async_tb" --sv-arg="+DPI_SHM=$SHM" --sv-log "$WORK/sv.log" \
  --sv-ready-marker "REVERSE_ASYNC_READY" --ready-timeout 10 \
  --qemu-cmd "$QEMU_BIN" \
  --qemu-arg=-M --qemu-arg=virt,uvm-proxy=on,gic-version=3 \
  --qemu-arg=-cpu --qemu-arg=cortex-a57 --qemu-arg=-m --qemu-arg=256 \
  --qemu-arg=-accel --qemu-arg=tcg,thread=multi \
  --qemu-arg=-display --qemu-arg=none --qemu-arg=-monitor --qemu-arg=none \
  --qemu-arg=-kernel --qemu-arg="$WORK/reverse_async.elf" \
  --qemu-arg=-serial --qemu-arg="file:$UART" \
  --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$SHM" \
  --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on \
  --qemu-log "$WORK/qemu.log" --overall-timeout 30 --exit-grace 3 \
  --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
  --meta-file "$META" --shm "$SHM" \
  --require-text "$WORK/sv.log::REVERSE_ASYNC_NESTED PASS" \
  --require-text "$WORK/sv.log::REVERSE_ASYNC_FORWARD_B PASS" \
  --require-text "$WORK/sv.log::VCORE_FINISH code=0" \
  --require-text "$WORK/sv.log::data=0x1122334455667788 resp=0" \
  --require-text "$UART::GUEST_ASYNC_REVERSE_PASS" > "$WORK/supervisor.log" 2>&1
suprc=$?
set -e
cat "$WORK/supervisor.log"
cat "$WORK/sv.log" 2>/dev/null || true
cat "$UART" 2>/dev/null || true
if grep -q 'REVERSE_ASYNC_REJECT' "$WORK/sv.log" 2>/dev/null; then
  cat "$WORK/qemu.log" >&2 || true
  echo "REVERSE ASYNC QEMU: FAIL (explicit reject marker)" >&2
  exit 1
fi
if [ "$suprc" != 0 ]; then
  echo "REVERSE ASYNC QEMU: FAIL (supervisor_rc=$suprc)" >&2
  cat "$META" >&2 || true
  cat "$WORK/qemu.log" >&2 || true
  exit 1
fi
grep -q 'REVERSE_ASYNC_NESTED PASS' "$WORK/sv.log"
grep -q 'REVERSE_ASYNC_FORWARD_B PASS' "$WORK/sv.log"
grep -q 'VCORE_FINISH code=0' "$WORK/sv.log"
grep -q 'GUEST_ASYNC_REVERSE_PASS' "$UART"
echo "REVERSE ASYNC QEMU: PASS (guest START -> reverse descriptor read -> forward B; debug finish preserved)"
