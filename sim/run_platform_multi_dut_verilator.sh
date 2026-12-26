#!/usr/bin/env bash
# Standard multi-DUT entry: same qemu_soc/qemu_soc_if + launch flow, switching
# DUT wiring (DUT_KIND 0=SoC test DUT, 1=native DMA example) and platform config.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
DUT_NAME="${1:-soc}"
case "$DUT_NAME" in
  soc) DUT_KIND=0 ;;
  dma) DUT_KIND=1 ;;
  *) echo "usage: $0 <soc|dma> [config.json]" >&2; exit 2 ;;
esac
CONFIG="${2:-${AXI_PLATFORM_CONFIG:-$REPO_ROOT/platform/address-map.json}}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-platform-${DUT_NAME}-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
CC_A64="${CC_A64:-clang}"; LD_LLD="${LD_LLD:-ld.lld}"
resolve_exec() { local x="$1"; case "$x" in */*) printf '%s\n' "$x";; *) command -v "$x" 2>/dev/null || printf '%s\n' "$x";; esac; }
QEMU_BIN="$(realpath "${QEMU_BIN}")"
CC_A64="$(resolve_exec "$CC_A64")"; LD_LLD="$(resolve_exec "$LD_LLD")"
[ -x "$QEMU_BIN" ] && [ -x "$CC_A64" ] && [ -x "$LD_LLD" ] || {
  echo "ERROR: missing QEMU/toolchain executable" >&2; exit 1; }
mkdir -p "$WORK/generated" "$WORK/obj"
python3 "$REPO_ROOT/scripts/gen-address-map.py" --write --config "$CONFIG" \
  --out-root "$WORK/generated" > "$WORK/generate.log" 2>&1
mapfile -t PLAT_QARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" qemu-args)
mapfile -t PLAT_SVARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" sv-plusargs)
RAM_BYTES=$(python3 - "$REPO_ROOT" "$CONFIG" <<'PY'
import sys
sys.path.insert(0, sys.argv[1] + "/scripts")
import hdvsoc_platform as hp
cfg = hp.normalize_config(hp.load_config(sys.argv[2]))
print(hp.parse_num(cfg["qemu"]["ram_size"]))
PY
)
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_platform_multi_dut_tb --Mdir "$WORK/obj" \
  -GDUT_KIND="$DUT_KIND" \
  -I"$WORK/generated/sim/sv" -I"$REPO_ROOT/sim/sv" -I"$REPO_ROOT/sim/tests" \
  -I"$REPO_ROOT/examples/bidirectional_axi/rtl" \
  -CFLAGS "-I$WORK/generated/shared -I$REPO_ROOT/shared -I$REPO_ROOT/sim/bridge -O2" \
  "$REPO_ROOT/sim/tests/axi_platform_multi_dut_tb.sv" \
  "$REPO_ROOT/sim/tests/axi_bidir_dut.sv" \
  "$REPO_ROOT/examples/bidirectional_axi/rtl/bidir_axi_dma.sv" \
  "$REPO_ROOT/sim/sv/qemu_soc.sv" "$REPO_ROOT/sim/sv/qemu_axi_master.sv" \
  "$REPO_ROOT/sim/sv/qemu_axi_slave.sv" "$REPO_ROOT/sim/sv/axi_qemu_backend.sv" \
  "$REPO_ROOT/sim/bridge/dpi_bridge.c" -o "$WORK/dut_tb" > "$WORK/build.log" 2>&1 || {
    tail -120 "$WORK/build.log" >&2; exit 1; }
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$REPO_ROOT/sim/guest/start.S" -o "$WORK/start.o"
if [ "$DUT_KIND" = 0 ]; then
  "$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
    -fno-stack-protector -mgeneral-regs-only -I"$WORK/generated/shared" \
    -I"$REPO_ROOT/shared" \
    -c "$REPO_ROOT/sim/guest/axi_bidir.c" -o "$WORK/guest.o"
  "$LD_LLD" -T "$REPO_ROOT/sim/guest/link.ld" -o "$WORK/guest.elf" \
    "$WORK/start.o" "$WORK/guest.o"
  GUEST_PASS='GUEST_AXI2_BIDIR_PASS'
else
  "$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
    -fno-stack-protector -mgeneral-regs-only -c "$REPO_ROOT/sim/guest/vectors.S" -o "$WORK/vectors.o"
  "$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
    -fno-stack-protector -mgeneral-regs-only -I"$WORK/generated/shared" \
    -I"$REPO_ROOT/shared" -I"$REPO_ROOT/sim/guest" \
    -c "$REPO_ROOT/examples/bidirectional_axi/guest/dma_test.c" -o "$WORK/guest.o"
  "$LD_LLD" -T "$REPO_ROOT/sim/guest/link.ld" -o "$WORK/guest.elf" \
    "$WORK/start.o" "$WORK/vectors.o" "$WORK/guest.o"
  GUEST_PASS='GUEST_AXI_DMA_PASS'
fi
SHM="$WORK/bridge.shm"; UART="$WORK/uart.log"; SVLOG="$WORK/sv.log"
META="$WORK/supervisor-meta.json"
QEMU_ARGS=(--qemu-cmd "$QEMU_BIN")
for a in "${PLAT_QARGS[@]}"; do QEMU_ARGS+=("--qemu-arg=$a"); done
QEMU_ARGS+=(--qemu-arg=-accel --qemu-arg=tcg,thread=multi
  --qemu-arg=-display --qemu-arg=none --qemu-arg=-monitor --qemu-arg=none
  --qemu-arg=-kernel --qemu-arg="$WORK/guest.elf"
  --qemu-arg=-serial --qemu-arg="file:$UART"
  --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$SHM"
  --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on)
SV_ARGS=(--sv-cmd "$WORK/dut_tb" --sv-arg="+DPI_SHM=$SHM"
  --sv-arg="+EXPECT_RAM_BYTES=$RAM_BYTES")
for a in "${PLAT_SVARGS[@]}"; do SV_ARGS+=("--sv-arg=$a"); done
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi-platform-$DUT_NAME" \
  "${SV_ARGS[@]}" --sv-log "$SVLOG" \
  --sv-ready-marker "AXI_PLATFORM_DUT_READY" --ready-timeout 20 \
  "${QEMU_ARGS[@]}" --qemu-log "$WORK/qemu.log" \
  --overall-timeout 90 --exit-grace 5 --terminate-grace 2 \
  --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
  --meta-file "$META" --shm "$SHM" \
  --require-text "$SVLOG::AXI_PLATFORM_DUT: PASS" \
  --require-text "$SVLOG::VCORE_FINISH code=0" \
  --require-text "$UART::$GUEST_PASS" > "$WORK/supervisor.log" 2>&1
suprc=$?
set -e
cat "$WORK/supervisor.log" || true
cat "$SVLOG" 2>/dev/null || true
cat "$UART" 2>/dev/null || true
if [ "$suprc" != 0 ]; then
  echo "AXI_PLATFORM_DUT_TEST: FAIL dut=$DUT_NAME supervisor_rc=$suprc" >&2
  cat "$META" >&2 || true
  cat "$WORK/qemu.log" >&2 || true
  exit 1
fi
grep -Fq 'AXI_PLATFORM_DUT: PASS' "$SVLOG"
grep -Fq 'VCORE_FINISH code=0' "$SVLOG"
grep -Fq "$GUEST_PASS" "$UART"
echo "AXI_PLATFORM_DUT_TEST: PASS dut=$DUT_NAME config=$CONFIG"
