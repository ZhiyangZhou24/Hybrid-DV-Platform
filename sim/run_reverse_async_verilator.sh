#!/usr/bin/env bash
# Verilator non-UVM AXI-06 test: SV clock/IRQ progress while an async reverse
# read is pending behind a held forward CPU write (mock QEMU peer).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-rev-async-XXXXXX")"
SV_PID=""; PEER_PID=""
cleanup() {
  [ -n "$SV_PID" ] && kill "$SV_PID" 2>/dev/null || true
  [ -n "$PEER_PID" ] && kill "$PEER_PID" 2>/dev/null || true
  [ -n "$SV_PID" ] && wait "$SV_PID" 2>/dev/null || true
  [ -n "$PEER_PID" ] && wait "$PEER_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal -Wno-BLKANDNBLK --timescale 1ns/1ps \
  --top-module reverse_async_tb --Mdir "$WORK/obj" \
  -I"$HERE/sv" -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge -O2" \
  "$HERE/sv/reverse_async_tb.sv" "$HERE/bridge/dpi_bridge.c" -o "$WORK/reverse_async_tb" \
  > "$WORK/verilator_build.log" 2>&1 || { tail -40 "$WORK/verilator_build.log" >&2; exit 1; }
python3 "$HERE/check_dpi_protos.py" "$WORK/obj/Vreverse_async_tb__Dpi.h" > "$WORK/dpi_proto.log"
"${CC:-cc}" -std=gnu11 -O2 -Wall -Wextra -I"$REPO_ROOT/shared" \
  "$HERE/tests/reverse_async_peer.c" -o "$WORK/reverse_async_peer"
SHM="$WORK/bridge"
stdbuf -oL "$WORK/reverse_async_tb" "+DPI_SHM=$SHM" "+REVERSE_ASYNC_MOCK" > "$WORK/sv.log" 2>&1 &
SV_PID=$!
for i in $(seq 1 200); do
  if grep -q 'REVERSE_ASYNC_READY' "$WORK/sv.log" 2>/dev/null; then break; fi
  kill -0 "$SV_PID" 2>/dev/null || { cat "$WORK/sv.log" >&2; exit 1; }
  sleep 0.05
done
grep -q 'REVERSE_ASYNC_READY' "$WORK/sv.log" || { cat "$WORK/sv.log" >&2; exit 1; }
peer_args=()
if [ -n "${REVERSE_ASYNC_PEER_ARGS:-}" ]; then
  read -r -a peer_args <<< "$REVERSE_ASYNC_PEER_ARGS"
fi
"$WORK/reverse_async_peer" "$SHM" "${peer_args[@]}" > "$WORK/peer.log" 2>&1 &
PEER_PID=$!
set +e
wait "$PEER_PID"; prc=$?
set -e
PEER_PID=""
set +e
timeout 10 bash -c 'while kill -0 "$1" 2>/dev/null; do sleep 0.05; done' _ "$SV_PID"
wait "$SV_PID"; svrc=$?
set -e
SV_PID=""
cat "$WORK/sv.log"
cat "$WORK/peer.log"
if [ "$prc" != 0 ] || [ "$svrc" != 0 ] ||
   ! grep -q 'REVERSE_ASYNC_NESTED PASS' "$WORK/sv.log" ||
   ! grep -q 'REVERSE_ASYNC_PEER PASS irq_seen=1 forward_b_after_reverse=1' "$WORK/peer.log"; then
  echo "REVERSE ASYNC VERILATOR: FAIL (sv_rc=$svrc peer_rc=$prc)" >&2
  exit 1
fi
echo "REVERSE ASYNC VERILATOR: PASS ($(grep 'REVERSE_ASYNC_NESTED PASS' "$WORK/sv.log"))"
