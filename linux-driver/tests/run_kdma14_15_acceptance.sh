#!/usr/bin/env bash
# KDMA-14 (multi-vCPU concurrency) and KDMA-15 (split debug kernels:
# Generic KASAN, and lockdep + DMA_API_DEBUG) acceptance runner.
#
# Defaults to a fresh unique evidence directory; refuses to overwrite a
# non-empty explicit EVID (exit 2). Intermediate work is private under TMPDIR.
# External modules are rebuilt for each selected kernel tree in an isolated
# source copy, and every artifact used by a case is hashed into meta.txt.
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
if [ -z "${KERNEL_SRC:-}" ]; then
  if [ -n "${LINUX_SRC:-}" ]; then
    KERNEL_SRC="$LINUX_SRC"
  else
    KERNEL_SRC="$(cd "$HANDOFF_ROOT/.." && pwd -P)/sw/linux"
  fi
fi
TC="${TC:-${TOOLCHAIN_ROOT:-$HANDOFF_ROOT/.build/toolchain-aarch64}}"
QEMU_BIN="${QEMU_BIN:-$HANDOFF_ROOT/qemu/build/qemu-system-aarch64}"
if [ -z "${DMA_VERILATOR_SIMV:-}" ]; then
  if [ -n "${DMA_SIMV:-}" ]; then
    DMA_VERILATOR_SIMV="$DMA_SIMV"   # legacy explicit override for this entry
  elif [ -n "${UVM_CACHE_DIR:-}" ]; then
    DMA_VERILATOR_SIMV="$UVM_CACHE_DIR/qemu-sv-vcore/dma/Vdma_qemu_tb"
  else
    DMA_VERILATOR_SIMV="${XDG_CACHE_HOME:-$HOME/.cache}/qemu-sv-vcore/dma/Vdma_qemu_tb"
  fi
fi
DMA_SIMV="$DMA_VERILATOR_SIMV"   # internal compatibility alias only
export DMA_VERILATOR_SIMV
RELEASE_KERNEL_BUILD="${RELEASE_KERNEL_BUILD:-${KERNEL_BUILD:-${LINUX_BUILD:-$HANDOFF_ROOT/.build/linux-build}}}"
RELEASE_IMAGE="${RELEASE_IMAGE:-$RELEASE_KERNEL_BUILD/arch/arm64/boot/Image}"
DEBUG_KASAN_O="${DEBUG_KASAN_O:-${LINUX_KASAN_BUILD:-}}"
DEBUG_LOCK_O="${DEBUG_LOCK_O:-${LINUX_LOCKDEP_BUILD:-}}"
KASAN_IMAGE="${KASAN_IMAGE:-${DEBUG_KASAN_O:+$DEBUG_KASAN_O/arch/arm64/boot/Image}}"
LOCK_IMAGE="${LOCK_IMAGE:-${DEBUG_LOCK_O:+$DEBUG_LOCK_O/arch/arm64/boot/Image}}"
PREP_RUN="${PREP_RUN:-}"
DTB_DIR="${DTB_DIR:-}"
INITRAMFS_DIR="${INITRAMFS_DIR:-}"
if [ -z "${EVID_BASE:-}" ]; then
  if [ -n "${EVIDENCE_ROOT:-}" ]; then
    EVID_BASE="$EVIDENCE_ROOT/regression"
  else
    EVID_BASE="$HANDOFF_ROOT/evidence/regression"
  fi
fi
TMP_BASE="${TMPDIR:-/tmp}"

GROUP="${KDMA_GROUP:-all}"
PROFILE_FILTER="${KDMA_PROFILE:-all}"
ONLY="${KDMA_ONLY:-}"
RELEASE_REPEAT_ROUNDS="${KDMA_RELEASE_REPEAT_ROUNDS:-3}"
RELEASE_XCORE_ROUNDS="${KDMA_RELEASE_XCORE_ROUNDS:-10}"
DEBUG_XCORE_ROUNDS="${KDMA_DEBUG_XCORE_ROUNDS:-2}"
UART_REPEAT="${KDMA_UART_REPEAT:-0}"

EXPLICIT_EVID="${EVID:-}"

usage() {
  cat <<'USAGE'
Usage: run_kdma14_15_acceptance.sh [options]
  --evid DIR             explicit empty/new evidence directory (refuse non-empty, rc=2)
  --group G              all | release | kdma15a | kdma15b | kdma15c (default all)
  --profile P            all | release | kasan | lock (default all)
  --only REGEX           run only cases whose dir base matches REGEX
  --release-repeat N     scenario 3/4 cold repeats per topology (default 3)
  --release-xcore N      scenario 5/6 rounds for release topology (default 10)
  --debug-xcore N        scenario 5/6 rounds for debug 15-B (default 2)
  --uart-repeat N        optional R4-02 UART repeat group under debug (default 0)
  --dtb-dir DIR          use prebuilt virt-N.dtb / virt-N-debug.dtb from DIR
  --initramfs-dir DIR    use DIR/<casedir>.cpio.gz when present
Environment: RELEASE_KERNEL_BUILD/RELEASE_IMAGE, DEBUG_KASAN_O/KASAN_IMAGE,
DEBUG_LOCK_O/LOCK_IMAGE, KERNEL_SRC, PREP_RUN, QEMU_BIN, DMA_VERILATOR_SIMV (legacy DMA_SIMV fallback), TC.
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --evid) EXPLICIT_EVID="${2:?missing value}"; shift 2 ;;
    --group|--matrix) GROUP="${2:?missing value}"; shift 2 ;;
    --profile) PROFILE_FILTER="${2:?missing value}"; shift 2 ;;
    --only) ONLY="${2:?missing value}"; shift 2 ;;
    --release-repeat) RELEASE_REPEAT_ROUNDS="${2:?missing value}"; shift 2 ;;
    --release-xcore) RELEASE_XCORE_ROUNDS="${2:?missing value}"; shift 2 ;;
    --debug-xcore) DEBUG_XCORE_ROUNDS="${2:?missing value}"; shift 2 ;;
    --uart-repeat) UART_REPEAT="${2:?missing value}"; shift 2 ;;
    --dtb-dir) DTB_DIR="${2:?missing value}"; shift 2 ;;
    --initramfs-dir) INITRAMFS_DIR="${2:?missing value}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
done

