#!/usr/bin/env bash
# AXI-19 instance isolation: two real QEMU+SV multi-IRQ instances run
# concurrently with independent generated configs/shm/logs/IRQ lines.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi19-par-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
pids=()
for i in 1 2; do
  "$REPO_ROOT/sim/run_axi19_real_irq_verilator.sh" > "$WORK/inst$i.log" 2>&1 &
  pids+=("$!")
done
rc=0
for p in "${pids[@]}"; do wait "$p" || rc=1; done
for i in 1 2; do
  cat "$WORK/inst$i.log"
  if ! grep -Fq 'AXI19_REAL_IRQ_TEST: PASS' "$WORK/inst$i.log"; then
    echo "AXI19_PARALLEL_ISOLATION: FAIL instance=$i" >&2
    rc=1
  fi
done
[ "$rc" = 0 ] || exit 1
grep -Fh 'AXI19_REAL_IRQ_TB: PASS' "$WORK/inst1.log" "$WORK/inst2.log" | \
  grep -Fq 'profile=alt-4irq-2cpu-128m-id8 irq_count=4' || {
    echo "AXI19_PARALLEL_ISOLATION: FAIL unexpected IRQ counts" >&2; exit 1; }
echo "AXI19_PARALLEL_ISOLATION: PASS (2 concurrent real QEMU+SV 4-line IRQ instances isolated)"
