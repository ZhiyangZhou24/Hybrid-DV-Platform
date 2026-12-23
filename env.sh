# Hybrid-DV-Platform workspace environment
# Usage (from any current directory):
#   source /path/to/hybrid_dv_platform/env.sh
#
# The repository root is derived from this file's physical location.
# The external workspace root (deps/, build/, evidence/) defaults to the
# parent directory of the repository and can be overridden with
# HDVP_WORKSPACE_ROOT before sourcing.  Tool/build paths can be overridden
# individually by exporting the variable before sourcing.
#
# This file never modifies ~/.bashrc, never hardcodes a user name or HOME
# directory, and refuses to mix with the legacy UVM/QEMU workspace
# environment.  Re-sourcing is idempotent; switching between two HDVP
# workspaces revokes only unchanged defaults previously supplied by env.sh
# and preserves explicit user overrides.

if [ -n "${BASH_VERSION:-}" ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  echo "source this file instead of executing it: source \"$0\"" >&2
  exit 2
fi

_hdvp_env_self="${BASH_SOURCE[0]:-$0}"
if command -v readlink >/dev/null 2>&1; then
  _hdvp_env_self="$(readlink -f "$_hdvp_env_self" 2>/dev/null || printf '%s' "$_hdvp_env_self")"
fi
_hdvp_env_dir="$(cd "$(dirname "$_hdvp_env_self")" && pwd -P)"

_hdvp_env_fail() {
  echo "ERROR: $*" >&2
  echo "HINT: start a clean shell (e.g. env -i HOME=\"\$HOME\" PATH=\"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\" bash) or unset HDVP_ENV_ROOT HDVP_ENV_PROVENANCE_VERSION HDVP_ENV_AUTO_DEFAULTS HDVP_ENV_AUTO_PATH HDVP_ENV_AUTO_LD HDVP_WORKSPACE_ROOT HDVP_REPO_ROOT COSIM_ROOT SIM_DIR LINUX_DRIVER_DIR UVM_ENV_ROOT UVM_ENV_PROVENANCE_VERSION UVM_ENV_AUTO_DEFAULTS UVM_ENV_AUTO_PATH UVM_ENV_AUTO_LD UVM_ROOT HANDOFF_ROOT before sourcing $_hdvp_env_dir/env.sh" >&2
}

# Never silently inherit the legacy workspace environment.
for _hdvp_old in UVM_ENV_ROOT UVM_ENV_PROVENANCE_VERSION UVM_ENV_AUTO_DEFAULTS UVM_ENV_AUTO_PATH UVM_ENV_AUTO_LD UVM_ROOT HANDOFF_ROOT; do
  if [[ -v "$_hdvp_old" ]] && [ -n "${!_hdvp_old}" ]; then
    _hdvp_env_fail "legacy UVM workspace variable $_hdvp_old is set (${!_hdvp_old}); refusing to mix the old UVM/QEMU workspace with HDVP."
    unset _hdvp_env_self _hdvp_env_dir _hdvp_env_fail _hdvp_old
    return 1 2>/dev/null || exit 1
  fi
done
unset _hdvp_old

_hdvp_prev_origin="${HDVP_ENV_ROOT:-}"
_hdvp_prev_version="${HDVP_ENV_PROVENANCE_VERSION:-}"
_hdvp_cross_root=0

# Any leftover provenance marker without HDVP_ENV_ROOT is incomplete metadata
# from a partially unset environment; refuse before making any decision.
if [ -z "$_hdvp_prev_origin" ]; then
  for _hdvp_marker in HDVP_ENV_PROVENANCE_VERSION HDVP_ENV_AUTO_DEFAULTS HDVP_ENV_AUTO_PATH HDVP_ENV_AUTO_LD; do
    if [[ -v "$_hdvp_marker" ]]; then
      _hdvp_env_fail "incomplete provenance metadata: $_hdvp_marker is set but HDVP_ENV_ROOT is missing/empty. Refusing to mix workspaces."
      unset _hdvp_env_self _hdvp_env_dir _hdvp_env_fail _hdvp_prev_origin _hdvp_prev_version _hdvp_cross_root _hdvp_marker
      return 1 2>/dev/null || exit 1
    fi
  done
  unset _hdvp_marker
fi

if [ -n "$_hdvp_prev_origin" ]; then
  if [ "$_hdvp_prev_version" != "2" ] || [ -z "${HDVP_ENV_AUTO_DEFAULTS+x}" ] || \
     [ -z "${HDVP_ENV_AUTO_PATH+x}" ] || [ -z "${HDVP_ENV_AUTO_LD+x}" ]; then
    _hdvp_env_fail "cannot safely load env from $_hdvp_env_dir: existing HDVP environment origin $_hdvp_prev_origin has incomplete provenance metadata (version='${_hdvp_prev_version:-unset}'). Refusing to mix workspaces."
    unset _hdvp_env_self _hdvp_env_dir _hdvp_env_fail _hdvp_prev_origin _hdvp_prev_version _hdvp_cross_root
    return 1 2>/dev/null || exit 1
  fi
  if [ "$_hdvp_prev_origin" != "$_hdvp_env_dir" ]; then
    _hdvp_cross_root=1
  fi
else
  # Fresh shell: reject ambiguous identity variables from another root
  # when they have no HDVP provenance metadata.
  _hdvp_expected_repo="$_hdvp_env_dir"
  _hdvp_expected_sim="$_hdvp_env_dir/sim"
  _hdvp_expected_ld="$_hdvp_env_dir/linux-driver"
  _hdvp_expected_cosim="$_hdvp_env_dir"
  for _hdvp_pair in \
    "HDVP_REPO_ROOT=$_hdvp_expected_repo" \
    "COSIM_ROOT=$_hdvp_expected_cosim" \
    "SIM_DIR=$_hdvp_expected_sim" \
    "LINUX_DRIVER_DIR=$_hdvp_expected_ld"; do
    _hdvp_name="${_hdvp_pair%%=*}"
    _hdvp_want="${_hdvp_pair#*=}"
    if [[ -v "$_hdvp_name" ]] && [ -n "${!_hdvp_name}" ]; then
      _hdvp_got="${!_hdvp_name}"
      _hdvp_got_r="$(readlink -f "$_hdvp_got" 2>/dev/null || printf '%s' "$_hdvp_got")"
      _hdvp_want_r="$(readlink -f "$_hdvp_want" 2>/dev/null || printf '%s' "$_hdvp_want")"
      if [ "$_hdvp_got_r" != "$_hdvp_want_r" ]; then
        _hdvp_env_fail "$_hdvp_name=$_hdvp_got conflicts with env.sh root $_hdvp_env_dir and has no provenance metadata. Refusing to mix workspaces."
        unset _hdvp_env_self _hdvp_env_dir _hdvp_env_fail _hdvp_prev_origin _hdvp_prev_version _hdvp_cross_root \
              _hdvp_expected_repo _hdvp_expected_sim _hdvp_expected_ld _hdvp_expected_cosim \
              _hdvp_pair _hdvp_name _hdvp_want _hdvp_got _hdvp_got_r _hdvp_want_r
        return 1 2>/dev/null || exit 1
      fi
    fi
  done
  unset _hdvp_expected_repo _hdvp_expected_sim _hdvp_expected_ld _hdvp_expected_cosim \
        _hdvp_pair _hdvp_name _hdvp_want _hdvp_got _hdvp_got_r _hdvp_want_r
fi

# Parse previous automatic-default metadata.
declare -A _hdvp_old_auto=()
_hdvp_old_path=()
_hdvp_old_ld=()
if [ -n "${HDVP_ENV_AUTO_DEFAULTS:-}" ]; then
  while IFS= read -r _hdvp_rec || [ -n "$_hdvp_rec" ]; do
    [ -n "$_hdvp_rec" ] || continue
    _hdvp_k="${_hdvp_rec%%=*}"
    _hdvp_v="${_hdvp_rec#*=}"
    _hdvp_old_auto["$_hdvp_k"]="$_hdvp_v"
  done <<< "${HDVP_ENV_AUTO_DEFAULTS}"
fi
if [ -n "${HDVP_ENV_AUTO_PATH:-}" ]; then
  while IFS= read -r _hdvp_e || [ -n "$_hdvp_e" ]; do
    [ -n "$_hdvp_e" ] && _hdvp_old_path+=("$_hdvp_e")
  done <<< "${HDVP_ENV_AUTO_PATH}"
fi
if [ -n "${HDVP_ENV_AUTO_LD:-}" ]; then
  while IFS= read -r _hdvp_e || [ -n "$_hdvp_e" ]; do
    [ -n "$_hdvp_e" ] && _hdvp_old_ld+=("$_hdvp_e")
  done <<< "${HDVP_ENV_AUTO_LD}"
fi

# Switching to another HDVP workspace/repository: revoke only old automatic
# defaults that are still unchanged, and strip path entries env.sh supplied.
if [ "$_hdvp_cross_root" = 1 ]; then
  for _hdvp_k in "${!_hdvp_old_auto[@]}"; do
    if [[ -v "$_hdvp_k" ]] && [ "${!_hdvp_k}" = "${_hdvp_old_auto[$_hdvp_k]}" ]; then
      unset "$_hdvp_k"
    fi
  done
  if [ "${#_hdvp_old_path[@]}" -gt 0 ] && [ -n "${PATH:-}" ]; then
    _hdvp_new_path_val=""
    IFS=':' read -ra _hdvp_parts <<< "$PATH"
    for _hdvp_part in "${_hdvp_parts[@]}"; do
      _hdvp_drop=0
      for _hdvp_e in "${_hdvp_old_path[@]}"; do
        [ "$_hdvp_part" = "$_hdvp_e" ] && { _hdvp_drop=1; break; }
      done
      [ "$_hdvp_drop" = 1 ] && continue
      if [ -n "$_hdvp_new_path_val" ]; then _hdvp_new_path_val="$_hdvp_new_path_val:$_hdvp_part"; else _hdvp_new_path_val="$_hdvp_part"; fi
    done
    PATH="$_hdvp_new_path_val"
    export PATH
    unset _hdvp_new_path_val _hdvp_parts _hdvp_part _hdvp_drop
  fi
  if [ "${#_hdvp_old_ld[@]}" -gt 0 ] && [ -n "${LD_LIBRARY_PATH:-}" ]; then
    _hdvp_new_ld_val=""
    IFS=':' read -ra _hdvp_parts <<< "$LD_LIBRARY_PATH"
    for _hdvp_part in "${_hdvp_parts[@]}"; do
      _hdvp_drop=0
      for _hdvp_e in "${_hdvp_old_ld[@]}"; do
        [ "$_hdvp_part" = "$_hdvp_e" ] && { _hdvp_drop=1; break; }
      done
      [ "$_hdvp_drop" = 1 ] && continue
      if [ -n "$_hdvp_new_ld_val" ]; then _hdvp_new_ld_val="$_hdvp_new_ld_val:$_hdvp_part"; else _hdvp_new_ld_val="$_hdvp_part"; fi
    done
    if [ -n "$_hdvp_new_ld_val" ]; then LD_LIBRARY_PATH="$_hdvp_new_ld_val"; export LD_LIBRARY_PATH; else unset LD_LIBRARY_PATH; fi
    unset _hdvp_new_ld_val _hdvp_parts _hdvp_part _hdvp_drop
  fi
  unset HDVP_ENV_AUTO_DEFAULTS HDVP_ENV_AUTO_PATH HDVP_ENV_AUTO_LD HDVP_ENV_PROVENANCE_VERSION
fi

declare -A _hdvp_new_auto=()
_hdvp_new_path=()
_hdvp_new_ld=()

_hdvp_set_default() {
  local _name="$1" _default="$2" _cur=""
  if [[ -v "$_name" ]]; then _cur="${!_name}"; fi
  if [ -n "$_cur" ]; then
    if [ "$_cur" = "$_default" ]; then
      _hdvp_new_auto["$_name"]="$_cur"
    fi
    export "$_name"
    return 0
  fi
  printf -v "$_name" '%s' "$_default"
  export "$_name"
  _hdvp_new_auto["$_name"]="$_default"
}

_hdvp_path_record() {
  local _entry="$1" _old
  for _old in "${_hdvp_new_path[@]}"; do [ "$_old" = "$_entry" ] && return 0; done
  _hdvp_new_path+=("$_entry")
}
_hdvp_ld_record() {
  local _entry="$1" _old
  for _old in "${_hdvp_new_ld[@]}"; do [ "$_old" = "$_entry" ] && return 0; done
  _hdvp_new_ld+=("$_entry")
}
_hdvp_path_has() { case ":${PATH:-}:" in *":$1:"*) return 0 ;; esac; return 1; }
_hdvp_ld_has() { case ":${LD_LIBRARY_PATH:-}:" in *":$1:"*) return 0 ;; esac; return 1; }
_hdvp_add_path_entry() {
  local _entry="$1" _mode="$2" _old
  [ -d "$_entry" ] || return 0
  if _hdvp_path_has "$_entry"; then
    for _old in "${_hdvp_old_path[@]}"; do [ "$_old" = "$_entry" ] && _hdvp_path_record "$_entry"; done
    return 0
  fi
  if [ "$_mode" = prepend ]; then PATH="$_entry:${PATH:-}"; else PATH="${PATH:-}:$_entry"; fi
  export PATH
  _hdvp_path_record "$_entry"
}
_hdvp_add_ld_entry() {
  local _entry="$1" _old
  [ -d "$_entry" ] || return 0
  if _hdvp_ld_has "$_entry"; then
    for _old in "${_hdvp_old_ld[@]}"; do [ "$_old" = "$_entry" ] && _hdvp_ld_record "$_entry"; done
    return 0
  fi
  if [ -n "${LD_LIBRARY_PATH:-}" ]; then LD_LIBRARY_PATH="$_entry:$LD_LIBRARY_PATH"; else LD_LIBRARY_PATH="$_entry"; fi
  export LD_LIBRARY_PATH
  _hdvp_ld_record "$_entry"
}

