#!/usr/bin/env bash
# HDVP-AXI Sprint 1 R2 S1-R1-01 negative tests: strict START/finish/reverse
# response validation for real-QEMU and mock-peer nested reverse flows.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
# shellcheck source=../../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"

if [ $# -gt 0 ]; then
  OUT="$1"; mkdir -p "$OUT"; CLEAN=0
else
  OUT="$(mktemp -d /tmp/hdvp-axi-s1-neg-XXXXXX)"; CLEAN=1
fi
cleanup() { [ "$CLEAN" = 1 ] && rm -rf "$OUT" || true; }
trap cleanup EXIT
SRC="$OUT/src"; mkdir -p "$SRC"
BASE="$REPO_ROOT/sim/guest/reverse_async.c"
# Default to the in-repo fixture; only explicit WRONG_START_DIFF overrides it.
WRONG_DIFF="${WRONG_START_DIFF:-$REPO_ROOT/sim/tests/fixtures/wrong-start-r1.diff}"
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS  $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $*" >&2; }

make_variant() { # name python replacement kind
  local name="$1" kind="$2" dest="$SRC/$name.c"
  python3 - "$BASE" "$dest" "$kind" <<'PY'
import sys
from pathlib import Path
base, out, kind = sys.argv[1:4]
s = Path(base).read_text()
start = "    *(volatile u32 *)(PROXY_BASE + 0x90) = 0x1u;\n"
assert start in s, "base guest START line not found"
if kind == "wrong_data":
    s = s.replace(start, "    *(volatile u32 *)(PROXY_BASE + 0x90) = 0x0u;\n", 1)
elif kind == "wrong_direction":
    s = s.replace(start, "    (void)*(volatile u32 *)(PROXY_BASE + 0x90);\n", 1)
elif kind == "wrong_width":
    s = s.replace(start, "    *(volatile u64 *)(PROXY_BASE + 0x90) = 0x1UL;\n", 1)
elif kind == "early_finish":
    fin = "    *(volatile u32 *)(PROXY_BASE + 0x0f004) = 0u;\n"
    s = s.replace(fin, "", 1)
    s = s.replace(start, fin + start, 1)
elif kind == "duplicate_start":
    s = s.replace(start, start + start, 1)
else:
    raise SystemExit("unknown variant " + kind)
Path(out).write_text(s)
PY
  echo "$dest"
}

expect_reject() { # name pattern -- cmd...
  local name="$1" pattern="$2"; shift 2; [ "$1" = -- ] && shift
  local log="$OUT/$name.log" rc
  set +e
  "$@" > "$log" 2>&1
  rc=$?
  set -e
  if [ "$rc" != 0 ] && grep -q "$pattern" "$log"; then
    ok "$name rejected rc=$rc pattern='$pattern'"
  else
    bad "$name did not reject as expected rc=$rc pattern='$pattern' (log $log)"
    tail -20 "$log" >&2
  fi
}

# 1) Codex wrong-start.diff applied to a temp copy must be rejected.
mkdir -p "$SRC/wrong-start-diff/sim/guest"
cp "$BASE" "$SRC/wrong-start-diff/sim/guest/reverse_async.c"
if [ -r "$WRONG_DIFF" ]; then
  ( cd "$SRC/wrong-start-diff" && patch -p0 --batch < "$WRONG_DIFF" >/dev/null )
  expect_reject wrong_start_diff 'REVERSE_ASYNC_REJECT START_ADDR' -- \
    "$REPO_ROOT/sim/run_reverse_async_qemu.sh" --guest-src "$SRC/wrong-start-diff/sim/guest/reverse_async.c"
else
  bad "missing wrong-start.diff: $WRONG_DIFF"
fi

# 2-6) Independent guest variants: wrong data/direction/width, early finish, duplicate START.
for pair in "wrong_data:START_DATA" "wrong_direction:START_DIR" "wrong_width:START_SIZE" \
            "early_finish:FINISH_EARLY" "duplicate_start:START_DUPLICATE"; do
  name="${pair%%:*}"; reason="${pair#*:}"
  src="$(make_variant "$name" "$name")"
  expect_reject "$name" "REVERSE_ASYNC_REJECT $reason" -- \
    "$REPO_ROOT/sim/run_reverse_async_qemu.sh" --guest-src "$src"
done

# 7-10) Strict reverse-response / ordering / WSTRB negative checks via mock peer.
expect_reject bad_reverse_data 'REVERSE_ASYNC_REJECT REVERSE_DATA' -- \
  env REVERSE_ASYNC_PEER_ARGS=--bad-rdata "$REPO_ROOT/sim/run_reverse_async_verilator.sh"
expect_reject bad_reverse_resp 'REVERSE_ASYNC_REJECT REVERSE_RESP' -- \
  env REVERSE_ASYNC_PEER_ARGS=--bad-resp "$REPO_ROOT/sim/run_reverse_async_verilator.sh"
expect_reject wrong_reverse_seq 'REVERSE_ASYNC_REJECT POLL' -- \
  env REVERSE_ASYNC_PEER_ARGS=--wrong-seq "$REPO_ROOT/sim/run_reverse_async_verilator.sh"
expect_reject bad_forward_wstrb 'REVERSE_ASYNC_REJECT START_WSTRB' -- \
  env REVERSE_ASYNC_PEER_ARGS=--bad-wstrb "$REPO_ROOT/sim/run_reverse_async_verilator.sh"

echo "REVERSE_ASYNC_NEGATIVES PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
