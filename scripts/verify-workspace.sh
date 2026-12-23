#!/usr/bin/env bash
# Verify the Hybrid-DV-Platform workspace and (with --full) its fast
# functional regression slice.  Portable checks require only the repository;
# host-local dependencies/artifacts that are not built yet are reported
# UNVERIFIED, while mismatches/conflicts are FAIL.
# Usage: scripts/verify-workspace.sh [--full] [--evidence-dir DIR] [--no-host-checks] [-q]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"

FULL=0
EVID_DIR=""
HOST_CHECKS="${HDVP_HOST_CHECKS:-${WORKSPACE_HOST_CHECKS:-1}}"
QUIET=0
while [ $# -gt 0 ]; do
  case "$1" in
    --full) FULL=1; shift ;;
    --evidence-dir) EVID_DIR="${2:?missing value}"; shift 2 ;;
    --no-host-checks) HOST_CHECKS=0; shift ;;
    -q|--quiet) QUIET=1; shift ;;
    -h|--help) echo "Usage: scripts/verify-workspace.sh [--full] [--evidence-dir DIR] [--no-host-checks] [-q]"; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ -n "${HDVP_LOCAL_CONFIG:-}" ] && [ -r "$HDVP_LOCAL_CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$HDVP_LOCAL_CONFIG"
fi
[ -n "${LOCAL_QEMU_PIN:-}" ] || LOCAL_QEMU_PIN=3e0bcba1ca7d6607ca49a988d165f052a3a53323
[ -n "${LOCAL_OT_PIN:-}" ] || LOCAL_OT_PIN=7433c2bb5a488beddffcacf15f821bd194cc60f0
[ -n "${LOCAL_LINUX_HEAD:-}" ] || LOCAL_LINUX_HEAD=d74658b96e25068f71203c4be3d2c2c827f8b10c
[ -n "${LOCAL_BASELINE_COMMIT:-}" ] || LOCAL_BASELINE_COMMIT=6dad23687b7fbce6429ae3d9c3bf665e6a66a39c

PASS=0 FAIL=0 UNVER=0
ok() { PASS=$((PASS+1)); [ "$QUIET" = 1 ] || echo "PASS  $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $*" >&2; }
unv() { UNVER=$((UNVER+1)); [ "$QUIET" = 1 ] || echo "UNVERIFIED  $*"; }
section() { [ "$QUIET" = 1 ] || echo; [ "$QUIET" = 1 ] || echo "== $* =="; }
check_existing() { # desc path
  if [ -e "$2" ]; then ok "$1: $2"; else unv "not built/configured: $1 ($2)"; fi
}
check_expected_sha() { # desc path expected
  local d="$1" p="$2" want="$3"
  [ -n "$want" ] || { unv "$d expected SHA not configured"; return; }
  if [ ! -e "$p" ]; then unv "$d missing ($p)"; return; fi
  local got; got="$(sha256sum "$p" | awk '{print $1}')"
  if [ "$got" = "$want" ]; then ok "$d SHA-256 matches $want"; else bad "$d SHA-256 mismatch: got=$got want=$want ($p)"; fi
}

section "Repository and environment anchors"
if [ -d "$HDVP_WORKSPACE_ROOT" ]; then ok "workspace root exists: $HDVP_WORKSPACE_ROOT"; else bad "workspace root missing: $HDVP_WORKSPACE_ROOT"; fi
if [ "$HDVP_REPO_ROOT" = "$REPO_ROOT" ]; then ok "env.sh HDVP_REPO_ROOT matches repository physical root"; else bad "HDVP_REPO_ROOT mismatch: $HDVP_REPO_ROOT vs $REPO_ROOT"; fi
if [ "${HDVP_ENV_PROVENANCE_VERSION:-}" = 2 ]; then ok "HDVP env provenance version=2"; else bad "HDVP env provenance missing/unsupported: ${HDVP_ENV_PROVENANCE_VERSION:-unset}"; fi
for legacy in UVM_ENV_ROOT UVM_ENV_PROVENANCE_VERSION UVM_ROOT HANDOFF_ROOT; do
  if [ -n "${!legacy:-}" ]; then bad "legacy workspace variable leaked: $legacy=${!legacy}"; else ok "legacy workspace variable unset: $legacy"; fi
done
if git -C "$REPO_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
  ok "repository is a git checkout"
  cur_branch="$(git -C "$REPO_ROOT" rev-parse --abbrev-ref HEAD 2>/dev/null || echo detached)"
  cur_head="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || true)"
  ok "git branch=$cur_branch HEAD=$cur_head"
  dirty_tree="$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null || true)"
  if [ -z "$dirty_tree" ]; then
    ok "git working tree clean"
  elif [ "$dirty_tree" = " M docs/TODO.md" ] && grep -q 'HDVP-AXI' "$REPO_ROOT/docs/TODO.md" 2>/dev/null; then
    ok "git working tree has only the preserved uncommitted HDVP-AXI planning in docs/TODO.md"
  else
    bad "git working tree has uncommitted/untracked files"
  fi
  if git -C "$REPO_ROOT" cat-file -e "$LOCAL_BASELINE_COMMIT^{commit}" 2>/dev/null; then
    ok "baseline commit present in repository: $LOCAL_BASELINE_COMMIT"
  else
    bad "baseline commit missing: $LOCAL_BASELINE_COMMIT"
  fi
else
  bad "repository is not a git checkout: $REPO_ROOT"
fi

section "Source files and old-workspace independence"
for rel in env.sh Makefile .gitignore .gitmodules patches/qemu.patch scripts/prepare-qemu.sh \
           scripts/repo-env.sh scripts/check-env.sh scripts/verify-workspace.sh \
           shared/bridge_abi.h shared/bridge_client.c shared/bridge_client.h \
           sim/Makefile sim/bridge/dpi_bridge.c sim/run_dma_verilator_qemu.sh \
           linux-driver/vcore_dma.c linux-driver/init.c linux-driver/run_linux_dma_test.sh \
           linux-driver/tests/run_kdma14_15_acceptance.sh \
           proto/opentitan_dma/rtl_files.txt; do
  if [ -f "$REPO_ROOT/$rel" ]; then ok "source present: $rel"; else bad "missing source: $rel"; fi
done
# Scan runtime code/config for legacy absolute workspace paths or implicit
# handoff roots (docs/fixtures are historical and excluded).  The legacy root
# is host-local configuration, never hardcoded in the repository.
legacy_hits=""
if [ -n "${LOCAL_LEGACY_WORKSPACE_ROOT:-}" ]; then
  legacy_hits="$(cd "$REPO_ROOT" && git grep -nF "$LOCAL_LEGACY_WORKSPACE_ROOT" -- \
    '*.sh' '*.py' 'Makefile' '*.mk' 'env.sh' 'sim/**' 'linux-driver/**' 'proto/**' 'scripts/**' \
    ':!*.uart.log' 2>/dev/null || true)"
fi
if [ -z "$legacy_hits" ]; then
  ok "no legacy absolute workspace path references in runtime code"
else
  bad "legacy path references found in runtime code:"
  printf '%s\n' "$legacy_hits" >&2
fi
# env.sh/check-env.sh/verify-workspace.sh/test-workspace-isolation.sh
# intentionally name legacy variables in rejection guards; scan functional
# runtime entry points for actual implicit handoff-root usage.
handoff_hits="$(cd "$REPO_ROOT" && git grep -nF 'HANDOFF_ROOT' -- \
  'sim/**' 'linux-driver/**' 'proto/**' 'Makefile' ':!*.uart.log' 2>/dev/null || true)"
if [ -z "$handoff_hits" ]; then
  ok "no implicit HANDOFF_ROOT references in runtime code"
else
  bad "HANDOFF_ROOT references found in runtime code:"
  printf '%s\n' "$handoff_hits" >&2
fi

section "Git submodules"
for pair in "qemu:$LOCAL_QEMU_PIN" "opentitan:$LOCAL_OT_PIN"; do
  name="${pair%%:*}"; want="${pair#*:}"
  path="$REPO_ROOT/third_party/$name"
  if [ ! -e "$path/.git" ] && [ ! -f "$path/.git" ]; then
    bad "submodule not initialized: $path"
    continue
  fi
  got="$(git -C "$path" rev-parse HEAD 2>/dev/null || true)"
  if [ "$got" = "$want" ]; then ok "submodule $name pinned at $got"; else bad "submodule $name pin mismatch: got=$got want=$want"; fi
  idx="$(git -C "$REPO_ROOT" rev-parse ":third_party/$name" 2>/dev/null || true)"
  if [ "$idx" = "$want" ]; then ok "submodule $name gitlink matches $want"; else bad "submodule $name gitlink mismatch: index=$idx"; fi
  if [ -z "$(git -C "$path" status --porcelain 2>/dev/null)" ]; then ok "submodule $name clean"; else bad "submodule $name dirty"; fi
done

section "Shared ABI, QEMU patch and worktree"
for f in bridge_abi.h bridge_client.c bridge_client.h; do
  check_existing "shared/$f" "$HDVP_REPO_ROOT/shared/$f"
done
if [ -f "$HDVP_REPO_ROOT/patches/qemu.patch" ]; then
  ok "QEMU patch present ($(wc -l < "$HDVP_REPO_ROOT/patches/qemu.patch") lines)"
else
  bad "missing patches/qemu.patch"
fi
if [ -d "$QEMU_WORKTREE" ] && [ -d "$QEMU_WORKTREE/.git" ]; then
  ok "QEMU worktree present: $QEMU_WORKTREE"
  wt_head="$(git -C "$QEMU_WORKTREE" rev-parse HEAD 2>/dev/null || true)"
  if [ "$wt_head" = "$LOCAL_QEMU_PIN" ]; then ok "QEMU worktree base $wt_head"; else bad "QEMU worktree base mismatch: $wt_head"; fi
  if git -C "$QEMU_WORKTREE" apply --reverse --check "$HDVP_REPO_ROOT/patches/qemu.patch" >/dev/null 2>&1; then
    ok "patches/qemu.patch is fully applied in QEMU worktree"
  else
    bad "patches/qemu.patch reverse-check failed in QEMU worktree"
  fi
  for f in hw/misc/bridge_abi.h hw/misc/bridge_client.c hw/misc/bridge_client.h \
           include/hw/misc/bridge_abi.h include/hw/misc/bridge_client.h; do
    target="$QEMU_WORKTREE/$f"
    base="${f##*/}"
    if [ -L "$target" ] && [ "$target" -ef "$HDVP_REPO_ROOT/shared/$base" ]; then
      ok "QEMU worktree bridge link resolves to repo shared/$base: $f"
    else
      bad "QEMU worktree bridge link missing/not pointing to repo shared/$base: $f"
    fi
  done
  if [ -x "$QEMU_BIN" ]; then ok "QEMU binary executable: $QEMU_BIN"; else unv "QEMU binary not built: $QEMU_BIN"; fi
  check_expected_sha "QEMU binary" "$QEMU_BIN" "${LOCAL_QEMU_BIN_SHA:-}"
else
  unv "QEMU worktree not prepared: $QEMU_WORKTREE"
  unv "QEMU binary not built: $QEMU_BIN"
fi

section "OpenTitan RTL"
rtl_list="$HDVP_REPO_ROOT/proto/opentitan_dma/rtl_files.txt"
if [ -f "$rtl_list" ]; then
  total="$(grep -cve '^[[:space:]]*$' "$rtl_list" || true)"
  present=0
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ -f "$OT_DIR/$line" ] && present=$((present+1))
  done < "$rtl_list"
  if [ "$total" -gt 0 ] && [ "$present" = "$total" ]; then
    ok "OpenTitan RTL list $present/$total files present under $OT_DIR"
  else
    bad "OpenTitan RTL missing files: $present/$total under $OT_DIR"
  fi
