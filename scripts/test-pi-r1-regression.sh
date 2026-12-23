#!/usr/bin/env bash
# Formal isolated regression for HDVP-R1-01/R1-02/R1-03:
# PI document ownership, relative-symlink resolution, normal switch,
# repeated operations and rollback recovery.  All writes are under a temp dir.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd -P)"
SW="$REPO/scripts/pi-switch.sh"
RB="$REPO/scripts/pi-rollback.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-pi-r1-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
PASS=0 FAIL=0
ok() { PASS=$((PASS+1)); echo "PASS  $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $*" >&2; }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }
manifest_count() { (find "$1" -maxdepth 1 -type d -name 'pi-switch-*' 2>/dev/null || true) | wc -l | tr -d ' '; }

make_tree() { # name
  local n="$1"; local t="$TMP/$n"
  mkdir -p "$t/pi" "$t/old/ws" "$t/old/build" "$t/old/pi" "$t/new/ws" "$t/new/build" "$t/new/pi"
  echo old-ws > "$t/old/ws/tag.txt"; echo old-build > "$t/old/build/tag.txt"; echo old-pi > "$t/old/pi/tag.txt"
  echo new-ws > "$t/new/ws/tag.txt"; echo new-build > "$t/new/build/tag.txt"; echo userdata > "$t/pi/user-note.txt"
}
switch_all() { # t cwd [extra args...]
  local t="$1" cwd="$2"; shift 2
  ( cd "$cwd" && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" \
      --legacy-workspace-target "$t/old/ws" --legacy-build-target "$t/old/build" --legacy-pi-target "$t/old/pi" \
      --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" "$@" )
}
rollback_cmd() { # t manifest cwd [extra]
  local t="$1" m="$2" cwd="$3"; shift 3
  ( cd "$cwd" && "$RB" --pi-dir "$t/pi" --manifest "$m" "$@" )
}

# --- A. Existing PI docs are refused in preflight/execution, never claimed by title ---
make_tree doc-project
t="$TMP/doc-project"
# existing core links plus custom PROJECT.md with the exact marker title
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
printf '# Hybrid-DV-Platform PI Project\n# custom content\n' > "$t/pi/PROJECT.md"
chmod 640 "$t/pi/PROJECT.md"
orig_hash="$(sha256sum "$t/pi/PROJECT.md" | awk '{print $1}')"; orig_mode="$(stat -c %a "$t/pi/PROJECT.md")"
set +e
switch_all "$t" "$t" --dry-run > "$TMP/doc-project-dry.log" 2>&1; rc=$?
set -e
check "A1 dry-run refuses existing PROJECT.md" test "$rc" != 0
check "A1 refusal mentions trusted ownership/title" grep -q 'without trusted manifest ownership' "$TMP/doc-project-dry.log"
check "A1 dry-run leaves PROJECT.md content/mode intact" bash -c '[ "$(sha256sum "$0"|awk "{print \$1}")" = "$1" ] && [ "$(stat -c %a "$0")" = "$2" ]' "$t/pi/PROJECT.md" "$orig_hash" "$orig_mode"
check "A1 dry-run creates no archive" test "$(manifest_count "$t/archive" 2>/dev/null || echo 0)" = 0
check "A1 dry-run keeps core links old" test "$(readlink "$t/pi/workspace")" = ../old/ws
set +e
switch_all "$t" / > "$TMP/doc-project-exec.log" 2>&1; rc=$?
set -e
check "A2 execution refuses existing PROJECT.md" test "$rc" != 0
check "A2 execution leaves PROJECT.md intact" test "$(sha256sum "$t/pi/PROJECT.md"|awk '{print $1}')" = "$orig_hash"
check "A2 execution creates no archive/legacy links" bash -c '[ ! -e "$0/archive" ] && [ ! -e "$1/legacy-workspace" ]' "$t" "$t/pi"

make_tree doc-context
t="$TMP/doc-context"
printf '# Hybrid-DV-Platform PI context\n# custom content\n' > "$t/pi/pi-context.env"
printf 'user notes\n' > "$t/pi/PROJECT.md"
orig_ctx="$(sha256sum "$t/pi/pi-context.env"|awk '{print $1}')"; orig_proj="$(sha256sum "$t/pi/PROJECT.md"|awk '{print $1}')"
set +e
switch_all "$t" "$t" > "$TMP/doc-context.log" 2>&1; rc=$?
set -e
check "A3 existing pi-context.env refused (even without core links)" test "$rc" != 0
check "A3 pi-context.env/PROJECT.md untouched" bash -c '[ "$(sha256sum "$0"|awk "{print \$1}")" = "$1" ] && [ "$(sha256sum "$2"|awk "{print \$1}")" = "$3" ]' "$t/pi/pi-context.env" "$orig_ctx" "$t/pi/PROJECT.md" "$orig_proj"
check "A3 no archive created" test ! -e "$t/archive"

