#!/usr/bin/env bash
# Build and run the DMA kernel-review acceptance suite (round 3 / R2 fixes).
# Defaults to a fresh unique evidence directory; refuses to overwrite a
# non-empty explicit EVID. All intermediate work is in a unique temp directory.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
DRIVER_DIR="$(cd "$HERE/.." && pwd -P)"
COSIM_DIR="$(cd "$DRIVER_DIR/.." && pwd -P)"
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
if [ -z "${KERNEL_SRC:-}" ]; then
  if [ -n "${LINUX_SRC:-}" ]; then
    KERNEL_SRC="$LINUX_SRC"
  else
    KERNEL_SRC="$(cd "$HANDOFF_ROOT/.." && pwd -P)/sw/linux"
  fi
fi
TC="${TC:-${TOOLCHAIN_ROOT:-$HANDOFF_ROOT/.build/toolchain-aarch64}}"
KERNEL_BUILD="${KERNEL_BUILD:-${LINUX_BUILD:-$HANDOFF_ROOT/.build/linux-build}}"
LINUX_TEST_DIR="${LINUX_TEST_DIR:-$HANDOFF_ROOT/.build/linux-test}"
if [ -z "${EVID_BASE:-}" ]; then
  if [ -n "${EVIDENCE_ROOT:-}" ]; then
    EVID_BASE="$EVIDENCE_ROOT/regression"
  else
    EVID_BASE="$HANDOFF_ROOT/evidence/regression"
  fi
fi
TMP_BASE="${TMPDIR:-/tmp}"
WORK=""

# Validate explicit EVID before creating anything (refuse non-empty).
if [ -n "${EVID:-}" ]; then
  case "$EVID" in
    ""|"/"|"."|"..") echo "ERROR: unsafe EVID path: $EVID" >&2; exit 2 ;;
  esac
  if [ -e "$EVID" ]; then
    [ -d "$EVID" ] || { echo "ERROR: EVID exists and is not a directory: $EVID" >&2; exit 2; }
    if [ -n "$(ls -A "$EVID" 2>/dev/null)" ]; then
      echo "ERROR: EVID exists and is non-empty, refusing to overwrite: $EVID" >&2
      exit 2
    fi
  fi
fi

# Create private WORK first; validates TMPDIR before any EVID_BASE writes.
WORK="$(mktemp -d "$TMP_BASE/dmafix-r3-work.XXXXXX")" || {
  echo "ERROR: mktemp failed for WORK under TMPDIR=$TMP_BASE" >&2
  exit 1
}
[ -n "$WORK" ] && [ -d "$WORK" ] || { echo "ERROR: invalid WORK" >&2; exit 1; }
: > "$WORK/.dmafix-private"
cleanup_work() {
  if [ -n "${WORK:-}" ] && [ -f "$WORK/.dmafix-private" ]; then
    case "$WORK" in
      "$TMP_BASE"/dmafix-r3-work.*) rm -rf -- "$WORK" ;;
      *) echo "ERROR: refusing to remove unverified WORK=$WORK" >&2 ;;
    esac
  fi
}
trap cleanup_work EXIT

# Create/finalize EVID only after WORK is safely established.
if [ -n "${EVID:-}" ]; then
  mkdir -p -- "$EVID" || { echo "ERROR: cannot create EVID: $EVID" >&2; exit 2; }
else
  mkdir -p -- "$EVID_BASE" || { echo "ERROR: cannot create EVID_BASE: $EVID_BASE" >&2; exit 2; }
  EVID="$(mktemp -d "$EVID_BASE/pi-fix-r3-$(date -u +%Y%m%d-%H%M%S)-XXXXXX")" || {
    echo "ERROR: mktemp failed under EVID_BASE=$EVID_BASE" >&2
    exit 2
  }
fi
[ -d "$EVID" ] && [ -w "$EVID" ] || { echo "ERROR: EVID not writable: $EVID" >&2; exit 2; }
mkdir -p "$EVID/build" "$EVID/cases" "$EVID/source/driver" "$EVID/source/tests"
: > "$EVID/commands.log"
cp_cmd() { echo "$*" >> "$EVID/commands.log"; }

export HANDOFF_ROOT
export PATH="$TC/usr/bin:$PATH"
export LD_LIBRARY_PATH="$TC/usr/lib/x86_64-linux-gnu"
export QEMU_BIN="${QEMU_BIN:-$HANDOFF_ROOT/qemu/build/qemu-system-aarch64}"

