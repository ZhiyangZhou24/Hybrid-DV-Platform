#!/usr/bin/env bash
# Restore the PI working entry from a manifest created by scripts/pi-switch.sh.
# User-modified links/files are skipped, never overwritten or deleted.
# Legacy/pre-existing docs were never replaced by pi-switch (strict ownership);
# only generated docs whose hash still matches owned-docs.sha256 are removed.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"

PI_DIR="${PI_DIR:-${HOME:-}/uvm-cosim}"
ARCHIVE_ROOT="${HDVP_ARCHIVE_ROOT:-$HDVP_WORKSPACE_ROOT/archive}"
MANIFEST=""
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --manifest) MANIFEST="${2:?missing value}"; shift 2 ;;
    --pi-dir) PI_DIR="${2:?missing value}"; shift 2 ;;
    --archive-root) ARCHIVE_ROOT="${2:?missing value}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) echo "Usage: scripts/pi-rollback.sh [--manifest DIR] [--pi-dir DIR] [--archive-root DIR] [--dry-run]"; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }
[ -n "$PI_DIR" ] && [ -d "$PI_DIR" ] || die "PI directory missing: $PI_DIR"
PI_DIR_ARG="$(cd "$PI_DIR" && pwd -P)"
if [ -z "$MANIFEST" ]; then
  [ -d "$ARCHIVE_ROOT" ] || die "archive root missing: $ARCHIVE_ROOT"
  MANIFEST="$(find "$ARCHIVE_ROOT" -maxdepth 1 -type d -name 'pi-switch-*' 2>/dev/null | LC_ALL=C sort | tail -1)"
fi
[ -n "$MANIFEST" ] && [ -d "$MANIFEST" ] || die "switch manifest not found (pass --manifest)"
for f in pre-switch-links.tsv post-switch-links.tsv switch-config.env; do
  [ -f "$MANIFEST/$f" ] || die "incomplete manifest, missing $f: $MANIFEST"
done

# shellcheck disable=SC1090
source "$MANIFEST/switch-config.env"
[ -n "${PI_DIR:-}" ] || die "manifest switch-config.env lacks PI_DIR: $MANIFEST"
MANIFEST_PI_DIR="$(cd "$PI_DIR" && pwd -P)" || die "manifest PI_DIR missing: $PI_DIR"
[ "$PI_DIR_ARG" = "$MANIFEST_PI_DIR" ] || die "manifest PI_DIR=$MANIFEST_PI_DIR does not match --pi-dir=$PI_DIR_ARG"
PI_DIR_RUN="$MANIFEST_PI_DIR"

resolved_link_target() { # link_path -> physical target; non-zero if broken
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

declare -A PRE_EXISTED PRE_RAW PRE_PHYS POST_KIND POST_RAW
while IFS=$'\t' read -r p kind raw phys existed; do
  [ -n "${p:-}" ] || continue
  case "$p" in \#*) continue ;; esac
  name="$(basename "$p")"
  if [ "$kind" = core ]; then
    case "$name" in workspace|build|pi) ;; *) die "unexpected core entry in manifest: $name" ;; esac
    PRE_EXISTED["$name"]="$existed"
    PRE_RAW["$name"]="$raw"
    PRE_PHYS["$name"]="${phys:-}"
  fi
done < "$MANIFEST/pre-switch-links.tsv"
while IFS=$'\t' read -r p kind raw; do
  [ -n "${p:-}" ] || continue
  case "$p" in \#*) continue ;; esac
  name="$(basename "$p")"
  case "$name" in
    workspace|build|pi|legacy-workspace|legacy-build|legacy-pi|PROJECT.md|pi-context.env) ;;
    *) die "unexpected entry in post-switch manifest: $name" ;;
  esac
  POST_KIND["$name"]="$kind"
  POST_RAW["$name"]="$raw"
done < "$MANIFEST/post-switch-links.tsv"

