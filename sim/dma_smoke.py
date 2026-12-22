#!/usr/bin/env python3
"""
dma_smoke.py - OpenTitan DMA DUT smoke test (M5).

Flow:
  simv_dma (VCS + UVM) runs tb_dma_top:
      dma_dut_wrapper = OpenTitan dma + axi2tlul_bridge + tlul_mem_shared
  QEMU runs guest/dma_test.elf on virt machine with shared RAM backend
      (-object memory-backend-file,mem-path=/dev/shm/uvm_ram,share=on)

The guest:
  - writes a 256-byte pattern into 0x40100000 (guest RAM = shared file)
  - configures DMA CSRs over axi-proxy window 0x0e000000
  - waits for dma_done IRQ (GICv3 SPI 48 / INTID 80)
  - verifies the 256 bytes at 0x40200000 and prints [guest] DMA PASS

The NV simulator side maps /dev/shm/uvm_ram via DPI (dpi_bridge plusargs) and
serves DMA host_tl_h memory transactions via tlul_mem_shared.
"""
import argparse
import os
import shlex
import signal
import subprocess
import sys
import tempfile
import time

from smoke_checks import check_simv_exit
from time_observe import check_time_report, time_args

HERE = os.path.dirname(os.path.realpath(__file__))
QEMU = os.environ.get(
    "QEMU_BIN",
    os.path.abspath(os.path.join(HERE, "../../qemu/build/qemu-system-aarch64")),
)
# VCS / Verilator-UVM binary uses DMA_SIMV (explicit override / --sim-bin-dir)
# and defaults to SIM_DIR/simv_dma. Standalone Verilator uses the dedicated
# DMA_VERILATOR_SIMV variable, configured by Linux/standalone-Verilator entry
# scripts; DMA_SIMV remains a legacy explicit fallback only for --verilator.
SIMV = os.environ.get("DMA_SIMV", os.path.join(HERE, "simv_dma"))
VERILATOR_SIMV = os.environ.get("DMA_VERILATOR_SIMV", SIMV)
GUEST = os.environ.get("DMA_GUEST", os.path.join(HERE, "guest/dma_test.elf"))
_run_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_dma_smoke_")
RAM_SIZE = 256 * 1024 * 1024
RAM_FILE = "/dev/shm/vcore_dma_ram_" + _run_tag
SHM = "/dev/shm/vcore_dma_shm_" + _run_tag
SIMV_LOG = os.path.join(_run_dir, "simv.log")
QEMU_LOG = os.path.join(_run_dir, "qemu.log")
UART_LOG = os.path.join(_run_dir, "uart.log")


