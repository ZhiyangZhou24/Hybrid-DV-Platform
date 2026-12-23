#!/usr/bin/env bash
# Check the Hybrid-DV-Platform development environment (after HDVP-03 setup).
# Usage: scripts/check-env.sh [-q] [-h|--help]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"

QUIET=0
while [ $# -gt 0 ]; do
  case "$1" in
    -q|--quiet) QUIET=1; shift ;;
    -h|--help) echo "Usage: scripts/check-env.sh [-q] [-h|--help]"; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done

if [ -n "${HDVP_LOCAL_CONFIG:-}" ] && [ -r "$HDVP_LOCAL_CONFIG" ]; then
  # shellcheck disable=SC1090
  source "$HDVP_LOCAL_CONFIG"
fi

PASS=0 FAIL=0 WARN=0
ok() { PASS=$((PASS+1)); [ "$QUIET" = 1 ] || echo "PASS  $*"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL  $*" >&2; }
warn() { WARN=$((WARN+1)); [ "$QUIET" = 1 ] || echo "WARN  $*"; }
section() { [ "$QUIET" = 1 ] || echo; [ "$QUIET" = 1 ] || echo "== $* =="; }

check_path() { # desc path
  local d="$1" p="$2"
  if [ -e "$p" ]; then ok "$d: $p"; else bad "missing $d: $p"; fi
}
check_exec() { # desc path
  local d="$1" p="$2"
  if [ -x "$p" ]; then ok "$d executable: $p"; else bad "missing/unexecutable $d: $p"; fi
}
check_cmd() { # cmd
  local c="$1"
  if command -v "$c" >/dev/null 2>&1; then ok "tool $c: $(command -v "$c")"; else bad "required tool not found: $c"; fi
}
check_git_pin() { # desc repo expected
  local d="$1" r="$2" want="$3" got
  if ! git -C "$r" rev-parse --git-dir >/dev/null 2>&1; then
    bad "$d is not a git checkout: $r"; return
  fi
  got="$(git -C "$r" rev-parse HEAD 2>/dev/null || true)"
  if [ "$got" = "$want" ]; then ok "$d pin $got"; else bad "$d pin mismatch: got=$got want=$want"; fi
  if [ -z "$(git -C "$r" status --porcelain --untracked-files=no 2>/dev/null)" ]; then
    ok "$d tracked tree clean"
  else
    bad "$d tracked tree dirty"
  fi
}

section "Workspace roots"
printf 'HDVP_WORKSPACE_ROOT=%s\nHDVP_REPO_ROOT=%s\nHDVP_ENV_ROOT=%s\n' \
  "$HDVP_WORKSPACE_ROOT" "$HDVP_REPO_ROOT" "$HDVP_ENV_ROOT"
if [ -d "$HDVP_WORKSPACE_ROOT" ]; then ok "workspace root exists: $HDVP_WORKSPACE_ROOT"; else bad "workspace root missing: $HDVP_WORKSPACE_ROOT"; fi
if [ "$HDVP_REPO_ROOT" = "$(cd "$REPO_ROOT" && pwd -P)" ]; then ok "repository root matches env.sh physical root"; else bad "repository root mismatch: $HDVP_REPO_ROOT"; fi
for legacy in UVM_ENV_ROOT UVM_ENV_PROVENANCE_VERSION UVM_ROOT HANDOFF_ROOT; do
  if [ -n "${!legacy:-}" ]; then bad "legacy workspace variable is set: $legacy=${!legacy}"; else ok "legacy workspace variable unset: $legacy"; fi
done

section "Repository source"
for f in env.sh Makefile shared/bridge_abi.h shared/bridge_client.c shared/bridge_client.h \
         sim/Makefile sim/bridge/dpi_bridge.c linux-driver/vcore_dma.c linux-driver/Kbuild \
         linux-driver/init.c linux-driver/run_linux_dma_test.sh linux-driver/tests/run_kdma14_15_acceptance.sh \
         proto/opentitan_dma/rtl_files.txt patches/qemu.patch; do
  check_path "source" "$REPO_ROOT/$f"
done
check_path "OpenTitan DMA RTL" "$OT_DIR/hw/ip/dma/rtl/dma.sv"
if [ -x "$QEMU_BIN" ]; then ok "QEMU binary: $QEMU_BIN"; else bad "missing QEMU binary: $QEMU_BIN (run make prepare-qemu && make qemu)"; fi

section "Pinned third-party sources"
QEMU_PIN="${LOCAL_QEMU_PIN:-3e0bcba1ca7d6607ca49a988d165f052a3a53323}"
OT_PIN="${LOCAL_OT_PIN:-7433c2bb5a488beddffcacf15f821bd194cc60f0}"
LINUX_HEAD="${LOCAL_LINUX_HEAD:-d74658b96e25068f71203c4be3d2c2c827f8b10c}"
check_git_pin "QEMU submodule" "$HDVP_REPO_ROOT/third_party/qemu" "$QEMU_PIN"
check_git_pin "OpenTitan submodule" "$HDVP_REPO_ROOT/third_party/opentitan" "$OT_PIN"
if [ -d "$LINUX_SRC" ]; then
  check_git_pin "Linux source" "$LINUX_SRC" "$LINUX_HEAD"
else
  bad "missing Linux source: $LINUX_SRC"
fi
if [ -d "$QEMU_WORKTREE" ]; then
  if [ "$(git -C "$QEMU_WORKTREE" rev-parse HEAD 2>/dev/null || true)" = "$QEMU_PIN" ]; then
    ok "QEMU prepared worktree base $QEMU_PIN"
  else
    bad "QEMU worktree base mismatch: $QEMU_WORKTREE"
  fi
else
  bad "missing QEMU prepared worktree: $QEMU_WORKTREE"
fi

section "Build dependencies and tools"
for c in bash make cc gcc python3 git git-lfs clang ld.lld ninja dtc fdtput cpio gzip timeout flock stdbuf modinfo nm strings; do
  if [ "$c" = git-lfs ] && ! command -v git-lfs >/dev/null 2>&1; then
    warn "optional tool not found: git-lfs"
  else
    check_cmd "$c"
  fi
done
check_exec "Verilator" "$VERILATOR"
if [ -x "$VERILATOR" ]; then
  ok "Verilator version: $("$VERILATOR" --version 2>/dev/null | head -1)"
fi
check_exec "AArch64 GCC" "$TOOLCHAIN_ROOT/usr/bin/aarch64-linux-gnu-gcc"
check_path "Verilator model" "$UVM_CACHE_DIR/qemu-sv-vcore/dma/Vdma_qemu_tb"
if [ -x "$UVM_CACHE_DIR/qemu-sv-vcore/dma/Vdma_qemu_tb" ]; then
  ok "Verilator model executable present"
else
  bad "missing/unexecutable Verilator model: $UVM_CACHE_DIR/qemu-sv-vcore/dma/Vdma_qemu_tb"
fi

section "Linux images, DTB and initramfs"
for prof in LINUX_BUILD LINUX_KASAN_BUILD LINUX_LOCKDEP_BUILD; do
  O="${!prof}"
  check_path "$prof Image" "$O/arch/arm64/boot/Image"
  check_path "$prof config" "$O/.config"
  check_path "$prof dmatest.ko" "$O/drivers/dma/dmatest.ko"
done
check_path "DTB" "$LINUX_TEST_DIR/vcore.dtb"
check_path "initramfs" "$LINUX_TEST_DIR/initramfs-linux.cpio.gz"
if [ -f "$LINUX_TEST_DIR/init" ]; then
  if grep -aq 'SNAP phase=' "$LINUX_TEST_DIR/init" && grep -aq 'uart_drain' "$LINUX_TEST_DIR/init"; then
    ok "init binary contains SNAP and uart_drain markers"
  else
    bad "init binary lacks SNAP/uart_drain markers: $LINUX_TEST_DIR/init"
  fi
else
  bad "missing init binary: $LINUX_TEST_DIR/init"
fi

section "Optional VCS/UVM environment"
if command -v vcs >/dev/null 2>&1; then
  ok "VCS found: $(command -v vcs)"
else
  warn "VCS not found (VCS/UVM regression status BLOCKED/UNVERIFIED on this host)"
fi
if [ -n "${UVM_SRC:-}" ] && [ -f "$UVM_SRC/uvm_pkg.sv" ]; then
  ok "UVM source: $UVM_SRC"
else
  warn "UVM source not configured (set UVM_SRC to a directory containing uvm_pkg.sv; Verilator UVM suite blocked/unverified)"
fi

echo
echo "== check-env summary: PASS=$PASS FAIL=$FAIL WARN=$WARN =="
[ "$FAIL" = 0 ]