CONFLICT=0
ANY_POST=0
say_action() { echo "$*"; }
declare -A CORE_STATE LEGACY_STATE DOC_STATE

# Preflight: classify current state without writing anything.
for name in workspace build pi; do
  p="$PI_DIR_RUN/$name"
  want_post="${POST_RAW[$name]:-}"
  [ -n "$want_post" ] || die "manifest lacks post target for $name"
  if [ -L "$p" ]; then
    raw="$(readlink -- "$p")"
    if [ "$raw" = "$want_post" ]; then
      CORE_STATE["$name"]=post; ANY_POST=1
    elif [ "${PRE_EXISTED[$name]:-0}" = 1 ] && [ "$raw" = "${PRE_RAW[$name]:-}" ]; then
      phys="$(resolved_link_target "$p" || true)"
      if [ -n "$phys" ] && { [ -z "${PRE_PHYS[$name]:-}" ] || [ "$phys" = "${PRE_PHYS[$name]}" ]; }; then
        CORE_STATE["$name"]=pre
      else
        CORE_STATE["$name"]=conflict; CONFLICT=1
      fi
    else
      CORE_STATE["$name"]=conflict; CONFLICT=1
    fi
  elif [ "${PRE_EXISTED[$name]:-0}" = 0 ] && [ ! -e "$p" ]; then
    CORE_STATE["$name"]=absent
  else
    CORE_STATE["$name"]=conflict; CONFLICT=1
  fi
done

for name in legacy-workspace legacy-build legacy-pi; do
  [ "${POST_KIND[$name]:-}" = owned-legacy ] || continue
  p="$PI_DIR_RUN/$name"
  if [ ! -e "$p" ] && [ ! -L "$p" ]; then
    LEGACY_STATE["$name"]=absent
  elif [ -L "$p" ] && [ "$(readlink -- "$p")" = "${POST_RAW[$name]}" ]; then
    LEGACY_STATE["$name"]=post; ANY_POST=1
  else
    echo "SKIP (user-modified legacy link, not removed): $p current=$(readlink -- "$p" 2>/dev/null || echo '<non-symlink>')" >&2
    LEGACY_STATE["$name"]=conflict; CONFLICT=1
  fi
done

if [ -f "$MANIFEST/owned-docs.sha256" ]; then
  while read -r hash rel; do
    [ -n "${rel:-}" ] || continue
    case "$rel" in PROJECT.md|pi-context.env) ;; *) die "unexpected doc entry in manifest: $rel" ;; esac
    p="$PI_DIR_RUN/$rel"
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then
      DOC_STATE["$rel"]=absent
    elif [ ! -L "$p" ] && [ -f "$p" ] && [ "$(sha256sum -- "$p" | awk '{print $1}')" = "$hash" ]; then
      DOC_STATE["$rel"]=post; ANY_POST=1
    else
      echo "SKIP (user-modified/symlink PI doc, not removed): $p" >&2
      DOC_STATE["$rel"]=conflict; CONFLICT=1
    fi
  done < "$MANIFEST/owned-docs.sha256"
fi

# A pre-state/absent core link is only accepted as idempotent when there is
# no remaining post-state managed artifact (true repeated rollback). While a
# switch is still active, a core link already pointing to the pre target (or
# missing) is a user modification and must be skipped/flagged, not claimed.
if [ "$ANY_POST" = 1 ]; then
  for name in workspace build pi; do
    if [ "${CORE_STATE[$name]:-}" = pre ] || [ "${CORE_STATE[$name]:-}" = absent ]; then
      p="$PI_DIR_RUN/$name"
      echo "SKIP (user-modified/absent, not overwritten): $p current=$(readlink -- "$p" 2>/dev/null || echo '<absent>') manifest=${POST_RAW[$name]:-}" >&2
      CORE_STATE["$name"]=conflict; CONFLICT=1
    fi
  done
fi