# ---- repository and workspace roots ----
_hdvp_repo_phys="$(cd "$_hdvp_env_dir" && pwd -P)"
HDVP_REPO_ROOT="$_hdvp_repo_phys"
export HDVP_REPO_ROOT
_hdvp_new_auto["HDVP_REPO_ROOT"]="$_hdvp_repo_phys"

_hdvp_default_ws="$(dirname "$_hdvp_repo_phys")"
_hdvp_set_default HDVP_WORKSPACE_ROOT "$_hdvp_default_ws"
if [ -d "$HDVP_WORKSPACE_ROOT" ]; then
  _hdvp_ws_phys="$(cd "$HDVP_WORKSPACE_ROOT" && pwd -P)"
  HDVP_WORKSPACE_ROOT_PHYSICAL="$_hdvp_ws_phys"
else
  HDVP_WORKSPACE_ROOT_PHYSICAL="$HDVP_WORKSPACE_ROOT"
fi
export HDVP_WORKSPACE_ROOT_PHYSICAL
# Physical workspace root follows the explicit value; track as an automatic
# default only when it equals the repository parent.
if [ "$HDVP_WORKSPACE_ROOT_PHYSICAL" = "$_hdvp_default_ws" ]; then
  _hdvp_new_auto["HDVP_WORKSPACE_ROOT_PHYSICAL"]="$HDVP_WORKSPACE_ROOT_PHYSICAL"