# Validate explicit EVID before creating anything.
if [ -n "$EXPLICIT_EVID" ]; then
  case "$EXPLICIT_EVID" in
    ""|"/"|"."|"..") echo "ERROR: unsafe EVID path: $EXPLICIT_EVID" >&2; exit 2 ;;
  esac
  if [ -e "$EXPLICIT_EVID" ]; then
    [ -d "$EXPLICIT_EVID" ] || { echo "ERROR: EVID exists and is not a directory: $EXPLICIT_EVID" >&2; exit 2; }
    if [ -n "$(ls -A "$EXPLICIT_EVID" 2>/dev/null)" ]; then
      echo "ERROR: EVID exists and is non-empty, refusing to overwrite: $EXPLICIT_EVID" >&2
      exit 2
    fi
  fi
fi

# Create private WORK first; validates TMPDIR before any EVID_BASE write.
WORK="$(mktemp -d "$TMP_BASE/kdma14-15-work.XXXXXX")" || {
  echo "ERROR: mktemp failed for WORK under TMPDIR=$TMP_BASE" >&2
  exit 1
}
[ -n "$WORK" ] && [ -d "$WORK" ] || { echo "ERROR: invalid WORK" >&2; exit 1; }
: > "$WORK/.kdma14-15-private"
cleanup_work() {
  if [ -n "${WORK:-}" ] && [ -f "$WORK/.kdma14-15-private" ]; then
    case "$WORK" in
      "$TMP_BASE"/kdma14-15-work.*) rm -rf -- "$WORK" ;;
      *) echo "ERROR: refusing to remove unverified WORK=$WORK" >&2 ;;
    esac
  fi
}
trap cleanup_work EXIT

# Create/finalize EVID only after WORK is safely established.
if [ -n "$EXPLICIT_EVID" ]; then
  mkdir -p -- "$EXPLICIT_EVID" || { echo "ERROR: cannot create EVID: $EXPLICIT_EVID" >&2; exit 2; }
  EVID="$EXPLICIT_EVID"
else
  mkdir -p -- "$EVID_BASE" || { echo "ERROR: cannot create EVID_BASE: $EVID_BASE" >&2; exit 2; }
  EVID="$(mktemp -d "$EVID_BASE/pi-kdma14-15-$(date -u +%Y%m%d-%H%M%S)-XXXXXX")" || {
    echo "ERROR: mktemp failed under EVID_BASE=$EVID_BASE" >&2
    exit 2
  }
fi
[ -d "$EVID" ] && [ -w "$EVID" ] || { echo "ERROR: EVID not writable: $EVID" >&2; exit 2; }
mkdir -p "$EVID"/{build,cases,dtb,source/driver,source/tests/fixtures}
: > "$EVID/commands.log"
: > "$EVID/paths.txt"
printf 'HANDOFF_ROOT=%s\nRUN=%s\nEVID=%s\nWORK=%s\n' "$HANDOFF_ROOT" "$EVID" "$EVID" "$WORK" > "$EVID/paths.txt"
printf 'RELEASE_KERNEL_BUILD=%s\nRELEASE_IMAGE=%s\nDEBUG_KASAN_O=%s\nKASAN_IMAGE=%s\nDEBUG_LOCK_O=%s\nLOCK_IMAGE=%s\nPREP_RUN=%s\nDMA_VERILATOR_SIMV=%s\n' \
  "$RELEASE_KERNEL_BUILD" "$RELEASE_IMAGE" "$DEBUG_KASAN_O" "$KASAN_IMAGE" "$DEBUG_LOCK_O" "$LOCK_IMAGE" "$PREP_RUN" "$DMA_VERILATOR_SIMV" >> "$EVID/paths.txt"

export HANDOFF_ROOT
export PATH="$TC/usr/bin:/usr/bin:/bin:$PATH"
export LD_LIBRARY_PATH="$TC/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export QEMU_BIN
export KERNEL_SRC
export RELEASE_KERNEL_BUILD

cmd_record() { echo "$*" >> "$EVID/commands.log"; }
sha_of() { sha256sum "$1" | awk '{print $1}'; }
need_file() { [ -r "$1" ] || { echo "ERROR: missing/unreadable $1" >&2; exit 1; }; }

for f in "$QEMU_BIN" "$DMA_SIMV" "$KERNEL_SRC/Makefile" "$RELEASE_IMAGE" "$TC/usr/bin/aarch64-linux-gnu-gcc"; do
  need_file "$f"
done
if [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = kasan ]; then
  [ -n "$DEBUG_KASAN_O" ] && [ -n "$KASAN_IMAGE" ] || { echo "ERROR: DEBUG_KASAN_O/KASAN_IMAGE required for kasan profile" >&2; exit 1; }
  need_file "$KASAN_IMAGE"
  need_file "$DEBUG_KASAN_O/.config"
fi
if [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = lock ]; then
  [ -n "$DEBUG_LOCK_O" ] && [ -n "$LOCK_IMAGE" ] || { echo "ERROR: DEBUG_LOCK_O/LOCK_IMAGE required for lock profile" >&2; exit 1; }
  need_file "$LOCK_IMAGE"
  need_file "$DEBUG_LOCK_O/.config"
fi
[ -n "$DTB_DIR" ] && need_file "$DTB_DIR"
[ -n "$INITRAMFS_DIR" ] && need_file "$INITRAMFS_DIR"

# ---- source snapshot -------------------------------------------------------
cp "$DRIVER_DIR/vcore_dma.c" "$DRIVER_DIR/Kbuild" "$DRIVER_DIR/init.c" \
   "$DRIVER_DIR/check_linux_log.py" "$DRIVER_DIR/run_linux_dma_test.sh" \
   "$DRIVER_DIR/README.md" "$EVID/source/driver/" 2>/dev/null || true
cp "$HERE/vcore_dma_test.c" "$HERE/vcore_irq_inject.c" "$HERE/Kbuild" \
   "$HERE/test_log_validator.sh" "$HERE/test_script_safety.sh" \
   "$HERE/test_kdma_script_safety.sh" "$HERE/run_dma_fix_acceptance.sh" \
   "$HERE/run_kdma14_15_acceptance.sh" "$EVID/source/tests/" 2>/dev/null || true
cp "$HERE/fixtures/"*.uart.log "$EVID/source/tests/fixtures/" 2>/dev/null || true