else
  bad "missing OpenTitan RTL list: $rtl_list"
fi

section "External dependencies and Linux assets"
if [ -d "$LINUX_SRC" ] && git -C "$LINUX_SRC" rev-parse --git-dir >/dev/null 2>&1; then
  lh="$(git -C "$LINUX_SRC" rev-parse HEAD 2>/dev/null || true)"
  if [ "$lh" = "$LOCAL_LINUX_HEAD" ]; then ok "Linux source pinned at $lh ($LINUX_SRC)"; else bad "Linux source commit mismatch: got=$lh want=$LOCAL_LINUX_HEAD"; fi
else
  unv "Linux source not present: $LINUX_SRC"
fi
for prof in LINUX_BUILD LINUX_KASAN_BUILD LINUX_LOCKDEP_BUILD; do
  O="${!prof}"
  check_existing "$prof Image" "$O/arch/arm64/boot/Image"
  check_existing "$prof config" "$O/.config"
  check_existing "$prof dmatest.ko" "$O/drivers/dma/dmatest.ko"
done
check_expected_sha "release Image" "$LINUX_BUILD/arch/arm64/boot/Image" "${LOCAL_LINUX_RELEASE_IMAGE_SHA:-}"
check_expected_sha "KASAN Image" "$LINUX_KASAN_BUILD/arch/arm64/boot/Image" "${LOCAL_LINUX_KASAN_IMAGE_SHA:-}"
check_expected_sha "lockdep Image" "$LINUX_LOCKDEP_BUILD/arch/arm64/boot/Image" "${LOCAL_LINUX_LOCKDEP_IMAGE_SHA:-}"
if [ -x "$TOOLCHAIN_ROOT/usr/bin/aarch64-linux-gnu-gcc" ]; then
  ok "AArch64 toolchain: $TOOLCHAIN_ROOT/usr/bin/aarch64-linux-gnu-gcc"