fi

_hdvp_set_default HDVP_DEPS_ROOT "$HDVP_WORKSPACE_ROOT/deps"
_hdvp_set_default HDVP_BUILD_ROOT "$HDVP_WORKSPACE_ROOT/build"
_hdvp_set_default HDVP_EVIDENCE_ROOT "$HDVP_WORKSPACE_ROOT/evidence"
_hdvp_set_default HDVP_REVIEWS_ROOT "$HDVP_WORKSPACE_ROOT/reviews"
_hdvp_set_default HDVP_ARCHIVE_ROOT "$HDVP_WORKSPACE_ROOT/archive"
_hdvp_set_default HDVP_LOCAL_CONFIG "$HDVP_WORKSPACE_ROOT/workspace-local.conf"

# Project/tool paths.  HDVP_REPO_ROOT is authoritative for source; optional
# compatibility aliases are provided for existing repo scripts/tests.
_hdvp_set_default COSIM_ROOT "$HDVP_REPO_ROOT"
_hdvp_set_default SIM_DIR "$HDVP_REPO_ROOT/sim"
_hdvp_set_default LINUX_DRIVER_DIR "$HDVP_REPO_ROOT/linux-driver"
_hdvp_set_default SHARED_DIR "$HDVP_REPO_ROOT/shared"
_hdvp_set_default PROTO_DIR "$HDVP_REPO_ROOT/proto"
_hdvp_set_default DOCS_DIR "$HDVP_REPO_ROOT/docs"
_hdvp_set_default TOOLS_DIR "$HDVP_REPO_ROOT/tools"