# Copy prep/round-build evidence (failed combined debug analysis, configs, logs)
if [ -n "$PREP_RUN" ] && [ -d "$PREP_RUN" ]; then
  cp "$PREP_RUN/R5-BASELINE-HASHES.log" "$EVID/build/" 2>/dev/null || true
  cp "$PREP_RUN/BASELINE-ENV.txt" "$EVID/build/" 2>/dev/null || true
  for f in full-debug-memory-pressure-analysis.txt full-debug-52bit-nokaslr-memblock-debug.log \
           debug-52bit.config debug-52bit-boot-hang.log debug-48bit-build.log \
           debug-48bit-olddefconfig.log kernel.config kernelrelease image.log \
           kasan-kernel.config kasan-diffconfig kasan-image.log kasan-image-sha256.txt kasan-kernelrelease \
           lock-kernel.config lock-diffconfig lock-image.log lock-image-sha256.txt lock-kernelrelease \
           init-build.log init-sha256.txt debug-modules-sha256.txt \
           nm-asan-vcore_dma.ko.txt nm-asan-vcore_dma_test.ko.txt; do
    [ -f "$PREP_RUN/build/$f" ] && cp "$PREP_RUN/build/$f" "$EVID/build/prep-$f"
  done
  cp "$PREP_RUN/paths.txt" "$EVID/build/prep-paths.txt" 2>/dev/null || true
fi

# ---- kernel artifacts ------------------------------------------------------
prepare_kernel_profile() {
  local prof="$1" O="$2" image="$3" src_evid="$4"
  local dst="$EVID/build/$prof"
  mkdir -p "$dst"
  cp "$image" "$dst/Image"
  cp "$O/.config" "$dst/kernel.config"
  cp "$O/System.map" "$dst/System.map" 2>/dev/null || true
  if [ -f "$O/kernelrelease" ]; then cp "$O/kernelrelease" "$dst/kernelrelease.txt"; else
    (make -C "$KERNEL_SRC" O="$O" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- -s kernelrelease 2>/dev/null || true) > "$dst/kernelrelease.txt"
  fi
  : > "$dst/VMLINUX-PATH-SHA256.txt"
  if [ -f "$O/vmlinux" ]; then
    printf '%s  %s\n' "$(sha_of "$O/vmlinux")" "$(cd "$O" && pwd)/vmlinux" >> "$dst/VMLINUX-PATH-SHA256.txt"
  fi
  if [ -f "$O/vmlinux.symvers" ]; then cp "$O/vmlinux.symvers" "$dst/vmlinux.symvers"; fi
  {
    echo "profile=$prof"
    echo "kernel_build_tree=$O"
    echo "kernel_image_source=$image"
    echo "kernel_image_copy=$dst/Image"
    echo "image_sha256=$(sha_of "$dst/Image")"
    echo "config_sha256=$(sha_of "$dst/kernel.config")"
    echo "qemu_sha256=$(sha_of "$QEMU_BIN")"
    echo "simv_sha256=$(sha_of "$DMA_SIMV")"
  } > "$dst/PROFILE.txt"
  grep -E '^CONFIG_(SMP|MODULES|DMA_ENGINE|DMATEST|DEBUG_FS|KASAN|KASAN_GENERIC|KASAN_OUTLINE|PROVE_LOCKING|LOCKDEP|DEBUG_LOCK_ALLOC|DEBUG_SPINLOCK|DEBUG_ATOMIC_SLEEP|DMA_API_DEBUG|DEBUG_KERNEL)=' \
    "$dst/kernel.config" > "$dst/kernel-relevant.config" 2>/dev/null || true
  cp "$dst/PROFILE.txt" "$dst/Image.sha256"
}
prepare_kernel_profile release "$RELEASE_KERNEL_BUILD" "$RELEASE_IMAGE" ""
if [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = kasan ]; then
  prepare_kernel_profile debug-kasan "$DEBUG_KASAN_O" "$KASAN_IMAGE" ""
  "$KERNEL_SRC/scripts/diffconfig" "$EVID/build/release/kernel.config" "$EVID/build/debug-kasan/kernel.config" > "$EVID/build/debug-kasan/diffconfig"
fi
if [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = lock ]; then
  prepare_kernel_profile debug-lockdep "$DEBUG_LOCK_O" "$LOCK_IMAGE" ""
  "$KERNEL_SRC/scripts/diffconfig" "$EVID/build/release/kernel.config" "$EVID/build/debug-lockdep/kernel.config" > "$EVID/build/debug-lockdep/diffconfig"
fi

# ---- DTB generation or selection -------------------------------------------
generate_base_dtb() {
  local n="$1" out="$2"
  "$QEMU_BIN" -machine "virt,gic-version=3,dumpdtb=$out" \
    -cpu cortex-a57 -accel tcg,thread=multi -smp "$n" -m 256 \
    -display none -monitor none -serial none
  local node=/vcore_dma@0e000000
  fdtput -c "$out" "$node"
  fdtput -t s "$out" "$node" compatible vcore,opentitan-dma
  fdtput -t x "$out" "$node" reg 0 e000000 0 10000
  fdtput -t i "$out" "$node" interrupts 0 48 4
  fdtput -t s "$out" "$node" status okay
}
validate_dtb() {
  local f="$1" n="$2" tag="$3"
  local cpus psci comp reg irq
  cpus="$(fdtget -l "$f" /cpus | grep -c '^cpu@')"
  [ "$cpus" = "$n" ] || { echo "ERROR: $tag cpus=$cpus != $n" >&2; exit 1; }
  psci="$(fdtget -t s "$f" /psci method)"
  comp="$(fdtget -t s "$f" /vcore_dma@0e000000 compatible)"
  reg="$(fdtget -t x "$f" /vcore_dma@0e000000 reg | tr '\n' ' ')"
  irq="$(fdtget -t i "$f" /vcore_dma@0e000000 interrupts | tr '\n' ' ')"
  [ "$psci" = "hvc" ] || { echo "ERROR: $tag psci=$psci" >&2; exit 1; }
  [ "$comp" = "vcore,opentitan-dma" ] || { echo "ERROR: $tag vcore compatible=$comp" >&2; exit 1; }
  case " $reg " in *" 0 e000000 0 10000 "*) ;; *) echo "ERROR: $tag vcore reg=$reg" >&2; exit 1 ;; esac
  case " $irq " in *" 0 48 4 "*) ;; *) echo "ERROR: $tag vcore irq=$irq" >&2; exit 1 ;; esac
}
for n in 1 2 4; do
  rel="$EVID/dtb/virt-$n.dtb"
  dbg="$EVID/dtb/virt-$n-debug.dtb"
  if [ -n "$DTB_DIR" ]; then
    need_file "$DTB_DIR/virt-$n.dtb"
    cp "$DTB_DIR/virt-$n.dtb" "$rel"
    if [ -f "$DTB_DIR/virt-$n-debug.dtb" ]; then
      cp "$DTB_DIR/virt-$n-debug.dtb" "$dbg"
    else
      cp "$rel" "$dbg"
      fdtput -t s "$dbg" /pcie@10000000 status disabled
      fdtput -t s "$dbg" /flash@0 status disabled
    fi
  else
    generate_base_dtb "$n" "$rel"
    cp "$rel" "$dbg"
    fdtput -t s "$dbg" /pcie@10000000 status disabled
    fdtput -t s "$dbg" /flash@0 status disabled
  fi
  validate_dtb "$rel" "$n" "release-$n"
  validate_dtb "$dbg" "$n" "debug-$n"
  dtc -I dtb -O dts -o "$EVID/dtb/virt-$n.dts" "$rel" 2> "$EVID/dtb/dtc-$n.log"
  dtc -I dtb -O dts -o "$EVID/dtb/virt-$n-debug.dts" "$dbg" 2> "$EVID/dtb/dtc-$n-debug.log"
  fdtget -t s "$dbg" /pcie@10000000 status > "$EVID/dtb/virt-$n-debug-node-status.txt" 2>/dev/null || true
  fdtget -t s "$dbg" /flash@0 status >> "$EVID/dtb/virt-$n-debug-node-status.txt" 2>/dev/null || true
