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
SV_PID=""; QEMU_PID=""
cleanup() {
  [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null || true
  [ -n "$SV_PID" ] && kill "$SV_PID" 2>/dev/null || true
  [ -n "$QEMU_PID" ] && wait "$QEMU_PID" 2>/dev/null || true
  [ -n "$SV_PID" ] && wait "$SV_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal -Wno-BLKANDNBLK --timescale 1ns/1ps \
  --top-module reverse_async_tb --Mdir "$WORK/obj" \
  -I"$HERE/sv" -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/sv/reverse_async_tb.sv" "$HERE/bridge/dpi_bridge.c" -o "$WORK/reverse_async_tb" \
  > "$WORK/verilator_build.log" 2>&1 || { tail -40 "$WORK/verilator_build.log" >&2; exit 1; }
python3 "$HERE/check_dpi_protos.py" "$WORK/obj/Vreverse_async_tb__Dpi.h" > "$WORK/dpi_proto.log"
"$CC_A64" --target=aarch64-none-elf -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/start.S" -o "$WORK/start.o"
"$CC_A64" --target=aarch64-none-elf -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$GUEST_SRC" -o "$WORK/reverse_async.o"
"$LD_LLD" -T "$HERE/guest/link.ld" -o "$WORK/reverse_async.elf" "$WORK/start.o" "$WORK/reverse_async.o"
SHM="$WORK/bridge"
UART="$WORK/uart.log"
stdbuf -oL "$WORK/reverse_async_tb" "+DPI_SHM=$SHM" > "$WORK/sv.log" 2>&1 &
SV_PID=$!
for i in $(seq 1 200); do
  if grep -q 'REVERSE_ASYNC_READY' "$WORK/sv.log" 2>/dev/null; then break; fi
  kill -0 "$SV_PID" 2>/dev/null || { cat "$WORK/sv.log" >&2; exit 1; }
  sleep 0.05
done
grep -q 'REVERSE_ASYNC_READY' "$WORK/sv.log" || { cat "$WORK/sv.log" >&2; exit 1; }
"$QEMU_BIN" -M virt,uvm-proxy=on,gic-version=3 -cpu cortex-a57 -m 256 \
  -accel tcg,thread=multi -display none -monitor none \
  -kernel "$WORK/reverse_async.elf" -serial "file:$UART" \
  -global "axi-proxy.shm-path=$SHM" -global axi-proxy.reverse=on \
  > "$WORK/qemu.log" 2>&1 &
QEMU_PID=$!
for i in $(seq 1 400); do
  if grep -q 'REVERSE_ASYNC_REJECT' "$WORK/sv.log" 2>/dev/null; then
    cat "$WORK/sv.log" >&2; cat "$WORK/qemu.log" >&2; exit 1
  fi
  if grep -q 'REVERSE_ASYNC_NESTED PASS' "$WORK/sv.log" 2>/dev/null &&
     grep -q 'REVERSE_ASYNC_FORWARD_B PASS' "$WORK/sv.log" 2>/dev/null &&
     grep -q 'VCORE_FINISH code=0' "$WORK/sv.log" 2>/dev/null &&
     grep -q 'GUEST_ASYNC_REVERSE_PASS' "$UART" 2>/dev/null; then break; fi
  kill -0 "$SV_PID" 2>/dev/null || { cat "$WORK/sv.log" >&2; cat "$WORK/qemu.log" >&2; exit 1; }
  kill -0 "$QEMU_PID" 2>/dev/null || { cat "$WORK/sv.log" >&2; cat "$WORK/qemu.log" >&2; exit 1; }
  sleep 0.05
done
grep -q 'REVERSE_ASYNC_REJECT' "$WORK/sv.log" && { cat "$WORK/sv.log" >&2; exit 1; }
grep -q 'REVERSE_ASYNC_NESTED PASS' "$WORK/sv.log" || { cat "$WORK/sv.log" >&2; cat "$WORK/qemu.log" >&2; exit 1; }
grep -q 'REVERSE_ASYNC_FORWARD_B PASS' "$WORK/sv.log" || { cat "$WORK/sv.log" >&2; cat "$WORK/qemu.log" >&2; exit 1; }
grep -q 'VCORE_FINISH code=0' "$WORK/sv.log" || { cat "$WORK/sv.log" >&2; cat "$WORK/qemu.log" >&2; exit 1; }
grep -q 'GUEST_ASYNC_REVERSE_PASS' "$UART" || { cat "$UART" >&2; cat "$WORK/sv.log" >&2; exit 1; }
# Stop only our child QEMU after the guest completed the test.
kill "$QEMU_PID" 2>/dev/null || true
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""
wait "$SV_PID"; svrc=$?
SV_PID=""
cat "$WORK/sv.log"
cat "$UART"
if [ "$svrc" != 0 ] || ! grep -q 'data=0x1122334455667788 resp=0' "$WORK/sv.log"; then
  echo "REVERSE ASYNC QEMU: FAIL (sv_rc=$svrc)" >&2
  exit 1
fi
echo "REVERSE ASYNC QEMU: PASS (guest START -> reverse descriptor read -> forward B; debug finish preserved)"
