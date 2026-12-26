#!/usr/bin/env bash
# AXI-11 example: real QEMU + qemu_soc + native AXI DMA DUT.
# Runs bare-metal DMA flow (DMA-001) and independent MMIO flow (MMIO-001).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$REPO_ROOT/sim/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-example-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
CONFIG="${AXI_PLATFORM_CONFIG:-$REPO_ROOT/platform/address-map.json}"
python3 "$REPO_ROOT/scripts/qemu-platform-guard.py" --config "$CONFIG" >/dev/null
mapfile -t PLAT_QARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" qemu-args)
CC_A64="${CC_A64:-clang}"; LD_LLD="${LD_LLD:-ld.lld}"
resolve_exec() { local x="$1"; case "$x" in */*) printf '%s\n' "$x";; *) command -v "$x" 2>/dev/null || printf '%s\n' "$x";; esac; }
QEMU_BIN="$(realpath "${QEMU_BIN}")"
CC_A64="$(resolve_exec "$CC_A64")"; LD_LLD="$(resolve_exec "$LD_LLD")"
[ -x "$QEMU_BIN" ] && [ -x "$CC_A64" ] && [ -x "$LD_LLD" ] || {
  echo "ERROR: missing QEMU/toolchain executable" >&2; exit 1; }
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module bidir_axi_example_tb --Mdir "$WORK/obj" \
  -I"$REPO_ROOT/sim/sv" -I"$HERE/tb" \
  -CFLAGS "-I$REPO_ROOT/shared -I$REPO_ROOT/sim/bridge -O2" \
  "$HERE/tb/bidir_axi_example_tb.sv" "$HERE/rtl/bidir_axi_dma.sv" \
  "$REPO_ROOT/sim/sv/qemu_soc.sv" "$REPO_ROOT/sim/sv/qemu_axi_master.sv" \
  "$REPO_ROOT/sim/sv/qemu_axi_slave.sv" "$REPO_ROOT/sim/sv/axi_qemu_backend.sv" \
  "$REPO_ROOT/sim/bridge/dpi_bridge.c" -o "$WORK/example_tb" > "$WORK/build.log" 2>&1 || {
    tail -120 "$WORK/build.log" >&2; exit 1; }
build_guest() { # src out
  local src="$1" out="$2"
  "$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
    -fno-stack-protector -mgeneral-regs-only -c "$REPO_ROOT/sim/guest/start.S" -o "$WORK/start.o"
  "$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
    -fno-stack-protector -mgeneral-regs-only -c "$REPO_ROOT/sim/guest/vectors.S" -o "$WORK/vectors.o"
  "$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
    -fno-stack-protector -mgeneral-regs-only -I"$REPO_ROOT/sim/guest" \
    -I"$REPO_ROOT/shared" \
    -c "$src" -o "$WORK/guest.o"
  "$LD_LLD" -T "$REPO_ROOT/sim/guest/link.ld" -o "$out" \
    "$WORK/start.o" "$WORK/vectors.o" "$WORK/guest.o"
}
build_guest "$HERE/guest/dma_test.c" "$WORK/dma_test.elf"
build_guest "$HERE/guest/mmio_test.c" "$WORK/mmio_test.elf"
# Forward slave protocol/WSTRB/burst unit regression (no QEMU).
mkdir -p "$WORK/obj-forward"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_dma_forward_tb --Mdir "$WORK/obj-forward" \
  -I"$REPO_ROOT/sim/sv" -I"$HERE/tb" \
  "$HERE/tb/axi_dma_forward_tb.sv" "$HERE/rtl/bidir_axi_dma.sv" \
  -o "$WORK/forward_tb" > "$WORK/forward_build.log" 2>&1 || {
    tail -120 "$WORK/forward_build.log" >&2; exit 1; }
"$WORK/forward_tb" > "$WORK/forward.log" 2>&1
cat "$WORK/forward.log"
grep -q 'AXI_DMA_FORWARD_TB: PASS' "$WORK/forward.log" || exit 1
run_mode() { # mode elf guest_pass tb_pass
  local mode="$1" elf="$2" gpass="$3" tpass="$4"
  local shm="$WORK/bridge-$mode" uart="$WORK/uart-$mode.log"
  local meta="$WORK/supervisor-meta-$mode.json"
  local qargs=(--qemu-cmd "$QEMU_BIN")
  local a
  for a in "${PLAT_QARGS[@]}"; do qargs+=("--qemu-arg=$a"); done
  qargs+=(--qemu-arg=-accel --qemu-arg=tcg,thread=multi
    --qemu-arg=-display --qemu-arg=none --qemu-arg=-monitor --qemu-arg=none
    --qemu-arg=-kernel --qemu-arg="$elf"
    --qemu-arg=-serial --qemu-arg="file:$uart"
    --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$shm"
    --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on)
  set +e
  python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi-example-$mode" \
    --sv-cmd "$WORK/example_tb" --sv-arg="+DPI_SHM=$shm" --sv-arg="+MODE=$mode" \
    --sv-log "$WORK/tb-$mode.log" \
    --sv-ready-marker "AXI_EXAMPLE_READY mode=$mode" --ready-timeout 10 \
    "${qargs[@]}" \
    --qemu-log "$WORK/qemu-$mode.log" --overall-timeout 30 --exit-grace 3 \
    --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
    --meta-file "$meta" --shm "$shm" \
    --require-text "$WORK/tb-$mode.log::$tpass" \
    --require-text "$WORK/tb-$mode.log::VCORE_FINISH code=0" \
    --require-text "$uart::$gpass" > "$WORK/supervisor-$mode.log" 2>&1
  local suprc=$?
  set -e
  cat "$WORK/supervisor-$mode.log"
  cat "$WORK/tb-$mode.log"
  cat "$uart" 2>/dev/null || true
  if [ "$suprc" != 0 ]; then
    echo "AXI_EXAMPLE mode=$mode: FAIL supervisor_rc=$suprc" >&2
    cat "$meta" >&2 || true
    cat "$WORK/qemu-$mode.log" >&2 || true
    exit 1
  fi
  grep -q "AXI_EXAMPLE_READY mode=$mode" "$WORK/tb-$mode.log"
  grep -q "$tpass" "$WORK/tb-$mode.log"
  grep -q 'VCORE_FINISH code=0' "$WORK/tb-$mode.log"
  grep -q "$gpass" "$uart"
}
run_mode dma "$WORK/dma_test.elf" GUEST_AXI_DMA_PASS "AXI_DMA_EXAMPLE_TB: PASS"
grep -q 'GUEST_AXI_DMA_IMMEDIATE_PASS' "$WORK/uart-dma.log"
grep -q 'GUEST_AXI_DMA_DELAYED_PASS' "$WORK/uart-dma.log"
echo "AXI_DMA_001: PASS (descriptor DDR -> local SRAM -> DDR, M_AXI verify, immediate+delayed WFI/IRQ)"
run_mode mmio "$WORK/mmio_test.elf" GUEST_AXI_MMIO_PASS "AXI_MMIO_EXAMPLE_TB: PASS"
echo "AXI_MMIO_001: PASS (independent forward M_AXI CSR MMIO, reverse path idle)"
