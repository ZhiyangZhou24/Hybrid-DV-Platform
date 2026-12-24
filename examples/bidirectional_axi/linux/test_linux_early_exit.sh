#!/usr/bin/env bash
# CORE-01 real-Linux guest early-poweroff negative test.
# Builds an alternate initramfs whose /init powers off WITHOUT VCORE_FINISH,
# runs the production run_linux_axi11_test.sh (shared supervisor), and requires:
#   - bounded nonzero return (S1-R4-02 scenario),
#   - qemu_rc=0 / sv killed after qemu exit / reason sv_hang_after_qemu_exit,
#   - logs preserved (early marker present, no VCORE_FINISH),
#   - only this instance's PIDs are gone,
#   - a parallel normal instance succeeds and an immediate normal rerun succeeds.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
ASSET_DIR="${AXI11_ASSET_DIR:-$BUILD_ROOT/axi11-linux-assets}"
LINUX_BUILD="${LINUX_BUILD:-$BUILD_ROOT/linux-release}"
TC_OR_DEFAULT="${TC:-${TOOLCHAIN_ROOT:-$BUILD_ROOT/toolchain-aarch64}}"
QEMU_BIN="$(realpath "${QEMU_BIN:?QEMU_BIN unset}")"
export PATH="$TC_OR_DEFAULT/usr/bin:/usr/bin:/bin:$PATH"
export LD_LIBRARY_PATH="$TC_OR_DEFAULT/usr/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
GCC="$TC_OR_DEFAULT/usr/bin/aarch64-linux-gnu-gcc"

if [ ! -r "$ASSET_DIR/vcore-axi11.dtb" ] || [ ! -r "$ASSET_DIR/initramfs-axi11.cpio.gz" ]; then
  AXI11_ASSET_DIR="$ASSET_DIR" "$HERE/build_assets.sh" >/dev/null
fi
for f in "$ASSET_DIR/vcore-axi11.dtb" "$ASSET_DIR/bidir_axi_dma.ko" "$ASSET_DIR/axi11_test"; do
  [ -r "$f" ] || { echo "ERROR: missing asset $f" >&2; exit 1; }
done
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi11-early-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

echo "[1/4] build early-poweroff initramfs"
"$GCC" -static -O2 -Wall -Wextra "$HERE/early_poweroff_init.c" -o "$WORK/init"
IR="$WORK/initramfs"; mkdir -p "$IR"/{proc,sys,dev,tmp}
install -m 0755 "$WORK/init" "$IR/init"
install -m 0644 "$ASSET_DIR/bidir_axi_dma.ko" "$IR/bidir_axi_dma.ko"
install -m 0755 "$ASSET_DIR/axi11_test" "$IR/axi11_test"
( cd "$IR" && find . -print0 | LC_ALL=C sort -z | cpio --null -o --format=newc 2>/dev/null | gzip -9 ) \
  > "$WORK/early-initramfs.cpio.gz"

echo "[2/4] run early-poweroff negative through production script"
t0=$(date +%s)
set +e
LINUX_AXI11_TIMEOUT=20 AXI11_EXIT_GRACE=1 AXI11_SKIP_BUILD=1 \
  AXI11_ASSET_DIR="$ASSET_DIR" AXI11_INITRAMFS="$WORK/early-initramfs.cpio.gz" \
  LOGDIR="$WORK/early-logs" \
  "$HERE/run_linux_axi11_test.sh" > "$WORK/early.log" 2>&1
NEG_RC=$?
set -e
ELAPSED=$(( $(date +%s) - t0 ))
cat "$WORK/early.log"
if [ "$NEG_RC" = 0 ]; then
  echo "LINUX_EARLY_EXIT_NEGATIVE: FAIL early-poweroff unexpectedly passed" >&2
  exit 1
fi
[ "$ELAPSED" -lt 25 ] || { echo "LINUX_EARLY_EXIT_NEGATIVE: FAIL not bounded elapsed=${ELAPSED}s" >&2; exit 1; }
META="$WORK/early-logs/supervisor-meta.json"
python3 - "$META" "$ELAPSED" <<'PYM'
import json, sys
m = json.load(open(sys.argv[1]))
assert m["status"] == "FAIL", m
assert m["reason"] == "sv_hang_after_qemu_exit", m
assert m["qemu_rc"] == 0 and m["qemu_rc_desc"] == "exit:0", m
assert m.get("sv_killed_after_qemu_exit") is True, m
assert m["sv_rc"] is not None and m["sv_rc"] < 0, m
print(f"LINUX_EARLY_META: PASS reason={m['reason']} qemu_rc={m['qemu_rc']} "
      f"sv_rc={m['sv_rc_desc']} elapsed={m['elapsed_s']}s")
PYM
grep -Fq '[AXI11_EARLY] poweroff_without_finish' "$WORK/early-logs/uart.log"
if grep -Fq 'VCORE_FINISH code=0' "$WORK/early-logs/sv.log"; then
  echo "LINUX_EARLY_EXIT_NEGATIVE: FAIL unexpected FINISH in early-poweroff log" >&2
  exit 1
fi
python3 - "$META" <<'PYP'
import json, os, sys, time
m = json.load(open(sys.argv[1]))
for label, pid in m.get("pids", {}).items():
    for _ in range(20):
        if not os.path.exists(f"/proc/{pid}"):
            break
        time.sleep(0.05)
    assert not os.path.exists(f"/proc/{pid}"), f"pids.{label}={pid} still exists"
print("LINUX_EARLY_CLEANUP: PASS no recorded child PID remains")
PYP

echo "[3/4] parallel normal instance + immediate rerun after failure"
common_env=(AXI11_SKIP_BUILD=1 AXI11_ASSET_DIR="$ASSET_DIR" LOGDIR="$WORK/normal-a-logs"
            LINUX_AXI11_TIMEOUT=60 AXI11_EXIT_GRACE=5)
env "${common_env[@]}" "$HERE/run_linux_axi11_test.sh" > "$WORK/normal-a.log" 2>&1 &
NPID=$!
# Start a second normal instance immediately after the failed early instance.
env AXI11_SKIP_BUILD=1 AXI11_ASSET_DIR="$ASSET_DIR" LOGDIR="$WORK/normal-b-logs" \
  LINUX_AXI11_TIMEOUT=60 AXI11_EXIT_GRACE=5 \
  "$HERE/run_linux_axi11_test.sh" > "$WORK/normal-b.log" 2>&1
wait "$NPID"
grep -q 'LINUX-AXI11-01: PASS' "$WORK/normal-a.log"
grep -q 'LINUX-AXI11-01: PASS' "$WORK/normal-b.log"
python3 - "$WORK/normal-a-logs/supervisor-meta.json" "$WORK/normal-b-logs/supervisor-meta.json" <<'PYN'
import json, sys
for p in sys.argv[1:]:
    m = json.load(open(p))
    assert m["status"] == "PASS" and m["reason"] == "both_exit_clean", m
    assert m["qemu_rc"] == 0 and m["sv_rc"] == 0, m
print("LINUX_EARLY_RERUN: PASS parallel normal + immediate rerun both both_exit_clean")
PYN
echo "LINUX_EARLY_EXIT_NEGATIVE: PASS (bounded failure, metadata/logs retained, clean PIDs, parallel+rerun normal PASS)"
