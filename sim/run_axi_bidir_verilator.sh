#!/usr/bin/env bash
# AXI2-BIDIR-001: real-QEMU guest + DUT five-channel bidirectional AXI loop.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-bidir-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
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
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/start.S" -o "$WORK/start.o"
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/axi_bidir.c" -o "$WORK/axi_bidir.o"
"$LD_LLD" -T "$HERE/guest/link.ld" -o "$WORK/axi_bidir.elf" "$WORK/start.o" "$WORK/axi_bidir.o"
SHM="$WORK/bridge"; UART="$WORK/uart.log"; META="$WORK/supervisor-meta.json"
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi-bidir" \
  --sv-cmd "$WORK/axi_bidir_tb" --sv-arg="+DPI_SHM=$SHM" --sv-log "$WORK/sv.log" \
  --sv-ready-marker "AXI2_BIDIR_READY" --ready-timeout 10 \
  --qemu-cmd "$QEMU_BIN" \
  --qemu-arg=-M --qemu-arg=virt,uvm-proxy=on,gic-version=3 \
  --qemu-arg=-cpu --qemu-arg=cortex-a57 --qemu-arg=-m --qemu-arg=256 \
  --qemu-arg=-accel --qemu-arg=tcg,thread=multi \
  --qemu-arg=-display --qemu-arg=none --qemu-arg=-monitor --qemu-arg=none \
  --qemu-arg=-kernel --qemu-arg="$WORK/axi_bidir.elf" \
  --qemu-arg=-serial --qemu-arg="file:$UART" \
  --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$SHM" \
  --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on \
  --qemu-log "$WORK/qemu.log" --overall-timeout 30 --exit-grace 3 \
  --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
  --meta-file "$META" --shm "$SHM" \
  --require-text "$WORK/sv.log::AXI2_BIDIR_001: PASS" \
  --require-text "$WORK/sv.log::VCORE_FINISH code=0" \
  --require-text "$UART::GUEST_AXI2_BIDIR_PASS" > "$WORK/supervisor.log" 2>&1
suprc=$?
set -e
cat "$WORK/supervisor.log"
cat "$WORK/sv.log"
cat "$UART" 2>/dev/null || true
if [ "$suprc" != 0 ]; then
  echo "AXI2_BIDIR_001: FAIL supervisor_rc=$suprc" >&2
  cat "$META" >&2 || true
  cat "$WORK/qemu.log" >&2 || true
  exit 1
fi
grep -q 'AXI2_BIDIR_001: PASS' "$WORK/sv.log"
grep -q 'VCORE_FINISH code=0' "$WORK/sv.log"
grep -q 'GUEST_AXI2_BIDIR_PASS' "$UART"
echo "AXI2_BIDIR_001: PASS (guest START -> DUT M_AXI read -> reverse R -> forward B -> guest result)"
