#!/usr/bin/env python3
"""
m2_smoke.py - M2 end-to-end smoke test.

Flow:
    qemu-system-aarch64 (-M virt,uvm-proxy=on)
        -> axi-proxy (shm) -> simv dpi_bridge -> axi_master_agent
        -> regbank_dut (S_AXI) -> response -> qemu

Checks:
    1) read  offset 0x000 (4B) -> 0xdeadbeef
    2) write offset 0x010 (4B) = 0x12345678, read back -> 0x12345678
    3) read  offset 0x1000 (4B) -> SLVERR (E14 in QEMU)
    4) write offset 0x040 = 1 / 0 -> DUT irq rises / falls (seen in simv log)
"""
import os
import subprocess
import sys
import tempfile
import time

from qemu_test_io import check_mmio, stop_process

from smoke_checks import check_simv_exit

HERE = os.path.dirname(os.path.realpath(__file__))
QEMU = os.environ.get(
    "QEMU_BIN",
    os.path.abspath(os.path.join(HERE, "../../qemu/build/qemu-system-aarch64")),
)
SIMV = os.environ.get("VCORE_SIMV", os.path.join(HERE, "simv"))
_run_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_m2_smoke_")
SHM = "/dev/shm/vcore_m2_shm_" + _run_tag
SIMV_LOG = os.path.join(_run_dir, "simv.log")
QEMU_LOG = os.path.join(_run_dir, "qemu.log")


def wait_log(path, needle, timeout):
    end = time.time() + timeout
    while time.time() < end:
        if os.path.exists(path):
            with open(path, "r", errors="replace") as f:
                txt = f.read()
            if needle in txt:
                return txt
        time.sleep(0.05)
    raise RuntimeError("timeout waiting for %r in %s" % (needle, path))


def main():
    if not os.path.exists(QEMU):
        print("FAIL: qemu binary not found: %s" % QEMU)
        return 1
    if not os.path.exists(SIMV):
        print("FAIL: simv not built; run 'make' in %s" % HERE)
        return 1

    for p in (SHM, SIMV_LOG, QEMU_LOG):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass

    simv = subprocess.Popen(
        ["stdbuf", "-oL", "-eL", SIMV, "+UVM_TESTNAME=m2_smoke_test",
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
        wait_log(SIMV_LOG, "bridge ready", 15)
        print("[1/4] simv bridge ready")

        qemu = subprocess.Popen(
            [
                QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57", "-m", "256",
                "-S", "-display", "none", "-serial", "none",
                "-gdb", "stdio", "-monitor", "none",
                "-global", "driver=axi-proxy,property=shm-path,value=" + SHM,
            ],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(QEMU_LOG, "w"),
        )
        check_mmio(qemu, 0x000, read=0xdeadbeef)
        print("[2/4] read offset 0x000 -> 0xdeadbeef OK")
        check_mmio(qemu, 0x010, 0x12345678)
        check_mmio(qemu, 0x010, read=0x12345678)
        print("[3/4] write 0x12345678 to offset 0x010, read back OK")
        check_mmio(qemu, 0x1000, error=True)
        check_mmio(qemu, 0x040, 1)
        check_mmio(qemu, 0x040, 0)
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
    need = [
        "RD addr=0x00000000 size=4",
        "WR addr=0x00000010 size=4 wdata=0x12345678",
        "RD addr=0x00000010 size=4 wdata=0x0 -> rdata=0x12345678",
        "RD addr=0x00001000 size=4 wdata=0x0 -> rdata=0x0 resp=2",
        "irq -> 1",
        "irq -> 0",
    ]
    for n in need:
        if n not in log:
            print("FAIL: missing in simv log: %r" % n)
            ok = False
    if "irq -> 1" in log and "irq -> 0" in log:
        print("[4/4] irq raise/clear propagated OK")
    v_ok, v_msg = check_simv_exit(log, simv_rc, simv_natural)
    if not v_ok:
        print("FAIL: %s" % v_msg)
        ok = False
    try: os.unlink(SHM)
    except FileNotFoundError: pass
    if ok:
        import shutil; shutil.rmtree(_run_dir, ignore_errors=True)
    else:
        print("logs in", _run_dir)
    print("M2 SMOKE: %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