# ---- isolated source copy and per-run module builds (R3-03) ----------------
SRC_COPY="$WORK/build/driver"
mkdir -p "$SRC_COPY/tests"
cp "$DRIVER_DIR/vcore_dma.c" "$DRIVER_DIR/Kbuild" "$SRC_COPY/"
cp "$HERE/vcore_dma_test.c" "$HERE/vcore_irq_inject.c" "$HERE/Kbuild" "$SRC_COPY/tests/"
cp_cmd "make -C $KERNEL_SRC O=$KERNEL_BUILD ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- M=$SRC_COPY modules"
make -C "$KERNEL_SRC" O="$KERNEL_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld M="$SRC_COPY" modules \
  > "$EVID/build/vcore_dma_module_build.log" 2>&1 || { echo "driver build failed" >&2; exit 1; }
cp_cmd "make -C $KERNEL_SRC O=$KERNEL_BUILD ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- M=$SRC_COPY/tests modules"
make -C "$KERNEL_SRC" O="$KERNEL_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld M="$SRC_COPY/tests" modules \
  > "$EVID/build/vcore_dma_test_module_build.log" 2>&1 || { echo "test module build failed" >&2; exit 1; }
MOD_KO="$SRC_COPY/vcore_dma.ko"
TEST_KO="$SRC_COPY/tests/vcore_dma_test.ko"
INJECT_KO="$SRC_COPY/tests/vcore_irq_inject.ko"
for f in "$MOD_KO" "$TEST_KO" "$INJECT_KO"; do
  [ -f "$f" ] || { echo "ERROR: missing built module $f" >&2; exit 1; }
done
DMATEST_KO="$KERNEL_BUILD/drivers/dma/dmatest.ko"
if [ ! -f "$DMATEST_KO" ]; then
  cp_cmd "make -C $KERNEL_SRC O=$KERNEL_BUILD ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- drivers/dma/dmatest.ko"
  make -C "$KERNEL_SRC" O="$KERNEL_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
    HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld drivers/dma/dmatest.ko \
    > "$EVID/build/dmatest_module_build.log" 2>&1 || { echo "dmatest build failed" >&2; exit 1; }
else
  echo "reusing existing $DMATEST_KO" > "$EVID/build/dmatest_module_build.log"
fi
cp_cmd "$TC/usr/bin/aarch64-linux-gnu-gcc -static -O2 -Wall -Wextra init.c -o init"
"$TC/usr/bin/aarch64-linux-gnu-gcc" -static -O2 -Wall -Wextra \
  "$DRIVER_DIR/init.c" -o "$WORK/init" \
  > "$EVID/build/init_build.log" 2>&1 || { echo "init build failed" >&2; exit 1; }

cp "$MOD_KO" "$TEST_KO" "$INJECT_KO" "$DMATEST_KO" "$EVID/build/"
cp "$WORK/init" "$EVID/build/init"
cp "$KERNEL_BUILD/.config" "$EVID/build/kernel.config"
grep -E '^CONFIG_(DMATEST|DMA_ENGINE|ASYNC_TX_ENABLE_CHANNEL_SWITCH|SMP|DEBUG_FS|KASAN|PROVE_LOCKING|DEBUG_SPINLOCK|DMA_API_DEBUG|MODULES|MODVERSIONS)' \
  "$KERNEL_BUILD/.config" > "$EVID/build/kernel-relevant.config" 2>/dev/null || true
sha256sum "$DRIVER_DIR/vcore_dma.c" "$DRIVER_DIR/init.c" "$DRIVER_DIR/check_linux_log.py" \
  "$HERE/vcore_dma_test.c" "$HERE/vcore_irq_inject.c" "$HERE/Kbuild" \
  "$DRIVER_DIR/Kbuild" "$MOD_KO" "$TEST_KO" "$INJECT_KO" "$DMATEST_KO" \
  "$KERNEL_BUILD/arch/arm64/boot/Image" \
  "$LINUX_TEST_DIR/vcore.dtb" "$QEMU_BIN" \
  > "$EVID/build/SHA256SUMS"

