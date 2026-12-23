#!/usr/bin/env bash
# Isolated tests for HDVP env.sh provenance/switching, old-workspace rejection,
# and PI switch/rollback ownership safety.  All writes happen in temp dirs;
# the real PI directory/workspace is never touched.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
REAL_ENV="$REPO_ROOT/env.sh"
REAL_SWITCH="$REPO_ROOT/scripts/pi-switch.sh"
REAL_ROLLBACK="$REPO_ROOT/scripts/pi-rollback.sh"

PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS  $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $*" >&2; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-isolation-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# 1) env.sh in a clean shell from arbitrary cwd, idempotent, dynamic roots.
out="$(
  cd /tmp
  env -i HOME="$TMP/home" PATH="/usr/bin:/bin" bash -c '
    set -euo pipefail
    source "$1/env.sh"
    printf "repo=%s ws=%s\n" "$HDVP_REPO_ROOT" "$HDVP_WORKSPACE_ROOT"
    p1="$PATH"; l1="${LD_LIBRARY_PATH:-}"
    source "$1/env.sh"
    p2="$PATH"; l2="${LD_LIBRARY_PATH:-}"
    [ "$p1" = "$p2" ] && [ "$l1" = "$l2" ] && echo idempotent
    [ "$HDVP_ENV_PROVENANCE_VERSION" = 2 ] && echo provenance2
    [ -z "${DMA_SIMV:-}" ] && [ -z "${DMA_VERILATOR_SIMV:-}" ] && echo no-dma-simv
    [ -z "${UVM_ROOT:-}" ] && [ -z "${HANDOFF_ROOT:-}" ] && echo no-legacy-vars
  ' _ "$REPO_ROOT"
)"
check "clean-shell arbitrary-cwd env" grep -q "repo=$REPO_ROOT ws=$(cd "$REPO_ROOT/.." && pwd -P)" <<<"$out"
check "re-source PATH/LD idempotent" grep -q '^idempotent$' <<<"$out"
check "provenance version 2" grep -q '^provenance2$' <<<"$out"
check "env does not export DMA_SIMV/DMA_VERILATOR_SIMV" grep -q '^no-dma-simv$' <<<"$out"
check "env does not export legacy identity vars" grep -q '^no-legacy-vars$' <<<"$out"
check "env does not modify ~/.bashrc" bash -c '! grep -q "hybrid_dv_platform/env.sh" "$HOME/.bashrc" 2>/dev/null'

# 2) Explicit environment overrides are preserved.
out="$(
  env -i HOME="$TMP/home" PATH="/usr/bin:/bin" \
    HDVP_WORKSPACE_ROOT="$TMP/custom-ws" LINUX_SRC="$TMP/custom-linux" \
    VERILATOR="$TMP/custom-verilator" UVM_SRC="$TMP/custom-uvm" \
    bash -c '
      set -euo pipefail
      source "$1/env.sh"
      printf "ws=%s linux=%s verilator=%s uvm=%s\n" \
        "$HDVP_WORKSPACE_ROOT" "$LINUX_SRC" "$VERILATOR" "$UVM_SRC"
    ' _ "$REPO_ROOT"
)"
check "explicit workspace/tool overrides preserved" grep -q "ws=$TMP/custom-ws linux=$TMP/custom-linux verilator=$TMP/custom-verilator uvm=$TMP/custom-uvm" <<<"$out"

# 3) Legacy UVM env variables are rejected (every provenance/identity marker).
for var in UVM_ENV_ROOT UVM_ROOT HANDOFF_ROOT UVM_ENV_PROVENANCE_VERSION; do
  if env -i HOME="$TMP/home" PATH="/usr/bin:/bin" "$var=/legacy/uvm-test" \
      bash -c 'source "$1/env.sh"' _ "$REPO_ROOT" >"$TMP/reject-$var.log" 2>&1; then
    bad "legacy env $var accepted"
  else
    if grep -q 'refusing to mix' "$TMP/reject-$var.log" && grep -q 'HINT:' "$TMP/reject-$var.log"; then
      ok "legacy env $var rejected with HINT"
    else
      bad "legacy env $var rejected without clear hint"
    fi
  fi
done

