#!/usr/bin/env bash
# AXI-16 differential verification: mock vs explicit direct RAM backend.
# Normal: 2 seeds PASS. Negative mutations: drop mock IRQ / swap direct
# completion order / alter recorded ID must each be detected and rejected.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi16-diff-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_differential_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/tests/axi_differential_tb.sv" "$HERE/sv/qemu_axi_slave.sv" \
  "$HERE/sv/axi_mock_backend.sv" "$HERE/sv/axi_direct_ram_backend.sv" \
  "$HERE/bridge/dpi_bridge.c" -o "$WORK/axi16_tb" \
  > "$WORK/build.log" 2>&1 || { tail -120 "$WORK/build.log" >&2; exit 1; }
for seed in 1 305419896; do
  truncate -s 64K "$WORK/ram-$seed.bin"
  "$WORK/axi16_tb" "+SHM=$WORK/bridge-$seed" "+RAM=$WORK/ram-$seed.bin" \
    "+SEED=$seed" > "$WORK/run-$seed.log" 2>&1 || {
      cat "$WORK/run-$seed.log" >&2; exit 1; }
  cat "$WORK/run-$seed.log"
  grep -q "AXI16_DIFFERENTIAL_TEST: PASS" "$WORK/run-$seed.log"
done
# Negative mutation controls: each must make the independent monitor detector
# reject (nonzero exit + explicit marker).
for mut in drop_irq_m swap_order_d wrong_id_m; do
  truncate -s 64K "$WORK/ram-mut-$mut.bin"
  set +e
  "$WORK/axi16_tb" "+SHM=$WORK/bridge-mut-$mut" "+RAM=$WORK/ram-mut-$mut.bin" \
    "+SEED=7" "+MUTATE=$mut" > "$WORK/run-mut-$mut.log" 2>&1
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] || ! grep -Fq "AXI16_MUTATION_DETECTED mode=$mut" "$WORK/run-mut-$mut.log"; then
    echo "AXI16_MUTATION: FAIL mode=$mut rc=$rc (detector missed mutation)" >&2
    cat "$WORK/run-mut-$mut.log" >&2
    exit 1
  fi
  echo "AXI16_MUTATION: PASS mode=$mut rejected rc=$rc"
done
echo "AXI16_DIFFERENTIAL_SUITE: PASS (2 seeds, independent per-path monitors + 3 negative mutations rejected + unsynced race diagnostic)"