else
  unv "AArch64 toolchain missing: $TOOLCHAIN_ROOT"
fi
if [ -x "$VERILATOR" ]; then
  ok "Verilator: $VERILATOR ($("$VERILATOR" --version 2>/dev/null | head -1))"
else
  unv "Verilator missing: $VERILATOR"
fi
model="$UVM_CACHE_DIR/qemu-sv-vcore/dma/Vdma_qemu_tb"
if [ -x "$model" ]; then ok "Verilator DMA model executable: $model"; else unv "Verilator DMA model not built: $model"; fi
check_expected_sha "Verilator DMA model" "$model" "${LOCAL_VERILATOR_MODEL_SHA:-}"
check_existing "DTB" "$LINUX_TEST_DIR/vcore.dtb"
if [ -f "$LINUX_TEST_DIR/initramfs-linux.cpio.gz" ]; then
  ok "initramfs present: $LINUX_TEST_DIR/initramfs-linux.cpio.gz"
  if [ -f "$LINUX_TEST_DIR/init" ] && grep -aq 'SNAP phase=' "$LINUX_TEST_DIR/init" && \
     grep -aq 'uart_drain' "$LINUX_TEST_DIR/init"; then
    ok "init binary contains SNAP and uart_drain markers"
  else
    bad "init binary missing or lacks SNAP/uart_drain markers: $LINUX_TEST_DIR/init"
  fi
