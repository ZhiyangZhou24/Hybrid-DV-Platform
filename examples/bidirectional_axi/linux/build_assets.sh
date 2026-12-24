#!/usr/bin/env bash
# Build AXI-11 Linux assets: driver module, static init, userspace test,
# initramfs/rootfs, and QEMU virt DTB with /bidir_axi_dma@0e000000 node.
# Outputs go to $AXI11_ASSET_DIR (default $BUILD_ROOT/axi11-linux-assets);
# existing vcore_dma/initramfs baseline assets are not modified.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$REPO_ROOT/examples/qemu_soc/../../scripts/repo-env.sh" >/dev/null 2>&1 || true

require_exec() { [ -x "$1" ] || { echo "ERROR: missing/executable $1" >&2; exit 1; }; }
require_file() { [ -r "$1" ] || { echo "ERROR: missing/readable $1" >&2; exit 1; }; }

OUT="${AXI11_ASSET_DIR:-$BUILD_ROOT/axi11-linux-assets}"
LINUX_BUILD="${LINUX_BUILD:-$BUILD_ROOT/linux-release}"
KERNEL_IMAGE="${KERNEL_IMAGE:-$LINUX_BUILD/arch/arm64/boot/Image}"
TC_OR_DEFAULT="${TC:-${TOOLCHAIN_ROOT:-$BUILD_ROOT/toolchain-aarch64}}"
QEMU_BIN="$(realpath "${QEMU_BIN:?QEMU_BIN unset}")"
require_exec "$QEMU_BIN"
require_exec "$TC_OR_DEFAULT/usr/bin/aarch64-linux-gnu-gcc"
require_file "$KERNEL_IMAGE"
require_file "$LINUX_BUILD/Module.symvers"
for c in dtc fdtput fdtget cpio gzip; do command -v "$c" >/dev/null 2>&1 || { echo "ERROR: missing tool $c" >&2; exit 1; }; done
export PATH="$TC_OR_DEFAULT/usr/bin:/usr/bin:/bin:$PATH"
export LD_LIBRARY_PATH="$TC_OR_DEFAULT/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi11-linux-assets-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$OUT"

echo "[1/5] build bidir_axi_dma.ko from examples/bidirectional_axi/linux/driver"
SRC="$WORK/src"
mkdir -p "$SRC/driver" "$SRC/uapi"
cp "$HERE/driver/bidir_axi_dma.c" "$HERE/driver/Kbuild" "$SRC/driver/"
cp "$HERE/uapi/bidir_axi_dma_uapi.h" "$SRC/uapi/"
make -s -C "$LINUX_SRC" O="$LINUX_BUILD" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
  HOSTCC=/usr/bin/gcc HOSTLD=/usr/bin/ld M="$SRC/driver" modules > "$WORK/modules.log" 2>&1 || {
  tail -80 "$WORK/modules.log" >&2; exit 1;
}
cp "$SRC/driver/bidir_axi_dma.ko" "$OUT/bidir_axi_dma.ko"

echo "[2/5] build static init and userspace axi11_test"
"$TC_OR_DEFAULT/usr/bin/aarch64-linux-gnu-gcc" -static -O2 -Wall -Wextra \
  "$HERE/init_axi11.c" -o "$OUT/init" > "$WORK/init-build.log" 2>&1 || {
  cat "$WORK/init-build.log" >&2; exit 1;
}
"$TC_OR_DEFAULT/usr/bin/aarch64-linux-gnu-gcc" -static -O2 -Wall -Wextra \
  -I"$HERE/uapi" "$HERE/axi11_linux_test.c" -o "$OUT/axi11_test" > "$WORK/test-build.log" 2>&1 || {
  cat "$WORK/test-build.log" >&2; exit 1;
}

echo "[3/5] pack AXI-11 initramfs/rootfs"
IR="$WORK/initramfs"
mkdir -p "$IR"/{proc,sys,dev,tmp}
install -m 0755 "$OUT/init" "$IR/init"
install -m 0644 "$OUT/bidir_axi_dma.ko" "$IR/bidir_axi_dma.ko"
install -m 0755 "$OUT/axi11_test" "$IR/axi11_test"
( cd "$IR" && find . -print0 | LC_ALL=C sort -z | cpio --null -o --format=newc 2>/dev/null | gzip -9 ) \
  > "$OUT/initramfs-axi11.cpio.gz"