make_tree doc-symlink
t="$TMP/doc-symlink"
printf '# Hybrid-DV-Platform PI Project\n# external genuine-looking file\n' > "$TMP/ext-doc"
ln -s "$TMP/ext-doc" "$t/pi/PROJECT.md"
ext_hash="$(sha256sum "$TMP/ext-doc"|awk '{print $1}')"
set +e
switch_all "$t" "$t" > "$TMP/doc-symlink.log" 2>&1; rc=$?
set -e
check "A4 existing PROJECT.md symlink refused" bash -c '[ "$1" != 0 ] && [ -L "$2" ] && [ "$(readlink "$2")" = "$3" ] && [ "$(sha256sum "$4"|awk "{print \$1}")" = "$5" ]' _ "$rc" "$t/pi/PROJECT.md" "$TMP/ext-doc" "$TMP/ext-doc" "$ext_hash"
check "A4 refusal mentions existing PI doc/symlink" grep -q 'existing PI doc' "$TMP/doc-symlink.log"

make_tree doc-symlink2
t="$TMP/doc-symlink2"
printf '# Hybrid-DV-Platform PI context\n# external genuine-looking file\n' > "$TMP/ext-ctx"
ln -s "$TMP/ext-ctx" "$t/pi/pi-context.env"
set +e
switch_all "$t" "$t" > "$TMP/doc-symlink2.log" 2>&1; rc=$?
set -e
check "A5 existing pi-context.env symlink refused and intact" bash -c '[ "$1" != 0 ] && [ -L "$2" ] && [ "$(readlink "$2")" = "$3" ]' _ "$rc" "$t/pi/pi-context.env" "$TMP/ext-ctx"

