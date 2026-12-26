#!/usr/bin/env bash
# AXI-19 real QEMU + qemu_soc multi-line IRQ acceptance (second platform config).
# Uses generated config (platform/address-map-alt.json: 2 vCPU, 128 MiB, ID8,
# 4 IRQ lines SPIs 48..51 level+edge) to build TB/guest and QEMU machine args.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$HERE/.." && pwd -P)"
source "$REPO_ROOT/scripts/repo-env.sh"
hdvp_load_repo_env "$REPO_ROOT"
source "$HERE/verilator_env.sh"
CONFIG="${1:-${AXI19_CONFIG:-$REPO_ROOT/platform/address-map-alt.json}}"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/hdvp-axi19-real-XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT
CC_A64="${CC_A64:-clang}"; LD_LLD="${LD_LLD:-ld.lld}"
resolve_exec() { local x="$1"; case "$x" in */*) printf '%s\n' "$x";; *) command -v "$x" 2>/dev/null || printf '%s\n' "$x";; esac; }
QEMU_BIN="$(realpath "${QEMU_BIN}")"
CC_A64="$(resolve_exec "$CC_A64")"; LD_LLD="$(resolve_exec "$LD_LLD")"
[ -x "$QEMU_BIN" ] && [ -x "$CC_A64" ] && [ -x "$LD_LLD" ] || {
  echo "ERROR: missing QEMU/toolchain executable" >&2; exit 1; }
mkdir -p "$WORK/generated" "$WORK/obj"
python3 "$REPO_ROOT/scripts/gen-address-map.py" --write --config "$CONFIG" \
  --out-root "$WORK/generated" > "$WORK/generate.log" 2>&1
mapfile -t PLAT_QARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" qemu-args)
mapfile -t PLAT_SVARGS < <(python3 "$REPO_ROOT/scripts/platcfg.py" --config "$CONFIG" sv-plusargs)
RAM_BYTES=$(python3 - "$REPO_ROOT" "$CONFIG" <<'PY'
import sys
sys.path.insert(0, sys.argv[1] + "/scripts")
import hdvsoc_platform as hp
cfg = hp.normalize_config(hp.load_config(sys.argv[2]))
print(hp.parse_num(cfg["qemu"]["ram_size"]))
PY
)
select_verilator "$WORK" "$REPO_ROOT"
"$VERILATOR" --binary --timing --assert -Wno-fatal --timescale 1ns/1ps \
  --top-module axi19_irq_real_tb --Mdir "$WORK/obj" \
  -I"$WORK/generated/sim/sv" -I"$REPO_ROOT/sim/sv" -I"$REPO_ROOT/sim/tests" \
  -CFLAGS "-I$WORK/generated/shared -I$REPO_ROOT/shared -I$REPO_ROOT/sim/bridge -O2" \
  "$REPO_ROOT/sim/tests/axi19_irq_real_tb.sv" \
  "$REPO_ROOT/sim/tests/axi19_irq_dut.sv" \
  "$REPO_ROOT/sim/sv/qemu_soc.sv" "$REPO_ROOT/sim/sv/qemu_axi_master.sv" \
  "$REPO_ROOT/sim/sv/qemu_axi_slave.sv" "$REPO_ROOT/sim/sv/axi_qemu_backend.sv" \
  "$REPO_ROOT/sim/bridge/dpi_bridge.c" -o "$WORK/irq_tb" > "$WORK/build.log" 2>&1 || {
    tail -120 "$WORK/build.log" >&2; exit 1; }
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$REPO_ROOT/sim/guest/start.S" -o "$WORK/start.o"
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -c "$REPO_ROOT/sim/guest/vectors.S" -o "$WORK/vectors.o"
"$CC_A64" --target=aarch64-none-elf -mstrict-align -ffreestanding -nostdlib -O2 \
  -fno-stack-protector -mgeneral-regs-only -I"$WORK/generated/shared" \
  -I"$REPO_ROOT/shared" -I"$REPO_ROOT/sim/guest" \
  -c "$REPO_ROOT/sim/guest/irq_multi_test.c" -o "$WORK/irq_guest.o"
"$LD_LLD" -T "$REPO_ROOT/sim/guest/link.ld" -o "$WORK/irq_guest.elf" \
  "$WORK/start.o" "$WORK/vectors.o" "$WORK/irq_guest.o"
SHM="$WORK/bridge.shm"; UART="$WORK/uart.log"; SVLOG="$WORK/sv.log"
META="$WORK/supervisor-meta.json"
QEMU_ARGS=(--qemu-cmd "$QEMU_BIN")
for a in "${PLAT_QARGS[@]}"; do QEMU_ARGS+=("--qemu-arg=$a"); done
QEMU_ARGS+=(--qemu-arg=-accel --qemu-arg=tcg,thread=multi
  --qemu-arg=-display --qemu-arg=none --qemu-arg=-monitor --qemu-arg=none
  --qemu-arg=-kernel --qemu-arg="$WORK/irq_guest.elf"
  --qemu-arg=-serial --qemu-arg="file:$UART"
  --qemu-arg=-global --qemu-arg="axi-proxy.shm-path=$SHM"
  --qemu-arg=-global --qemu-arg=axi-proxy.reverse=on)
SV_ARGS=(--sv-cmd "$WORK/irq_tb" --sv-arg="+DPI_SHM=$SHM"
  --sv-arg="+EXPECT_RAM_BYTES=$RAM_BYTES")
for a in "${PLAT_SVARGS[@]}"; do SV_ARGS+=("--sv-arg=$a"); done
set +e
python3 "$REPO_ROOT/scripts/sim_supervisor.py" --name "axi19-real-irq" \
  "${SV_ARGS[@]}" --sv-log "$SVLOG" \
  --sv-ready-marker "AXI19_REAL_READY" --ready-timeout 20 \
  "${QEMU_ARGS[@]}" --qemu-log "$WORK/qemu.log" \
  --overall-timeout 90 --exit-grace 5 --terminate-grace 2 \
  --sv-exit-action terminate-qemu --qemu-exit-action wait-sv --drain-ms 100 \
  --meta-file "$META" --shm "$SHM" \
  --require-text "$SVLOG::AXI19_REAL_IRQ_TB: PASS" \
  --require-text "$SVLOG::VCORE_FINISH code=0" \
  --require-text "$UART::GUEST_AXI19_PASS" > "$WORK/supervisor.log" 2>&1
suprc=$?
set -e
cat "$WORK/supervisor.log" || true
cat "$SVLOG" 2>/dev/null || true
cat "$UART" 2>/dev/null || true
if [ "$suprc" != 0 ]; then
  echo "AXI19_REAL_IRQ_TEST: FAIL supervisor_rc=$suprc" >&2
  cat "$META" >&2 || true
  cat "$WORK/qemu.log" >&2 || true
  exit 1
fi
grep -Fq 'AXI19_REAL_IRQ_TB: PASS' "$SVLOG"
grep -Fq 'VCORE_FINISH code=0' "$SVLOG"
grep -Fq 'GUEST_AXI19_PASS' "$UART"
SUMMARY=$(python3 - "$REPO_ROOT" "$CONFIG" <<'PY'
import sys
sys.path.insert(0, sys.argv[1] + "/scripts")
import hdvsoc_platform as hp
cfg = hp.normalize_config(hp.load_config(sys.argv[2]))
ln = cfg["interrupts"]["lines"]
spis = ",".join(str(x["spi"]) for x in ln)
trigs = ",".join(x["trigger"] for x in ln)
print(f"profile={cfg['platform']['profile']} irq_count={len(ln)} spis={spis} triggers={trigs} "
      f"signals={ln[0]['signal']}..{ln[-1]['signal']} cpu={cfg['qemu']['cpu_count']} "
      f"ram_mib={hp.parse_num(cfg['qemu']['ram_size'])//(1024*1024)} id_bits={cfg['axi']['id_bits']}")
PY
)
echo "AXI19_REAL_IRQ_TEST: PASS ($SUMMARY)"