# 4) Incomplete HDVP provenance rejected before any switches.
for drop in HDVP_ENV_ROOT HDVP_ENV_PROVENANCE_VERSION HDVP_ENV_AUTO_DEFAULTS HDVP_ENV_AUTO_PATH HDVP_ENV_AUTO_LD; do
  if env -i HOME="$TMP/home" PATH="/usr/bin:/bin" \
      HDVP_ENV_ROOT="$REPO_ROOT" HDVP_ENV_PROVENANCE_VERSION=2 \
      HDVP_ENV_AUTO_DEFAULTS= HDVP_ENV_AUTO_PATH= HDVP_ENV_AUTO_LD= \
      bash -c '
        set -euo pipefail
        source "$1/env.sh"
        # break provenance in a controlled way: unset selected via caller
      ' _ "$REPO_ROOT" >/dev/null 2>&1; then
    : # complete baseline works; tested individually below
  fi
done
# Build a valid previous env then drop each marker in a subshell and re-source.
for drop in HDVP_ENV_ROOT HDVP_ENV_PROVENANCE_VERSION HDVP_ENV_AUTO_DEFAULTS HDVP_ENV_AUTO_PATH HDVP_ENV_AUTO_LD; do
  if env -i HOME="$TMP/home" PATH="/usr/bin:/bin" bash -c '
      set -euo pipefail
      source "$1/env.sh"
      case "$2" in
        HDVP_ENV_ROOT) unset HDVP_ENV_ROOT ;;
        HDVP_ENV_PROVENANCE_VERSION) unset HDVP_ENV_PROVENANCE_VERSION ;;
        HDVP_ENV_AUTO_DEFAULTS) unset HDVP_ENV_AUTO_DEFAULTS ;;
        HDVP_ENV_AUTO_PATH) unset HDVP_ENV_AUTO_PATH ;;
        HDVP_ENV_AUTO_LD) unset HDVP_ENV_AUTO_LD ;;
      esac
      source "$1/env.sh" >/dev/null
    ' _ "$REPO_ROOT" "$drop" >"$TMP/partial-$drop.log" 2>&1; then
    bad "incomplete provenance ($drop missing) accepted"
  else
    if grep -q 'incomplete provenance' "$TMP/partial-$drop.log" && grep -q 'HINT:' "$TMP/partial-$drop.log"; then
      ok "incomplete provenance ($drop missing) rejected with HINT"
    else
      bad "incomplete provenance ($drop missing) rejection unclear"
    fi
  fi
done

# 5) Fresh shell conflicting identity variables rejected; explicit tool paths allowed.
if env -i HOME="$TMP/home" PATH="/usr/bin:/bin" COSIM_ROOT="/tmp/some-other-root" \
    bash -c 'source "$1/env.sh"' _ "$REPO_ROOT" >"$TMP/conflict.log" 2>&1; then
  bad "fresh conflicting COSIM_ROOT accepted"
else
  check "fresh conflicting COSIM_ROOT rejected with HINT" grep -q 'HINT:' "$TMP/conflict.log"
fi

# 6) Cross-root HDVP workspace switch preserves explicit overrides and
#    revokes only unchanged auto defaults.
mkdir -p "$TMP/wsA/repoA" "$TMP/wsB/repoB" "$TMP/wsB/deps/linux" "$TMP/wsB/build"
cp "$REAL_ENV" "$TMP/wsA/repoA/env.sh"
cp "$REAL_ENV" "$TMP/wsB/repoB/env.sh"
out="$(
  env -i HOME="$TMP/home" PATH="/usr/bin:/bin" LINUX_SRC="$TMP/explicit-linux" \
    bash -c '
      set -euo pipefail
      source "$1/wsA/repoA/env.sh"
      old_ws="$HDVP_WORKSPACE_ROOT"; old_build="$BUILD_ROOT"
      source "$1/wsB/repoB/env.sh"
      printf "old_ws=%s new_ws=%s old_build=%s new_build=%s linux=%s envroot=%s\n" \
        "$old_ws" "$HDVP_WORKSPACE_ROOT" "$old_build" "$BUILD_ROOT" "$LINUX_SRC" "$HDVP_ENV_ROOT"
      source "$1/wsB/repoB/env.sh"
      echo "switched-$HDVP_WORKSPACE_ROOT"
    ' _ "$TMP"
)"
check "cross-root switch selects B workspace" grep -q "new_ws=$TMP/wsB" <<<"$out"
check "cross-root switch revokes old B build default and uses B build" grep -q "old_build=$TMP/wsA/build new_build=$TMP/wsB/build" <<<"$out"
check "cross-root switch keeps explicit LINUX_SRC" grep -q "linux=$TMP/explicit-linux" <<<"$out"
check "cross-root switch records B env root" grep -q "envroot=$TMP/wsB/repoB" <<<"$out"
check "cross-root re-source idempotent" grep -q "switched-$TMP/wsB" <<<"$out"