else
  unv "initramfs not built: $LINUX_TEST_DIR/initramfs-linux.cpio.gz"
fi
check_expected_sha "initramfs" "$LINUX_TEST_DIR/initramfs-linux.cpio.gz" "${LOCAL_INITRAMFS_SHA:-}"
for c in clang ld.lld ninja dtc fdtput cpio gzip timeout flock; do
  if command -v "$c" >/dev/null 2>&1; then ok "tool $c: $(command -v "$c")"; else bad "required tool missing: $c"; fi
done

section "PI entry and legacy access"
if [ -n "${LOCAL_LEGACY_PI_DIR:-}" ] && [ -d "$LOCAL_LEGACY_PI_DIR" ]; then
  pi_dir="$LOCAL_LEGACY_PI_DIR"
  for pair in "workspace:$HDVP_REPO_ROOT" "build:$HDVP_BUILD_ROOT" "pi:$HDVP_REPO_ROOT"; do
    name="${pair%%:*}"; want="${pair#*:}"
    p="$pi_dir/$name"
    if [ -L "$p" ] && [ -d "$want" ] && [ "$p" -ef "$want" ]; then
      ok "PI entry $name -> new workspace target ($want)"
    elif [ -e "$p" ] || [ -L "$p" ]; then
      bad "PI entry $name does not resolve to expected new target: $p -> $(readlink "$p" 2>/dev/null || echo non-symlink) (want $want)"
    else
      unv "PI entry not switched yet: $p"
    fi
  done
  for pair in "legacy-workspace:${LOCAL_LEGACY_PI_WORKSPACE_TARGET:-}" "legacy-build:${LOCAL_LEGACY_PI_BUILD_TARGET:-}" "legacy-pi:${LOCAL_LEGACY_PI_TARGET:-}"; do
    name="${pair%%:*}"; want="${pair#*:}"
    [ -n "$want" ] || { unv "legacy PI target for $name not configured"; continue; }
    p="$pi_dir/$name"
    if [ -L "$p" ] && [ -e "$p" ]; then ok "legacy PI access $name -> $want"; else unv "legacy PI link missing: $p"; fi
  done
  if [ -f "$pi_dir/PROJECT.md" ] && grep -q '^# Hybrid-DV-Platform PI Project' "$pi_dir/PROJECT.md"; then
    ok "PI PROJECT.md points at Hybrid-DV-Platform"
    if grep -q 'usage convention' "$pi_dir/PROJECT.md" && grep -q 'not filesystem-enforced' "$pi_dir/PROJECT.md"; then
      ok "PI PROJECT.md documents legacy access as convention-only (permissions unchanged)"
    else
      bad "PI PROJECT.md lacks convention-only read-only clarification: $pi_dir/PROJECT.md"
    fi
  else
    unv "PI PROJECT.md not installed: $pi_dir/PROJECT.md"
  fi
  if [ -f "$pi_dir/pi-context.env" ] && grep -q "HDVP_REPO_ROOT=\"$HDVP_REPO_ROOT\"" "$pi_dir/pi-context.env" 2>/dev/null; then
    ok "PI context config points at $HDVP_REPO_ROOT"
  else
    unv "PI pi-context.env not installed"
  fi
