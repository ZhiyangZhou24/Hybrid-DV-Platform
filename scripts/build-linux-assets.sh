#!/usr/bin/env bash
# Build the workspace-local Linux assets from the current repository sources:
#   - release provider/dmatest modules -> static init -> initramfs (with
#     snapshot + uart_drain markers from linux-driver/init.c)
#   - virt-{1,2,4}[-debug].dtb with /vcore_dma@0e000000 and default vcore.dtb
# Outputs go to $LINUX_TEST_DIR.  Old evidence/installed initramfs are never
# used as defaults.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"

require_file() { [ -r "$1" ] || { echo "ERROR: missing/readable $1" >&2; exit 1; }; }
require_exec() { [ -x "$1" ] || { echo "ERROR: missing/executable $1" >&2; exit 1; }; }

require_exec "$QEMU_BIN"
TC_OR_DEFAULT="${TC:-${TOOLCHAIN_ROOT:-$BUILD_ROOT/toolchain-aarch64}}"
require_exec "$TC_OR_DEFAULT/usr/bin/aarch64-linux-gnu-gcc"
require_file "$LINUX_BUILD/arch/arm64/boot/Image"
require_file "$LINUX_BUILD/drivers/dma/dmatest.ko"
require_file "$LINUX_BUILD/Module.symvers"
for c in dtc fdtput fdtget cpio gzip; do command -v "$c" >/dev/null 2>&1 || { echo "ERROR: missing tool $c" >&2; exit 1; }; done
export PATH="$TC_OR_DEFAULT/usr/bin:/usr/bin:/bin:$PATH"
export LD_LIBRARY_PATH="$TC_OR_DEFAULT/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-linux-assets-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$LINUX_TEST_DIR"

echo "[1/4] build release provider modules from current repo source"
SRC="$WORK/driver"
mkdir -p "$SRC/tests"
cp "$LINUX_DRIVER_DIR/vcore_dma.c" "$LINUX_DRIVER_DIR/Kbuild" "$SRC/"
cp "$LINUX_DRIVER_DIR/tests/vcore_dma_test.c" "$LINUX_DRIVER_DIR/tests/vcore_irq_inject.c" \
   "$LINUX_DRIVER_DIR/tests/Kbuild" "$SRC/tests/"
make -s -C "$LINUX_SRC" O="$LINUX_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld M="$SRC" modules > "$WORK/modules.log" 2>&1 || {
  tail -40 "$WORK/modules.log" >&2; exit 1;
}
cp "$SRC/vcore_dma.ko" "$WORK/vcore_dma.ko"
cp "$LINUX_BUILD/drivers/dma/dmatest.ko" "$WORK/dmatest.ko"

echo "[2/4] build static init from current linux-driver/init.c"
"$TC_OR_DEFAULT/usr/bin/aarch64-linux-gnu-gcc" -static -O2 -Wall -Wextra \
  "$LINUX_DRIVER_DIR/init.c" -o "$WORK/init" > "$WORK/init-build.log" 2>&1 || {
  cat "$WORK/init-build.log" >&2; exit 1;
}
grep -aq 'SNAP phase=' "$WORK/init" || { echo "ERROR: init lacks SNAP marker" >&2; exit 1; }
grep -aq 'uart_drain' "$WORK/init" || { echo "ERROR: init lacks uart_drain marker" >&2; exit 1; }
install -m 0755 "$WORK/init" "$LINUX_TEST_DIR/init"
sha256sum "$LINUX_TEST_DIR/init" > "$LINUX_TEST_DIR/init.sha256"

echo "[3/4] pack default initramfs"
IR="$WORK/initramfs"
mkdir -p "$IR"/{proc,sys,dev,tmp}
install -m 0755 "$WORK/init" "$IR/init"
install -m 0644 "$WORK/vcore_dma.ko" "$IR/vcore_dma.ko"
install -m 0644 "$WORK/dmatest.ko" "$IR/dmatest.ko"
printf '%s\n' 'iterations=8 test_buf_size=4096 timeout=5000 verbose=1 run=1' > "$IR/dmatest.params"
( cd "$IR" && find . -print0 | LC_ALL=C sort -z | cpio --null -o --format=newc 2>/dev/null | gzip -9 ) \
  > "$WORK/initramfs-linux.cpio.gz"
