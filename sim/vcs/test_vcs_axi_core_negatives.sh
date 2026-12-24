#!/usr/bin/env bash
# VCS-07 negative validation: real VCS compile/run must fail with nonzero exit
# and preserve build/run logs for missing marker, wrong seq, and forced exit.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
LOGDIR="${VCS_AXI_CORE_NEG_LOG:-${TMPDIR:-/tmp}/hdvp-vcs-axi-neg}"
mkdir -p "$LOGDIR"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-vcs-axi-neg-src-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
PEER="$REPO_ROOT/sim/vcs/axi_core_vcs_peer.c"
fails=0
passes=0

run_case() { # name peer_src expect_substring
  local name="$1" src="$2" expect="$3"
  local log="$LOGDIR/$name" rc
  rm -rf "$log"
  mkdir -p "$log"
  set +e
  VCS_AXI_CORE_LOG="$log" VCS_REQUIRE=1 VCS_AXI_CORE_PEER_SRC="$src" \
    "$REPO_ROOT/sim/vcs/verify_vcs_axi_core.sh" > "$log/negative-run.log" 2>&1
  rc=$?
  set -e
  local ok=1
  if [ "$rc" = 0 ]; then
    echo "FAIL $name: verify script unexpectedly returned 0" >&2
    ok=0
  fi
  if ! grep -Fq 'VCS_AXI_CORE: FAIL' "$log/negative-run.log"; then
    echo "FAIL $name: missing VCS_AXI_CORE: FAIL in log" >&2
    ok=0
  fi
  if [ -n "$expect" ] && ! grep -Fq "$expect" "$log/negative-run.log"; then
    echo "FAIL $name: log lacks expected failure context: $expect" >&2
    ok=0
  fi
  for f in vcs-axi-core.log vcs-build.log; do
    if [ ! -s "$log/$f" ]; then
      echo "FAIL $name: missing/empty preserved log $log/$f" >&2
      ok=0
    fi
  done
  if [ "$ok" = 1 ]; then
    echo "PASS $name (expected rc=$rc, logs=$log)"
    passes=$((passes + 1))
  else
    fails=$((fails + 1))
  fi
}

# 1. Missing required peer PASS marker (real VCS sim completes, peer exits 0).
sed 's/AXI_CORE_VCS_PEER: PASS/AXI_CORE_VCS_PEER: MISSING_MARKER/' \
  "$PEER" > "$TMP/peer_bad_marker.c"
run_case missing_peer_marker "$TMP/peer_bad_marker.c" "marker/uvm-summary check failed"

# 2. Wrong reverse seq expectation in peer (peer exits nonzero, no normal flow).
sed 's/if (!got || rt.seq != 1 ||/if (!got || rt.seq != 99 ||/' \
  "$PEER" > "$TMP/peer_wrong_seq.c"
run_case wrong_reverse_seq "$TMP/peer_wrong_seq.c" "VCS_AXI_CORE: FAIL"

# 3. Forced peer nonzero exit after printing the normal PASS marker.
python3 - "$PEER" "$TMP/peer_bad_exit.c" <<'PY'
import sys
s=open(sys.argv[1]).read()
assert s.rstrip().endswith('return 0;\n}') or 'return 0;' in s
idx=s.rfind('return 0;')
s=s[:idx]+'return 9;'+s[idx+len('return 0;'):]
open(sys.argv[2],'w').write(s)
PY
run_case forced_peer_exit "$TMP/peer_bad_exit.c" "peer_rc=9"

if [ "$fails" = 0 ]; then
  echo "VCS_AXI_CORE_NEGATIVES: PASS ($passes/3 rejected, logs=$LOGDIR)"
  exit 0
fi
echo "VCS_AXI_CORE_NEGATIVES: FAIL passed=$passes failed=$fails logs=$LOGDIR" >&2
exit 1
