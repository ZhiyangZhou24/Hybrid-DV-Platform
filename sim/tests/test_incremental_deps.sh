#!/usr/bin/env bash
# S1-R2-02 incremental build test: every sim/Makefile target that compiles
# sim/bridge/dpi_bridge.c must depend on shared/hdvsoc_address_map.h.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-inc-deps-XXXXXX")"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

# Minimal clean copy of the C build inputs (no prebuilt binaries/caches).
mkdir -p "$TMP/sim/bridge" "$TMP/sim/tests" "$TMP/shared" "$TMP/proto/opentitan_dma"
cp -p "$REPO_ROOT/sim/Makefile" "$TMP/sim/Makefile"
cp -p "$REPO_ROOT/sim/bridge/dpi_bridge.c" "$REPO_ROOT/sim/bridge/dpi_bridge.h" \
      "$REPO_ROOT/sim/bridge/test_bridge.c" "$TMP/sim/bridge/"
cp -p "$REPO_ROOT/sim/tests/test_reverse_transport.c" \
      "$REPO_ROOT/sim/tests/test_reverse_async.c" \
      "$REPO_ROOT/sim/tests/qemu_bin.h" \
      "$REPO_ROOT/sim/tests/test_bridge_lifecycle.c" \
      "$REPO_ROOT/sim/tests/test_abi_negative.c" \
      "$REPO_ROOT/sim/tests/test_abi_order.c" \
      "$REPO_ROOT/sim/tests/test_axi_proxy_mt.c" \
      "$REPO_ROOT/sim/tests/smp_responder.c" "$TMP/sim/tests/"
cp -p "$REPO_ROOT"/shared/* "$TMP/shared/"
cp -p "$REPO_ROOT/proto/opentitan_dma/rtl_files.txt" "$TMP/proto/opentitan_dma/"
# Read-only links/copies for VCS target prerequisite discovery (dry-run only).
ln -s "$REPO_ROOT/sim/sv" "$TMP/sim/sv"
ln -s "$REPO_ROOT/sim/perf" "$TMP/sim/perf"
ln -s "$REPO_ROOT/third_party" "$TMP/third_party"
cp -p "$REPO_ROOT/sim/tests/signal_tb.sv" "$TMP/sim/tests/signal_tb.sv"

C_TARGETS="tests/test_reverse_transport tests/test_reverse_async \
  tests/test_bridge_lifecycle tests/test_abi_negative tests/test_abi_order \
  tests/test_axi_proxy_mt bridge/test_bridge tests/smp_responder"
ALL_TARGETS="$C_TARGETS simv simv_ddr simv_dma perf_bridge_simv signal_simv"

# 1) Clean build succeeds and produces all local C binaries.
( cd "$TMP/sim" && make $C_TARGETS ) > "$TMP/build-initial.log" 2>&1
declare -A old_mtime
for t in $C_TARGETS; do
  test -x "$TMP/sim/$t" || { echo "INCREMENTAL_DEPS: FAIL missing binary $t"; exit 1; }
  old_mtime[$t]=$(stat -c %Y "$TMP/sim/$t")
done
sleep 1

# 2) Simulate an address-policy update to the generated header; no -B/-W.
printf '\n/* incremental policy update test */\n' >> "$TMP/shared/hdvsoc_address_map.h"
( cd "$TMP/sim" && make $C_TARGETS ) > "$TMP/build-updated.log" 2>&1
for t in $C_TARGETS; do
  new=$(stat -c %Y "$TMP/sim/$t")
  if [ "$new" -le "${old_mtime[$t]}" ]; then
    echo "INCREMENTAL_DEPS: FAIL $t did not rebuild after hdvsoc_address_map.h update"
    exit 1
  fi
done
for marker in tests/test_reverse_transport.c tests/test_reverse_async.c \
              tests/test_bridge_lifecycle.c tests/test_abi_negative.c \
              tests/test_abi_order.c tests/test_axi_proxy_mt.c \
              bridge/test_bridge.c tests/smp_responder.c; do
  grep -q "$marker" "$TMP/build-updated.log" || {
    echo "INCREMENTAL_DEPS: FAIL rebuild log missing $marker"; exit 1; }
done

# 3) No source/header change => no rebuild (incremental correctness).
declare -A post_mtime
for t in $C_TARGETS; do post_mtime[$t]=$(stat -c %Y "$TMP/sim/$t"); done
( cd "$TMP/sim" && make $C_TARGETS ) > "$TMP/build-noop.log" 2>&1
for t in $C_TARGETS; do
  now=$(stat -c %Y "$TMP/sim/$t")
  if [ "$now" -ne "${post_mtime[$t]}" ]; then
    echo "INCREMENTAL_DEPS: FAIL $t rebuilt without changes"
    exit 1
  fi
done
grep -E '(^|[[:space:]])cc .* -o (tests/|bridge/)' "$TMP/build-noop.log" > "$TMP/noop-cc.log" || true
if [ -s "$TMP/noop-cc.log" ]; then
  echo "INCREMENTAL_DEPS: FAIL no-op make unexpectedly compiled C targets"
  cat "$TMP/build-noop.log" >&2
  exit 1
fi

# 4) VCS-only targets (VCS unavailable on this host): dry-run with -W must
#    also show recompilation recipes, proving their dependency registration.
( cd "$TMP/sim" && make -n -W ../shared/hdvsoc_address_map.h $ALL_TARGETS ) \
  > "$TMP/dryrun-all.log" 2>&1
for marker in 'sv/tb_top.sv' 'sv/ddr_tb.sv' 'sv/tb_dma_top.sv' \
              'tb_perf_bridge.sv' 'tests/signal_tb.sv' \
              'tests/test_reverse_async.c' 'tests/test_reverse_transport.c' \
              'tests/test_bridge_lifecycle.c' 'tests/test_abi_negative.c' \
              'tests/test_abi_order.c' 'tests/test_axi_proxy_mt.c' \
              'bridge/test_bridge.c' 'tests/smp_responder.c'; do
  grep -q "$marker" "$TMP/dryrun-all.log" || {
    echo "INCREMENTAL_DEPS: FAIL dry-run missing rebuild recipe for $marker"; exit 1; }
done
vcs_count=$(grep -c '^vcs -full64' "$TMP/dryrun-all.log" || true)
if [ "$vcs_count" -lt 5 ]; then
  echo "INCREMENTAL_DEPS: FAIL expected >=5 VCS rebuild recipes, got $vcs_count"
  cat "$TMP/dryrun-all.log" >&2
  exit 1
fi
echo "INCREMENTAL_DEPS: PASS (8 C targets rebuilt on header change; no-op unchanged; 5 VCS dry-run dependencies present)"
