#!/usr/bin/env python3
"""Functional regression runner with case metadata / traceability.

Cases cover existing L0-L3 feature checks.  Each case runs a self-contained
command, validates an explicit PASS marker, records duration and saves logs
on failure.  Run after `source ~/eda/env.sh`.
"""
import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
SIM_DIR = HERE.parent
RESULTS = HERE / "results"
sys.path.insert(0, str(SIM_DIR))
from time_observe import parse_time

CASES = [
    {
        "id": "ABI-SELFTEST-01",
        "feature": "ABI v3 init/ring/signals/time",
        "layer": "L0",
        "cmd": ["./bridge/test_bridge", "--selftest"],
        "expect": "selftest: PASS",
        "timeout": 30,
    },
    {
        "id": "ABI-NEG-01",
        "feature": "ABI v3 negative/boundary/OOR + RAM backdoor load/dump",
        "layer": "L0",
        "cmd": ["./tests/test_abi_negative"],
        "expect": "ABI_NEGATIVE_TEST: PASS",
        "timeout": 30,
    },
    {
        "id": "ABI-ORDER-01",
        "feature": "ABI v3 ordering/field passthrough/multi-dev/signals",
        "layer": "L0",
        "cmd": ["./tests/test_abi_order"],
        "expect": "abi_order: PASS",
        "timeout": 30,
    },
    {
        "id": "BRIDGE-RESTART-01",
        "feature": "BridgeClient stale-response / client restart seq isolation",
        "layer": "L0",
        "cmd": ["./tests/test_bridge_restart"],
        "expect": "BRIDGE_RESTART_TEST: PASS",
        "timeout": 30,
    },
    {
        "id": "BRIDGE-LIFECYCLE-01",
        "feature": "restart after cursor wrap / failed enqueue, cancellation, stalled dispatcher",
        "layer": "L0",
        "cmd": ["./tests/test_bridge_lifecycle"],
        "expect": "BRIDGE_LIFECYCLE: PASS",
        "timeout": 30,
    },
    {
        "id": "SMOKE-CHECKS-01",
        "feature": "reject conflicting finish/UVM summaries and incorrect DMA responses",
        "layer": "L0",
        "cmd": [sys.executable, "tests/test_smoke_checks.py"],
        "expect": "SMOKE_CHECKS: PASS",
        "timeout": 10,
    },
    {
        "id": "AXI-PROXY-MT-01",
        "feature": "multi-producer bridge client: seq/credit/backpressure/dispatch",
        "layer": "L0",
        "cmd": ["./tests/test_axi_proxy_mt"],
        "expect": "AXI_PROXY_MT: PASS",
        "timeout": 60,
    },
    {
        "id": "AXI-MASTER-01",
        "feature": "AXI master single/burst INCR-FIXED-WRAP/narrow/error",
        "layer": "L1",
        "cmd": ["./axi_master_simv"],
        "expect": "AXI_MASTER_TEST: PASS",
        "expect_all": ["AXI_MASTER_TEST: PASS", "UVM_ERROR :    0"],
        "forbid": ["AXI_PROTOCOL_ERROR"],
        "timeout": 60,
    },
    {
        "id": "AXI-UVM-01",
        "feature": "UVM monitor/scoreboard/coverage + protocol checker",
        "layer": "L1",
        "cmd": ["./axi_uvm_simv"],
        "expect": "AXI_UVM_TEST: PASS",
        "expect_all": ["AXI_UVM_TEST: PASS", "UVM_ERROR :    0", "UVM_FATAL :    0"],
        "forbid": ["AXI_PROTOCOL_ERROR"],
        "timeout": 60,
    },
    {
        "id": "AXI-AW-W-01",
        "feature": "AW/W independent progress (slave waits WVALID/early W) + monitor/checker",
        "layer": "L1",
        "cmd": ["./axi_aw_w_simv"],
        "expect": "AXI_AW_W_TEST: PASS",
        "expect_all": ["AXI_AW_W_TEST: PASS", "AXI_AW_W_SLAVE: PASS",
                       "UVM_ERROR :    0", "UVM_FATAL :    0"],
        "forbid": ["AXI_PROTOCOL_ERROR"],
        "timeout": 60,
    },
    {
        "id": "AXI-CHECKER-01",
        "feature": "protocol checker negative injection (AW stability, early and missing RLAST)",
        "layer": "L1",
        "cmd": ["./axi_checker_simv"],
        "expect": "AXI_CHECKER_NEGATIVE: PASS",
        "expect_all": ["AXI_CHECKER_NEGATIVE: PASS", "AXI_PROTOCOL_ERROR", "RLAST mismatch"],
        "timeout": 60,
    },
    {
        "id": "SIG-IF-01",
        "feature": "vcore_signal_if multi-line levels/events/short pulse",
        "layer": "L1",
        "cmd": [sys.executable, "tests/run_signal_test.py"],
        "expect": "SIGNAL SMOKE: PASS",
        "timeout": 60,
    },
    {
        "id": "VCORE-SYNC-01",
        "feature": "vcore sync monitor: addr/data/strobe pattern match -> uvm_event",
        "layer": "L1",
        "cmd": ["./vcore_sync_simv"],
        "expect": "VCORE_SYNC_TEST: PASS",
        "expect_all": ["VCORE_SYNC_TEST: PASS", "UVM_ERROR :    0"],
        "timeout": 60,
    },
    {
        "id": "RTL-DDR-01",
        "feature": "AXI slave/DDR burst/wstrb/ID/4K/DECERR/multi-region-err-RO",
        "layer": "L2",
        "cmd": ["./simv_ddr", "+DDR_MULTIREGION_TEST"],
        "expect": "DDR TEST: PASS",
        "timeout": 60,
    },
    {
        "id": "M2-SMOKE-01",
        "feature": "QEMU axi-proxy + UVM regbank + IRQ",
        "layer": "L3",
        "cmd": [sys.executable, "m2_smoke.py"],
        "expect": "M2 SMOKE: PASS",
        "timeout": 120,
    },
    {
        "id": "GUEST-SMOKE-01",
        "feature": "bare-metal guest MMIO 4B/8B and read/write sync",
        "layer": "L3",
        "cmd": [sys.executable, "guest_smoke.py"],
        "expect": "GUEST SMOKE: PASS",
        "timeout": 120,
    },
    {
        "id": "IRQ-SMOKE-01",
        "feature": "GICv3 SPI48 sync + WFI async IRQ",
        "layer": "L3",
        "cmd": [sys.executable, "irq_smoke.py"],
        "expect": "IRQ SMOKE: PASS",
        "timeout": 120,
    },
    {
        "id": "DDR-SHARE-01",
        "feature": "shared RAM QEMU <-> host consistency",
        "layer": "L2",
        "cmd": [sys.executable, "ddr_share_test.py"],
        "expect": "DDR SHARE TEST: PASS",
        "timeout": 120,
    },
    {
        "id": "QEMU-SMP-OVERLAP-01",
        "feature": "real 2-vCPU QEMU concurrent axi-proxy MMIO, reverse responses, per-core values",
        "layer": "L3",
        "cmd": [sys.executable, "tests/qemu_smp_overlap_test.py"],
        "expect": "QEMU_SMP_OVERLAP: PASS",
        "expect_all": ["QEMU_SMP_OVERLAP: PASS"],
        "forbid": ["FAIL:"],
        "timeout": 60,
    },
    {
        "id": "DMA-CSR-GUARD-01",
        "feature": "DMA CSR window limit: +0x200 alias returns DECERR, legal CSRs intact",
        "layer": "L3",
        "cmd": [sys.executable, "tests/dma_csr_guard_test.py"],
        "expect": "DMA_CSR_GUARD: PASS",
        "expect_all": ["DMA_CSR_ALIAS_CHECK: OK", "DMA_CSR_DECERR_CHECK: OK", "DMA_CSR_GUARD: PASS"],
        "forbid": ["FAIL:"],
        "timeout": 60,
    },
    {
        "id": "DMA-VPLAN-01",
        "feature": "DMA vplan CPU cases V1-V12 (memory/error/abort/stress)",
        "layer": "L3",
        "cmd": [sys.executable, "dma_smoke.py"],
        "expect": "DMA SMOKE: PASS",
        "expect_all": ["DMA SMOKE: PASS", "[guest] DMA PASS"],
        "timeout": 180,
    },
    {
        "id": "DMA-SMOKE-01",
        "feature": "OpenTitan DMA T1-T8 + UVM + QEMU",
        "layer": "L3",
        "cmd": [sys.executable, "dma_smoke.py"],
        "expect": "DMA SMOKE: PASS",
        "timeout": 180,
    },
]


