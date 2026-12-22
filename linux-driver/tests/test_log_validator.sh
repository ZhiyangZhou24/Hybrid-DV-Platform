#!/usr/bin/env bash
# DMA-08 negative log-validator self-test.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
DRIVER_DIR="$(cd "$HERE/.." && pwd -P)"
# Load standard workspace environment only when its logical workspace resolves
# to this physical package (MIG-R1-01 package isolation; explicit env wins).
pkgroot="$(cd "$HERE/../.." && pwd -P)"
_uvm_workspace_env_loaded=0
_uvm_scan_dir="$HERE"
for _uvm_i in 1 2 3 4 5; do
  if [ -f "$_uvm_scan_dir/env.sh" ] && grep -q "UVM/QEMU co-simulation workspace environment" "$_uvm_scan_dir/env.sh" 2>/dev/null; then
    _uvm_cosim_real="$(readlink -f "$_uvm_scan_dir/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ -n "$_uvm_cosim_real" ] && [ "$_uvm_cosim_real" = "$pkgroot" ]; then
      # shellcheck disable=SC1090
      source "$_uvm_scan_dir/env.sh"
      _uvm_workspace_env_loaded=1
      break
    fi
  fi
  _uvm_scan_dir="$(dirname "$_uvm_scan_dir")"
done
if [ "$_uvm_workspace_env_loaded" = 1 ]; then
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded
else
  if [ -n "${UVM_ENV_ROOT:-}" ]; then
    _uvm_amb_cosim="$(readlink -f "$UVM_ENV_ROOT/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ "$_uvm_amb_cosim" != "$pkgroot" ]; then
      echo "ERROR: inherited workspace environment from $UVM_ENV_ROOT does not match this package ($pkgroot); start a clean shell or source this workspace's env.sh" >&2
      exit 1
    fi
  fi
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded _uvm_amb_cosim
fi
HANDOFF_ROOT="${HANDOFF_ROOT:-$(cd "$DRIVER_DIR/../.." && pwd -P)}"
LINUX_TEST_DIR="${LINUX_TEST_DIR:-$HANDOFF_ROOT/.build/linux-test}"
VALIDATOR="$DRIVER_DIR/check_linux_log.py"
OUTDIR="${OUTDIR:-$LINUX_TEST_DIR/validator-negatives}"
DEFAULT_LOG="${DEFAULT_LOG:-$HERE/fixtures/default.uart.log}"
TWO_LOG="${TWO_LOG:-$HERE/fixtures/two_threads.uart.log}"
SCENARIO0_LOG="${SCENARIO0_LOG:-$HERE/fixtures/scenario0.uart.log}"
SCENARIO1_LOG="${SCENARIO1_LOG:-$HERE/fixtures/scenario1.uart.log}"
R2_01_LOG="${R2_01_LOG:-$HERE/fixtures/r2_01_injection.uart.log}"
SCENARIO3_LOG="${SCENARIO3_LOG:-$HERE/fixtures/scenario3.uart.log}"
SCENARIO4_LOG="${SCENARIO4_LOG:-$HERE/fixtures/scenario4.uart.log}"
K14_XCORE_LOG="${K14_XCORE_LOG:-$HERE/fixtures/kdma14_xcore.uart.log}"
K14_XTERM_LOG="${K14_XTERM_LOG:-$HERE/fixtures/kdma14_xterm.uart.log}"
K15_KASAN_LOG="${K15_KASAN_LOG:-$HERE/fixtures/kdma15_kasan.uart.log}"
K15_LOCK_LOG="${K15_LOCK_LOG:-$HERE/fixtures/kdma15_lockdep.uart.log}"
K14_FAULTS_LOG="${K14_FAULTS_LOG:-$HERE/fixtures/kdma14_faults.uart.log}"

for f in "$DEFAULT_LOG" "$TWO_LOG" "$SCENARIO0_LOG" "$SCENARIO1_LOG" "$R2_01_LOG" "$SCENARIO3_LOG" "$SCENARIO4_LOG" "$K14_XCORE_LOG" "$K14_XTERM_LOG" "$K15_KASAN_LOG" "$K15_LOCK_LOG" "$K14_FAULTS_LOG"; do
  [ -f "$f" ] || { echo "missing baseline $f" >&2; exit 1; }
