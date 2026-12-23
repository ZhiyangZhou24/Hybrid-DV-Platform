# Shared helper for repository entry scripts.
# Source this file, then call: hdvp_load_repo_env "<physical repo root>"
# It loads only the env.sh belonging to this repository; the legacy UVM env
# and incomplete/mismatched HDVP provenance are rejected by env.sh itself.

hdvp_load_repo_env() {
  local repo="${1:-}"
  local envf repo_phys
  [ -n "$repo" ] || { echo "ERROR: hdvp_load_repo_env: missing repo root" >&2; return 1; }
  [ -d "$repo" ] || { echo "ERROR: hdvp_load_repo_env: no such repo root: $repo" >&2; return 1; }
  repo_phys="$(cd "$repo" && pwd -P)"
  envf="$repo_phys/env.sh"
  [ -f "$envf" ] || { echo "ERROR: missing workspace environment: $envf" >&2; return 1; }
  # shellcheck source=/dev/null
  source "$envf" || return 1
  if [ "${HDVP_REPO_ROOT:-}" != "$repo_phys" ]; then
    echo "ERROR: loaded HDVP_REPO_ROOT=${HDVP_REPO_ROOT:-unset} does not match script repository $repo_phys" >&2
    return 1
  fi
  return 0
}
