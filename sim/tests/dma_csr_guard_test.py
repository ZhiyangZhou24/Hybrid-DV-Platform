#!/usr/bin/env python3
"""dma_csr_guard_test.py - verify DMA CSRs do not alias at +0x200 (DECERR)."""
import argparse
import os
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.realpath(__file__))
SIM_DIR = os.path.dirname(HERE)
sys.path.insert(0, SIM_DIR)
from qemu_test_io import check_mmio, stop_process
from smoke_checks import check_dma_guard, check_simv_exit

QEMU = os.environ.get(
    "QEMU_BIN",
    os.path.abspath(os.path.join(SIM_DIR, "../../qemu/build/qemu-system-aarch64")))
SIMV = os.environ.get("DMA_SIMV", os.path.join(SIM_DIR, "simv_dma"))
_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_dma_csr_guard_")
SHM = "/dev/shm/vcore_dma_csr_guard_shm_" + _tag
SIMV_LOG = os.path.join(_run_dir, "simv.log")
QEMU_LOG = os.path.join(_run_dir, "qemu.log")


def wait_log(path, needles, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            with open(path, "r", errors="replace") as f:
                txt = f.read()
            if any(n in txt for n in needles):
                return txt
        time.sleep(0.05)
    return None


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--verilator", metavar="BINARY",
                        help="run the standalone DMA model instead of VCS")
    args = parser.parse_args()
    model = os.path.abspath(args.verilator) if args.verilator else SIMV
    model_args = ["+DPI_SHM=" + SHM]
    if args.verilator:
        ram = os.path.join(_run_dir, "ram")
        with open(ram, "wb") as f:
            f.truncate(256 << 20)
        model_args.extend(["+DPI_TRACE", "+DPI_RAM=" + ram])
    else:
        model_args.append("+UVM_TESTNAME=dma_smoke_test")
    for p in (SHM, SIMV_LOG, QEMU_LOG):
        try: os.unlink(p)
        except FileNotFoundError: pass
    if not os.path.exists(model):
        print("FAIL: missing %s" % model); return 1
    if not os.path.exists(QEMU):
        print("FAIL: missing %s" % QEMU); return 1

    simv = subprocess.Popen(
        ["stdbuf", "-oL", "-eL", model, *model_args],
        cwd=SIM_DIR, stdout=open(SIMV_LOG, "w"), stderr=subprocess.STDOUT)
    qemu = None
    ok = True
    simv_rc = None
    simv_natural = False
    try:
        if wait_log(SIMV_LOG, ["bridge ready"], 20) is None:
            raise RuntimeError("simv_dma bridge did not become ready")
        qemu = subprocess.Popen(
            [QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
             "-m", "256", "-S", "-display", "none", "-serial", "none",
             "-gdb", "stdio", "-monitor", "none",
             "-global", "driver=axi-proxy,property=shm-path,value=" + SHM],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(QEMU_LOG, "w"))
        check_mmio(qemu, 0x038, read=0)
        check_mmio(qemu, 0x038, 0x55)
        check_mmio(qemu, 0x038, read=0x55)
        check_mmio(qemu, 0x200, error=True)
        check_mmio(qemu, 0x244, error=True)
        check_mmio(qemu, 0x044, read=0)
        check_mmio(qemu, 0x044, 0)
        # Neither GO nor any status changes may reach the mirrored registers.
        check_mmio(qemu, 0x244, 0x80000100, error=True)
        check_mmio(qemu, 0x044, read=0)
        check_mmio(qemu, 0x050, read=0)
        check_mmio(qemu, 0xf000, read=0x56434f52)
        check_mmio(qemu, 0x238, error=True)
        check_mmio(qemu, 0x238, 0xaa, error=True)
        check_mmio(qemu, 0x038, read=0x55)
        print("DMA_CSR_ALIAS_CHECK: OK")
        check_mmio(qemu, 0xf004, 0)
        simv_rc = simv.wait(timeout=5)
        simv_natural = True
    except Exception as e:
        print(f"FAIL: {e}")
        ok = False
    finally:
        stop_process(qemu)
        stop_process(simv)

    with open(SIMV_LOG, "r", errors="replace") as f:
        log = f.read()
    bus_ok, bus_msg = check_dma_guard(log)
    if not bus_ok:
        print("FAIL: %s" % bus_msg); ok = False
    else:
        print("DMA_CSR_DECERR_CHECK: OK")
    v_ok, v_msg = check_simv_exit(log, simv_rc, simv_natural, uvm=not args.verilator)
    if not v_ok:
        print("FAIL: %s" % v_msg); ok = False
    try: os.unlink(SHM)
    except FileNotFoundError: pass
    if ok:
        import shutil; shutil.rmtree(_run_dir, ignore_errors=True)
        print("DMA_CSR_GUARD: PASS")
    else:
        print("logs in", _run_dir)
        print("DMA_CSR_GUARD: FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