done
{
  echo "# DTB construction (KDMA-14/15)"
  echo "Base: QEMU arm64 virt,gic-version=3 dumpdtb, -cpu cortex-a57 -accel tcg,thread=multi -smp N -m 256"
  echo "Injected node: /vcore_dma@0e000000 compatible=vcore,opentitan-dma reg=0xe000000/0x10000 interrupts=0 48 4 status=okay"
  echo "Debug DTB: derived from the same per-N DTB by setting /pcie@10000000 and /flash@0 status=disabled"
  echo "Reason: full Generic KASAN image under 256 MiB OOMs during initcall ioremap shadow population"
  echo "        (PCIe ECAM and physmap flash); memory map, vcore node and CPU topology unchanged."
  echo "Release and debug-lockdep use virt-N.dtb; debug-kasan uses virt-N-debug.dtb."
} > "$EVID/dtb/README.txt"
( cd "$EVID/dtb" && sha256sum *.dtb > SHA256SUMS )

# ---- module build in isolated source copies --------------------------------
build_profile_modules() {
  local prof="$1" O="$2"
  need_file "$O/Module.symvers"
  local src="$WORK/modsrc/$prof"
  mkdir -p "$src/tests"
  cp "$DRIVER_DIR/vcore_dma.c" "$DRIVER_DIR/Kbuild" "$src/"
  cp "$HERE/vcore_dma_test.c" "$HERE/vcore_irq_inject.c" "$HERE/Kbuild" "$src/tests/"
  local dst="$EVID/build/$prof"
  mkdir -p "$dst"
  local klog="$dst/module-build.log"
  : > "$klog"
  cmd_record "make -C $KERNEL_SRC O=$O ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld M=$src modules"
  local kmake=(make -C "$KERNEL_SRC" O="$O" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld)
  "${kmake[@]}" M="$src" modules >> "$klog" 2>&1 || { echo "ERROR: $prof provider module build failed" >&2; tail -40 "$klog" >&2; exit 1; }
  "${kmake[@]}" M="$src/tests" modules >> "$klog" 2>&1 || { echo "ERROR: $prof test module build failed" >&2; tail -40 "$klog" >&2; exit 1; }
  need_file "$O/drivers/dma/dmatest.ko"
  cp "$O/drivers/dma/dmatest.ko" "$dst/dmatest.ko"
  cp "$src/vcore_dma.ko" "$dst/vcore_dma.ko"
  cp "$src/tests/vcore_dma_test.ko" "$dst/vcore_dma_test.ko"
  cp "$src/tests/vcore_irq_inject.ko" "$dst/vcore_irq_inject.ko"
  ( cd "$dst" && sha256sum dmatest.ko vcore_dma.ko vcore_dma_test.ko vcore_irq_inject.ko > module-sha256.txt )
  for ko in "$dst"/*.ko; do
    printf '%s vermagic: ' "$(basename "$ko")" >> "$dst/vermagic.txt"
    modinfo -F vermagic "$ko" 2>/dev/null >> "$dst/vermagic.txt" || echo unknown >> "$dst/vermagic.txt"
  done
  nm "$dst/vcore_dma.ko" 2>/dev/null | grep '__asan_' > "$dst/nm-asan-vcore_dma.ko.txt" || true
  nm "$dst/vcore_dma_test.ko" 2>/dev/null | grep '__asan_' > "$dst/nm-asan-vcore_dma_test.ko.txt" || true
  local asan_refs
  asan_refs="$(wc -l < "$dst/nm-asan-vcore_dma.ko.txt")"
  if [ "$prof" = debug-kasan ] && [ "$asan_refs" -eq 0 ]; then
    echo "ERROR: KASAN module has no __asan_* refs" >&2; exit 1
  fi
  if [ "$prof" != debug-kasan ] && [ "$asan_refs" -ne 0 ]; then
    echo "ERROR: non-KASAN module has __asan_* refs ($prof)" >&2; exit 1
  fi
  printf 'provider_sha256=%s\ntest_sha256=%s\nkasan_refs_provider=%s\n' \
    "$(sha_of "$dst/vcore_dma.ko")" "$(sha_of "$dst/vcore_dma_test.ko")" "$asan_refs" > "$dst/MODULE-BUILD.txt"
}
build_profile_modules release "$RELEASE_KERNEL_BUILD"
if [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = kasan ]; then
  build_profile_modules debug-kasan "$DEBUG_KASAN_O"
fi
if [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = lock ]; then
  build_profile_modules debug-lockdep "$DEBUG_LOCK_O"
fi

# ---- static init -----------------------------------------------------------
cmd_record "$TC/usr/bin/aarch64-linux-gnu-gcc -static -O2 -Wall -Wextra init.c -o $EVID/init"
"$TC/usr/bin/aarch64-linux-gnu-gcc" -static -O2 -Wall -Wextra \
  "$DRIVER_DIR/init.c" -o "$EVID/init" > "$EVID/build/init-build.log" 2>&1 || {
    echo "ERROR: init build failed" >&2; cat "$EVID/build/init-build.log" >&2; exit 1; }
cp "$EVID/init" "$WORK/init"
sha_of "$EVID/init" > "$EVID/build/init-sha256.txt"

# ---- profile -> runtime selection ------------------------------------------
profile_profile_name() {
  case "$1" in
    release) echo release ;;
    kasan) echo debug-kasan ;;
    lock) echo debug-lockdep ;;
    *) echo "ERROR: bad profile $1" >&2; exit 1 ;;
  esac
}
profile_image() { local p; p="$(profile_profile_name "$1")"; echo "$EVID/build/$p/Image"; }
profile_dtb() {
  local p="$1" n="$2"; p="$(profile_profile_name "$p")"
  if [ "$p" = debug-kasan ]; then echo "$EVID/dtb/virt-$n-debug.dtb"; else echo "$EVID/dtb/virt-$n.dtb"; fi
}
profile_moddir() { local p; p="$(profile_profile_name "$1")"; echo "$EVID/build/$p"; }
matrix_group() {
  case "$1" in
    14-*) echo release ;;
    15-A*) echo kdma15a ;;
    15-B*) echo kdma15b ;;
    *) echo kdma15a ;;
  esac
}

# ---- case selection / initramfs builder ------------------------------------
case_selected() {
  local group="$1" profile="$2" base="$3"
  [ "$GROUP" = all ] || [ "$GROUP" = "$group" ] || return 1
  [ "$PROFILE_FILTER" = all ] || [ "$PROFILE_FILTER" = "$profile" ] || return 1
  [ -z "$ONLY" ] || [[ "$base" =~ $ONLY ]] || return 1
  return 0
}

build_initrd_dir() {
  local ir="$1" profile="$2"
  mkdir -p "$ir"/{proc,sys,dev,tmp}
  cp "$WORK/init" "$ir/init"
  cp "$(profile_moddir "$profile")/vcore_dma.ko" "$ir/vcore_dma.ko"
}
pack_initrd() {
  local ir="$1" out="$2"
  ( cd "$ir" && find . -print0 | cpio --null -o --format=newc 2>/dev/null | gzip -9 > "$out" )
}

# Common execute_case; caller prepares $ir_spec file and $initrd.
# Args: profile vpus matrix name round mode timeout sv_args scenario inject xcore threads expected_text ir
execute_case() {
  local profile="$1" vpus="$2" matrix="$3" name="$4" rnd="$5"
  local mode="$6" timeout_s="$7" sv_args="$8" scenario="$9" inject="${10}"
  local xcore="${11}" threads="${12}" expected_text="${13}" ir="${14}"
  local pname dirbase dir initrd override_src initrd_src
  pname="$(profile_profile_name "$profile")"
  dirbase="$pname-${vpus}cpu-$name-r$rnd"
  dir="$EVID/cases/$dirbase"
  mkdir -p "$dir"
  initrd="$dir/initramfs.cpio.gz"
  initrd_src="built"
  if [ -n "$INITRAMFS_DIR" ] && [ -f "$INITRAMFS_DIR/$dirbase.cpio.gz" ]; then
    cp "$INITRAMFS_DIR/$dirbase.cpio.gz" "$initrd"
    initrd_src="override:$INITRAMFS_DIR/$dirbase.cpio.gz"
  else
    pack_initrd "$ir" "$initrd"
    # Save human-readable initramfs spec (files and params).
    {
      echo "profile=$profile"
      echo "kind=generated"
      for f in "$ir"/init "$ir"/*.ko "$ir"/*.params "$ir"/expect_probe_fail "$ir"/selftest_fail_reprobe; do
        [ -e "$f" ] || continue
        echo "file=$(basename "$f") size=$(stat -c%s "$f") sha256=$(sha_of "$f")"
        case "$(basename "$f")" in
          *.params) echo "  content=$(tr '\n' ' ' < "$f")" ;;
        esac
      done
    } > "$dir/initramfs.txt"
  fi
  if [ "$initrd_src" != built ]; then
    { echo "profile=$profile"; echo "kind=override"; echo "source=$initrd_src"; } > "$dir/initramfs.txt"
  fi
  [ -n "$initrd_src" ]
  local image dtb moddir
  image="$(profile_image "$profile")"
  dtb="$(profile_dtb "$profile" "$vpus")"
  moddir="$(profile_moddir "$profile")"
  {
    echo "matrix_id=$matrix"
    echo "profile=$profile"
    echo "validator_profile=$pname"
    echo "vpus=$vpus"
    echo "case=$name"
    echo "round=$rnd"
    echo "mode=$mode"
    echo "timeout_s=$timeout_s"
    echo "sv_args=$sv_args"
    echo "expected_scenario=$scenario"
    echo "expected_injection=$inject"
    echo "expected_xcore_rounds=$xcore"
    echo "expected_threads=$threads"
    printf 'expected=%s\n' "$expected_text"
    echo "initrd_source=$initrd_src"
  } > "$dir/expected.txt"
  echo "CASE $dirbase: $expected_text" >> "$EVID/commands.log"
  local cmd
  cmd="INITRAMFS=$initrd LOGDIR=$dir CHECK_MODE=$mode EXPECT_THREADS='$threads' EXPECT_SCENARIO='$scenario' EXPECT_INJECTION='$inject' EXPECT_XCORE_ROUNDS='$xcore' VCPUS=$vpus PROFILE=$pname KERNEL_IMAGE=$image DTB=$dtb LINUX_DMA_TIMEOUT=$timeout_s SV_ARGS='$sv_args' $DRIVER_DIR/run_linux_dma_test.sh"
  echo "$cmd" >> "$EVID/commands.log"
  set +e
  INITRAMFS="$initrd" LOGDIR="$dir" CHECK_MODE="$mode" EXPECT_THREADS="$threads" \
    EXPECT_SCENARIO="$scenario" EXPECT_INJECTION="$inject" EXPECT_XCORE_ROUNDS="$xcore" \
    VCPUS="$vpus" PROFILE="$pname" KERNEL_IMAGE="$image" DTB="$dtb" \
    LINUX_DMA_TIMEOUT="$timeout_s" SV_ARGS="$sv_args" \
    timeout $((timeout_s + 30)) "$DRIVER_DIR/run_linux_dma_test.sh" > "$dir/run.log" 2>&1
  local rc=$?
  set -e
  grep '\[VCORE_LINUX_INIT\] SNAP' "$dir/uart.log" > "$dir/snapshots.txt" 2>/dev/null || true
  {
    echo "matrix_id=$matrix"
    echo "profile=$profile"
    echo "vpus=$vpus"
    echo "case=$name"
    echo "round=$rnd"
    echo "exit_code=$rc"
    echo "result=$([ "$rc" = 0 ] && echo PASS || echo FAIL)"
    echo "timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "kernel_image=$image"
    echo "kernel_image_sha256=$(sha_of "$image")"
    echo "dtb=$dtb"
    echo "dtb_sha256=$(sha_of "$dtb")"
    echo "initrd=$initrd"
    echo "initrd_sha256=$(sha_of "$initrd")"
    echo "initrd_source=$initrd_src"
    echo "init_sha256=$(sha_of "$WORK/init")"
    echo "provider_ko_sha256=$(sha_of "$moddir/vcore_dma.ko")"
    echo "test_ko_sha256=$(sha_of "$moddir/vcore_dma_test.ko")"
    echo "inject_ko_sha256=$(sha_of "$moddir/vcore_irq_inject.ko")"
    echo "dmatest_ko_sha256=$(sha_of "$moddir/dmatest.ko")"
    echo "qemu_sha256=$(sha_of "$QEMU_BIN")"
    echo "simv_sha256=$(sha_of "$DMA_SIMV")"
    echo "run_log=run.log uart=uart.log sv=sv.log qemu_argv=qemu.argv.txt snapshots=snapshots.txt"
    echo "validator=$([ "$rc" = 0 ] && echo PASS || echo FAIL)"
  } > "$dir/meta.txt"
  if [ "$rc" = 0 ]; then
    echo "PASS $dirbase"
  else
    echo "FAIL $dirbase rc=$rc"
    FAIL=$((FAIL + 1))
  fi
  FAILED_CASES="${FAILED_CASES}${FAILED_CASES:+ }$([ "$rc" = 0 ] || echo "$dirbase")"
}

# ---- case helpers ----------------------------------------------------------
run_dmatest_case() {
  local profile="$1" vpus="$2" matrix="$3" name="$4" rnd="$5" params="$6"
  local threads="$7" timeout_s="$8" sv_args="${9:-}" inject="${10:-0}"
  local pname base ir
  pname="$(profile_profile_name "$profile")"
  base="$pname-${vpus}cpu-$name-r$rnd"
  case_selected "$(matrix_group "$matrix")" "$profile" "$base" || return 0
  ir="$WORK/ir/$base"
  mkdir -p "$ir"
  build_initrd_dir "$ir" "$profile"
  cp "$(profile_moddir "$profile")/dmatest.ko" "$ir/dmatest.ko"
  printf '%s\n' "$params" > "$ir/dmatest.params"
  if [ "$inject" != 0 ]; then
    cp "$(profile_moddir "$profile")/vcore_irq_inject.ko" "$ir/pre.ko"
    printf 'mask=7 delay_ms=25 interval_ms=20 count=%s\n' "$inject" > "$ir/pre.params"
    [[ "$params" == *self_test_timeout_ms* ]] || printf 'self_test_timeout_ms=5000\n' > "$ir/vcore_dma.params"
  fi
  execute_case "$profile" "$vpus" "$matrix" "$name" "$rnd" dmatest "$timeout_s" "$sv_args" "" "$inject" "" \
    "$threads" "dmatest params='$params' threads=$threads injection=$inject" "$ir"
}

run_provider_case() {
  local profile="$1" vpus="$2" matrix="$3" name="$4" rnd="$5" scenario="$6"
  local xcore="$7" timeout_s="$8" sv_args="${9:-}"
  local pname base ir params
  pname="$(profile_profile_name "$profile")"
  base="$pname-${vpus}cpu-$name-r$rnd"
  case_selected "$(matrix_group "$matrix")" "$profile" "$base" || return 0
  ir="$WORK/ir/$base"
  mkdir -p "$ir"
  build_initrd_dir "$ir" "$profile"
  cp "$(profile_moddir "$profile")/vcore_dma_test.ko" "$ir/vcore_dma_test.ko"
  params="scenario=$scenario expected_cpus=$vpus"
  [ -n "$xcore" ] && params="$params xcore_rounds=$xcore"
  printf '%s\n' "$params" > "$ir/vcore_dma_test.params"
  execute_case "$profile" "$vpus" "$matrix" "$name" "$rnd" provider "$timeout_s" "$sv_args" \
    "$scenario" "" "$xcore" "" "scenario=$scenario cpus=$vpus xcore_rounds=$xcore" "$ir"
}

run_selftest_case() {
  local profile="$1" vpus="$2" matrix="$3" name="$4" rnd="$5" variant="$6" timeout_s="$7"
  local pname base ir
  pname="$(profile_profile_name "$profile")"
  base="$pname-${vpus}cpu-$name-r$rnd"
  case_selected kdma15a "$profile" "$base" || return 0
  ir="$WORK/ir/$base"
  mkdir -p "$ir"
  build_initrd_dir "$ir" "$profile"
  : > "$ir/selftest_fail_reprobe"
  if [ "$variant" = lostirq ]; then
    cp "$(profile_moddir "$profile")/dmatest.ko" "$ir/dmatest.ko"
    printf 'self_test_inject=1 self_test_timeout_ms=500\n' > "$ir/vcore_dma.params"
    printf 'self_test_inject=0 self_test_timeout_ms=2000\n' > "$ir/vcore_dma_retry.params"
    printf 'iterations=2 test_buf_size=1024 timeout=5000 verbose=1 run=1\n' > "$ir/dmatest.params"
    execute_case "$profile" "$vpus" "$matrix" "$name" "$rnd" selftest-fail-reprobe "$timeout_s" "" \
      "" "" "" "dma0chan0-copy0:2" "selftest lostirq reprobe + dmatest copy0:2" "$ir"
  else
    printf 'self_test_timeout_ms=1\n' > "$ir/vcore_dma.params"
    printf 'self_test_timeout_ms=20000\n' > "$ir/vcore_dma_retry.params"
    execute_case "$profile" "$vpus" "$matrix" "$name" "$rnd" selftest-fail-reprobe "$timeout_s" \
      "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000" \
      "" "" "" "" "selftest hwdelay reprobe" "$ir"
  fi
}

run_probefail_case() {
  local profile="$1" vpus="$2" matrix="$3" name="$4" rnd="$5" timeout_s="$6"
  local pname base ir
  pname="$(profile_profile_name "$profile")"
  base="$pname-${vpus}cpu-$name-r$rnd"
  case_selected kdma15a "$profile" "$base" || return 0
  ir="$WORK/ir/$base"
  mkdir -p "$ir"
  build_initrd_dir "$ir" "$profile"
  printf 'range_base=0x50000000 range_limit=0x40000000\n' > "$ir/vcore_dma.params"
  : > "$ir/expect_probe_fail"
  execute_case "$profile" "$vpus" "$matrix" "$name" "$rnd" probe-fail "$timeout_s" "" \
    "" "" "" "" "invalid DMA range probe failure" "$ir"
}

# ---- matrix definitions ----------------------------------------------------
FAIL=0
FAILED_CASES=""

# KDMA-14 release matrix
for v in 1 2 4; do
  run_dmatest_case release "$v" "14-A" "kdma14a-dmatest-default" 1 \
    "iterations=8 test_buf_size=4096 timeout=5000 verbose=1 run=1" \
    "dma0chan0-copy0:8" 120 "" 0
done
for v in 2 4; do
  for r in 1 2 3; do
    threads=""
    for ((i=0; i<v; i++)); do
      threads="${threads}${threads:+,}dma0chan0-copy$i:16"
    done
    run_dmatest_case release "$v" "14-B" "kdma14b-dmatest-irq" "$r" \
      "iterations=16 test_buf_size=4096 timeout=5000 verbose=1 threads_per_chan=$v run=1" \
      "$threads" 180 "" 0
  done
  run_dmatest_case release "$v" "14-C" "kdma14c-dmatest-polled" 1 \
    "iterations=4 test_buf_size=4096 timeout=5000 verbose=1 polled=1 run=1" \
    "dma0chan0-copy0:4" 150 "" 0
  run_dmatest_case release "$v" "14-C" "kdma14c-dmatest-16k" 1 \
    "iterations=4 test_buf_size=16384 timeout=5000 verbose=1 run=1" \
    "dma0chan0-copy0:4" 150 "" 0
  run_provider_case release "$v" "14-D" "kdma14d-xcore-submit-irq" 1 5 \
    "$RELEASE_XCORE_ROUNDS" 240 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=100"
  run_provider_case release "$v" "14-E" "kdma14e-xterm-terminate" 1 6 \
    "$RELEASE_XCORE_ROUNDS" 240 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=100"
  run_provider_case release "$v" "14-E" "kdma14e-lifecycle-faults" 1 7 \
    "" 240 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=100"
  for s in 0 1 2; do
    run_provider_case release "$v" "14-E" "kdma14e-provider-$s" 1 "$s" "" 180 ""
  done
  for r in $(seq 1 "$RELEASE_REPEAT_ROUNDS"); do
    run_provider_case release "$v" "14-E" "kdma14e-concurrent-release" "$r" 3 "" 240 \
      "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=2000"
    run_provider_case release "$v" "14-E" "kdma14e-failure-cleanup" "$r" 4 "" 180 ""
  done
done

# KDMA-15-A/B debug matrices for split KASAN and lockdep profiles
for prof in kasan lock; do
  # 15-A: 13 guest cases from R4 main suite on 1 vCPU
  run_dmatest_case "$prof" 1 "15-A" "kdma15a-dmatest-default" 1 \
    "iterations=8 test_buf_size=4096 timeout=5000 verbose=1 run=1" \
    "dma0chan0-copy0:8" 240 "" 0
  run_dmatest_case "$prof" 1 "15-A" "kdma15a-dmatest-polled" 1 \
    "iterations=4 test_buf_size=4096 timeout=5000 verbose=1 polled=1 run=1" \
    "dma0chan0-copy0:4" 240 "" 0
  run_dmatest_case "$prof" 1 "15-A" "kdma15a-dmatest-16k" 1 \
    "iterations=4 test_buf_size=16384 timeout=5000 verbose=1 run=1" \
    "dma0chan0-copy0:4" 240 "" 0
  run_dmatest_case "$prof" 1 "15-A" "kdma15a-dmatest-2threads" 1 \
    "iterations=4 test_buf_size=4096 timeout=5000 verbose=1 threads_per_chan=2 run=1" \
    "dma0chan0-copy0:4,dma0chan0-copy1:4" 240 "" 0
  run_dmatest_case "$prof" 1 "15-A" "kdma15a-r2-01-selftest-inject" 1 \
    "iterations=2 test_buf_size=1024 timeout=5000 verbose=1 run=1" \
    "dma0chan0-copy0:2" 240 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000" 3
  for s in 0 1 2; do
    run_provider_case "$prof" 1 "15-A" "kdma15a-provider-$s" 1 "$s" "" 240 ""
  done
  run_provider_case "$prof" 1 "15-A" "kdma15a-provider-3" 1 3 "" 240 \
    "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=2000"
  run_provider_case "$prof" 1 "15-A" "kdma15a-provider-4" 1 4 "" 240 ""
  run_selftest_case "$prof" 1 "15-A" "kdma15a-selftest-lostirq" 1 lostirq 240
  run_selftest_case "$prof" 1 "15-A" "kdma15a-selftest-hwdelay" 1 hwdelay 240
  run_probefail_case "$prof" 1 "15-A" "kdma15a-invalid-window" 1 150
  # Optional R4-02 UART repeat group (default 0)
  for r in $(seq 1 "$UART_REPEAT"); do
    run_dmatest_case "$prof" 1 "15-A" "kdma15a-r4-02-uart-repeat" "$r" \
      "iterations=2 test_buf_size=1024 timeout=5000 verbose=1 run=1" \
      "dma0chan0-copy0:2" 240 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=1000" 3
  done
  # 15-B: 2/4 vCPU debug replay
  for v in 2 4; do
    threads=""
    for ((i=0; i<v; i++)); do
      threads="${threads}${threads:+,}dma0chan0-copy$i:16"
    done
    run_dmatest_case "$prof" "$v" "15-B" "kdma15b-dmatest-irq" 1 \
      "iterations=16 test_buf_size=4096 timeout=5000 verbose=1 threads_per_chan=$v run=1" \
      "$threads" 300 "" 0
    run_provider_case "$prof" "$v" "15-B" "kdma15b-xcore" 1 5 \
      "$DEBUG_XCORE_ROUNDS" 300 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=100"
    run_provider_case "$prof" "$v" "15-B" "kdma15b-xterm" 1 6 \
      "$DEBUG_XCORE_ROUNDS" 300 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=100"
    run_provider_case "$prof" "$v" "15-B" "kdma15b-lifecycle-faults" 1 7 \
      "" 300 "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=100"
    for s in 0 1 2; do
      run_provider_case "$prof" "$v" "15-B" "kdma15b-provider-$s" 1 "$s" "" 300 ""
    done
    run_provider_case "$prof" "$v" "15-B" "kdma15b-provider-3" 1 3 "" 300 \
      "+TLUL_MEM_DELAY_BASE=40000000 +TLUL_MEM_DELAY_SIZE=10000000 +TLUL_MEM_DELAY_CYCLES=2000"
    run_provider_case "$prof" "$v" "15-B" "kdma15b-provider-4" 1 4 "" 300 ""
  done
done

# ---- KDMA-15-C validator and script safety self-tests ----------------------
case_selected kdma15c all "kdma15c-validator-selftest" && true || true
if [ "$GROUP" = all ] || [ "$GROUP" = kdma15c ]; then
  if [ "$PROFILE_FILTER" = all ]; then
    NEGDIR="$EVID/cases/kdma15c-validator-selftest"
    mkdir -p "$NEGDIR"
    set +e
    OUTDIR="$NEGDIR/samples" "$HERE/test_log_validator.sh" > "$NEGDIR/run.log" 2>&1
    NRC=$?
    set -e
    {
      echo "matrix_id=15-C"
      echo "case=kdma15c-validator-selftest"
      echo "exit_code=$NRC"
      echo "result=$([ "$NRC" = 0 ] && echo PASS || echo FAIL)"
      echo "summary=$NEGDIR/samples/summary.log"
      echo "timestamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } > "$NEGDIR/meta.txt"
    if [ "$NRC" = 0 ]; then echo "PASS kdma15c-validator-selftest"; else echo "FAIL kdma15c-validator-selftest rc=$NRC"; FAIL=$((FAIL+1)); FAILED_CASES="${FAILED_CASES}${FAILED_CASES:+ }kdma15c-validator-selftest"; fi
    SAFEOLD="$EVID/cases/kdma15c-script-safety-r4"
    mkdir -p "$SAFEOLD"
    set +e
    "$HERE/test_script_safety.sh" "$WORK/safety-old" > "$SAFEOLD/run.log" 2>&1
    SRC1=$?
    set -e
    { echo "matrix_id=15-C"; echo "case=kdma15c-script-safety-r4"; echo "exit_code=$SRC1"; echo "result=$([ "$SRC1" = 0 ] && echo PASS || echo FAIL)"; } > "$SAFEOLD/meta.txt"
    if [ "$SRC1" = 0 ]; then echo "PASS kdma15c-script-safety-r4"; else echo "FAIL kdma15c-script-safety-r4 rc=$SRC1"; FAIL=$((FAIL+1)); FAILED_CASES="${FAILED_CASES}${FAILED_CASES:+ }kdma15c-script-safety-r4"; fi
    SAFENEW="$EVID/cases/kdma15c-script-safety-kdma"
    mkdir -p "$SAFENEW"
    set +e
    "$HERE/test_kdma_script_safety.sh" "$WORK/safety-new" > "$SAFENEW/run.log" 2>&1
    SRC2=$?
    set -e
    { echo "matrix_id=15-C"; echo "case=kdma15c-script-safety-kdma"; echo "exit_code=$SRC2"; echo "result=$([ "$SRC2" = 0 ] && echo PASS || echo FAIL)"; } > "$SAFENEW/meta.txt"
    if [ "$SRC2" = 0 ]; then echo "PASS kdma15c-script-safety-kdma"; else echo "FAIL kdma15c-script-safety-kdma rc=$SRC2"; FAIL=$((FAIL+1)); FAILED_CASES="${FAILED_CASES}${FAILED_CASES:+ }kdma15c-script-safety-kdma"; fi
  fi
fi

# ---- summary and manifest --------------------------------------------------
{
  echo "# KDMA-14/15 acceptance evidence summary"
  echo
  echo "- EVID: $EVID"
  echo "- Prepared via: $EVID/paths.txt"
  echo "- Result: $([ "$FAIL" = 0 ] && echo PASS || echo FAIL)"
  echo "- Failed cases: ${FAILED_CASES:-none}"
  echo
  echo "## Kernel profiles"
  echo "- Release: $EVID/build/release/PROFILE.txt"
  if [ -d "$EVID/build/debug-kasan" ]; then
    echo "- Debug KASAN: Generic KASAN + DEBUG_FS, no lockdep/DMA_API_DEBUG (split profile)"
  fi
  if [ -d "$EVID/build/debug-lockdep" ]; then
    echo "- Debug lockdep: PROVE_LOCKING/lockdep + DEBUG_ATOMIC_SLEEP + DMA_API_DEBUG, no KASAN (split profile)"
  fi
  echo "- Combined KASAN+lockdep+DMA_API_DEBUG: NOT RUN (256 MiB memory pressure; see build/prep-full-debug-memory-pressure-analysis.txt)"
  echo
  echo "## Cases (relative to evidence root)"
  echo "| case | matrix | profile | vCPUs | result | exit_code |"
  echo "|---|---|---|---|---|---|"
  for d in "$EVID"/cases/*/; do
    [ -f "$d/meta.txt" ] || continue
    n="$(basename "$d")"
    mid="$(grep -s '^matrix_id=' "$d/meta.txt" | cut -d= -f2 || true)"
    prof="$(grep -s '^profile=' "$d/meta.txt" | cut -d= -f2 || true)"
    v="$(grep -s '^vpus=' "$d/meta.txt" | cut -d= -f2 || true)"
    rc="$(grep -s '^exit_code=' "$d/meta.txt" | cut -d= -f2 || true)"
    res="$(grep -s '^result=' "$d/meta.txt" | cut -d= -f2 || true)"
    echo "| $n | ${mid:-15-C} | ${prof:-n/a} | ${v:-1} | ${res:-?} | ${rc:-?} |"
  done
} > "$EVID/SUMMARY.md"

if [ "$FAIL" != 0 ]; then
  echo "KDMA-14-15 ACCEPTANCE: FAIL ($FAIL cases) EVID=$EVID"
  exit 1
fi
echo "KDMA-14-15 ACCEPTANCE: PASS EVID=$EVID"
exit 0
