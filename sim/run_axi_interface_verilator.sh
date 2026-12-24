#!/usr/bin/env bash
# AXI2 AXI-03 interface parameter support and rejection checks (Verilator).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi-interface-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
mkdir -p "$WORK/obj"
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi_interface_tb --Mdir "$WORK/obj" -I"$HERE/sv" \
  "$HERE/tests/axi_interface_tb.sv" "$HERE/sv/axi_if.sv" -o "$WORK/interface_tb" \
  > "$WORK/build.log" 2>&1 || { tail -60 "$WORK/build.log" >&2; exit 1; }
"$WORK/interface_tb" | tee "$WORK/ok.log"
grep -q 'AXI_INTERFACE_TEST: PASS' "$WORK/ok.log"

bad_case() { # tag ADDR DATA ID expected_msg
  local tag="$1" aw="$2" dw="$3" iw="$4" msg="$5"
  "$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
    --top-module axi_bad_param_tb --Mdir "$WORK/obj-$tag" -I"$HERE/sv" \
    -GADDR_WIDTH=$aw -GDATA_WIDTH=$dw -GID_WIDTH=$iw \
    "$HERE/tests/axi_bad_param_tb.sv" "$HERE/sv/axi_if.sv" -o "$WORK/bad-$tag" \
    > "$WORK/build-$tag.log" 2>&1 || { tail -60 "$WORK/build-$tag.log" >&2; exit 1; }
  set +e
  "$WORK/bad-$tag" > "$WORK/bad-$tag.log" 2>&1
  local rc=$?
  set -e
  if [ "$rc" = 0 ] || ! grep -q "$msg" "$WORK/bad-$tag.log"; then
    echo "AXI_INTERFACE_REJECT_FAIL: $tag rc=$rc expected='$msg'" >&2
    cat "$WORK/bad-$tag.log" >&2
    exit 1
  fi
  echo "AXI_INTERFACE_REJECT: PASS $tag -> $msg"
}
bad_case bad_addr 24 64 4 "unsupported ADDR_WIDTH=24"
bad_case bad_data 32 32 4 "unsupported DATA_WIDTH=32"
bad_case bad_id 32 64 9 "unsupported ID_WIDTH=9"
# Existing non-UVM Verilator DMA harness compatibility compile (default axi_if).
"$VERILATOR" --binary --timing -Wno-fatal --top-module dma_tb -Mdir "$WORK/obj-dma" \
  -I"$HERE/sv" -I"$REPO_ROOT/third_party/opentitan/hw/ip/prim/rtl" \
  -CFLAGS "-I$REPO_ROOT/shared -I$HERE/bridge" +define+SYNTHESIS \
  $(sed "s|^|$REPO_ROOT/third_party/opentitan/|" "$REPO_ROOT/proto/opentitan_dma/rtl_files.txt") \
  "$HERE/sv/dma_tb_verilator.sv" "$HERE/bridge/dpi_bridge.c" \
  > "$WORK/dma_compat_build.log" 2>&1 || { tail -60 "$WORK/dma_compat_build.log" >&2; exit 1; }
echo "AXI_INTERFACE_TEST: PASS (default/32/64 + invalid-param rejection + legacy DMA Verilator compile)"
