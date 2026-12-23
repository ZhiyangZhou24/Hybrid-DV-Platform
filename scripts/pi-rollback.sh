#!/usr/bin/env bash
# Restore the PI working entry from a manifest created by scripts/pi-switch.sh.
# User-modified links/files are skipped, never overwritten or deleted.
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
[ -n "$PI_DIR" ] && [ -d "$PI_DIR" ] || { echo "ERROR: PI directory missing: $PI_DIR" >&2; exit 1; }
if [ -z "$MANIFEST" ]; then
  [ -d "$ARCHIVE_ROOT" ] || { echo "ERROR: archive root missing: $ARCHIVE_ROOT" >&2; exit 1; }
  MANIFEST="$(find "$ARCHIVE_ROOT" -maxdepth 1 -type d -name 'pi-switch-*' 2>/dev/null | LC_ALL=C sort | tail -1)"
fi
[ -n "$MANIFEST" ] && [ -d "$MANIFEST" ] || { echo "ERROR: switch manifest not found (pass --manifest)" >&2; exit 1; }
for f in pre-switch-links.tsv post-switch-links.tsv switch-config.env; do
  [ -f "$MANIFEST/$f" ] || { echo "ERROR: incomplete manifest, missing $f: $MANIFEST" >&2; exit 1; }
done

PI_DIR_ARG="$PI_DIR"
# shellcheck disable=SC1090
source "$MANIFEST/switch-config.env"
if [ -n "$PI_DIR_ARG" ] && [ "$PI_DIR_ARG" != "$PI_DIR" ]; then
  echo "ERROR: manifest PI_DIR=$PI_DIR does not match --pi-dir=$PI_DIR_ARG" >&2; exit 1
fi
PI_DIR_RUN="${PI_DIR_ARG:-$PI_DIR}"
[ -n "$PI_DIR_RUN" ] && [ -d "$PI_DIR_RUN" ] || { echo "ERROR: PI directory missing: $PI_DIR_RUN" >&2; exit 1; }

declare -A PRE_EXISTED PRE_RAW POST_KIND POST_RAW
while IFS=$'\t' read -r p kind raw phys existed; do
  [ -n "${p:-}" ] || continue
  case "$p" in \#*) continue ;; esac
  name="$(basename "$p")"
  if [ "$kind" = core ]; then
    PRE_EXISTED["$name"]="$existed"
    PRE_RAW["$name"]="$raw"
  fi
done < "$MANIFEST/pre-switch-links.tsv"
while IFS=$'\t' read -r p kind raw; do
  [ -n "${p:-}" ] || continue
  case "$p" in \#*) continue ;; esac
  name="$(basename "$p")"
  POST_KIND["$name"]="$kind"
  POST_RAW["$name"]="$raw"
done < "$MANIFEST/post-switch-links.tsv"

CONFLICT=0
say_action() { echo "$*"; }

# Preflight/current-state checks.
for name in workspace build pi; do
  p="$PI_DIR_RUN/$name"
  want_post="${POST_RAW[$name]:-}"
  [ -n "$want_post" ] || { echo "ERROR: manifest lacks post target for $name" >&2; exit 1; }
  if [ ! -L "$p" ] || [ "$(readlink "$p")" != "$want_post" ]; then
    echo "SKIP (user-modified/absent, not overwritten): $p current=$(readlink "$p" 2>/dev/null || echo '<absent/non-symlink>') manifest=$want_post" >&2
    CONFLICT=1
  fi
done
for name in legacy-workspace legacy-build legacy-pi; do
  [ "${POST_KIND[$name]:-}" = owned-legacy ] || continue
  p="$PI_DIR_RUN/$name"
  if [ -L "$p" ] && [ "$(readlink "$p")" = "${POST_RAW[$name]}" ]; then
    :
  elif [ -e "$p" ] || [ -L "$p" ]; then
    echo "SKIP (user-modified legacy link, not removed): $p current=$(readlink "$p" 2>/dev/null || echo '<non-symlink>')" >&2
    CONFLICT=1
  fi
done
if [ -f "$MANIFEST/owned-docs.sha256" ]; then
  while read -r hash rel; do
    [ -n "${rel:-}" ] || continue
    p="$PI_DIR_RUN/$rel"
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then
      continue
    fi
    if [ -f "$p" ] && [ "$(sha256sum "$p" | awk '{print $1}')" = "$hash" ]; then
      :
    else
      echo "SKIP (user-modified PI doc, not removed): $p" >&2
      CONFLICT=1
    fi
  done < "$MANIFEST/owned-docs.sha256"
fi
if [ "$DRY_RUN" = 1 ]; then
  echo "DRY-RUN PI rollback manifest=$MANIFEST pi_dir=$PI_DIR_RUN conflicts=$CONFLICT"
  for name in workspace build pi; do
    echo "would restore $name: existed=${PRE_EXISTED[$name]} -> ${PRE_RAW[$name]:-<remove>}"
  done
  for name in legacy-workspace legacy-build legacy-pi; do
    [ "${POST_KIND[$name]:-}" = owned-legacy ] && echo "would remove owned legacy link: $name"
  done
  [ -f "$MANIFEST/owned-docs.sha256" ] && echo "would remove owned generated docs if hash matches"
  [ "$CONFLICT" = 0 ] || exit 1
  exit 0
fi

restore_core() { # name
  local name="$1" p="$PI_DIR_RUN/$1" tmp="$PI_DIR_RUN/.${1}.hdvp-rb.$$"
  local want_post="${POST_RAW[$name]:-}"
  if [ ! -L "$p" ] || [ "$(readlink "$p")" != "$want_post" ]; then
    say_action "SKIP core (user-modified): $p"
    return 0
  fi
  if [ "${PRE_EXISTED[$name]}" = 1 ]; then
    rm -f "$tmp"
    ln -s "${PRE_RAW[$name]}" "$tmp"
    mv -Tf "$tmp" "$p"
    say_action "RESTORE core $name -> ${PRE_RAW[$name]}"
  else
    rm -f "$p"
    say_action "REMOVE core link $name (absent before switch)"
  fi
}
for name in workspace build pi; do restore_core "$name"; done
for name in legacy-workspace legacy-build legacy-pi; do
  [ "${POST_KIND[$name]:-}" = owned-legacy ] || continue
  p="$PI_DIR_RUN/$name"
  if [ -L "$p" ] && [ "$(readlink "$p")" = "${POST_RAW[$name]}" ]; then
    rm -f "$p"
    say_action "REMOVE owned legacy link $name"
  elif [ -e "$p" ] || [ -L "$p" ]; then
    say_action "SKIP legacy (user-modified): $p"
  fi
done
if [ -f "$MANIFEST/owned-docs.sha256" ]; then
  while read -r hash rel; do
    [ -n "${rel:-}" ] || continue
    p="$PI_DIR_RUN/$rel"
    if [ -f "$p" ] && [ "$(sha256sum "$p" | awk '{print $1}')" = "$hash" ]; then
      rm -f "$p"
      say_action "REMOVE owned generated doc $rel"
    elif [ -e "$p" ] || [ -L "$p" ]; then
      say_action "SKIP doc (user-modified): $p"
    fi
  done < "$MANIFEST/owned-docs.sha256"
fi
{
  echo "timestamp_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "pi_dir=$PI_DIR_RUN"
  echo "conflicts=$CONFLICT"
} > "$MANIFEST/rollback-record.txt"
echo "PI rollback complete: $MANIFEST conflicts=$CONFLICT"
[ "$CONFLICT" = 0 ]