else
  unv "PI directory not configured/present (LOCAL_LEGACY_PI_DIR='${LOCAL_LEGACY_PI_DIR:-}')"
fi

section "Read-only legacy evidence baselines"
if [ "$HOST_CHECKS" = 1 ] && [ -n "${LOCAL_LEGACY_EVIDENCE_ROOT:-}" ] && [ -n "${LOCAL_LEGACY_EVIDENCE_SPECS+x}" ]; then
  for spec in "${LOCAL_LEGACY_EVIDENCE_SPECS[@]}"; do
    name="${spec%%|*}"; want="${spec#*|}"
    d="$LOCAL_LEGACY_EVIDENCE_ROOT/$name"
    m="$d/EVIDENCE-MANIFEST.sha256"
    if [ ! -d "$d" ] || [ ! -f "$m" ]; then
      unv "legacy evidence manifest missing: $d"
      continue
    fi
    if [ -n "$want" ]; then
      got="$(sha256sum "$m" | awk '{print $1}')"
      if [ "$got" = "$want" ]; then ok "legacy manifest file SHA unchanged: $d"; else bad "legacy manifest file SHA changed: $d got=$got want=$want"; fi
    fi
    if (cd "$d" && sha256sum -c --quiet EVIDENCE-MANIFEST.sha256) >/dev/null 2>&1; then
      ok "legacy evidence manifest PASS: $d"
    else
      bad "legacy evidence manifest FAIL: $d"
    fi
  done
else
  unv "legacy evidence host checks not configured/disabled"
