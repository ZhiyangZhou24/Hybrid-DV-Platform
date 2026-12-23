#!/usr/bin/env bash
# Optional Verilator + Accellera UVM build for the existing functional suite.
# Keep generated C++ and executables outside the VCS working directory.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
# shellcheck source=../scripts/repo-env.sh
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
cd "$SCRIPT_DIR/.."
source sim/verilator_env.sh
repo="$REPO_ROOT"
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
  for src in "${HDVP_DEPS_ROOT:-$repo/../deps}"/uvm/src "$repo"/.deps/bazel/*/external/+coralnpu_deps_ext+uvm/src; do
    if [[ -f $src/uvm_pkg.sv ]]; then UVM_SRC=$src; break; fi
  done
fi
if [[ ! -f ${UVM_SRC:-}/uvm_pkg.sv ]]; then
  echo "Set UVM_SRC to the directory containing uvm_pkg.sv" >&2
  exit 1
fi
uvm=$(realpath "$UVM_SRC")
if [ -z "${OT_DIR:-}" ]; then
  OT_DIR="$REPO_ROOT/third_party/opentitan"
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