def build_selected(selected):
    # These QEMU tests use host-side responders, without an SV simulator.
    host_targets = {
        "QEMU-SMP-OVERLAP-01": ["guest/smp_overlap.elf", "tests/smp_responder"],
        "DDR-SHARE-01": ["bridge/test_bridge"],
    }
    need_vcs = any(c["layer"] != "L0" and c["id"] not in host_targets for c in selected)
    targets = [
        "bridge/test_bridge", "tests/test_abi_negative", "tests/test_abi_order",
        "tests/test_bridge_restart", "tests/test_bridge_lifecycle", "tests/test_axi_proxy_mt", "tests/signal_mock",
        "vcore_sync_simv",
        "signal_simv", "axi_master_simv", "axi_uvm_simv", "axi_aw_w_simv",
        "axi_checker_simv",
        "simv_ddr", "simv", "simv_dma", "guest/guest.elf",
        "guest/irq_test.elf", "guest/dma_test.elf", "guest/dma_vplan_test.elf",
        "guest/smp_overlap.elf", "tests/smp_responder",
    ]
    if not need_vcs:
        targets = [c["cmd"][0][2:] for c in selected if c["cmd"][0].startswith("./")]
        for case in selected:
            targets.extend(host_targets.get(case["id"], []))
        targets = list(dict.fromkeys(targets))
    if not targets:
        return
    cmd = ["make", "-s"] + targets
    print(f"[build] {' '.join(cmd)}", flush=True)
    r = subprocess.run(cmd, cwd=str(SIM_DIR))
    if r.returncode != 0:
        raise SystemExit(f"build failed: rc={r.returncode}")
    if not need_vcs:
        return
    r = subprocess.run([sys.executable, "check_dpi_protos.py"],
                       cwd=str(SIM_DIR))
    if r.returncode != 0:
        raise SystemExit(f"DPI prototype check failed: rc={r.returncode}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--case", action="append", default=None,
                    help="case id (repeatable); default all")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--no-build", action="store_true")
    ap.add_argument("--sim-bin-dir", type=Path,
                    help="use prebuilt simulator executables from this directory")
    ap.add_argument("--json", default=None)
    timing = ap.add_mutually_exclusive_group()
    timing.add_argument("--quantum-ns", type=int, help="single-core time window in ns")
    timing.add_argument("--observe", action="store_true",
                        help="measure clocks in guest, IRQ and DMA smoke tests only")
    args = ap.parse_args()

    if args.list:
        for c in CASES:
            print(f"{c['id']:16s} {c['layer']:3s} {c['feature']}")
        return 0
    selected = CASES
    if args.case:
        want = set(args.case)
        selected = [c for c in CASES if c["id"] in want]
        if len(selected) != len(want):
            raise SystemExit(f"unknown case id(s): {sorted(want - {c['id'] for c in selected})}")

    if args.quantum_ns is not None and not 1000 <= args.quantum_ns <= 1000000:
        ap.error("--quantum-ns must be 1000..1000000")
    timed = args.observe or args.quantum_ns is not None
    if timed:
        supported = {"GUEST-SMOKE-01", "IRQ-SMOKE-01", "DMA-SMOKE-01", "DMA-VPLAN-01"}
        if args.case and not set(args.case) <= supported:
            ap.error("time modes require guest, IRQ or DMA smoke cases")
        selected = [c for c in selected if c["id"] in supported]
    env = os.environ.copy()
    env["VCORE_QUANTUM_NS"] = str(args.quantum_ns or 0)
    env["VCORE_OBSERVE"] = "1" if args.observe else "0"
    if args.sim_bin_dir:
        binaries = args.sim_bin_dir.resolve()
        env.update(VCORE_SIMV=str(binaries / "simv"),
                   DMA_SIMV=str(binaries / "simv_dma"),
                   SIGNAL_SIMV=str(binaries / "signal_simv"))
        # 500k RTL cycles already take ~40 s with the Verilator UVM model.
        # Leave headroom inside the unchanged 120 s case timeout.
        env.setdefault("VCORE_IRQ_UART_TIMEOUT", "75")
    elif not args.no_build:
        build_selected(selected)

    ts = time.strftime("%Y%m%d-%H%M%S")
    outdir = RESULTS / ts
    outdir.mkdir(parents=True, exist_ok=True)
    results = []
    failed = 0
    for c in selected:
        t0 = time.monotonic()
        timed_out = False
        tmpdir = None
        cmd = list(c["cmd"])
        case_env = env.copy()
        timeout = c["timeout"]
        if args.quantum_ns and c["id"] in ("DMA-SMOKE-01", "DMA-VPLAN-01"):
            # CPU buffer fills now advance millions of simulated RTL cycles.
            if args.sim_bin_dir and c["id"] == "DMA-VPLAN-01":
                timeout = 720
            case_env["VCORE_DMA_UART_TIMEOUT"] = str(timeout - 40)
        if c["id"] == "DMA-VPLAN-01":
            case_env["DMA_GUEST"] = str(SIM_DIR / "guest/dma_vplan_test.elf")
        if args.sim_bin_dir and cmd[0].startswith("./") and c["layer"] != "L0":
            cmd[0] = str(binaries / cmd[0])
        if c["id"] == "RTL-DDR-01":
            # isolated shm + 1MiB RAM file for ddr_tb
            tmpdir = tempfile.mkdtemp(prefix="vcore_ddr_")
            shm = os.path.join(tmpdir, "bridge")
            ram = os.path.join(tmpdir, "ram")
            with open(ram, "wb") as f:
                f.truncate(1024 * 1024)
            cmd += [f"+DPI_SHM={shm}", f"+DPI_RAM={ram}",
                    "+DDR_ERR_BASE=40008000", "+DDR_ERR_SIZE=1000",
                    "+DDR_ERR_RESP=2", "+DDR_RO_BASE=40009000",
                    "+DDR_RO_SIZE=1000", "+DDR_MULTIREGION_TEST"]
        try:
            p = subprocess.run(cmd, cwd=str(SIM_DIR), env=case_env,
                               capture_output=True, text=True,
                               timeout=timeout)
            out, rc = p.stdout + p.stderr, p.returncode
        except subprocess.TimeoutExpired as e:
            def _txt(x):
                if x is None:
                    return ""
                if isinstance(x, (bytes, bytearray)):
                    return x.decode(errors="replace")
                return str(x)
            out = _txt(e.stdout) + _txt(e.stderr)
            rc = -9
            timed_out = True
        finally:
            if tmpdir:
                import shutil
                shutil.rmtree(tmpdir, ignore_errors=True)
        dur = time.monotonic() - t0
        expects = c.get("expect_all", [c["expect"]])
        ok = (rc == 0 and all(e in out for e in expects)
              and not any(f in out for f in c.get("forbid", [])))
        if not ok:
            failed += 1
            (outdir / f"{c['id']}.log").write_text(out)
        print(f"[{'PASS' if ok else 'FAIL'}] {c['id']:16s} {c['layer']:3s} "
              f"{dur:6.2f}s  {c['feature']}"
              + (" (timeout)" if timed_out else ""), flush=True)
        results.append({
            "id": c["id"], "feature": c["feature"], "layer": c["layer"],
            "ok": ok, "rc": rc, "duration_s": dur, "timed_out": timed_out,
        })

        if timed and ok:
            line = next(line for line in out.splitlines() if line.startswith("VCORE_TIME "))
            print(line)
            results[-1]["time"] = parse_time(line)

    print(f"\nfunctional summary: {len(selected)-failed}/{len(selected)} PASS")
    if failed:
        print(f"failure logs: {outdir}")
    data = {"timestamp": ts, "results": results}
    if args.json:
        Path(args.json).write_text(json.dumps(data, indent=2))
        print(f"wrote {args.json}")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
