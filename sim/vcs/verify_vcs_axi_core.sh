#!/usr/bin/env bash
# CORE-04 VCS/UVM entry: compile/run qemu_soc UVM test + C peer.
# If VCS or UVM source/license is unavailable, records BLOCKED (exit 0 unless
# VCS_REQUIRE=1) and leaves an explicit independent pending item; never fakes a
# VCS pass with Verilator.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/../.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
LOGDIR="${VCS_AXI_CORE_LOG:-${TMPDIR:-/tmp}/hdvp-vcs-axi-core-logs}"
SEED="${VCS_AXI_CORE_SEED:-1}"
# Negative-test override only: default is the checked-in peer source.
PEER_SRC="${VCS_AXI_CORE_PEER_SRC:-sim/vcs/axi_core_vcs_peer.c}"
mkdir -p "$LOGDIR"
: > "$LOGDIR/vcs-axi-core.log"
# CORE-R1-03 static startup/compile/DPI checks run even when VCS is absent.
set +e
python3 "$REPO_ROOT/sim/vcs/check_uvm_startup_static.py" --self-test \
  > "$LOGDIR/vcs-static.log" 2>&1
static_rc=$?
set -e
cat "$LOGDIR/vcs-static.log" | tee -a "$LOGDIR/vcs-axi-core.log"
if [ "$static_rc" != 0 ]; then
  echo "VCS_AXI_CORE: FAIL static_startup_rc=$static_rc" | tee -a "$LOGDIR/vcs-axi-core.log" >&2
  exit 1
fi
find_vcs() {
  if [ -n "${VCS_BIN:-}" ] && [ -x "$VCS_BIN" ]; then echo "$VCS_BIN"; return 0; fi
  command -v vcs 2>/dev/null || return 1
}
find_uvm() {
  local d
  for d in "${UVM_SRC:-}" "${VCS_HOME:-}/etc/uvm" "${VCS_HOME:-}/etc/uvm-1.2" \
           "${HDVP_DEPS_ROOT:-$REPO_ROOT/../deps}/uvm/src" \
           "${HDVP_DEPS_ROOT:-$REPO_ROOT/../deps}/uvm"; do
    [ -n "$d" ] || continue
    if [ -f "$d/uvm_pkg.sv" ] || [ -f "$d/src/uvm_pkg.sv" ]; then
      echo "$d"
      return 0
    fi
  done
  return 1
}
blocked() {
  local why="$1"
  {
    echo "VCS_AXI_CORE: BLOCKED ($why)"
    echo "static_checks=VCS_AXI_CORE_STATIC PASS (time-zero config_db/run_test, delayed init/READY init_done, filelist, DPI link command)"
    echo "pending_items:"
    echo "  - VCS version/command/result record (double-direction access, IRQ, reset, exit)"
    echo "  - real VCS compile of sim/vcs/axi_core_vcs.f + DPI link (sim/bridge/dpi_bridge.c)"
    echo "  - UVM run: axi_core_uvm_tb with uvm_testname=axi_core_uvm_test + axi_core_vcs_peer"
    echo "  - per-case result table in sim/vcs/VCS-AXI-CORE-PENDING.md"
  } | tee -a "$LOGDIR/vcs-axi-core.log"
  if [ "${VCS_REQUIRE:-0}" = 1 ]; then return 2; fi
  return 0
}
VCS_BIN="$(find_vcs || true)"
if [ -z "$VCS_BIN" ]; then blocked "vcs executable not found"; exit $?; fi
UVM_DIR="$(find_uvm || true)"
if [ -z "$UVM_DIR" ]; then blocked "UVM source not found (set UVM_SRC)"; exit $?; fi
# Support both common UVM source layouts:
#   flat:   <dir>/uvm_pkg.sv      (VCS_HOME/etc/uvm, as on this host)
#   nested: <dir>/src/uvm_pkg.sv  (legacy UVM_SRC root with src/)
if [ -f "$UVM_DIR/uvm_pkg.sv" ]; then
  UVM_PKG="$UVM_DIR/uvm_pkg.sv"
  UVM_INCDIR="$UVM_DIR"
elif [ -f "$UVM_DIR/src/uvm_pkg.sv" ]; then
  UVM_PKG="$UVM_DIR/src/uvm_pkg.sv"
  UVM_INCDIR="$UVM_DIR/src"
else
  blocked "UVM package uvm_pkg.sv not found under $UVM_DIR"
  exit $?
fi
VCS_VERSION="$("$VCS_BIN" -ID 2>&1 | head -8 | tr '\n' ';' || true)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-vcs-axi-core-XXXXXX")"
cleanup() { [ -n "${PEER_PID:-}" ] && kill "$PEER_PID" 2>/dev/null || true
            [ -n "${PEER_PID:-}" ] && wait "$PEER_PID" 2>/dev/null || true
            rm -rf "$WORK"; }
