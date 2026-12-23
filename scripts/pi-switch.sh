#!/usr/bin/env bash
# Switch the PI working entry (/home/<user>/uvm-cosim by default) to the
# Hybrid-DV-Platform repository while preserving legacy access and rollback.
#
# Ownership rules (HDVP-R1-01/R1-02/R1-03):
# - Only symlinks that resolve to the configured legacy targets (or absent
#   entries) are replaced. Relative link targets are resolved against the
#   directory containing the link, never against the caller's current cwd.
# - Existing regular files, directories, broken symlinks and unknown symlinks
#   are refused before any write. Existing PROJECT.md/pi-context.env files or
#   symlinks are never claimed by title and never overwritten.
# - legacy-* links are a usage-convention reference only; filesystem
#   permissions of the old tree are not changed or enforced read-only.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
if [ -n "${HDVP_LOCAL_CONFIG:-}" ] && [ -r "$HDVP_LOCAL_CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$HDVP_LOCAL_CONFIG"
fi

if [ -z "${PI_DIR:-}" ]; then
  [ -n "${HOME:-}" ] || { echo "ERROR: HOME unset; specify --pi-dir" >&2; exit 2; }
  PI_DIR="${LOCAL_LEGACY_PI_DIR:-$HOME/uvm-cosim}"
fi
ARCHIVE_ROOT="${HDVP_ARCHIVE_ROOT:-$HDVP_WORKSPACE_ROOT/archive}"
NEW_WORKSPACE_TARGET="${HDVP_PI_NEW_WORKSPACE_TARGET:-$HDVP_REPO_ROOT}"
NEW_BUILD_TARGET="${HDVP_PI_NEW_BUILD_TARGET:-$HDVP_BUILD_ROOT}"
NEW_PI_TARGET="${HDVP_PI_NEW_PI_TARGET:-$HDVP_REPO_ROOT}"
OLD_WORKSPACE_TARGET="${HDVP_PI_LEGACY_WORKSPACE_TARGET:-${LOCAL_LEGACY_PI_WORKSPACE_TARGET:-}}"
OLD_BUILD_TARGET="${HDVP_PI_LEGACY_BUILD_TARGET:-${LOCAL_LEGACY_PI_BUILD_TARGET:-}}"
OLD_PI_TARGET="${HDVP_PI_LEGACY_PI_TARGET:-${LOCAL_LEGACY_PI_TARGET:-}}"
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --pi-dir) PI_DIR="${2:?missing value}"; shift 2 ;;
    --archive-root) ARCHIVE_ROOT="${2:?missing value}"; shift 2 ;;
    --new-workspace-target) NEW_WORKSPACE_TARGET="${2:?missing value}"; shift 2 ;;
    --new-build-target) NEW_BUILD_TARGET="${2:?missing value}"; shift 2 ;;
    --new-pi-target) NEW_PI_TARGET="${2:?missing value}"; shift 2 ;;
    --legacy-workspace-target) OLD_WORKSPACE_TARGET="${2:?missing value}"; shift 2 ;;
    --legacy-build-target) OLD_BUILD_TARGET="${2:?missing value}"; shift 2 ;;
    --legacy-pi-target) OLD_PI_TARGET="${2:?missing value}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) echo "Usage: scripts/pi-switch.sh [--dry-run] [options]"; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done

die() { echo "ERROR: $*" >&2; exit 1; }
[ -n "$PI_DIR" ] || die "PI_DIR is empty (HOME unset?); pass --pi-dir"
[ -d "$PI_DIR" ] && [ ! -L "$PI_DIR" ] || die "PI directory does not exist or is a symlink: $PI_DIR"
PI_DIR="$(cd "$PI_DIR" && pwd -P)"

canonical_dir() { # existing directory -> physical path
  local p="$1"
  [ -d "$p" ] || return 1
  ( cd "$p" && pwd -P )
}
NEW_WORKSPACE_TARGET="$(canonical_dir "$NEW_WORKSPACE_TARGET")" || die "new workspace target does not exist/not directory: $NEW_WORKSPACE_TARGET"
NEW_BUILD_TARGET="$(canonical_dir "$NEW_BUILD_TARGET")" || die "new build target does not exist/not directory: $NEW_BUILD_TARGET"
NEW_PI_TARGET="$(canonical_dir "$NEW_PI_TARGET")" || die "new pi target does not exist/not directory: $NEW_PI_TARGET"