_hdvp_set_default QEMU_SRC "$HDVP_REPO_ROOT/third_party/qemu"
_hdvp_set_default QEMU_WORKTREE "$HDVP_REPO_ROOT/build/qemu"
_hdvp_set_default QEMU_BIN "$QEMU_WORKTREE/build/qemu-system-aarch64"
_hdvp_set_default OT_DIR "$HDVP_REPO_ROOT/third_party/opentitan"
_hdvp_set_default LINUX_SRC "$HDVP_DEPS_ROOT/linux"
_hdvp_set_default BUILDROOT_SRC "$HDVP_DEPS_ROOT/buildroot"

_hdvp_set_default BUILD_ROOT "$HDVP_BUILD_ROOT"
_hdvp_set_default LINUX_BUILD "$BUILD_ROOT/linux-release"
_hdvp_set_default LINUX_KASAN_BUILD "$BUILD_ROOT/linux-kasan"
_hdvp_set_default LINUX_LOCKDEP_BUILD "$BUILD_ROOT/linux-lockdep"
_hdvp_set_default TOOLCHAIN_ROOT "$BUILD_ROOT/toolchain-aarch64"
_hdvp_set_default LINUX_TEST_DIR "$BUILD_ROOT/initramfs"
_hdvp_set_default VERILATOR "$HDVP_DEPS_ROOT/verilator-5.038/bin/verilator"
_hdvp_set_default UVM_CACHE_DIR "$BUILD_ROOT/verilator/cache"
# VCS/UVM source is an optional external dependency; do not fabricate it.
_hdvp_set_default UVM_SRC ""