install -m 0644 "$WORK/initramfs-linux.cpio.gz" "$LINUX_TEST_DIR/initramfs-linux.cpio.gz"
{
  echo "profile=release"
  echo "kind=generated"
  for f in "$IR/init" "$IR"/*.ko "$IR"/*.params; do
    [ -e "$f" ] || continue
    echo "file=$(basename "$f") size=$(stat -c%s "$f") sha256=$(sha256sum "$f" | awk '{print $1}')"
  done
} > "$LINUX_TEST_DIR/initramfs.txt"

echo "[4/4] build DTBs with new QEMU + /vcore_dma node"
gen_dtb() { # n out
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
  local f="$1" n="$2" tag="$3" cpus psci comp reg irq
  cpus="$(fdtget -l "$f" /cpus | grep -c '^cpu@')"
  [ "$cpus" = "$n" ] || { echo "ERROR: $tag cpus=$cpus != $n" >&2; exit 1; }
  psci="$(fdtget -t s "$f" /psci method)"
  comp="$(fdtget -t s "$f" /vcore_dma@0e000000 compatible)"
  reg="$(fdtget -t x "$f" /vcore_dma@0e000000 reg | tr '\n' ' ')"
  irq="$(fdtget -t i "$f" /vcore_dma@0e000000 interrupts | tr '\n' ' ')"
  [ "$psci" = hvc ] || { echo "ERROR: $tag psci=$psci" >&2; exit 1; }
  [ "$comp" = vcore,opentitan-dma ] || { echo "ERROR: $tag compatible=$comp" >&2; exit 1; }
  case " $reg " in *" 0 e000000 0 10000 "*) ;; *) echo "ERROR: $tag reg=$reg" >&2; exit 1 ;; esac
  case " $irq " in *" 0 48 4 "*) ;; *) echo "ERROR: $tag irq=$irq" >&2; exit 1 ;; esac
}
for n in 1 2 4; do
  out="$WORK/virt-$n.dtb"; dbg="$WORK/virt-$n-debug.dtb"
  gen_dtb "$n" "$out"
  cp "$out" "$dbg"
  fdtput -t s "$dbg" /pcie@10000000 status disabled
  fdtput -t s "$dbg" /flash@0 status disabled
  validate_dtb "$out" "$n" "release-$n"
  validate_dtb "$dbg" "$n" "debug-$n"
  dtc -I dtb -O dts -o "$WORK/virt-$n.dts" "$out" 2> "$WORK/dtc-$n.log"
  dtc -I dtb -O dts -o "$WORK/virt-$n-debug.dts" "$dbg" 2> "$WORK/dtc-$n-debug.log"
  install -m 0644 "$out" "$LINUX_TEST_DIR/virt-$n.dtb"
  install -m 0644 "$dbg" "$LINUX_TEST_DIR/virt-$n-debug.dtb"
  install -m 0644 "$WORK/virt-$n.dts" "$LINUX_TEST_DIR/virt-$n.dts"
  install -m 0644 "$WORK/virt-$n-debug.dts" "$LINUX_TEST_DIR/virt-$n-debug.dts"
done
install -m 0644 "$WORK/virt-1.dtb" "$LINUX_TEST_DIR/vcore.dtb"
install -m 0644 "$WORK/virt-1.dts" "$LINUX_TEST_DIR/vcore.dts"
cat > "$LINUX_TEST_DIR/DTB-README.txt" <<'EOF'
DTBs generated from the workspace QEMU binary (virt,gic-version=3 dumpdtb, 256 MiB,
cortex-a57, 1/2/4 vCPUs) with injected /vcore_dma@0e000000 node.
Debug DTBs disable /pcie@10000000 and /flash@0 for Generic KASAN under 256 MiB.
vcore.dtb is a copy of virt-1.dtb for the default Linux regression.
EOF
( cd "$LINUX_TEST_DIR" && sha256sum vcore.dtb vcore.dts virt-1.dtb virt-2.dtb virt-4.dtb \
    virt-1-debug.dtb virt-2-debug.dtb virt-4-debug.dtb initramfs-linux.cpio.gz init \
    > SHA256SUMS )
echo "Linux assets ready in $LINUX_TEST_DIR"
( cd "$LINUX_TEST_DIR" && sha256sum init initramfs-linux.cpio.gz vcore.dtb )
