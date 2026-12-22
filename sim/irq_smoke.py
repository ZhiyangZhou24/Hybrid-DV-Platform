#!/usr/bin/env python3
"""
irq_smoke.py - bare-metal AArch64 interrupt test (GICv3 SPI 48 / INTID 80).

Runs guest/irq_test.elf on QEMU virt,gic-version=3:
  phase1: guest writes regbank_dut 0x40 = 1 -> irq -> GIC -> EL1 IRQ handler
  phase2: guest arms delayed irq (0x48 = 500000), masks IRQ, WFI; async irq
          wakes CPU (QEMU's periodic irq sampling), then handler clears it.
"""
import os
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
SIMV = os.environ.get("VCORE_SIMV", os.path.join(HERE, "simv"))
EDGE = os.environ.get("VCORE_IRQ_EDGE") == "1"
GUEST = os.path.join(HERE, "guest/irq_edge.elf" if EDGE else "guest/irq_test.elf")
_run_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_irq_smoke_")
SHM = "/dev/shm/vcore_irq_shm_" + _run_tag
SIMV_LOG = os.path.join(_run_dir, "simv.log")
QEMU_LOG = os.path.join(_run_dir, "qemu.log")
UART_LOG = os.path.join(_run_dir, "uart.log")


def wait_log(path, needles, timeout):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if os.path.exists(path):
            with open(path, "r", errors="replace") as f:
                txt = f.read()
            if any(n in txt for n in needles):
                return txt
        time.sleep(0.05)
    return None


def main():
    for p in (SHM, SIMV_LOG, QEMU_LOG, UART_LOG):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    if not os.path.exists(GUEST):
        print("FAIL: %s not built; run 'make guest'" % GUEST)
        return 1
    if not os.path.exists(SIMV):
        print("FAIL: simv not built; run 'make'")
        return 1

    simv = subprocess.Popen(
        ["stdbuf", "-oL", "-eL", SIMV, "+UVM_TESTNAME=m2_smoke_test",
         "+DPI_SHM=" + SHM] + (["+VCORE_IRQ_PULSE"] if EDGE else []),
        cwd=HERE,
        stdout=open(SIMV_LOG, "w"),
        stderr=subprocess.STDOUT,
    )
    qemu = None
    ok = True
    simv_rc = None
    simv_natural = False
    try:
        if wait_log(SIMV_LOG, ["bridge ready"], 15) is None:
            raise RuntimeError("simv bridge did not become ready")
        print("[1/4] simv bridge ready")

        qemu = subprocess.Popen(
            [
                QEMU, *time_args(), *(["-global", "axi-proxy.irq-edge=on"] if EDGE else []), "-M", "virt,uvm-proxy=on,gic-version=3",
                "-cpu", "cortex-a57", "-m", "256",
                "-kernel", GUEST, "-serial", "file:" + UART_LOG,
                "-display", "none", "-monitor", "none",
                "-global", "driver=axi-proxy,property=shm-path,value=" + SHM,
            ],
            stdout=open(QEMU_LOG, "w"),
            stderr=subprocess.STDOUT,
        )
        uart_timeout = float(os.environ.get("VCORE_IRQ_UART_TIMEOUT", "100" if EDGE else "40"))
        txt = wait_log(UART_LOG, ["[guest] IRQ PASS", "[guest] IRQ FAIL",
                                  "[guest] UNEXPECTED"], uart_timeout)
        if txt is None:
            print("FAIL: timeout waiting for guest irq output")
            ok = False
        elif "[guest] IRQ PASS" not in txt:
            print("FAIL: guest reported failure")
            ok = False
        else:
            print("[2/4] guest phase1/phase2 IRQ PASS")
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
    print("=== guest UART output ===")
    print(uart.strip())
    with open(SIMV_LOG, "r", errors="replace") as f:
        log = f.read()
    need = [
        "WR addr=0x00000040 size=4 wdata=0x1",
        "irq -> 1",
        "WR addr=0x00000048 size=4 wdata=0x7a120",
        "irq -> 0",
        "WR addr=0x00000040 size=4 wdata=0x0",
    ]
    if EDGE:
        need.append("VCORE_IRQ_PULSE one cycle")
        with open(QEMU_LOG, errors="replace") as f:
            report = f.read().split()
        if not {"irq_rises=2", "irq_delivered=2", "irq_recovered=1"} <= set(report):
            print("FAIL: expected two interrupts including one recovered pulse", report[-8:])
            ok = False
    for n in need:
        if n not in log:
            print("FAIL: missing in simv log: %r" % n)
            ok = False
    if ok:
        print("[3/4] simv saw irq raise/clear and delayed-irq register write")
        print("[4/4] QEMU GICv3 + EL1 IRQ handler took INTID 80")
    v_ok, v_msg = check_simv_exit(log, simv_rc, simv_natural)
    time_ok, msg = check_time_report(QEMU_LOG, log, require_irq=True)
    if not time_ok:
        print("FAIL: %s" % msg)
        ok = False
    if not v_ok:
        print("FAIL: %s" % v_msg)
        ok = False
    try: os.unlink(SHM)
    except FileNotFoundError: pass
    if ok:
        import shutil; shutil.rmtree(_run_dir, ignore_errors=True)
    else:
        print("logs in", _run_dir)
    print("IRQ SMOKE: %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