# --- B. Normal switch, repeat operations, rollback recovery/idempotence ---
make_tree normal
t="$TMP/normal"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
pre_ws="$(readlink "$t/pi/workspace")"; pre_b="$(readlink "$t/pi/build")"; pre_p="$(readlink "$t/pi/pi")"
switch_all "$t" "$t" --dry-run > "$TMP/normal-dry.log" 2>&1
check "B1 dry-run success no writes" bash -c '[ ! -e "$0/archive" ] && [ "$(readlink "$1/workspace")" = "$2" ] && [ ! -e "$1/PROJECT.md" ]' "$t" "$t/pi" "$pre_ws"
switch_all "$t" "$t" > "$TMP/normal-switch.log" 2>&1
m="$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | head -1)"
check "B2 switch core links point new" bash -c '[ "$(readlink "$0/workspace")" = "$1" ] && [ "$(readlink "$0/build")" = "$2" ] && [ "$(readlink "$0/pi")" = "$3" ]' "$t/pi" "$t/new/ws" "$t/new/build" "$t/new/pi"
check "B2 switch legacy links preserve raw old" bash -c '[ "$(readlink "$0/legacy-workspace")" = "$1" ] && [ "$(readlink "$0/legacy-build")" = "$2" ] && [ "$(readlink "$0/legacy-pi")" = "$3" ]' "$t/pi" "$pre_ws" "$pre_b" "$pre_p"
check "B2 generated docs exist with usage-convention caveat" bash -c 'grep -q "usage convention" "$0/PROJECT.md" && grep -q "filesystem-enforced" "$0/PROJECT.md" && grep -q "permissions" "$0/PROJECT.md" && [ -f "$0/pi-context.env" ]' "$t/pi"
check "B2 generated PROJECT no longer claims read-only archive" bash -c '! grep -q "read-only archive" "$0/PROJECT.md"' "$t/pi"
check "B2 manifest pre raw/physical recorded" bash -c 'grep -q "workspace	core	../old/ws	$1	1" "$0/pre-switch-links.tsv"' "$m" "$t/old/ws"
check "B2 user file preserved" test "$(cat "$t/pi/user-note.txt")" = userdata
doc_hash="$(sha256sum "$t/pi/PROJECT.md"|awk '{print $1}')"; ctx_hash="$(sha256sum "$t/pi/pi-context.env"|awk '{print $1}')"
set +e
switch_all "$t" "$t" > "$TMP/normal-repeat-switch.log" 2>&1; rc=$?
set -e
check "B3 second switch refused (already new)" test "$rc" != 0
check "B3 second switch changes no docs/archives" bash -c '[ "$(sha256sum "$1/PROJECT.md"|awk "{print \$1}")" = "$2" ] && [ "$(sha256sum "$1/pi-context.env"|awk "{print \$1}")" = "$3" ] && [ "$(find "$0/archive" -maxdepth 1 -type d -name "pi-switch-*" | wc -l)" = 1 ]' "$t" "$t/pi" "$doc_hash" "$ctx_hash"
rollback_cmd "$t" "$m" "$t" --dry-run > "$TMP/normal-rb-dry.log" 2>&1
check "B4 rollback dry-run conflicts=0 and no writes" bash -c 'grep -q "conflicts=0" "$0" && [ ! -e "$1/rollback-record.txt" ] && [ "$(readlink "$2/workspace")" = "$3" ]' "$TMP/normal-rb-dry.log" "$m" "$t/pi" "$t/new/ws"
rollback_cmd "$t" "$m" "$t" > "$TMP/normal-rb.log" 2>&1
check "B5 rollback restores raw links" bash -c '[ "$(readlink "$0/workspace")" = "$1" ] && [ "$(readlink "$0/build")" = "$2" ] && [ "$(readlink "$0/pi")" = "$3" ]' "$t/pi" "$pre_ws" "$pre_b" "$pre_p"
check "B5 rollback removes legacy links and generated docs" bash -c '[ ! -e "$0/legacy-workspace" ] && [ ! -L "$0/legacy-workspace" ] && [ ! -e "$0/legacy-build" ] && [ ! -e "$0/legacy-pi" ] && [ ! -e "$0/PROJECT.md" ] && [ ! -e "$0/pi-context.env" ]' "$t/pi"
check "B5 rollback preserves user file" test "$(cat "$t/pi/user-note.txt")" = userdata
check "B5 rollback record written" test -f "$m/rollback-record.txt"
rollback_cmd "$t" "$m" "$t" > "$TMP/normal-rb2.log" 2>&1
check "B6 repeated rollback idempotent rc=0/conflicts=0" bash -c 'grep -q "conflicts=0" "$0" && [ "$(readlink "$1/workspace")" = "$2" ] && [ ! -e "$1/PROJECT.md" ]' "$TMP/normal-rb2.log" "$t/pi" "$pre_ws"
switch_all "$t" "$t" > "$TMP/normal-switch2.log" 2>&1
check "B7 switch again after rollback succeeds" test "$(manifest_count "$t/archive")" = 2
m2="$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | LC_ALL=C sort | tail -1)"
rollback_cmd "$t" "$m2" "$t" > "$TMP/normal-rb3.log" 2>&1
check "B7 rollback second cycle restores old links" bash -c '[ "$(readlink "$0/workspace")" = "$1" ] && [ ! -e "$0/PROJECT.md" ]' "$t/pi" "$pre_ws"

# --- C. Relative symlink resolution against link directory (core + legacy) ---
make_tree rel-wrong
t="$TMP/rel-wrong"
mkdir -p "$t/pi/old"
ln -s old "$t/pi/workspace"
orig="$(readlink "$t/pi/workspace")"
set +e
( cd "$t" && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" \
    --legacy-workspace-target "$t/old" --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" --dry-run ) > "$TMP/rel-wrong-dry.log" 2>&1; rc=$?
set -e
check "C1 same-name different-dir relative link refused in dry-run" bash -c '[ "$1" != 0 ] && [ "$(readlink "$2")" = "$3" ] && [ ! -e "$0/archive" ]' "$t" "$rc" "$t/pi/workspace" "$orig"
check "C1 rejection resolves against link dir (pi/old not cwd/old)" grep -q "resolved: $t/pi/old" "$TMP/rel-wrong-dry.log"
set +e
( cd / && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" \
    --legacy-workspace-target "$t/old" --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" ) > "$TMP/rel-wrong-run.log" 2>&1; rc=$?
set -e
check "C2 wrong relative link refused from another cwd" bash -c '[ "$1" != 0 ] && [ "$(readlink "$2")" = "$3" ] && [ ! -e "$0/archive" ]' "$t" "$rc" "$t/pi/workspace" "$orig"

