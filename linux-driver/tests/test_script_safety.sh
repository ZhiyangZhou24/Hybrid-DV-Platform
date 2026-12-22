#!/usr/bin/env bash
# R3-03 controlled negative tests for run_dma_fix_acceptance.sh path safety.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/run_dma_fix_acceptance.sh"
BASE="${1:-$(mktemp -d /tmp/dmafix-safety.XXXXXX)}"
mkdir -p "$BASE"
FAIL=0
say() { echo "$*"; }

# 1. Invalid TMPDIR: mktemp for WORK must fail before any EVID_BASE write.
EV1="$BASE/evid-should-not-exist"
set +e
TMPDIR=/nonexistent/for-dmafix R3_SAFETY_PROBE=1 EVID_BASE="$EV1" \
  timeout 15 "$SCRIPT" > "$BASE/invalid-tmp.log" 2>&1
rc1=$?
set -e
if [ "$rc1" != 0 ] && [ ! -e "$EV1" ]; then
  say "PASS  invalid TMPDIR rc=$rc1 evid_base_not_created"
else
  say "FAIL  invalid TMPDIR rc=$rc1 evid_created=$([ -e "$EV1" ] && echo yes || echo no)"
  FAIL=1
fi

# 2. Unavailable EVID_BASE: fail before build, no files under bad base.
EV2="/proc/dmafix-nonexistent/evid"
set +e
TMPDIR=/tmp EVID_BASE="$EV2" timeout 15 "$SCRIPT" > "$BASE/bad-evidbase.log" 2>&1
rc2=$?
set -e
if [ "$rc2" != 0 ] && [ ! -e "$(dirname "$EV2")" ]; then
  say "PASS  unavailable EVID_BASE rc=$rc2 no_write"
else
  say "FAIL  unavailable EVID_BASE rc=$rc2"
  FAIL=1
fi

# 3. Existing non-empty explicit EVID: refuse rc=2, contents unchanged.
EV3="$BASE/existing-evid"
mkdir -p "$EV3"
printf 'sentinel\n' > "$EV3/sentinel.txt"
H_BEFORE="$(sha256sum "$EV3/sentinel.txt" | awk '{print $1}')"
set +e
TMPDIR=/tmp EVID="$EV3" timeout 15 "$SCRIPT" > "$BASE/nonempty-evid.log" 2>&1
rc3=$?
set -e
H_AFTER="$(sha256sum "$EV3/sentinel.txt" | awk '{print $1}')"
if [ "$rc3" = 2 ] && [ "$H_BEFORE" = "$H_AFTER" ]; then
  say "PASS  nonempty EVID refusal rc=2 hash_unchanged"
else
  say "FAIL  nonempty EVID refusal rc=$rc3 hash_before=$H_BEFORE hash_after=$H_AFTER"
  FAIL=1
fi

if [ "$FAIL" = 0 ]; then
  say "R3-03 SCRIPT SAFETY: PASS"
else
  say "R3-03 SCRIPT SAFETY: FAIL"
fi
exit "$FAIL"
