#!/usr/bin/env python3
"""
guest_smoke.py - bare-metal AArch64 guest smoke test (M2/M3 platform check).

Runs guest/guest.elf on the QEMU 'virt' machine CPU.  The guest performs real
MMIO loads/stores to 0x0e000000 (axi-proxy window); QEMU forwards them over
shared memory to simv (VCS/UVM) and the placeholder DUT (regbank_dut).
Guest output goes to the PL011 UART captured in a file.

Checks:
    - guest prints [guest] PASS
    - simv log shows the 4-byte and 8-byte read/write transactions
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
GUEST = os.path.join(HERE, "guest/guest.elf")
_run_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_guest_smoke_")
SHM = "/dev/shm/vcore_guest_shm_" + _run_tag
SIMV_LOG = os.path.join(_run_dir, "simv.log")
QEMU_LOG = os.path.join(_run_dir, "qemu.log")
UART_LOG = os.path.join(_run_dir, "uart.log")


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
        ["stdbuf", "-oL", "-eL", SIMV, "+UVM_TESTNAME=m2_smoke_test", "+CHECK_GUEST_SYNC",
         "+DPI_SHM=" + SHM],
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
        print("[1/3] simv bridge ready")

        qemu = subprocess.Popen(
            [
                QEMU, *time_args(), "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57", "-m", "256",
                "-kernel", GUEST, "-serial", "file:" + UART_LOG,
                "-display", "none", "-monitor", "none",
                "-global", "driver=axi-proxy,property=shm-path,value=" + SHM,
            ],
            stdout=open(QEMU_LOG, "w"),
            stderr=subprocess.STDOUT,
        )
        txt = wait_log(UART_LOG, ["[guest] PASS", "[guest] FAIL"], 20)
        if txt is None:
            print("FAIL: timeout waiting for guest output")
            ok = False
            txt = ""
        elif "[guest] PASS" not in txt:
            print("FAIL: guest reported failure")
            ok = False
        else:
            print("[2/3] bare-metal guest reported PASS")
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
        "GUEST_SYNC_MATCH: PASS",
        "RD addr=0x00000000 size=4 wdata=0x0 -> rdata=0xdeadbeef",
        "WR addr=0x00000010 size=4 wdata=0x11223344",
        "RD addr=0x00000010 size=4 wdata=0x0 -> rdata=0x11223344",
        "WR addr=0x00000018 size=8 wdata=0x123456789abcdef",
        "RD addr=0x00000018 size=8 wdata=0x0 -> rdata=0x123456789abcdef",
    ]
    for n in need:
        if n not in log:
            print("FAIL: missing in simv log: %r" % n)
            ok = False
    if ok:
        print("[3/3] simv saw expected 4B/8B transactions")
    v_ok, v_msg = check_simv_exit(log, simv_rc, simv_natural)
    time_ok, msg = check_time_report(QEMU_LOG, log, require_irq=False)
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
    print("GUEST SMOKE: %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