fi
if [ "$HOST_CHECKS" = 1 ] && [ -n "${LOCAL_LEGACY_WORKSPACE_ROOT:-}" ] && [ -d "$LOCAL_LEGACY_WORKSPACE_ROOT" ]; then
  if [ -z "$(cd "$REPO_ROOT" && git grep -nF "$LOCAL_LEGACY_WORKSPACE_ROOT" -- '*.sh' '*.py' 'Makefile' '*.mk' 'env.sh' 'sim/**' 'linux-driver/**' 'proto/**' 'scripts/**' ':!*.uart.log' 2>/dev/null || true)" ]; then
    ok "no runtime code references legacy workspace root $LOCAL_LEGACY_WORKSPACE_ROOT"
  else
    bad "runtime code references legacy workspace root $LOCAL_LEGACY_WORKSPACE_ROOT"
  fi
else
  unv "legacy workspace root path check skipped"
fi

if [ "$FULL" = 1 ]; then
  section "Full verification regression (fresh evidence directory)"
  if [ -z "$EVID_DIR" ]; then
    mkdir -p "$EVIDENCE_REGRESSION"
    EVID_DIR="$(mktemp -d "$EVIDENCE_REGRESSION/hdvp-verify-$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
  else
    case "$EVID_DIR" in
      ""|"/"|"."|"..") echo "ERROR: unsafe evidence dir: $EVID_DIR" >&2; exit 2 ;;
    esac
    if [ -e "$EVID_DIR" ]; then
      [ -d "$EVID_DIR" ] || { echo "ERROR: evidence dir exists and is not a directory: $EVID_DIR" >&2; exit 2; }
      if [ -n "$(ls -A "$EVID_DIR" 2>/dev/null)" ]; then
        echo "ERROR: evidence dir exists and is non-empty, refusing to overwrite: $EVID_DIR" >&2; exit 2
      fi
    fi
    mkdir -p "$EVID_DIR"
  fi
  echo "evidence_dir=$EVID_DIR"
  if (make -C "$REPO_ROOT" check) >"$EVID_DIR/make-check.log" 2>&1; then
    ok "make check (bridge selftest + log validator 88 cases) PASS"
  else
    bad "make check FAIL (see $EVID_DIR/make-check.log)"
  fi
  if (cd "$SIM_DIR" && python3 tests/run_tests.py --case ABI-SELFTEST-01 --case ABI-NEG-01 \
        --case ABI-ORDER-01 --case BRIDGE-RESTART-01 --case BRIDGE-LIFECYCLE-01 \
        --case SMOKE-CHECKS-01 --case AXI-PROXY-MT-01) >"$EVID_DIR/l0.log" 2>&1; then
    if grep -q 'functional summary: 7/7 PASS' "$EVID_DIR/l0.log"; then
      ok "L0 7/7 PASS"
    else
      bad "L0 summary not 7/7 (see $EVID_DIR/l0.log)"
    fi
  else
    bad "L0 command FAIL (see $EVID_DIR/l0.log)"
  fi
  if OUTDIR="$EVID_DIR/validator-negatives" bash "$LINUX_DRIVER_DIR/tests/test_log_validator.sh" >"$EVID_DIR/validator.log" 2>&1; then
    ok "log validator self-test PASS (88 cases)"
  else
    bad "log validator self-test FAIL (see $EVID_DIR/validator.log)"
  fi
  for target in dma-guard-verilator-qemu dma-verilator-qemu dma-vplan-verilator-qemu dma-route-verilator dma-sram-verilator-qemu; do
    log="$EVID_DIR/$target.log"
    if (cd "$SIM_DIR" && make "$target") >"$log" 2>&1; then
      ok "make $target PASS"
    else
      bad "make $target FAIL (see $log)"
    fi
  done
  mkdir -p "$EVID_DIR/linux-dma-default"
  if LOGDIR="$EVID_DIR/linux-dma-default" "$LINUX_DRIVER_DIR/run_linux_dma_test.sh" >"$EVID_DIR/linux-dma-default.log" 2>&1; then
    ok "Linux DMA default dmatest PASS"
  else
    bad "Linux DMA default dmatest FAIL (see $EVID_DIR/linux-dma-default.log)"
  fi
fi

echo
echo "== verify-workspace summary: PASS=$PASS FAIL=$FAIL UNVERIFIED=$UNVER =="
[ "$FAIL" = 0 ]
