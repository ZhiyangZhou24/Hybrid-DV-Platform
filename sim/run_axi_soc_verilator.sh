#!/usr/bin/env bash
# AXI-10 qemu_soc unified component integration test with real QEMU guest.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-soc-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
CONFIG="${AXI_PLATFORM_CONFIG:-$REPO_ROOT/platform/address-map.json}"
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" --config "$CONFIG" >/dev/null
mapfile -t PLAT_QARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" qemu-args)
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
  --top-module axi_soc_tb --Mdir "$WORK/obj" -I"$HERE/sv" -I"$HERE/tests" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_soc_tb.sv" "$HERE/tests/axi_bidir_dut.sv" \
  "$HERE/sv/qemu_soc.sv" "$HERE/sv/qemu_axi_master.sv" \
  "$HERE/sv/qemu_axi_slave.sv" "$HERE/sv/axi_qemu_backend.sv" \
  "$HERE/bridge/dpi_bridge.c" -o "$WORK/axi_soc_tb" > "$WORK/build.log" 2>&1 || {
    tail -100 "$WORK/build.log" >&2; exit 1; }
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/start.S" -o "$WORK/start.o"
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$HERE/guest/axi_bidir.c" -o "$WORK/axi_bidir.o"
"$LD_LLD" -T "$HERE/guest/link.ld" -o "$WORK/axi_bidir.elf" "$WORK/start.o" "$WORK/axi_bidir.o"
SHM="$WORK/bridge"; UART="$WORK/uart.log"; META="$WORK/supervisor-meta.json"
QARGS=(--qemu-cmd "$QEMU_BIN")
for a in "${PLAT_QARGS[@]}"; do QARGS+=("--qemu-arg=$a"); done
QARGS+=(--qemu-arg="-accel" --qemu-arg="tcg,thread=multi"
  --qemu-arg="-display" --qemu-arg="none" --qemu-arg="-monitor" --qemu-arg="none"
  --qemu-arg="-kernel" --qemu-arg="$WORK/axi_bidir.elf"
  --qemu-arg="-serial" --qemu-arg="file:$UART"
  --qemu-arg="-global" --qemu-arg="axi-proxy.shm-path=$SHM"
  --qemu-arg="-global" --qemu-arg="axi-proxy.reverse=on")
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi-soc" \
  --sv-cmd "$WORK/axi_soc_tb" --sv-arg="+DPI_SHM=$SHM" --sv-log "$WORK/sv.log" \
  --sv-ready-marker "AXI_SOC_READY" --ready-timeout 10 \
  "${QARGS[@]}" \
  --qemu-log "$WORK/qemu.log" --overall-timeout 30 --exit-grace 3 \
  --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
  --meta-file "$META" --shm "$SHM" \
  --require-text "$WORK/sv.log::AXI_SOC_TEST: PASS" \
  --require-text "$WORK/sv.log::VCORE_FINISH code=0" \
  --require-text "$UART::GUEST_AXI2_BIDIR_PASS" > "$WORK/supervisor.log" 2>&1
suprc=$?
set -e
cat "$WORK/supervisor.log"
cat "$WORK/sv.log"
cat "$UART" 2>/dev/null || true
if [ "$suprc" != 0 ]; then
  echo "AXI_SOC_TEST: FAIL supervisor_rc=$suprc" >&2
  cat "$META" >&2 || true
  cat "$WORK/qemu.log" >&2 || true
  exit 1
fi
grep -q 'AXI_SOC_TEST: PASS' "$WORK/sv.log"
grep -q 'VCORE_FINISH code=0' "$WORK/sv.log"
grep -q 'GUEST_AXI2_BIDIR_PASS' "$UART"
echo "AXI_SOC_TEST: PASS (qemu_soc M_AXI/S_AXI/IRQ unified loop)"