# Resolve a symlink target against the link's own physical directory, not the
# current working directory. Returns non-zero for non-symlinks, dangling
# links, or targets that do not exist.
resolved_link_target() { # link_path
  local p="$1" raw base cand resolved
  [ -L "$p" ] || return 1
  raw="$(readlink -- "$p")" || return 1
  [ -n "$raw" ] || return 1
  base="$(cd "$(dirname "$p")" && pwd -P)" || return 1
  case "$raw" in
    /*) cand="$raw" ;;
    *)  cand="$base/$raw" ;;
  esac
  resolved="$(readlink -f -- "$cand" 2>/dev/null || true)"
  [ -n "$resolved" ] && [ -e "$resolved" ] || return 1
  printf '%s\n' "$resolved"
}

expected_legacy_raw() {
  case "$1" in
    workspace) printf '%s' "$OLD_WORKSPACE_TARGET" ;;
    build) printf '%s' "$OLD_BUILD_TARGET" ;;
    pi) printf '%s' "$OLD_PI_TARGET" ;;
    *) printf '' ;;
  esac
}
new_target_for() {
  case "$1" in
    workspace) printf '%s' "$NEW_WORKSPACE_TARGET" ;;
    build) printf '%s' "$NEW_BUILD_TARGET" ;;
    pi) printf '%s' "$NEW_PI_TARGET" ;;
  esac
}

# Canonical expected legacy targets (must be existing directories when set).
declare -A OLD_EXPECTED_PHYS=()
for name in workspace build pi; do
  want="$(expected_legacy_raw "$name")"
  if [ -n "$want" ]; then
    want_phys="$(canonical_dir "$want")" || die "configured legacy target for $name is missing/not directory: $want"
    OLD_EXPECTED_PHYS["$name"]="$want_phys"
  else
    OLD_EXPECTED_PHYS["$name"]=""
  fi
done

# Preflight core entries: only absent entries or symlinks whose physical
# target is exactly the configured legacy directory are accepted.
declare -A PRE_EXISTED PRE_RAW PRE_PHYS
for name in workspace build pi; do
  p="$PI_DIR/$name"
  new_phys="$(new_target_for "$name")"
  if [ -L "$p" ]; then
    raw="$(readlink -- "$p")"
    phys="$(resolved_link_target "$p")" || die "refusing broken/dangling PI link: $p -> $raw"
    if [ -n "${OLD_EXPECTED_PHYS[$name]}" ] && [ "$phys" = "${OLD_EXPECTED_PHYS[$name]}" ]; then
      PRE_EXISTED["$name"]=1; PRE_RAW["$name"]="$raw"; PRE_PHYS["$name"]="$phys"
    elif [ "$phys" = "$new_phys" ]; then
      die "PI entry $p already points to the new workspace; use scripts/pi-rollback.sh to undo"
    else
      die "refusing to overwrite unknown/modified PI link: $p -> $raw (resolved: $phys; expected legacy target: ${OLD_EXPECTED_PHYS[$name]:-<not configured>})"
    fi
  elif [ -e "$p" ]; then
    die "refusing to overwrite non-symlink PI entry: $p"
  else
    PRE_EXISTED["$name"]=0; PRE_RAW["$name"]=""; PRE_PHYS["$name"]=""
  fi
done

# Preflight pre-existing legacy-* links using the same link-relative
# resolution rules. A valid pre-existing legacy link is external and is not
# claimed or modified; unknown/broken links are refused.
for legacy_name in legacy-workspace legacy-build legacy-pi; do
  core="${legacy_name#legacy-}"
  p="$PI_DIR/$legacy_name"
  if [ -L "$p" ]; then
    raw="$(readlink -- "$p")"
    phys="$(resolved_link_target "$p")" || die "refusing broken/dangling legacy PI link: $p -> $raw"
    if [ "${PRE_EXISTED[$core]}" = 1 ] && [ "$phys" = "${PRE_PHYS[$core]}" ]; then
      :
    else
      die "refusing to overwrite unknown pre-existing legacy link: $p -> $raw (resolved: $phys)"
    fi
  elif [ -e "$p" ]; then
    die "refusing to overwrite non-symlink path: $p"
  fi
done

# Existing PI docs are never claimed by title; require an explicit rollback /
# removal before a switch can install generated docs.
for doc in PROJECT.md pi-context.env; do
  p="$PI_DIR/$doc"
  if [ -e "$p" ] || [ -L "$p" ]; then
    die "refusing to overwrite existing PI doc without trusted manifest ownership: $p (title is not ownership proof; remove/rollback first)"
  fi
done

ts="$(date -u +%Y%m%dT%H%M%SZ)"
archive_dir="$ARCHIVE_ROOT/pi-switch-$ts-$$"
if [ "$DRY_RUN" = 1 ]; then
  echo "DRY-RUN PI switch"
  echo "pi_dir=$PI_DIR"
  echo "would create archive=$archive_dir"
  for name in workspace build pi; do
    echo "core $name: existed=${PRE_EXISTED[$name]} old=${PRE_RAW[$name]:-<absent>} old_phys=${PRE_PHYS[$name]:-<none>} new=$(new_target_for "$name")"
  done
  for name in legacy-workspace legacy-build legacy-pi; do
    core="${name#legacy-}"
    if [ "${PRE_EXISTED[$core]}" = 1 ] && [ ! -e "$PI_DIR/$name" ] && [ ! -L "$PI_DIR/$name" ]; then
      echo "would create legacy link $name -> ${PRE_RAW[$core]}"
    fi
  done
  echo "would install PROJECT.md and pi-context.env (existing docs refused)"
  exit 0
fi

mkdir -p "$ARCHIVE_ROOT"
mkdir -p "$archive_dir"
chmod 700 "$archive_dir"
{
  echo "# path	kind	raw_target	physical_target	existed"
  for name in workspace build pi; do
    echo "$PI_DIR/$name	core	${PRE_RAW[$name]}	${PRE_PHYS[$name]}	${PRE_EXISTED[$name]}"
  done
} > "$archive_dir/pre-switch-links.tsv"
ls -la "$PI_DIR" > "$archive_dir/pre-switch-pi-listing.txt" 2>&1 || true
{
  echo "HDVP_REPO_ROOT=$HDVP_REPO_ROOT"
  echo "HDVP_WORKSPACE_ROOT=$HDVP_WORKSPACE_ROOT"
  echo "PI_DIR=$PI_DIR"
  echo "NEW_WORKSPACE_TARGET=$NEW_WORKSPACE_TARGET"
  echo "NEW_BUILD_TARGET=$NEW_BUILD_TARGET"
  echo "NEW_PI_TARGET=$NEW_PI_TARGET"
} > "$archive_dir/switch-config.env"

declare -A POST_RAW KIND
# Create legacy access links first (only when core existed and legacy absent).
create_legacy_if_needed() {
  local core="$1" legacy="$2"
  [ "${PRE_EXISTED[$core]}" = 1 ] || return 0
  local lp="$PI_DIR/$legacy"
  if [ -L "$lp" ]; then
    return 0
  fi
  [ ! -e "$lp" ] || die "refusing to overwrite non-symlink legacy path: $lp"
  ln -s -- "${PRE_RAW[$core]}" "$lp"
  POST_RAW["$legacy"]="$(readlink -- "$lp")"
  KIND["$legacy"]="owned-legacy"
}
create_legacy_if_needed workspace legacy-workspace
create_legacy_if_needed build legacy-build
create_legacy_if_needed pi legacy-pi

switch_link() { # name target
  local name="$1" target="$2"
  local p="$PI_DIR/$name" tmp
  tmp="$PI_DIR/.${name}.hdvp-tmp.$$.$RANDOM"
  ln -s -- "$target" "$tmp"
  mv -Tf -- "$tmp" "$p"
  POST_RAW["$name"]="$(readlink -- "$p")"
  KIND["$name"]="owned-core"
}
switch_link workspace "$NEW_WORKSPACE_TARGET"
switch_link build "$NEW_BUILD_TARGET"
switch_link pi "$NEW_PI_TARGET"

branch="$(git -C "$HDVP_REPO_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo unknown)"
head="$(git -C "$HDVP_REPO_ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
tmpdoc="$PI_DIR/.PROJECT.md.hdvp-tmp.$$.$RANDOM"
cat > "$tmpdoc" <<EOF
# Hybrid-DV-Platform PI Project

This PI working directory is switched to the Hybrid-DV-Platform Git repository.
Only \`workspace\`, \`build\` and \`pi\` are managed by \`scripts/pi-switch.sh\`;
\`legacy-*\` links provide access to the preserved legacy workspace for
reference only. That read-only access is a usage convention, not filesystem-enforced isolation:
permissions of the old tree are unchanged and writing through a legacy link would still modify it. Do not write there.
All future source development must happen in the new Git repository.

- Active repository: \`$NEW_PI_TARGET\`
- Workspace root: \`$HDVP_WORKSPACE_ROOT\`
- Active branch: \`$branch\` (HEAD \`$head\`)
- Environment: \`source "$HDVP_REPO_ROOT/env.sh"\` from any directory
- Project guide: \`$HDVP_REPO_ROOT/docs/hdvp-workspace-guide.md\`
- Legacy workspace (reference-only access by convention; permissions unchanged): \`${PRE_PHYS[workspace]:-<not present>}\`
- Legacy handoff root (reference-only access by convention; permissions unchanged): \`${PRE_PHYS[pi]:-<not present>}\`
- Switch manifest: \`$archive_dir\`

## Development rules

1. Do not write to or build the legacy workspace. Legacy links are reference-only by convention; their permissions are not changed and are not enforced read-only.
2. Do not add a second independent source tree; use \`hdvp_repo_root\` above.
3. Source the new \`env.sh\` in a clean shell; do not source the old UVM \`env.sh\`.
4. Keep generated binaries/toolchains/evidence out of Git; use \`$HDVP_WORKSPACE_ROOT/evidence/regression/<unique>\` for new evidence.
5. Rollback: \`$HDVP_REPO_ROOT/scripts/pi-rollback.sh --manifest "$archive_dir"\`.
EOF
mv -Tf -- "$tmpdoc" "$PI_DIR/PROJECT.md"
tmpctx="$PI_DIR/.pi-context.env.hdvp-tmp.$$.$RANDOM"
cat > "$tmpctx" <<EOF
# Hybrid-DV-Platform PI context (generated by scripts/pi-switch.sh)
export HDVP_REPO_ROOT="$HDVP_REPO_ROOT"
export HDVP_WORKSPACE_ROOT="$HDVP_WORKSPACE_ROOT"
export HDVP_ENV_SH="$HDVP_REPO_ROOT/env.sh"
export HDVP_PROJECT_MD="$PI_DIR/PROJECT.md"
export HDVP_SWITCH_MANIFEST="$archive_dir"
EOF
mv -Tf -- "$tmpctx" "$PI_DIR/pi-context.env"
POST_RAW["PROJECT.md"]="$PI_DIR/PROJECT.md"; KIND["PROJECT.md"]="owned-doc"
POST_RAW["pi-context.env"]="$PI_DIR/pi-context.env"; KIND["pi-context.env"]="owned-doc"

{
  echo "# path	kind	post_raw"
  for name in workspace build pi legacy-workspace legacy-build legacy-pi PROJECT.md pi-context.env; do
    [ -n "${KIND[$name]:-}" ] || continue
    echo "$PI_DIR/$name	${KIND[$name]}	${POST_RAW[$name]}"
  done
} > "$archive_dir/post-switch-links.tsv"
( cd "$PI_DIR" && sha256sum PROJECT.md pi-context.env > "$archive_dir/owned-docs.sha256" )
echo "PI switch complete: $archive_dir"
for name in workspace build pi legacy-workspace legacy-build legacy-pi; do
  [ -e "$PI_DIR/$name" ] || [ -L "$PI_DIR/$name" ] || continue
  echo "  $name -> $(readlink -- "$PI_DIR/$name" 2>/dev/null || echo '<not-symlink>')"
done