echo "[4/5] generate virt DTB with /bidir_axi_dma@0e000000"
DTB="$OUT/vcore-axi11.dtb"
"$QEMU_BIN" -machine "virt,gic-version=3,dumpdtb=$DTB" \
  -cpu cortex-a57 -accel tcg,thread=multi -smp 1 -m 256 \
  -display none -monitor none -serial none
node=/bidir_axi_dma@0e000000
fdtput -c "$DTB" "$node"
fdtput -t s "$DTB" "$node" compatible vcore,bidir-axi-dma
fdtput -t x "$DTB" "$node" reg 0 e000000 0 10000
fdtput -t i "$DTB" "$node" interrupts 0 48 4
fdtput -t s "$DTB" "$node" status okay
if [ "${AXI11_DTB_DEBUG:-0}" = 1 ]; then
  fdtput -t s "$DTB" /pcie@10000000 status disabled
  fdtput -t s "$DTB" /flash@0 status disabled
fi
cpus="$(fdtget -l "$DTB" /cpus | grep -c '^cpu@')"
[ "$cpus" = 1 ] || { echo "ERROR: dtb cpus=$cpus !=1" >&2; exit 1; }
comp="$(fdtget -t s "$DTB" "$node" compatible)"
reg="$(fdtget -t x "$DTB" "$node" reg | tr '\n' ' ')"
irq="$(fdtget -t i "$DTB" "$node" interrupts | tr '\n' ' ')"
[ "$comp" = "vcore,bidir-axi-dma" ] || { echo "ERROR: compatible=$comp" >&2; exit 1; }
case " $reg " in *" 0 e000000 0 10000 "*) ;; *) echo "ERROR: reg=$reg" >&2; exit 1 ;; esac
case " $irq " in *" 0 48 4 "*) ;; *) echo "ERROR: irq=$irq" >&2; exit 1 ;; esac
dtc -I dtb -O dts -o "$OUT/vcore-axi11.dts" "$DTB" 2> "$WORK/dtc.log"

echo "[5/5] write metadata and checksums"
{
  echo "profile=release"
  echo "kind=axi11-generated"
  echo "dtb_node=$node compatible=vcore,bidir-axi-dma reg=0x0e000000/0x10000 interrupts=SPI48"
  echo "kernel_image=$KERNEL_IMAGE"
  echo "kernel_image_sha256=$(sha256sum "$KERNEL_IMAGE" | awk '{print $1}')"
  for f in init axi11_test bidir_axi_dma.ko initramfs-axi11.cpio.gz vcore-axi11.dtb vcore-axi11.dts; do
    echo "file=$f size=$(stat -c%s "$OUT/$f") sha256=$(sha256sum "$OUT/$f" | awk '{print $1}')"
  done
} > "$OUT/ASSETS-META.txt"
( cd "$OUT" && sha256sum init axi11_test bidir_axi_dma.ko initramfs-axi11.cpio.gz vcore-axi11.dtb vcore-axi11.dts > SHA256SUMS )
cat > "$OUT/DTB-README.txt" <<'EOB'
AXI-11 DTB generated from workspace QEMU virt,gic-version=3 dumpdtb (256 MiB,
cortex-a57, 1 vCPU) with injected /bidir_axi_dma@0e000000 node:
  compatible = "vcore,bidir-axi-dma"; reg = <0 0x0e000000 0 0x10000>;
  interrupts = <0 48 4> (SPI 48 / GIC INTID 80).
Initramfs-axi11.cpio.gz contains /init, /bidir_axi_dma.ko, /axi11_test.
Existing vcore_dma/initramfs baseline assets are untouched.
EOB
( cd "$OUT" && sha256sum -c SHA256SUMS >/dev/null )
echo "Linux AXI-11 assets ready in $OUT"
( cd "$OUT" && sha256sum init axi11_test bidir_axi_dma.ko initramfs-axi11.cpio.gz vcore-axi11.dtb )