def select_simv(verilator):
    """MIG-R1-02: isolate VCS/UVM vs standalone Verilator model selection."""
    return VERILATOR_SIMV if verilator else SIMV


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
    parser.add_argument("--verilator", action="store_true",
                        help="use the standalone DMA model (DMA_VERILATOR_SIMV)")
    args = parser.parse_args()
    model = select_simv(args.verilator)
    for p in (SHM, RAM_FILE):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    if not os.path.exists(GUEST):
        print("FAIL: %s not built; run 'make guest'" % GUEST)
        return 1
    if not os.path.exists(model):
        print("FAIL: %s not built; run 'make simv_dma' or set the matching simulator override" % model)
        return 1
    if not os.path.exists(QEMU):
        print("FAIL: qemu not found: %s" % QEMU)
        return 1

    # fresh shared RAM file (256 MiB)
    with open(RAM_FILE, "wb") as f:
        f.truncate(RAM_SIZE)

    simv_cmd = [
        "stdbuf", "-oL", "-eL", model,
        "+DPI_TRACE" if args.verilator else "+UVM_TESTNAME=dma_smoke_test",
        "+DPI_SHM=" + SHM,
        "+DPI_RAM=" + RAM_FILE,
        "+DPI_RAM_BASE=40000000",
        "+DPI_RAM_SIZE=10000000",
    ]
    simv_cmd += shlex.split(os.environ.get("DMA_SIMV_ARGS", ""))
    simv = subprocess.Popen(
        simv_cmd,
        cwd=HERE,
        stdout=open(SIMV_LOG, "w"),
        stderr=subprocess.STDOUT,
    )
    qemu = None
    ok = True
    simv_rc = None
    simv_natural = False
    try:
        if wait_log(SIMV_LOG, ["bridge ready"], 20) is None:
            raise RuntimeError("simv_dma bridge did not become ready")
        print("[1/4] simv_dma bridge ready (shared RAM mapped)")

        qemu = subprocess.Popen(
            [
                QEMU, *time_args(), "-M", "virt,uvm-proxy=on,gic-version=3,memory-backend=ram",
                "-object", "memory-backend-file,id=ram,size=%d,mem-path=%s,share=on"
                % (RAM_SIZE, RAM_FILE),
                "-cpu", "cortex-a57", "-m", "256",
                "-kernel", GUEST,
                "-serial", "file:" + UART_LOG,
                "-display", "none", "-monitor", "none",
                "-global", "driver=axi-proxy,property=shm-path,value=" + SHM,
            ],
            stdout=open(QEMU_LOG, "w"),
            stderr=subprocess.STDOUT,
        )
        uart_timeout = float(os.environ.get("VCORE_DMA_UART_TIMEOUT", "40"))
        txt = wait_log(UART_LOG, ["[guest] DMA PASS", "[guest] DMA FAIL",
                                  "[guest] UNEXPECTED"], uart_timeout)
        if txt is None:
            print("FAIL: timeout waiting for guest DMA output")
            ok = False
        elif "[guest] DMA PASS" not in txt:
            print("FAIL: guest reported DMA failure")
            ok = False
        else:
            print("[2/4] guest DMA tests PASS")
    except Exception as e:
        print("FAIL: %s" % e)
        ok = False
    finally:
        # The guest writes the debug finish register at the end, which lets
        # the UVM test drop its objection and simv exit naturally.
        try:
            simv_rc = simv.wait(timeout=5)
            simv_natural = True
        except Exception:
            ok = False
            try:
                simv.send_signal(signal.SIGTERM)
                try:
                    simv_rc = simv.wait(timeout=2)
                except Exception:
                    simv.kill()
                    simv_rc = simv.wait()
            except Exception:
                simv.kill()
        if qemu is not None:
            try:
                qemu.terminate()
                qemu.wait(timeout=2)
            except Exception:
                qemu.kill()
                qemu.wait()

    uart = ""
    if os.path.exists(UART_LOG):
        with open(UART_LOG, "r", errors="replace") as f:
            uart = f.read()
    if "[guest] DMA FAIL" in uart or "UNEXPECTED" in uart:
        ok = False
    if os.environ.get("DMA_SRAM_TEST") == "1":
        for i in range(1, 6):
            if not any(line.startswith(f"[guest] S{i} ") and line.endswith(" PASS")
                       for line in uart.splitlines()):
                print(f"FAIL: missing SRAM S{i} PASS")
                ok = False
    print("=== guest UART output ===")
    print(uart.strip())
    with open(SIMV_LOG, "r", errors="replace") as f:
        log = f.read()
    need = [
        "WR addr=0x00000044 size=4 wdata=0x80000100",   # T1: DMA CONTROL go
        "RD addr=0x00000000 size=4",                    # INTR_STATE in ISR
        "WR addr=0x00000050 size=4 wdata=0x2e",         # STATUS W1C clear
        "WR addr=0x00000044 size=4 wdata=0x80000101",   # T6: SHA-256 opcode
        "RD addr=0x00000058 size=4",                    # T6: digest read
        "WR addr=0x00000044 size=4 wdata=0x80000000",   # T5: chunk1 restart
    ]
    if args.verilator:
        need.extend(["irq -> 1", "irq -> 0"])
    for n in need:
        if n not in log:
            print("FAIL: missing in simv log: %r" % n)
            ok = False
    if ok:
        print("[3/4] simv saw DMA CSR configuration/IRQ/clear transactions")
        print("[4/4] shared RAM copy handled by tlul_mem_shared -> PASS")
    v_ok, v_msg = check_simv_exit(log, simv_rc, simv_natural, uvm=not args.verilator)
    time_ok, msg = check_time_report(QEMU_LOG, log, require_irq=True)
    if not time_ok:
        print("FAIL: %s" % msg)
        ok = False
    if not v_ok:
        print("FAIL: %s" % v_msg)
        ok = False
    for p in (SHM, RAM_FILE):
        try: os.unlink(p)
        except FileNotFoundError: pass
    if ok:
        import shutil; shutil.rmtree(_run_dir, ignore_errors=True)
    else:
        print("logs in", _run_dir)
    print("DMA SMOKE: %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