done
mkdir -p "$OUTDIR"
rm -f "$OUTDIR"/*.log "$OUTDIR/summary.log"
SUMMARY="$OUTDIR/summary.log"
: > "$SUMMARY"
fails=0

run_val() {
  local name="$1" expect="$2" log="$3"; shift 3
  local out rc
  set +e
  out="$(python3 "$VALIDATOR" "$log" "$@" 2>&1)"
  rc=$?
  set -e
  printf '%s\n' "$out" > "$OUTDIR/$name.validate.log"
  if { [ "$expect" = pass ] && [ "$rc" = 0 ]; } || { [ "$expect" = fail ] && [ "$rc" != 0 ]; }; then
    echo "PASS  $name expect=$expect rc=$rc" | tee -a "$SUMMARY"
  else
    echo "FAIL  $name expect=$expect rc=$rc" | tee -a "$SUMMARY"
    cat "$OUTDIR/$name.validate.log" | tee -a "$SUMMARY"
    fails=$((fails+1))
  fi
}

cp "$DEFAULT_LOG" "$OUTDIR/01_default_positive.log"
run_val 01_default_positive pass "$OUTDIR/01_default_positive.log" \
  --mode dmatest --thread dma0chan0-copy0:8
cp "$TWO_LOG" "$OUTDIR/02_two_threads_positive.log"
run_val 02_two_threads_positive pass "$OUTDIR/02_two_threads_positive.log" \
  --mode dmatest --thread dma0chan0-copy0:4 --thread dma0chan0-copy1:4

python3 - "$TWO_LOG" "$OUTDIR/03_other_thread_failure.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s=s.replace("dma0chan0-copy1: summary 4 tests, 0 failures",
            "dma0chan0-copy1: summary 4 tests, 1 failures")
s=s.replace("dma0chan0-copy1: result #1: 'test passed'",
            "dma0chan0-copy1: result #1: 'test failed'")
open(sys.argv[2],"w").write(s)
PY
run_val 03_other_thread_failure fail "$OUTDIR/03_other_thread_failure.log" \
  --mode dmatest --thread dma0chan0-copy0:4 --thread dma0chan0-copy1:4

python3 - "$TWO_LOG" "$OUTDIR/04_missing_thread.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "dma0chan0-copy1" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 04_missing_thread fail "$OUTDIR/04_missing_thread.log" \
  --mode dmatest --thread dma0chan0-copy0:4 --thread dma0chan0-copy1:4

python3 - "$DEFAULT_LOG" "$OUTDIR/05_fewer_iterations_summary.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s=s.replace("dma0chan0-copy0: summary 8 tests, 0 failures",
            "dma0chan0-copy0: summary 7 tests, 0 failures")
open(sys.argv[2],"w").write(s)
PY
run_val 05_fewer_iterations_summary fail "$OUTDIR/05_fewer_iterations_summary.log" \
  --mode dmatest --thread dma0chan0-copy0:8

python3 - "$DEFAULT_LOG" "$OUTDIR/06_missing_result_line.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "dma0chan0-copy0: result #8:" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 06_missing_result_line fail "$OUTDIR/06_missing_result_line.log" \
  --mode dmatest --thread dma0chan0-copy0:8

python3 - "$DEFAULT_LOG" "$OUTDIR/07_wait_timeout.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s=s.replace("[VCORE_LINUX_INIT] dmatest finished (run=N)",
            "[VCORE_LINUX_INIT] dmatest wait timeout")
open(sys.argv[2],"w").write(s)
PY
run_val 07_wait_timeout fail "$OUTDIR/07_wait_timeout.log" \
  --mode dmatest --thread dma0chan0-copy0:8

python3 - "$DEFAULT_LOG" "$OUTDIR/08_module_load_fail.log" <<'PY'
import sys,re
s=open(sys.argv[1]).read()
s=re.sub(r'(finit_module /dmatest\.ko .* ret=)0', r'\1-1', s)
open(sys.argv[2],"w").write(s)
PY
run_val 08_module_load_fail fail "$OUTDIR/08_module_load_fail.log" \
  --mode dmatest --thread dma0chan0-copy0:8

python3 - "$DEFAULT_LOG" "$OUTDIR/09_missing_summary.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if ": summary " not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 09_missing_summary fail "$OUTDIR/09_missing_summary.log" \
  --mode dmatest --thread dma0chan0-copy0:8

for marker in "Oops: test" "BUG: test" "Kernel panic - not syncing: test"; do
  name="10_fatal_$(echo "$marker" | tr ' :' '__' | tr -cd 'A-Za-z0-9_')"
  cp "$DEFAULT_LOG" "$OUTDIR/$name.log"
  echo "$marker" >> "$OUTDIR/$name.log"
  run_val "$name" fail "$OUTDIR/$name.log" \
    --mode dmatest --thread dma0chan0-copy0:8
done

cp "$SCENARIO0_LOG" "$OUTDIR/11_provider_scenario0_positive.log"
run_val 11_provider_scenario0_positive pass "$OUTDIR/11_provider_scenario0_positive.log" \
  --mode provider --expect-scenario 0
cp "$SCENARIO1_LOG" "$OUTDIR/12_provider_scenario1_positive.log"
run_val 12_provider_scenario1_positive pass "$OUTDIR/12_provider_scenario1_positive.log" \
  --mode provider --expect-scenario 1

python3 - "$SCENARIO0_LOG" "$OUTDIR/13_provider_pass_scenario99.log" <<'PY'
import sys
s=open(sys.argv[1]).read().replace("VCORE_DMA_TEST: PASS scenario=0",
                                   "VCORE_DMA_TEST: PASS scenario=99")
open(sys.argv[2],"w").write(s)
PY
run_val 13_provider_pass_scenario99 fail "$OUTDIR/13_provider_pass_scenario99.log" \
  --mode provider --expect-scenario 0

cp "$SCENARIO0_LOG" "$OUTDIR/14_provider_swap_expect1.log"
run_val 14_provider_swap_expect1 fail "$OUTDIR/14_provider_swap_expect1.log" \
  --mode provider --expect-scenario 1
cp "$SCENARIO1_LOG" "$OUTDIR/15_provider_swap_expect0.log"
run_val 15_provider_swap_expect0 fail "$OUTDIR/15_provider_swap_expect0.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO0_LOG" "$OUTDIR/16_provider_duplicate_start.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s += "\nVCORE_DMA_TEST: start scenario=0\n"
open(sys.argv[2],"w").write(s)
PY
run_val 16_provider_duplicate_start fail "$OUTDIR/16_provider_duplicate_start.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO0_LOG" "$OUTDIR/17_provider_duplicate_pass.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s += "\nVCORE_DMA_TEST: PASS scenario=0\n"
open(sys.argv[2],"w").write(s)
PY
run_val 17_provider_duplicate_pass fail "$OUTDIR/17_provider_duplicate_pass.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO0_LOG" "$OUTDIR/18_provider_missing_subitem.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "range boundaries PASS" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 18_provider_missing_subitem fail "$OUTDIR/18_provider_missing_subitem.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO0_LOG" "$OUTDIR/19_provider_wrong_load_param.log" <<'PY'
import sys
s=open(sys.argv[1]).read().replace('params="scenario=0"', 'params="scenario=1"')
open(sys.argv[2],"w").write(s)
PY
run_val 19_provider_wrong_load_param fail "$OUTDIR/19_provider_wrong_load_param.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO0_LOG" "$OUTDIR/20_provider_missing_start.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "VCORE_DMA_TEST: start scenario=" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 20_provider_missing_start fail "$OUTDIR/20_provider_missing_start.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO1_LOG" "$OUTDIR/21_provider_missing_scenario1_item.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "held-channel unbind/rebind copy PASS" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 21_provider_missing_scenario1_item fail "$OUTDIR/21_provider_missing_scenario1_item.log" \
  --mode provider --expect-scenario 1

cp "$R2_01_LOG" "$OUTDIR/22_r2_01_injection_positive.log"
run_val 22_r2_01_injection_positive pass "$OUTDIR/22_r2_01_injection_positive.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3
cp "$SCENARIO3_LOG" "$OUTDIR/23_scenario3_barrier_positive.log"
run_val 23_scenario3_barrier_positive pass "$OUTDIR/23_scenario3_barrier_positive.log" \
  --mode provider --expect-scenario 3

python3 - "$R2_01_LOG" "$OUTDIR/24_no_injection.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "VCORE_IRQ_INJECT:" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 24_no_injection fail "$OUTDIR/24_no_injection.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3

python3 - "$R2_01_LOG" "$OUTDIR/25_wrong_injection_count.log" <<'PY'
import sys
lines=open(sys.argv[1]).read().splitlines(True)
removed=False
out=[]
for l in lines:
    if not removed and "VCORE_IRQ_INJECT: write #3" in l:
        removed=True
        continue
    out.append(l)
open(sys.argv[2],"w").writelines(out)
PY
run_val 25_wrong_injection_count fail "$OUTDIR/25_wrong_injection_count.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3

python3 - "$R2_01_LOG" "$OUTDIR/26_injection_bad_stage.log" <<'PY'
import sys,re
lines=open(sys.argv[1]).read().splitlines(True)
out=[]
for l in lines:
    if "VCORE_IRQ_INJECT: write #" in l:
        l=re.sub(r"^\s*\[\s*[0-9]+\.[0-9]+\]", "[   99.000000]", l)
    out.append(l)
open(sys.argv[2],"w").writelines(out)
PY
run_val 26_injection_bad_stage fail "$OUTDIR/26_injection_bad_stage.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3

python3 - "$R2_01_LOG" "$OUTDIR/27_nonterminal_count_zero.log" <<'PY'
import sys,re
s=open(sys.argv[1]).read()
s=re.sub(r"nonterminal_irq_count=\d+", "nonterminal_irq_count=0", s)
open(sys.argv[2],"w").write(s)
PY
run_val 27_nonterminal_count_zero fail "$OUTDIR/27_nonterminal_count_zero.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3

python3 - "$R2_01_LOG" "$OUTDIR/28_injection_expect_mismatch.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
open(sys.argv[2],"w").write(s)
PY
run_val 28_injection_expect_mismatch fail "$OUTDIR/28_injection_expect_mismatch.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 4

python3 - "$SCENARIO3_LOG" "$OUTDIR/29_no_barrier.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "quiesce: barrier" not in l and "synchronize: serialized" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 29_no_barrier fail "$OUTDIR/29_no_barrier.log" \
  --mode provider --expect-scenario 3

python3 - "$SCENARIO3_LOG" "$OUTDIR/30_duplicate_drain_pass.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s += "\n[    9.999999] VCORE_DMA_TEST: concurrent release/unbind drain PASS (elapsed_remove_ns=1 elapsed_release_ns=1)\n"
open(sys.argv[2],"w").write(s)
PY
run_val 30_duplicate_drain_pass fail "$OUTDIR/30_duplicate_drain_pass.log" \
  --mode provider --expect-scenario 3

python3 - "$SCENARIO3_LOG" "$OUTDIR/31_barrier_bad_status.log" <<'PY'
import sys
s=open(sys.argv[1]).read().replace("quiesce: barrier done status=00000002",
                                   "quiesce: barrier done status=00000001")
open(sys.argv[2],"w").write(s)
PY
run_val 31_barrier_bad_status fail "$OUTDIR/31_barrier_bad_status.log" \
  --mode provider --expect-scenario 3

python3 - "$SCENARIO3_LOG" "$OUTDIR/32_barrier_bad_order.log" <<'PY'
import sys,re
lines=open(sys.argv[1]).read().splitlines(True)
out=[]
for l in lines:
    if "synchronize: serialized behind active drain caller" in l:
        l=re.sub(r"^\s*\[\s*[0-9]+\.[0-9]+\]", "[    0.000001]", l)
    out.append(l)
open(sys.argv[2],"w").writelines(out)
PY
run_val 32_barrier_bad_order fail "$OUTDIR/32_barrier_bad_order.log" \
  --mode provider --expect-scenario 3

python3 - "$SCENARIO0_LOG" "$OUTDIR/33_duplicate_core_subitem.log" <<'PY'
import sys
s=open(sys.argv[1]).read()
s += "\n[    9.999999] VCORE_DMA_TEST: range boundaries PASS\n"
open(sys.argv[2],"w").write(s)
PY
run_val 33_duplicate_core_subitem fail "$OUTDIR/33_duplicate_core_subitem.log" \
  --mode provider --expect-scenario 0

cp "$SCENARIO4_LOG" "$OUTDIR/34_scenario4_cleanup_positive.log"
run_val 34_scenario4_cleanup_positive pass "$OUTDIR/34_scenario4_cleanup_positive.log" \
  --mode provider --expect-scenario 4

python3 - "$SCENARIO4_LOG" "$OUTDIR/35_scenario4_missing_cleanup_marker.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "second-thread-create failure cleanup PASS" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 35_scenario4_missing_cleanup_marker fail "$OUTDIR/35_scenario4_missing_cleanup_marker.log" \
  --mode provider --expect-scenario 4

python3 - "$DEFAULT_LOG" "$OUTDIR/36_missing_uart_tail.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "latency_stats:" not in l and "[VCORE_LINUX_INIT] PASS" not in l and "uart_drain " not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 36_missing_uart_tail fail "$OUTDIR/36_missing_uart_tail.log" \
  --mode dmatest --thread dma0chan0-copy0:8

python3 - "$R2_01_LOG" "$OUTDIR/37_r2_01_missing_tail.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "latency_stats:" not in l and "[VCORE_LINUX_INIT] PASS" not in l and "uart_drain " not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 37_r2_01_missing_tail fail "$OUTDIR/37_r2_01_missing_tail.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3

python3 - "$SCENARIO0_LOG" "$OUTDIR/38_scenario0_missing_mapping_marker.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "mapping failure to_cnt cleanup PASS" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 38_scenario0_missing_mapping_marker fail "$OUTDIR/38_scenario0_missing_mapping_marker.log" \
  --mode provider --expect-scenario 0

python3 - "$SCENARIO4_LOG" "$OUTDIR/39_scenario4_missing_handoff_marker.log" <<'PY'
import sys
lines=[l for l in open(sys.argv[1]) if "timeout-release handoff PASS" not in l]
open(sys.argv[2],"w").writelines(lines)
PY
run_val 39_scenario4_missing_handoff_marker fail "$OUTDIR/39_scenario4_missing_handoff_marker.log" \
  --mode provider --expect-scenario 4


# ---- KDMA-14/15 fixed-sample negative tests (round 15-C) -------------------
cp "$K14_XCORE_LOG" "$OUTDIR/40_kdma14_xcore_positive.log"
run_val 40_kdma14_xcore_positive pass "$OUTDIR/40_kdma14_xcore_positive.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots
cp "$K14_XTERM_LOG" "$OUTDIR/41_kdma14_xterm_positive.log"
run_val 41_kdma14_xterm_positive pass "$OUTDIR/41_kdma14_xterm_positive.log" \
  --mode provider --expect-scenario 6 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/42_kdma14_xcore_same_cpu_masquerade.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read()
s=s.replace("submit_cpu0=0 submit_cpu1=0 irq_cpu=1", "submit_cpu0=0 submit_cpu1=0 irq_cpu=0", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 42_kdma14_xcore_same_cpu_masquerade fail "$OUTDIR/42_kdma14_xcore_same_cpu_masquerade.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/43_kdma14_xcore_missing_irq_delta.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read()
s=s.replace("irq_delta_target=2 irq_delta_other=0 irq_delta_total=2",
            "irq_delta_target=0 irq_delta_other=0 irq_delta_total=0", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 43_kdma14_xcore_missing_irq_delta fail "$OUTDIR/43_kdma14_xcore_missing_irq_delta.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

cp "$K14_XCORE_LOG" "$OUTDIR/44_kdma14_xcore_cpu_count_mismatch.log"
run_val 44_kdma14_xcore_cpu_count_mismatch fail "$OUTDIR/44_kdma14_xcore_cpu_count_mismatch.log" \
  --mode provider --expect-scenario 5 --expect-cpus 4 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XTERM_LOG" "$OUTDIR/45_kdma14_xterm_bad_barrier.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("barrier_delta=1", "barrier_delta=2", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 45_kdma14_xterm_bad_barrier fail "$OUTDIR/45_kdma14_xterm_bad_barrier.log" \
  --mode provider --expect-scenario 6 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

cp "$K15_KASAN_LOG" "$OUTDIR/46_kdma15_kasan_positive.log"
run_val 46_kdma15_kasan_positive pass "$OUTDIR/46_kdma15_kasan_positive.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-kasan --require-snapshots
cp "$K15_LOCK_LOG" "$OUTDIR/47_kdma15_lockdep_positive.log"
run_val 47_kdma15_lockdep_positive pass "$OUTDIR/47_kdma15_lockdep_positive.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_KASAN_LOG" "$OUTDIR/48_kdma15_kasan_missing_init.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "KernelAddressSanitizer initialized (generic)" not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 48_kdma15_kasan_missing_init fail "$OUTDIR/48_kdma15_kasan_missing_init.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-kasan --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/49_kdma15_lockdep_debug_locks_zero.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("debug_locks=1", "debug_locks=0")
open(sys.argv[2],"w").write(s)
PYINNER
run_val 49_kdma15_lockdep_debug_locks_zero fail "$OUTDIR/49_kdma15_lockdep_debug_locks_zero.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/50_kdma15_lockdep_dma_disabled.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("dma_api_disabled=N", "dma_api_disabled=Y", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 50_kdma15_lockdep_dma_disabled fail "$OUTDIR/50_kdma15_lockdep_dma_disabled.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/51_kdma15_lockdep_dma_error_count.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("dma_error_count=0", "dma_error_count=1", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 51_kdma15_lockdep_dma_error_count fail "$OUTDIR/51_kdma15_lockdep_dma_error_count.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_KASAN_LOG" "$OUTDIR/52_kdma15_kasan_tail_truncated.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "[VCORE_LINUX_INIT] PASS" not in l and "uart_drain " not in l and "latency_stats:" not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 52_kdma15_kasan_tail_truncated fail "$OUTDIR/52_kdma15_kasan_tail_truncated.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-kasan --require-snapshots

cp "$K15_LOCK_LOG" "$OUTDIR/53_release_profile_no_kasan_false_positive.log"
run_val 53_release_profile_no_kasan_false_positive pass "$OUTDIR/53_release_profile_no_kasan_false_positive.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile release

cp "$SCENARIO0_LOG" "$OUTDIR/54_require_snapshots_missing_old_fixture.log"
run_val 54_require_snapshots_missing_old_fixture fail "$OUTDIR/54_require_snapshots_missing_old_fixture.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --require-snapshots


python3 - "$R2_01_LOG" "$OUTDIR/55_interleaved_selftest_pass.log" <<'PYINNER'
import sys
lines=open(sys.argv[1]).read().splitlines(True)
out=[]
for l in lines:
    if "VCORE_DMA_SELFTEST: PASS" in l and l.lstrip().startswith("["):
        ts_part=l[l.index("["):]
        l="[VCORE_LINUX_INIT] finit_module /vcore_dma.ko params=\"\" ret=0 errno=0 (Success)"+ts_part
    out.append(l)
open(sys.argv[2],"w").writelines(out)
PYINNER
run_val 55_interleaved_selftest_pass pass "$OUTDIR/55_interleaved_selftest_pass.log" \
  --mode dmatest --thread dma0chan0-copy0:2 --expect-injection 3


python3 - "$K14_XCORE_LOG" "$OUTDIR/56_rcu_stall.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read()
s += "\n[   99.000001] rcu: INFO: rcu_preempt self-detected stall on CPU\n"
open(sys.argv[2],"w").write(s)
PYINNER
run_val 56_rcu_stall fail "$OUTDIR/56_rcu_stall.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/57_xcore_bad_cb_cpu.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("cb_cpu0=1 cb_cpu1=1", "cb_cpu0=99 cb_cpu1=1", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 57_xcore_bad_cb_cpu fail "$OUTDIR/57_xcore_bad_cb_cpu.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/58_xcore_bad_total_delta.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("irq_delta_total=2", "irq_delta_total=99", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 58_xcore_bad_total_delta fail "$OUTDIR/58_xcore_bad_total_delta.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/59_xcore_no_trace_active.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace(
    "trace_second_active_cookie=2 second_submit_active_match=1",
    "trace_second_active_cookie=99 second_submit_active_match=0", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 59_xcore_no_trace_active fail "$OUTDIR/59_xcore_no_trace_active.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XTERM_LOG" "$OUTDIR/60_xterm_late_old_cb.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("old_cb_final=0", "old_cb_final=1", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 60_xterm_late_old_cb fail "$OUTDIR/60_xterm_late_old_cb.log" \
  --mode provider --expect-scenario 6 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XTERM_LOG" "$OUTDIR/61_xterm_late_write_tail.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("tail_ok=1", "tail_ok=0", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 61_xterm_late_write_tail fail "$OUTDIR/61_xterm_late_write_tail.log" \
  --mode provider --expect-scenario 6 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XTERM_LOG" "$OUTDIR/62_xterm_same_cookie.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("old_cookie=2 reuse_cookie=3", "old_cookie=2 reuse_cookie=2", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 62_xterm_same_cookie fail "$OUTDIR/62_xterm_same_cookie.log" \
  --mode provider --expect-scenario 6 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/63_lockdep_filter_missing.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("dma_driver_filter=empty", "dma_driver_filter=missing", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 63_lockdep_filter_missing fail "$OUTDIR/63_lockdep_filter_missing.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/64_lockdep_filter_none.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("dma_driver_filter=empty", "dma_driver_filter=none", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 64_lockdep_filter_none fail "$OUTDIR/64_lockdep_filter_none.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/65_lockdep_dma_field_empty.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("dma_nr_total_entries=65536", "dma_nr_total_entries=empty", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 65_lockdep_dma_field_empty fail "$OUTDIR/65_lockdep_dma_field_empty.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

python3 - "$K15_LOCK_LOG" "$OUTDIR/66_lockdep_dma_missing.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("dma_error_count=0", "dma_error_count=missing", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 66_lockdep_dma_missing fail "$OUTDIR/66_lockdep_dma_missing.log" \
  --mode provider --expect-scenario 0 --expect-cpus 1 --profile debug-lockdep --require-snapshots

cp "$K14_FAULTS_LOG" "$OUTDIR/67_lifecycle_faults_positive.log"
run_val 67_lifecycle_faults_positive pass "$OUTDIR/67_lifecycle_faults_positive.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/68_lifecycle_faults_missing_marker.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "LIFECYCLE FAULT terminate-timeout cleanup PASS" not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 68_lifecycle_faults_missing_marker fail "$OUTDIR/68_lifecycle_faults_missing_marker.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots


python3 - "$K14_FAULTS_LOG" "$OUTDIR/69_scenario7_timeout_drain_conflict.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read()
s=s.replace("timed_out0=1 timed_out1=1 thread_err=0", "timed_out0=0 timed_out1=0 thread_err=0", 1)
s=s.replace("drain_rc=0 cleanup=ok", "drain_rc=-5 cleanup=ok", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 69_scenario7_timeout_drain_conflict fail "$OUTDIR/69_scenario7_timeout_drain_conflict.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/70_scenario7_missing_detail.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "XCORE FAULT callback-timeout " not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 70_scenario7_missing_detail fail "$OUTDIR/70_scenario7_missing_detail.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/71_scenario7_duplicate_detail.log" <<'PYINNER'
import sys
lines=open(sys.argv[1]).read().splitlines(True)
out=[]; dup=None
for l in lines:
    out.append(l)
    if "XCORE FAULT callback-timeout " in l:
        dup=l
out.append(dup if dup else "")
open(sys.argv[2],"w").writelines(out)
PYINNER
run_val 71_scenario7_duplicate_detail fail "$OUTDIR/71_scenario7_duplicate_detail.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/72_scenario7_submit_err.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("submit_err0=0 submit_err1=0", "submit_err0=-5 submit_err1=0", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 72_scenario7_submit_err fail "$OUTDIR/72_scenario7_submit_err.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/73_scenario7_cleanup_bad.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("cleanup=ok", "cleanup=bad", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 73_scenario7_cleanup_bad fail "$OUTDIR/73_scenario7_cleanup_bad.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/74_scenario7_missing_xterm_detail.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "XTERM FAULT kind=terminate-timeout" not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 74_scenario7_missing_xterm_detail fail "$OUTDIR/74_scenario7_missing_xterm_detail.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/75_scenario7_xterm_conflict.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace(
 "XTERM FAULT kind=terminate-timeout fault_seen=1 old_cb=0 cookie_status=DMA_ERROR drain_rc=0 cleanup=ok",
 "XTERM FAULT kind=terminate-timeout fault_seen=1 old_cb=0 cookie_status=DMA_ERROR drain_rc=-5 cleanup=bad", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 75_scenario7_xterm_conflict fail "$OUTDIR/75_scenario7_xterm_conflict.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/76_scenario7_alloc_missing_slot.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "XCORE FAULT alloc-fail slot=3 " not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 76_scenario7_alloc_missing_slot fail "$OUTDIR/76_scenario7_alloc_missing_slot.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/77_scenario7_alloc_conflict.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace(
 "XCORE FAULT alloc-fail slot=2 err=-12 alloc_ok=1 alloc_freed=1 submit_delta=0 issue_delta=0 cleanup=ok",
 "XCORE FAULT alloc-fail slot=2 err=-12 alloc_ok=1 alloc_freed=1 submit_delta=1 issue_delta=0 cleanup=bad", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 77_scenario7_alloc_conflict fail "$OUTDIR/77_scenario7_alloc_conflict.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/78_xcore_irq_subcount_conflict.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace(
 "dev_valid_irq_delta=2 dev_empty_irq_delta=0 dev_active_irq_delta=2",
 "dev_valid_irq_delta=0 dev_empty_irq_delta=2 dev_active_irq_delta=2", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 78_xcore_irq_subcount_conflict fail "$OUTDIR/78_xcore_irq_subcount_conflict.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/79_xcore_extra_valid_irq.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace(
 "irq_delta_target=2 irq_delta_other=0 irq_delta_total=2 dev_start_delta=2 dev_submit_delta=2 dev_issue_delta=2 dev_valid_irq_delta=2 dev_empty_irq_delta=0 dev_active_irq_delta=2",
 "irq_delta_target=3 irq_delta_other=0 irq_delta_total=3 dev_start_delta=2 dev_submit_delta=2 dev_issue_delta=2 dev_valid_irq_delta=3 dev_empty_irq_delta=0 dev_active_irq_delta=2", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 79_xcore_extra_valid_irq fail "$OUTDIR/79_xcore_extra_valid_irq.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots

python3 - "$K14_XCORE_LOG" "$OUTDIR/80_xcore_trace_sqd_missing.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("trace_sqd0=1 trace_sqd1=1", "trace_sqd0=0 trace_sqd1=1", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 80_xcore_trace_sqd_missing fail "$OUTDIR/80_xcore_trace_sqd_missing.log" \
  --mode provider --expect-scenario 5 --expect-cpus 2 --expect-xcore-rounds 2 --require-snapshots


python3 - "$K14_FAULTS_LOG" "$OUTDIR/81_scenario7_missing_recovery_round.log" <<'PYINNER'
import sys
lines=[l for l in open(sys.argv[1]) if "VCORE_DMA_TEST: XCORE round=" not in l]
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 81_scenario7_missing_recovery_round fail "$OUTDIR/81_scenario7_missing_recovery_round.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/82_scenario7_duplicate_recovery_round.log" <<'PYINNER'
import sys
lines=open(sys.argv[1]).read().splitlines(True)
out=[]; dup=None
for l in lines:
    out.append(l)
    if "VCORE_DMA_TEST: XCORE round=" in l:
        dup=l
out.append(dup if dup else "")
open(sys.argv[2],"w").writelines(out)
PYINNER
run_val 82_scenario7_duplicate_recovery_round fail "$OUTDIR/82_scenario7_duplicate_recovery_round.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/83_scenario7_wrong_order_recovery_round.log" <<'PYINNER'
import sys
lines=open(sys.argv[1]).read().splitlines(True)
ridx=[i for i,l in enumerate(lines) if "VCORE_DMA_TEST: XCORE round=" in l][0]
sidx=[i for i,l in enumerate(lines) if "LIFECYCLE FAULT alloc-fail-suite PASS" in l][0]
line=lines.pop(ridx)
# insert before suite marker (account for removed index)
sidx=[i for i,l in enumerate(lines) if "LIFECYCLE FAULT alloc-fail-suite PASS" in l][0]
lines.insert(sidx, line)
open(sys.argv[2],"w").writelines(lines)
PYINNER
run_val 83_scenario7_wrong_order_recovery_round fail "$OUTDIR/83_scenario7_wrong_order_recovery_round.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/84_scenario7_recovery_sqd_break.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("trace_sqd0=1 trace_sqd1=1", "trace_sqd0=0 trace_sqd1=1", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 84_scenario7_recovery_sqd_break fail "$OUTDIR/84_scenario7_recovery_sqd_break.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/85_scenario7_recovery_irq_conflict.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace(
 "dev_valid_irq_delta=2 dev_empty_irq_delta=0 dev_active_irq_delta=2",
 "dev_valid_irq_delta=0 dev_empty_irq_delta=2 dev_active_irq_delta=2", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 85_scenario7_recovery_irq_conflict fail "$OUTDIR/85_scenario7_recovery_irq_conflict.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

python3 - "$K14_FAULTS_LOG" "$OUTDIR/86_scenario7_recovery_round_nonzero.log" <<'PYINNER'
import sys
s=open(sys.argv[1]).read().replace("VCORE_DMA_TEST: XCORE round=0", "VCORE_DMA_TEST: XCORE round=1", 1)
open(sys.argv[2],"w").write(s)
PYINNER
run_val 86_scenario7_recovery_round_nonzero fail "$OUTDIR/86_scenario7_recovery_round_nonzero.log" \
  --mode provider --expect-scenario 7 --expect-cpus 2 --require-snapshots

if [ "$fails" != 0 ]; then
  echo "DMA08-LOG-VALIDATOR: FAIL ($fails cases)" >&2
  exit 1
fi
echo "DMA08-LOG-VALIDATOR: PASS ($(grep -c '^PASS' "$SUMMARY") cases)" | tee -a "$SUMMARY"
