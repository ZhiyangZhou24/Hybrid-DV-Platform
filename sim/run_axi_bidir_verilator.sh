#!/usr/bin/env bash
# AXI2-BIDIR-001: real-QEMU guest + DUT five-channel bidirectional AXI loop.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-bidir-XXXXXX")"
SV_PID=""; QEMU_PID=""
cleanup() {
  [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null || true
  [ -n "$SV_PID" ] && kill "$SV_PID" 2>/dev/null || true
  [ -n "$QEMU_PID" ] && wait "$QEMU_PID" 2>/dev/null || true
  [ -n "$SV_PID" ] && wait "$SV_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" \
  --ram-base 0x40000000 --ram-size 0x10000000 >/dev/null
CC_A64="${CC_A64:-clang}"
LD_LLD="${LD_LLD:-ld.lld}"
resolve_exec() { local x="$1"; case "$x" in */*) printf '%s\n' "$x";; *) command -v "$x" 2>/dev/null || printf '%s\n' "$x";; esac; }
QEMU_BIN="$(realpath "${QEMU_BIN}")"
CC_A64="$(resolve_exec "$CC_A64")"; LD_LLD="$(resolve_exec "$LD_LLD")"
[ -x "$QEMU_BIN" ] && [ -x "$CC_A64" ] && [ -x "$LD_LLD" ] || {
  echo "ERROR: missing QEMU/toolchain executable" >&2; exit 1; }
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_bidir_tb --Mdir "$WORK/obj" -I"$HERE/sv" -I"$HERE/tests" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_bidir_tb.sv" "$HERE/tests/axi_bidir_dut.sv" \
  "$HERE/sv/qemu_axi_master.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_qemu_backend.sv" "$HERE/bridge/dpi_bridge.c" \
  -o "$WORK/axi_bidir_tb" > "$WORK/build.log" 2>&1 || {
    tail -80 "$WORK/build.log" >&2; exit 1; }
"$CC_A64" --target=aarch64-none-elf -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/start.S" -o "$WORK/start.o"
"$CC_A64" --target=aarch64-none-elf -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/axi_bidir.c" -o "$WORK/axi_bidir.o"
"$LD_LLD" -T "$HERE/guest/link.ld" -o "$WORK/axi_bidir.elf" "$WORK/start.o" "$WORK/axi_bidir.o"
SHM="$WORK/bridge"; UART="$WORK/uart.log"
stdbuf -oL "$WORK/axi_bidir_tb" "+DPI_SHM=$SHM" > "$WORK/sv.log" 2>&1 &
SV_PID=$!
for i in $(seq 1 200); do
  grep -q 'AXI2_BIDIR_READY' "$WORK/sv.log" 2>/dev/null && break
  kill -0 "$SV_PID" 2>/dev/null || { cat "$WORK/sv.log" >&2; exit 1; }
  sleep 0.02
done
"$QEMU_BIN" -M virt,uvm-proxy=on,gic-version=3 -cpu cortex-a57 -m 256 \
  -accel tcg,thread=multi -display none -monitor none \
  -kernel "$WORK/axi_bidir.elf" -serial "file:$UART" \
  -global "axi-proxy.shm-path=$SHM" -global axi-proxy.reverse=on \
  > "$WORK/qemu.log" 2>&1 &
QEMU_PID=$!
set +e
wait "$SV_PID"; svrc=$?
set -e
SV_PID=""
kill "$QEMU_PID" 2>/dev/null || true
wait "$QEMU_PID" 2>/dev/null || true
QEMU_PID=""
cat "$WORK/sv.log"
cat "$UART" 2>/dev/null || true
grep -q 'AXI2_BIDIR_001: PASS' "$WORK/sv.log"
grep -q 'VCORE_FINISH code=0' "$WORK/sv.log"
grep -q 'GUEST_AXI2_BIDIR_PASS' "$UART"
[ "$svrc" = 0 ]
echo "AXI2_BIDIR_001: PASS (guest START -> DUT M_AXI read -> reverse R -> forward B -> guest result)"