make_tree rel-good
t="$TMP/rel-good"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
pre_ws="$(readlink "$t/pi/workspace")"; pre_b="$(readlink "$t/pi/build")"; pre_p="$(readlink "$t/pi/pi")"
( cd /tmp && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" \
    --legacy-workspace-target "$t/old/ws" --legacy-build-target "$t/old/build" --legacy-pi-target "$t/old/pi" \
    --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" ) > "$TMP/rel-good.log" 2>&1
m="$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | head -1)"
check "C3 correct relative core links accepted from unrelated cwd" bash -c '[ "$(readlink "$0/workspace")" = "$1" ] && [ "$(readlink "$0/build")" = "$2" ] && [ "$(readlink "$0/pi")" = "$3" ]' "$t/pi" "$t/new/ws" "$t/new/build" "$t/new/pi"
check "C3 manifest stores raw relative and physical correct" bash -c 'grep -q "workspace	core	../old/ws	$0	1" "$1/pre-switch-links.tsv"' "$t/old/ws" "$m"
check "C3 relative legacy links preserve raw and resolve old" bash -c '[ "$(readlink "$0/legacy-workspace")" = "../old/ws" ] && [ -f "$0/legacy-workspace/tag.txt" ]' "$t/pi"
rollback_cmd "$t" "$m" /tmp > "$TMP/rel-good-rb.log" 2>&1
check "C4 rollback restores relative raw links exactly" bash -c '[ "$(readlink "$0/workspace")" = "$1" ] && [ "$(readlink "$0/build")" = "$2" ] && [ "$(readlink "$0/pi")" = "$3" ] && [ "$(readlink -f "$0/workspace")" = "$4" ]' "$t/pi" "$pre_ws" "$pre_b" "$pre_p" "$t/old/ws"
check "C4 rollback removed legacy/docs" bash -c '[ ! -e "$0/legacy-workspace" ] && [ ! -e "$0/PROJECT.md" ]' "$t/pi"

make_tree rel-broken
t="$TMP/rel-broken"
ln -s ../old/missing "$t/pi/workspace"
set +e
( cd "$t" && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" --legacy-workspace-target "$t/old/ws" --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" ) > "$TMP/rel-broken.log" 2>&1; rc=$?
set -e
check "C5 broken relative core symlink refused" bash -c '[ "$1" != 0 ] && [ -L "$2" ] && [ ! -e "$3/archive" ] && grep -q "broken/dangling PI link" "$4"' _ "$rc" "$t/pi/workspace" "$t" "$TMP/rel-broken.log"

make_tree rel-legacy-ok
t="$TMP/rel-legacy-ok"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/ws "$t/pi/legacy-workspace"
ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
legacy_raw="$(readlink "$t/pi/legacy-workspace")"
( cd / && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" --legacy-workspace-target "$t/old/ws" --legacy-build-target "$t/old/build" --legacy-pi-target "$t/old/pi" --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" ) > "$TMP/rel-legacy-ok.log" 2>&1
m="$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | head -1)"
check "C6 valid pre-existing relative legacy link accepted as external" bash -c '[ -L "$0/legacy-workspace" ] && [ "$(readlink "$0/legacy-workspace")" = "$1" ]' "$t/pi" "$legacy_raw"
rollback_cmd "$t" "$m" "$t" > "$TMP/rel-legacy-ok-rb.log" 2>&1
check "C6 rollback leaves external pre-existing legacy link intact" bash -c '[ -L "$0/legacy-workspace" ] && [ "$(readlink "$0/legacy-workspace")" = "$1" ]' "$t/pi" "$legacy_raw"

make_tree rel-legacy-wrong
t="$TMP/rel-legacy-wrong"
mkdir -p "$t/pi/ws"
ln -s ../old/ws "$t/pi/workspace"; ln -s ws "$t/pi/legacy-workspace"
set +e
( cd "$t/pi" && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" --legacy-workspace-target "$t/old/ws" --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" ) > "$TMP/rel-legacy-wrong.log" 2>&1; rc=$?
set -e
check "C7 wrong pre-existing relative legacy link refused (same resolver)" bash -c '[ "$1" != 0 ] && [ "$(readlink "$2/legacy-workspace")" = "ws" ] && [ ! -e "$0/archive" ]' "$t" "$rc" "$t/pi"