# source snapshot, layered driver/tests
cp "$DRIVER_DIR/vcore_dma.c" "$DRIVER_DIR/Kbuild" "$DRIVER_DIR/init.c" \
   "$DRIVER_DIR/check_linux_log.py" "$DRIVER_DIR/run_linux_dma_test.sh" \
   "$DRIVER_DIR/README.md" "$EVID/source/driver/"
cp "$HERE/vcore_dma_test.c" "$HERE/vcore_irq_inject.c" "$HERE/Kbuild" \
   "$HERE/test_log_validator.sh" "$HERE/test_script_safety.sh" \
   "$HERE/run_dma_fix_acceptance.sh" "$EVID/source/tests/"
mkdir -p "$EVID/source/tests/fixtures"
cp "$HERE/fixtures/"*.uart.log "$EVID/source/tests/fixtures/"
if [ -f "$COSIM_DIR/docs/dma-kernel-review-r4-fixes.md" ]; then
  cp "$COSIM_DIR/docs/dma-kernel-review-r4-fixes.md" "$EVID/FIX-REPORT.md"
fi
if [ -f "$COSIM_DIR/docs/dma-kernel-review-r4-evidence.md" ]; then
  cp "$COSIM_DIR/docs/dma-kernel-review-r4-evidence.md" "$EVID/RTL-EVIDENCE.md"
fi

