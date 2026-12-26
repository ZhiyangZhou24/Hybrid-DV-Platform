#!/usr/bin/env bash
# AXI-19 multi-line IRQ bridge regression (SV/DPI signal matrix, no QEMU needed).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi19-irq-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi19_multi_irq_tb --Mdir "$WORK/obj" \
  -GIRQ_LINES=4 -GSIGNAL_BASE=56 \
  -I"$HERE/sv" -I"$HERE/tests" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi19_multi_irq_tb.sv" "$HERE/sv/qemu_soc.sv" \
  "$HERE/sv/qemu_axi_master.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_qemu_backend.sv" "$HERE/bridge/dpi_bridge.c" \
  -o "$WORK/axi19_tb" > "$WORK/build.log" 2>&1 || {
    tail -120 "$WORK/build.log" >&2; exit 1; }
"$WORK/axi19_tb" "+DPI_SHM=$WORK/bridge.shm" > "$WORK/run.log" 2>&1 || {
  cat "$WORK/run.log" >&2; exit 1; }
cat "$WORK/run.log"
grep -Fq 'AXI19_MULTI_IRQ: PASS' "$WORK/run.log"
grep -Fq 'AXI19_MULTI_IRQ: PASS' "$WORK/run.log" >/dev/null
echo "AXI19_MULTI_IRQ_CASE: PASS (4 independent level/edge bridge lines, repeat/clear/reset)"