make_tree rel-legacy-broken
t="$TMP/rel-legacy-broken"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/missing "$t/pi/legacy-workspace"
set +e
( cd "$t" && "$SW" --pi-dir "$t/pi" --archive-root "$t/archive" --legacy-workspace-target "$t/old/ws" --new-workspace-target "$t/new/ws" --new-build-target "$t/new/build" --new-pi-target "$t/new/pi" ) > "$TMP/rel-legacy-broken.log" 2>&1; rc=$?
set -e
check "C8 broken pre-existing legacy link refused" bash -c '[ "$1" != 0 ] && [ -L "$2/legacy-workspace" ] && [ ! -e "$0/archive" ]' "$t" "$rc" "$t/pi"

# --- D. Rollback protects user-modified/generated docs and symlinks ---
make_tree rb-doc-mod
t="$TMP/rb-doc-mod"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
switch_all "$t" "$t" > /dev/null 2>&1
m="$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | head -1)"
printf '\n# user modification after switch\n' >> "$t/pi/PROJECT.md"
mod_hash="$(sha256sum "$t/pi/PROJECT.md"|awk '{print $1}')"
set +e
rollback_cmd "$t" "$m" "$t" --dry-run > "$TMP/rb-doc-mod-dry.log" 2>&1; rc=$?
set -e
check "D1 rollback dry-run reports user-modified doc conflict" bash -c '[ "$1" != 0 ] && grep -q "user-modified/symlink PI doc" "$0" && [ ! -e "$2/rollback-record.txt" ]' "$TMP/rb-doc-mod-dry.log" "$rc" "$m"
set +e
rollback_cmd "$t" "$m" "$t" > "$TMP/rb-doc-mod.log" 2>&1; rc=$?
set -e
check "D2 rollback preserves modified PROJECT.md and restores links" bash -c '[ "$1" != 0 ] && [ "$(sha256sum "$0/PROJECT.md"|awk "{print \$1}")" = "$2" ] && [ "$(readlink "$0/workspace")" = "../old/ws" ] && [ ! -e "$0/pi-context.env" ]' "$t/pi" "$rc" "$mod_hash"

make_tree rb-doc-symlink
t="$TMP/rb-doc-symlink"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
switch_all "$t" "$t" > /dev/null 2>&1
m="$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | head -1)"
cp "$t/pi/pi-context.env" "$TMP/ctx-copy"; mv "$t/pi/pi-context.env" "$TMP/ctx-orig"; ln -s "$TMP/ctx-copy" "$t/pi/pi-context.env"
set +e
rollback_cmd "$t" "$m" "$t" > "$TMP/rb-doc-symlink.log" 2>&1; rc=$?
set -e
check "D3 rollback refuses to delete/overwrite symlink doc even with matching hash" bash -c '[ "$1" != 0 ] && [ -L "$0/pi-context.env" ] && [ "$(readlink "$0/pi-context.env")" = "$2" ] && [ "$(readlink "$0/workspace")" = "../old/ws" ]' "$t/pi" "$rc" "$TMP/ctx-copy"

# --- E. R1-03 wording and no permission changes on legacy tree ---
make_tree wording
t="$TMP/wording"
ln -s ../old/ws "$t/pi/workspace"; ln -s ../old/build "$t/pi/build"; ln -s ../old/pi "$t/pi/pi"
old_mode_before="$(stat -c %a "$t/old/ws")"
switch_all "$t" "$t" > /dev/null 2>&1
check "E1 generated PROJECT explicitly marks convention-only read-only and unchanged permissions" bash -c 'grep -qi "usage convention" "$0/PROJECT.md" && grep -qi "permissions.*unchanged" "$0/PROJECT.md" && grep -qi "not filesystem-enforced" "$0/PROJECT.md"' "$t/pi"
check "E2 switch did not modify legacy tree permissions" test "$(stat -c %a "$t/old/ws")" = "$old_mode_before"
check "E3 repo workspace guide documents convention-only read-only and no permission change" bash -c 'grep -q "使用约定" "$0/docs/hdvp-workspace-guide.md" && grep -q "不修改其文件系统权限" "$0/docs/hdvp-workspace-guide.md" && grep -q "不是强制只读隔离" "$0/docs/hdvp-workspace-guide.md"' "$REPO"
check "E4 README documents convention-only old workspace access" bash -c 'grep -q "使用约定只读" "$0/README.md" && grep -q "不修改其文件系统权限" "$0/README.md"' "$REPO"
rollback_cmd "$t" "$(find "$t/archive" -maxdepth 1 -type d -name 'pi-switch-*' | head -1)" "$t" > /dev/null 2>&1
check "E5 rollback leaves legacy tree permissions unchanged" test "$(stat -c %a "$t/old/ws")" = "$old_mode_before"

echo "HDVP_PI_R1_SUMMARY PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