# ---- initramfs builders -----------------------------------------------------
make_base_dir() {
  local d="$1"
  case "$d" in
    "$WORK"/initramfs/*) ;;
    *) echo "ERROR: unsafe initramfs path: $d" >&2; exit 1 ;;
  esac
  mkdir -p "$d"/{proc,sys,dev,tmp}
  cp "$WORK/init" "$d/init"
  cp "$MOD_KO" "$d/vcore_dma.ko"
}
pack_dir() { local d="$1" out="$2"; (cd "$d" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 > "$out"); }
IR="$WORK/initramfs"
mkdir -p "$IR"
make_base_dir "$IR/default"
cp "$DMATEST_KO" "$IR/default/dmatest.ko"
pack_dir "$IR/default" "$IR/default.cpio.gz"
for v in polled 16k 2threads; do
  make_base_dir "$IR/$v"
  cp "$DMATEST_KO" "$IR/$v/dmatest.ko"
done
printf 'iterations=4 test_buf_size=4096 timeout=5000 verbose=1 polled=1 run=1\n' > "$IR/polled/dmatest.params"
printf 'iterations=4 test_buf_size=16384 timeout=5000 verbose=1 run=1\n' > "$IR/16k/dmatest.params"
printf 'iterations=4 test_buf_size=4096 timeout=5000 verbose=1 threads_per_chan=2 run=1\n' > "$IR/2threads/dmatest.params"
for v in polled 16k 2threads; do pack_dir "$IR/$v" "$IR/$v.cpio.gz"; done
# R2-01: selftest with nonterminal INTR_TEST injection during BUSY
make_base_dir "$IR/r2-selftest-inject"
cp "$DMATEST_KO" "$IR/r2-selftest-inject/dmatest.ko"
cp "$INJECT_KO" "$IR/r2-selftest-inject/pre.ko"
printf 'mask=7 delay_ms=25 interval_ms=20 count=3\n' > "$IR/r2-selftest-inject/pre.params"
printf 'self_test_timeout_ms=5000\n' > "$IR/r2-selftest-inject/vcore_dma.params"
printf 'iterations=2 test_buf_size=1024 timeout=5000 verbose=1 run=1\n' > "$IR/r2-selftest-inject/dmatest.params"
pack_dir "$IR/r2-selftest-inject" "$IR/r2-selftest-inject.cpio.gz"
# provider scenarios 0..3
for v in 0 1 2 3 4; do
  make_base_dir "$IR/provider-$v"
  cp "$TEST_KO" "$IR/provider-$v/vcore_dma_test.ko"
  printf 'scenario=%s\n' "$v" > "$IR/provider-$v/vcore_dma_test.params"
  pack_dir "$IR/provider-$v" "$IR/provider-$v.cpio.gz"
done
# selftest lost irq reprobe
make_base_dir "$IR/selftestfail"
cp "$DMATEST_KO" "$IR/selftestfail/dmatest.ko"
printf 'self_test_inject=1 self_test_timeout_ms=500\n' > "$IR/selftestfail/vcore_dma.params"
printf 'self_test_inject=0 self_test_timeout_ms=2000\n' > "$IR/selftestfail/vcore_dma_retry.params"
printf 'iterations=2 test_buf_size=1024 timeout=5000 verbose=1 run=1\n' > "$IR/selftestfail/dmatest.params"
: > "$IR/selftestfail/selftest_fail_reprobe"
pack_dir "$IR/selftestfail" "$IR/selftestfail.cpio.gz"
# selftest hardware delay reprobe
make_base_dir "$IR/selftestdelay"
printf 'self_test_timeout_ms=1\n' > "$IR/selftestdelay/vcore_dma.params"
printf 'self_test_timeout_ms=20000\n' > "$IR/selftestdelay/vcore_dma_retry.params"
: > "$IR/selftestdelay/selftest_fail_reprobe"
pack_dir "$IR/selftestdelay" "$IR/selftestdelay.cpio.gz"
# invalid window probe fail
make_base_dir "$IR/probefail"
printf 'range_base=0x50000000 range_limit=0x40000000\n' > "$IR/probefail/vcore_dma.params"
: > "$IR/probefail/expect_probe_fail"
pack_dir "$IR/probefail" "$IR/probefail.cpio.gz"

# ---- case runner ------------------------------------------------------------
FAIL=0
run_case() {
  local name="$1" initrd="$2" mode="$3" threads="$4" timeout_s="$5" sv_args="$6" scenario="${7:-}" inject="${8:-}"
  local dir="$EVID/cases/$name"
  mkdir -p "$dir"
  local cmd="INITRAMFS=$initrd LOGDIR=$dir CHECK_MODE=$mode EXPECT_THREADS=$threads EXPECT_SCENARIO=$scenario EXPECT_INJECTION=$inject LINUX_DMA_TIMEOUT=$timeout_s SV_ARGS=\"$sv_args\" $DRIVER_DIR/run_linux_dma_test.sh"
  echo "$name: $cmd" >> "$EVID/commands.log"
  set +e
  INITRAMFS="$initrd" LOGDIR="$dir" CHECK_MODE="$mode" EXPECT_THREADS="$threads" \
    EXPECT_SCENARIO="$scenario" EXPECT_INJECTION="$inject" LINUX_DMA_TIMEOUT="$timeout_s" SV_ARGS="$sv_args" \
    timeout $((timeout_s + 20)) "$DRIVER_DIR/run_linux_dma_test.sh" > "$dir/run.log" 2>&1
  local rc=$?
  set -e
  {
    echo "case=$name"
    echo "command=$cmd"
    echo "exit_code=$rc"
    echo "timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "uart=uart.log"
    echo "sv=sv.log"
    echo "run_log=run.log"
  } > "$dir/meta.txt"
  if [ "$rc" = 0 ]; then
    echo "PASS $name rc=0"
  else
    echo "FAIL $name rc=$rc"
    FAIL=1
  fi
}

run_case kdma-01-default-dmatest "$IR/default.cpio.gz" dmatest "dma0chan0-copy0:8" 90 ""
run_case kdma-01-polled "$IR/polled.cpio.gz" dmatest "dma0chan0-copy0:4" 90 ""
run_case kdma-01-16k "$IR/16k.cpio.gz" dmatest "dma0chan0-copy0:4" 90 ""
run_case kdma-01-2threads "$IR/2threads.cpio.gz" dmatest "dma0chan0-copy0:4,dma0chan0-copy1:4" 90 ""
run_case r2-01-selftest-irq-inject "$IR/r2-selftest-inject.cpio.gz" dmatest "dma0chan0-copy0:2" 120 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000" "" 3
run_case kdma-02-07-09-10-11-16-provider-core "$IR/provider-0.cpio.gz" provider "" 180 "" 0
run_case kdma-04-05-11-12-lifecycle "$IR/provider-1.cpio.gz" provider "" 180 "" 1
run_case r2-02-pending-irq-unbind "$IR/provider-2.cpio.gz" provider "" 180 "" 2
run_case r2-03-concurrent-drain "$IR/provider-3.cpio.gz" provider "" 180 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=2000" 3
run_case r3-01-failure-cleanup "$IR/provider-4.cpio.gz" provider "" 180 "" 4
run_case kdma-08-selftest-lostirq "$IR/selftestfail.cpio.gz" selftest-fail-reprobe "dma0chan0-copy0:2" 90 ""
run_case kdma-08-selftest-hwdelay "$IR/selftestdelay.cpio.gz" selftest-fail-reprobe "" 180 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000"
run_case kdma-09-invalid-window "$IR/probefail.cpio.gz" probe-fail "" 60 ""

# ---- R4-02 UART repeat group (default 10, raw UART preserved) ---------------
REPEAT_N="${R4_REPEAT_RUNS:-10}"
R4_REPEAT_SV_ARGS="+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000"
for i in $(seq 1 "$REPEAT_N"); do
  rname="$(printf 'r4-02-uart-repeat-%02d' "$i")"
  run_case "$rname" "$IR/r2-selftest-inject.cpio.gz" dmatest "dma0chan0-copy0:2" 120 "$R4_REPEAT_SV_ARGS" "" 3
done
if [ "$REPEAT_N" -gt 0 ]; then
  {
    echo "R4-02 UART repeat group count=$REPEAT_N"
    for i in $(seq 1 "$REPEAT_N"); do
      rname="$(printf 'r4-02-uart-repeat-%02d' "$i")"
      rdir="$EVID/cases/$rname"
      rrc="$(grep -s '^exit_code=' "$rdir/meta.txt" | cut -d= -f2)"
      rsha="$(sha256sum "$rdir/uart.log" | awk '{print $1}')"
      rtail="$(grep -E 'latency_stats:|\[VCORE_LINUX_INIT\] PASS|uart_drain ' "$rdir/uart.log" | tr '\n' '|')"
      echo "$rname rc=$rrc uart_sha256=$rsha tail=$rtail"
    done
  } > "$EVID/R4-02-UART-REPEAT-SUMMARY.log"
fi

# ---- DMA-08/R3-02 negative validator samples (independent fixtures) ---------
NEGDIR="$EVID/cases/kdma-13-negative-log-validator"
mkdir -p "$NEGDIR"
set +e
OUTDIR="$NEGDIR/samples" \
  "$HERE/test_log_validator.sh" > "$NEGDIR/run.log" 2>&1
NRC=$?
set -e
{
  echo "case=kdma-13-negative-log-validator"
  echo "command=$HERE/test_log_validator.sh (baseline logs from sibling cases)"
  echo "exit_code=$NRC"
  echo "summary=samples/summary.log"
} > "$NEGDIR/meta.txt"
if [ "$NRC" = 0 ]; then echo "PASS kdma-13-negative-log-validator rc=0"; else echo "FAIL kdma-13-negative-log-validator rc=$NRC"; FAIL=1; fi

# ---- KDMA-14/15 limitations --------------------------------------------------
cat > "$EVID/cases/kdma-14-15-not_run.txt" <<'NOTRUN'
KDMA-14/15 (SMP, KASAN, lockdep, DMA API debug) were NOT run in this target build.
Kernel was built with defconfig; see build/kernel-relevant.config:
- KASAN/PROVE_LOCKING/DEBUG_SPINLOCK/DMA_API_DEBUG are not enabled.
- QEMU+Verilator tests run -smp 1 with the existing Image/DTB.
All other KDMA cases in this directory were run independently on the target.
NOTRUN

# ---- manifest ---------------------------------------------------------------
{
  echo "# PI DMA review fix acceptance evidence (R4 / round 5)"
  echo
  echo "- Host/workspace: $HANDOFF_ROOT"
  echo "- Kernel source: $KERNEL_SRC (7.4.0-rc7-gd74658b96e25)"
  echo "- Driver source sha256: $(sha256sum "$DRIVER_DIR/vcore_dma.c" | awk '{print $1}')"
  echo "- Result: $([ "$FAIL" = 0 ] && echo PASS || echo FAIL)"
  echo
  echo "## Cases (paths relative to evidence root)"
  for d in "$EVID"/cases/*/; do
    n="$(basename "$d")"
    rc="$(grep -s '^exit_code=' "$d/meta.txt" | cut -d= -f2)"
    printf '| %s | %s | cases/%s/ |\n' "$n" "${rc:-?}" "$n"
  done
  echo
  echo "- R4-02 UART repeat runs: $REPEAT_N"
  echo "## Kernel relevant config"
  cat "$EVID/build/kernel-relevant.config"
} > "$EVID/SUMMARY.md"

echo "EVID=$EVID FAIL=$FAIL"
exit "$FAIL"
