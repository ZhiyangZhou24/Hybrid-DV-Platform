#!/usr/bin/env python3
"""
ddr_share_test.py - verifies QEMU guest RAM shared with the simulator side via
/dev/shm/uvm_ram (memory-backend-file, share=on).

Steps:
  1) QEMU 'virt' with -object memory-backend-file,mem-path=/dev/shm/uvm_ram
  2) write 0x1122334455667788 to GPA 0x40001000 through the gdbstub M packet,
     check it shows up in the host mmap of /dev/shm/uvm_ram at offset 0x1000
  3) write 0xcafebabedeadbeef to host mmap offset 0x2000, read GPA 0x40002000
     via the gdbstub and check the value
"""
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path

from qemu_test_io import check_memory, stop_process

HERE = os.path.dirname(os.path.realpath(__file__))
QEMU = os.environ.get(
    "QEMU_BIN",
    os.path.abspath(os.path.join(HERE, "../../qemu/build/qemu-system-aarch64")),
)

STUB = os.path.join(HERE, "bridge/test_bridge")
RAM_SIZE = 256 * 1024 * 1024
_run_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_ddr_share_")
RAM_FILE = "/dev/shm/vcore_ddr_share_ram_" + _run_tag
SHM = "/dev/shm/vcore_ddr_share_bridge_" + _run_tag
QEMU_LOG = os.path.join(_run_dir, "qemu.log")
STUB_LOG = os.path.join(_run_dir, "stub.log")


def main():
    ok = True
    for p in (SHM, RAM_FILE, QEMU_LOG, STUB_LOG):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    if not os.path.exists(QEMU):
        print("FAIL: qemu not found: %s" % QEMU)
        return 1

    # fresh shared RAM file
    with open(RAM_FILE, "wb") as f:
        f.truncate(RAM_SIZE)

    stub = subprocess.Popen(
        ["stdbuf", "-oL", "-eL", STUB, "--shm", SHM],
        cwd=HERE,
        stdout=open(STUB_LOG, "w"),
        stderr=subprocess.STDOUT,
    )
    qemu = None
    try:
        end = time.time() + 10
        while time.time() < end:
            if os.path.exists(STUB_LOG) and "bridge ready" in Path(STUB_LOG).read_text():
                break
            time.sleep(0.05)
        else:
            raise RuntimeError("bridge shm not created by test_bridge")

        qemu = subprocess.Popen(
            [
                QEMU, "-M", "virt,uvm-proxy=on,gic-version=3,memory-backend=ram",
                "-object", "memory-backend-file,id=ram,size=%d,mem-path=%s,share=on"
                % (RAM_SIZE, RAM_FILE),
                "-cpu", "cortex-a57", "-m", "256", "-S",
                "-display", "none", "-serial", "none",
                "-gdb", "stdio", "-monitor", "none",
                "-global", "driver=axi-proxy,property=shm-path,value=" + SHM,
            ],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=open(QEMU_LOG, "w"),
        )

        # 2) QEMU -> shared file
        val = (0x1122334455667788).to_bytes(8, "little")
        check_memory(qemu, 0x40001000, 0x1122334455667788, size=8)
        with open(RAM_FILE, "rb") as f:
            f.seek(0x1000)
            got = f.read(8)
        if got != val:
            print("FAIL: QEMU write not visible in shm file: %s" % got.hex())
            ok = False
        else:
            print("[1/2] QEMU gdbstub write -> shared RAM offset 0x1000 OK")

        # 3) shared file -> QEMU
        with open(RAM_FILE, "r+b") as f:
            f.seek(0x2000)
            f.write((0xCAFEBABEDEADBEEF).to_bytes(8, "little"))
            f.flush()
        check_memory(qemu, 0x40002000, read=0xcafebabedeadbeef, size=8)
        print("[2/2] host write -> QEMU GPA 0x40002000 read OK")
    except Exception as e:
        print(f"FAIL: {e}")
        ok = False
    finally:
        stop_process(qemu)
        stop_process(stub)

    for p in (SHM, RAM_FILE):
        try:
            os.unlink(p)
        except FileNotFoundError:
            pass
    if ok:
        import shutil
        shutil.rmtree(_run_dir, ignore_errors=True)
    else:
        print("logs in", _run_dir)
    print("DDR SHARE TEST: %s" % ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
