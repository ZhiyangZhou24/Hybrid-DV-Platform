#!/usr/bin/env bash
# Optional Verilator + Accellera UVM build for the existing functional suite.
# Keep generated C++ and executables outside the VCS working directory.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# Load standard workspace environment only when its logical workspace resolves
# to this physical package (MIG-R1-01 package isolation; explicit env wins).
pkgroot="$(cd "$SCRIPT_DIR/.." && pwd -P)"
_uvm_workspace_env_loaded=0
_uvm_scan_dir="$SCRIPT_DIR"
for _uvm_i in 1 2 3 4 5; do
  if [ -f "$_uvm_scan_dir/env.sh" ] && grep -q "UVM/QEMU co-simulation workspace environment" "$_uvm_scan_dir/env.sh" 2>/dev/null; then
    _uvm_cosim_real="$(readlink -f "$_uvm_scan_dir/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ -n "$_uvm_cosim_real" ] && [ "$_uvm_cosim_real" = "$pkgroot" ]; then
      # shellcheck disable=SC1090
      source "$_uvm_scan_dir/env.sh"
      _uvm_workspace_env_loaded=1
      break
    fi
  fi
  _uvm_scan_dir="$(dirname "$_uvm_scan_dir")"
done
if [ "$_uvm_workspace_env_loaded" = 1 ]; then
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded
else
  if [ -n "${UVM_ENV_ROOT:-}" ]; then
    _uvm_amb_cosim="$(readlink -f "$UVM_ENV_ROOT/workspace/uvm-qemu-cosim" 2>/dev/null || true)"
    if [ "$_uvm_amb_cosim" != "$pkgroot" ]; then
      echo "ERROR: inherited workspace environment from $UVM_ENV_ROOT does not match this package ($pkgroot); start a clean shell or source this workspace's env.sh" >&2
      exit 1
    fi
  fi
  unset _uvm_scan_dir _uvm_i _uvm_cosim_real pkgroot _uvm_workspace_env_loaded _uvm_amb_cosim
fi
cd "$SCRIPT_DIR/.."
source sim/verilator_env.sh
repo=$(realpath ..)
if [ -n "${UVM_BUILD_DIR:-}" ]; then
  cache="$UVM_BUILD_DIR"
elif [ -n "${UVM_CACHE_DIR:-}" ]; then
  cache="$UVM_CACHE_DIR/qemu-sv-vcore/uvm"
else
  cache="${XDG_CACHE_HOME:-$HOME/.cache}/qemu-sv-vcore/uvm"
fi
mkdir -p "$cache/bin"
cache=$(realpath "$cache")
exec 9>"$cache/build.lock"
flock 9
select_verilator "$cache" "$repo"
if [[ -z ${UVM_SRC:-} ]]; then
  for src in "$repo"/.deps/bazel/*/external/+coralnpu_deps_ext+uvm/src; do
    if [[ -f $src/uvm_pkg.sv ]]; then UVM_SRC=$src; break; fi
  done
fi
if [[ ! -f ${UVM_SRC:-}/uvm_pkg.sv ]]; then
  echo "Set UVM_SRC to the directory containing uvm_pkg.sv" >&2
  exit 1
fi
uvm=$(realpath "$UVM_SRC")
if [ -z "${OT_DIR:-}" ]; then
  if [ -d "$repo/opentitan/hw/ip/dma" ]; then OT_DIR="$repo/opentitan"
  elif [ -d "$repo/../opentitan/hw/ip/dma" ]; then OT_DIR="$repo/../opentitan"
  else OT_DIR="$repo/opentitan"; fi
fi
ot=$(realpath "$OT_DIR")
mapfile -t rtl < <(sed "s|^|$ot/|" proto/opentitan_dma/rtl_files.txt)
make -s -C sim guest bridge/test_bridge tests/test_abi_negative tests/test_abi_order \
  tests/test_bridge_restart tests/test_bridge_lifecycle tests/test_axi_proxy_mt \
  tests/signal_mock tests/smp_responder

build_top() {
  local target=$1 file=$2 top=${2##*/} dir
  local -a opts=() files=()
  local jobs=3
  dir=$(realpath -m "$cache/$top")
  if [[ $top == tb_top || $top == tb_dma_top ]]; then jobs=4; fi
  if [[ $top == axi_checker_tb || $top == ddr_tb ]]; then
    opts=(-Isim/sv -CFLAGS "-I$PWD/shared -I$PWD/sim/bridge -O0")
  else
    opts=(-I"$uvm" -Isim/sv)
    if [[ $file == tests/* ]]; then opts+=(-Isim/tests); fi
    opts+=(+define+UVM_NO_DPI +define+UVM_VERILATOR
           -CFLAGS "-I$PWD/shared -I$PWD/sim/bridge -O0" -MAKEFLAGS "OPT_FAST=-O0 OPT_SLOW=-O0")
    files+=("$uvm/uvm_pkg.sv")
  fi
  if [[ $top == tb_dma_top ]]; then
    files+=(-I"$ot/hw/ip/prim/rtl" +define+SYNTHESIS "${rtl[@]}")
  fi
  echo "[Verilator] $top"
  "$VERILATOR" --binary -j "${JOBS:-$jobs}" --timing --assert -Wno-fatal -Wno-BLKANDNBLK \
    --timescale 1ns/1ps --top-module "$top" --Mdir "$dir" "${opts[@]}" \
    "${files[@]}" "sim/$file.sv" "$PWD/sim/bridge/dpi_bridge.c" >"$cache/$top.build.log" 2>&1 || {
      tail -n 40 "$cache/$top.build.log" >&2
      exit 1
    }
  ln -sfn "$dir/V$top" "$cache/bin/$target"
  if [[ $top == tb_top || $top == tb_dma_top ]]; then
    python3 sim/check_dpi_protos.py "$dir/V${top}__Dpi.h"
  fi
}
build_top simv sv/tb_top
build_top simv_dma sv/tb_dma_top
build_top simv_ddr sv/ddr_tb
build_top axi_checker_simv tests/axi_checker_tb
build_top signal_simv tests/signal_tb
build_top axi_master_simv tests/axi_master_tb
build_top axi_aw_w_simv tests/axi_aw_w_tb
build_top axi_uvm_simv tests/axi_uvm_tb
build_top vcore_sync_simv tests/vcore_sync_tb
exec python3 sim/tests/run_tests.py --sim-bin-dir "$cache/bin" "$@"