# 7) Entry scripts reject inherited legacy env instead of mixing.
if env -i HOME="$TMP/home" PATH="/usr/bin:/bin" UVM_ENV_ROOT=/legacy/uvm-test \
    bash "$REPO_ROOT/sim/run_dma_verilator.sh" >"$TMP/script-old.log" 2>&1; then
  bad "runtime script accepted legacy env"
else
  check "runtime script rejects legacy env with HINT" grep -q 'HINT:' "$TMP/script-old.log"
fi

# 8) PI switch/rollback in an isolated fake PI directory.
PI="$TMP/pi"; ARCH="$TMP/archive"
OLDW="$TMP/old/ws"; OLDB="$TMP/old/build"; OLDP="$TMP/old/pi"
NEWW="$TMP/new/ws"; NEWB="$TMP/new/build"; NEWP="$TMP/new/repo"
for d in "$PI" "$OLDW" "$OLDB" "$OLDP" "$NEWW" "$NEWB" "$NEWP"; do mkdir -p "$d"; done
echo old > "$OLDW/old.txt"; echo old > "$OLDB/old.txt"; echo old > "$OLDP/old.txt"
echo new > "$NEWW/new.txt"; echo new > "$NEWB/new.txt"; echo new > "$NEWP/new.txt"
ln -s "$OLDW" "$PI/workspace"; ln -s "$OLDB" "$PI/build"; ln -s "$OLDP" "$PI/pi"
echo userdata > "$PI/user-note.txt"
pre_ws="$(readlink "$PI/workspace")"; pre_b="$(readlink "$PI/build")"; pre_p="$(readlink "$PI/pi")"

"$REAL_SWITCH" --pi-dir "$PI" --archive-root "$ARCH" \
  --new-workspace-target "$NEWW" --new-build-target "$NEWB" --new-pi-target "$NEWP" \
  --legacy-workspace-target "$OLDW" --legacy-build-target "$OLDB" --legacy-pi-target "$OLDP" \
  --dry-run > "$TMP/pi-switch-dry.log" 2>&1
check "PI switch dry-run makes no changes" test "$(readlink "$PI/workspace")" = "$pre_ws"
check "PI switch dry-run did not create archive dir" test ! -e "$ARCH"

"$REAL_SWITCH" --pi-dir "$PI" --archive-root "$ARCH" \
  --new-workspace-target "$NEWW" --new-build-target "$NEWB" --new-pi-target "$NEWP" \
  --legacy-workspace-target "$OLDW" --legacy-build-target "$OLDB" --legacy-pi-target "$OLDP" \
  > "$TMP/pi-switch.log" 2>&1
check "PI core workspace -> new target" test "$(readlink "$PI/workspace")" = "$NEWW"
check "PI core build -> new target" test "$(readlink "$PI/build")" = "$NEWB"
check "PI core pi -> new target" test "$(readlink "$PI/pi")" = "$NEWP"
check "PI legacy workspace -> old target" test "$(readlink "$PI/legacy-workspace")" = "$pre_ws"
check "PI legacy build -> old target" test "$(readlink "$PI/legacy-build")" = "$pre_b"
check "PI legacy pi -> old target" test "$(readlink "$PI/legacy-pi")" = "$pre_p"
check "PI old access preserved" test -f "$PI/legacy-workspace/old.txt"
check "PI new access works" test -f "$PI/workspace/new.txt"
check "PI PROJECT.md installed and names new repo" grep -q "Active repository: \`$NEWP\`" "$PI/PROJECT.md"
check "PI pi-context.env installed" grep -q "HDVP_REPO_ROOT=\"$HDVP_REPO_ROOT\"" "$PI/pi-context.env"
check "PI user file preserved" test "$(cat "$PI/user-note.txt")" = userdata
manifest="$(find "$ARCH" -maxdepth 1 -type d -name 'pi-switch-*' | LC_ALL=C sort | tail -1)"
check "PI switch manifest generated" test -f "$manifest/pre-switch-links.tsv"
check "PI switch post manifest generated" test -f "$manifest/post-switch-links.tsv"
pre_manifest_hash="$(sha256sum "$manifest/pre-switch-links.tsv" | awk '{print $1}')"