_hdvp_set_default EVIDENCE_ROOT "$HDVP_EVIDENCE_ROOT"
_hdvp_set_default EVIDENCE_BASELINE "$EVIDENCE_ROOT/baseline"
_hdvp_set_default EVIDENCE_REGRESSION "$EVIDENCE_ROOT/regression"

_hdvp_ldlld_default=""
if command -v ld.lld >/dev/null 2>&1; then
  _hdvp_ldlld_default="$(command -v ld.lld)"
elif [ -x "$HDVP_DEPS_ROOT/bin/ld.lld" ]; then
  _hdvp_ldlld_default="$HDVP_DEPS_ROOT/bin/ld.lld"
fi
_hdvp_set_default LD_LLD "$_hdvp_ldlld_default"

# Idempotent PATH / library path additions (tracked for cross-root revoke).
_hdvp_add_path_entry "$TOOLCHAIN_ROOT/usr/bin" prepend
_hdvp_add_path_entry "$HDVP_REPO_ROOT/scripts" append
_hdvp_add_path_entry "$HDVP_DEPS_ROOT/verilator-5.038/bin" append
_hdvp_add_ld_entry "$TOOLCHAIN_ROOT/usr/lib/x86_64-linux-gnu"

_hdvp_serialize_auto=""
if [ "${#_hdvp_new_auto[@]}" -gt 0 ]; then
  while IFS= read -r _hdvp_k; do
    [ -n "$_hdvp_k" ] || continue
    if [ -n "$_hdvp_serialize_auto" ]; then _hdvp_serialize_auto+=$'\n'; fi
    _hdvp_serialize_auto+="$_hdvp_k=${_hdvp_new_auto[$_hdvp_k]}"
  done < <(printf '%s\n' "${!_hdvp_new_auto[@]}" | LC_ALL=C sort)
fi
HDVP_ENV_AUTO_DEFAULTS="$_hdvp_serialize_auto"
export HDVP_ENV_AUTO_DEFAULTS

_hdvp_serialize_path=""
for _hdvp_e in "${_hdvp_new_path[@]}"; do
  if [ -n "$_hdvp_serialize_path" ]; then _hdvp_serialize_path+=$'\n'; fi
  _hdvp_serialize_path+="$_hdvp_e"
done
HDVP_ENV_AUTO_PATH="$_hdvp_serialize_path"
export HDVP_ENV_AUTO_PATH

_hdvp_serialize_ld=""
for _hdvp_e in "${_hdvp_new_ld[@]}"; do
  if [ -n "$_hdvp_serialize_ld" ]; then _hdvp_serialize_ld+=$'\n'; fi
  _hdvp_serialize_ld+="$_hdvp_e"
done
HDVP_ENV_AUTO_LD="$_hdvp_serialize_ld"
export HDVP_ENV_AUTO_LD
HDVP_ENV_ROOT="$_hdvp_env_dir"
export HDVP_ENV_ROOT
HDVP_ENV_PROVENANCE_VERSION="2"
export HDVP_ENV_PROVENANCE_VERSION

unset -f _hdvp_set_default _hdvp_path_record _hdvp_ld_record _hdvp_path_has _hdvp_ld_has \
         _hdvp_add_path_entry _hdvp_add_ld_entry _hdvp_env_fail 2>/dev/null || true
unset _hdvp_env_self _hdvp_env_dir _hdvp_prev_origin _hdvp_prev_version _hdvp_cross_root \
      _hdvp_old_auto _hdvp_old_path _hdvp_old_ld _hdvp_new_auto _hdvp_new_path _hdvp_new_ld \
      _hdvp_rec _hdvp_k _hdvp_v _hdvp_e _hdvp_part _hdvp_parts _hdvp_drop \
      _hdvp_repo_phys _hdvp_default_ws _hdvp_ws_phys \
      _hdvp_ldlld_default _hdvp_serialize_auto _hdvp_serialize_path _hdvp_serialize_ld 2>/dev/null || true