if [ "$DRY_RUN" = 1 ]; then
  echo "DRY-RUN PI rollback manifest=$MANIFEST pi_dir=$PI_DIR_RUN conflicts=$CONFLICT"
  for name in workspace build pi; do
    case "${CORE_STATE[$name]:-conflict}" in
      post) echo "would restore $name: existed=${PRE_EXISTED[$name]:-?} -> ${PRE_RAW[$name]:-<remove>}" ;;
      pre) echo "core $name already restored: ${PRE_RAW[$name]:-}" ;;
      absent) echo "core $name already absent (restored state)" ;;
      *) echo "core $name conflict (would skip)" ;;
    esac
  done
  for name in legacy-workspace legacy-build legacy-pi; do
    [ "${POST_KIND[$name]:-}" = owned-legacy ] || continue
    case "${LEGACY_STATE[$name]:-conflict}" in
      post) echo "would remove owned legacy link: $name" ;;
      absent) echo "legacy link $name already absent" ;;
      *) echo "legacy link $name conflict (would skip)" ;;
    esac
  done
  if [ -f "$MANIFEST/owned-docs.sha256" ]; then
    while read -r hash rel; do
      [ -n "${rel:-}" ] || continue
      case "${DOC_STATE[$rel]:-conflict}" in
        post) echo "would remove owned generated doc: $rel" ;;
        absent) echo "owned generated doc $rel already absent" ;;
        *) echo "doc $rel conflict (would skip)" ;;
      esac
    done < "$MANIFEST/owned-docs.sha256"
  fi
  [ "$CONFLICT" = 0 ] || exit 1
  exit 0
fi

restore_core() { # name
  local name="$1" p="$PI_DIR_RUN/$1" tmp state
  state="${CORE_STATE[$name]:-conflict}"
  case "$state" in
    post)
      if [ "${PRE_EXISTED[$name]}" = 1 ]; then
        tmp="$PI_DIR_RUN/.${name}.hdvp-rb.$$.$RANDOM"
        ln -s -- "${PRE_RAW[$name]}" "$tmp"
        mv -Tf -- "$tmp" "$p"
        say_action "RESTORE core $name -> ${PRE_RAW[$name]} (raw preserved)"
      else
        rm -f -- "$p"
        say_action "REMOVE core link $name (absent before switch)"
      fi
      ;;
    pre) say_action "KEEP core $name (already restored to ${PRE_RAW[$name]})" ;;
    absent) say_action "KEEP core $name absent (already restored state)" ;;
    *) say_action "SKIP core (user-modified): $p" ;;
  esac
}
for name in workspace build pi; do restore_core "$name"; done

for name in legacy-workspace legacy-build legacy-pi; do
  [ "${POST_KIND[$name]:-}" = owned-legacy ] || continue
  p="$PI_DIR_RUN/$name"
  case "${LEGACY_STATE[$name]:-conflict}" in
    post) rm -f -- "$p"; say_action "REMOVE owned legacy link $name" ;;
    absent) say_action "KEEP legacy link $name absent (already restored)" ;;
    *) say_action "SKIP legacy (user-modified): $p" ;;
  esac
done

if [ -f "$MANIFEST/owned-docs.sha256" ]; then
  while read -r hash rel; do
    [ -n "${rel:-}" ] || continue
    p="$PI_DIR_RUN/$rel"
    case "${DOC_STATE[$rel]:-conflict}" in
      post) rm -f -- "$p"; say_action "REMOVE owned generated doc $rel" ;;
      absent) say_action "KEEP doc $rel absent (already restored)" ;;
      *) say_action "SKIP doc (user-modified): $p" ;;
    esac
  done < "$MANIFEST/owned-docs.sha256"
fi
{
  echo "timestamp_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "pi_dir=$PI_DIR_RUN"
  echo "conflicts=$CONFLICT"
} > "$MANIFEST/rollback-record.txt"
echo "PI rollback complete: $MANIFEST conflicts=$CONFLICT"
[ "$CONFLICT" = 0 ]