"$REAL_ROLLBACK" --manifest "$manifest" --pi-dir "$PI" --dry-run > "$TMP/pi-rollback-dry.log" 2>&1
check "PI rollback dry-run leaves new links" test "$(readlink "$PI/workspace")" = "$NEWW"
check "PI rollback dry-run does not write rollback record" test ! -e "$manifest/rollback-record.txt"
check "PI rollback dry-run leaves pre manifest unchanged" test "$(sha256sum "$manifest/pre-switch-links.tsv" | awk '{print $1}')" = "$pre_manifest_hash"

"$REAL_ROLLBACK" --manifest "$manifest" --pi-dir "$PI" > "$TMP/pi-rollback.log" 2>&1
check "PI rollback restores workspace link" test "$(readlink "$PI/workspace")" = "$pre_ws"
check "PI rollback restores build link" test "$(readlink "$PI/build")" = "$pre_b"
check "PI rollback restores pi link" test "$(readlink "$PI/pi")" = "$pre_p"
check "PI rollback removes legacy links" bash -c '[ ! -e "$1/legacy-workspace" ] && [ ! -L "$1/legacy-workspace" ] && [ ! -e "$1/legacy-build" ] && [ ! -L "$1/legacy-build" ] && [ ! -e "$1/legacy-pi" ] && [ ! -L "$1/legacy-pi" ]' _ "$PI"
check "PI rollback removes generated docs" bash -c '[ ! -e "$1/PROJECT.md" ] && [ ! -e "$1/pi-context.env" ]' _ "$PI"
check "PI rollback preserves user file" test "$(cat "$PI/user-note.txt")" = userdata
check "PI old access still works after rollback" test -f "$PI/workspace/old.txt"
check "PI rollback record written" test -f "$manifest/rollback-record.txt"

# 9) Unknown file at workspace path: switch refuses without modifying anything.
PI2="$TMP/pi2"; mkdir -p "$PI2"; echo unknown > "$PI2/workspace"
if "$REAL_SWITCH" --pi-dir "$PI2" --archive-root "$TMP/archive2" \
    --new-workspace-target "$NEWW" --new-build-target "$NEWB" --new-pi-target "$NEWP" \
    --legacy-workspace-target "$OLDW" --legacy-build-target "$OLDB" --legacy-pi-target "$OLDP" \
    > "$TMP/pi-unknown.log" 2>&1; then
  bad "PI switch overwrote regular file"
else
  check "PI switch refuses unknown regular file untouched" bash -c '[ "$(cat "$1/workspace")" = unknown ] && [ ! -e "$TMP/archive2" ]' _ "$PI2"
fi

# 10) User-modified link after switch is not overwritten/deleted on rollback.
PI3="$TMP/pi3"; mkdir -p "$PI3"
ln -s "$OLDW" "$PI3/workspace"; ln -s "$OLDB" "$PI3/build"; ln -s "$OLDP" "$PI3/pi"
"$REAL_SWITCH" --pi-dir "$PI3" --archive-root "$TMP/archive3" \
  --new-workspace-target "$NEWW" --new-build-target "$NEWB" --new-pi-target "$NEWP" \
  --legacy-workspace-target "$OLDW" --legacy-build-target "$OLDB" --legacy-pi-target "$OLDP" \
  > "$TMP/pi-switch3.log" 2>&1
m3="$(find "$TMP/archive3" -maxdepth 1 -type d -name 'pi-switch-*' | LC_ALL=C sort | tail -1)"
rm "$PI3/workspace"; ln -s "$OLDW" "$PI3/workspace"  # user changes link after switch
if "$REAL_ROLLBACK" --manifest "$m3" --pi-dir "$PI3" > "$TMP/pi-rollback3.log" 2>&1; then
  bad "PI rollback succeeded despite user-modified link"
else
  check "PI rollback refuses/skips user-modified link (exit nonzero)" grep -q 'SKIP (user-modified/absent' "$TMP/pi-rollback3.log"
  check "PI rollback leaves user-modified link intact" test "$(readlink "$PI3/workspace")" = "$OLDW"
  check "PI rollback still restores untouched build/pi links" bash -c '[ "$(readlink "$1/build")" = "$2" ] && [ "$(readlink "$1/pi")" = "$3" ]' _ "$PI3" "$OLDB" "$OLDP"
fi

echo "HDVP_ISOLATION_SUMMARY PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