trap cleanup EXIT
cd "$REPO_ROOT"
if ! cc -std=gnu11 -O2 -Wall -Wextra -Ishared "$PEER_SRC" -o "$WORK/peer" > "$WORK/peer-build.log" 2>&1; then
  cp "$WORK/peer-build.log" "$LOGDIR/peer-build.log"
  echo "VCS_AXI_CORE: FAIL peer_compile_rc=1 (full log: $LOGDIR/peer-build.log)" | tee -a "$LOGDIR/vcs-axi-core.log" >&2
  exit 1
fi
{
  echo "VCS_AXI_CORE: RUN vcs=$VCS_BIN uvm=$UVM_DIR"
  echo "VCS_VERSION=$VCS_VERSION"
  echo "VCS_HOME=${VCS_HOME:-unset} LM_LICENSE_FILE=${LM_LICENSE_FILE:-unset} SNPSLMD_LICENSE_FILE=${SNPSLMD_LICENSE_FILE:-unset}"
  echo "UVM_DIR=$UVM_DIR UVM_PKG=$UVM_PKG UVM_INCDIR=$UVM_INCDIR"
  echo "SEED=$SEED PEER_SRC=$PEER_SRC"
  echo "COMMAND=$VCS_BIN -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps -Mdir=$WORK/csrc +incdir+$UVM_INCDIR +incdir+sim/sv +incdir+sim/tests +incdir+sim/vcs $UVM_PKG -f sim/vcs/axi_core_vcs.f sim/bridge/dpi_bridge.c -CFLAGS '-Ishared -Isim/bridge -O2' -o $WORK/simv"
} | tee "$LOGDIR/vcs-axi-core.log"
set +e
"$VCS_BIN" -full64 -sverilog -assert svaext -ntb_opts uvm -timescale=1ns/1ps \
  -Mdir="$WORK/csrc" \
  "+incdir+$UVM_INCDIR" +incdir+sim/sv +incdir+sim/tests +incdir+sim/vcs \
  "$UVM_PKG" -f sim/vcs/axi_core_vcs.f sim/bridge/dpi_bridge.c \
  -CFLAGS "-I$REPO_ROOT/shared -I$REPO_ROOT/sim/bridge -O2" \
  -o "$WORK/simv" > "$WORK/vcs-build.log" 2>&1
rc=$?
set -e
cp "$WORK/vcs-build.log" "$LOGDIR/vcs-build.log"
if [ "$rc" != 0 ]; then
  tail -100 "$WORK/vcs-build.log" | tee -a "$LOGDIR/vcs-axi-core.log" >&2
  echo "VCS_AXI_CORE: FAIL compile_rc=$rc (full log: $LOGDIR/vcs-build.log)" | tee -a "$LOGDIR/vcs-axi-core.log" >&2
  exit 1
fi
SHM="$WORK/shm"
stdbuf -oL timeout 60 "$WORK/simv" "+DPI_SHM=$SHM" "+ntb_random_seed=$SEED" \
  +UVM_TESTNAME=axi_core_uvm_test +UVM_VERBOSITY=UVM_LOW \
  > "$WORK/simv.log" 2>&1 &
SIMPID=$!
for i in $(seq 1 500); do
  grep -q 'AXI_CORE_UVM_READY' "$WORK/simv.log" 2>/dev/null && break
  kill -0 "$SIMPID" 2>/dev/null || break
  sleep 0.02
done
"$WORK/peer" "$SHM" > "$WORK/peer.log" 2>&1 &
PEER_PID=$!
set +e
wait "$SIMPID"; simrc=$?
wait "$PEER_PID"; peerrc=$?
set -e
PEER_PID=""
cp "$WORK/peer.log" "$LOGDIR/peer.log"
cp "$WORK/simv.log" "$LOGDIR/simv.log"
cat "$WORK/peer.log" "$WORK/simv.log" | tee -a "$LOGDIR/vcs-axi-core.log"
if [ "$simrc" != 0 ] || [ "$peerrc" != 0 ] ||
   ! grep -Fq 'AXI_CORE_VCS_PEER: PASS forward=3 reverse=1 irq=1 finish=0' "$WORK/peer.log" ||
   ! grep -Fq 'AXI_CORE_UVM_TEST: PASS bidirectional=1 irq=1 reset=1 finish=1' "$WORK/simv.log" ||
   ! grep -Fq 'VCORE_FINISH code=0' "$WORK/simv.log" ||
   ! grep -Eq 'UVM_ERROR[[:space:]]*:[[:space:]]*0([^0-9]|$)' "$WORK/simv.log" ||
   ! grep -Eq 'UVM_FATAL[[:space:]]*:[[:space:]]*0([^0-9]|$)' "$WORK/simv.log"; then
  echo "VCS_AXI_CORE: FAIL sim_rc=$simrc peer_rc=$peerrc marker/uvm-summary check failed (logs: $LOGDIR/simv.log $LOGDIR/peer.log)" | tee -a "$LOGDIR/vcs-axi-core.log" >&2
  exit 1
fi
echo "VCS_AXI_CORE: PASS (bidirectional access, IRQ, reset, exit; see $LOGDIR/vcs-axi-core.log)" | tee -a "$LOGDIR/vcs-axi-core.log"
