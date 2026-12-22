"""Read/write checks for the local paused QEMU used in co-simulation tests."""
import os
import select
import subprocess
import time


def rsp_checksum(s):
    return sum(s.encode()) & 0xff


def check_memory(qemu, addr, value=None, *, read=None, error=False, size=4):
    """Use a private stdio gdbstub. Check the complete reply, including errors."""
    if value is None:
        body = f"m{addr:x},{size:x}"
        expected = None if error else read.to_bytes(size, "little").hex()
    else:
        body = f"M{addr:x},{size:x}:{value.to_bytes(size, 'little').hex()}"
        expected = "OK"
    if error:
        expected = "E14"
    qemu.stdin.write(f"${body}#{rsp_checksum(body):02x}".encode())
    qemu.stdin.flush()
    resp = b""
    deadline = time.monotonic() + 5
    while b"#" not in resp or len(resp.split(b"#", 1)[1]) < 2:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([qemu.stdout], [], [], remaining)[0]:
            raise TimeoutError(f"no complete reply to {body}: {resp!r}")
        data = os.read(qemu.stdout.fileno(), 1024)
        if not data:
            raise RuntimeError(f"gdbstub closed before replying to {body}")
        resp += data
    qemu.stdin.write(b"+")
    qemu.stdin.flush()
    packet = f"${expected}#{rsp_checksum(expected):02x}".encode()
    if resp.lstrip(b"+") != packet:
        raise RuntimeError(f"{body} expected {packet!r}, got {resp!r}")


def check_mmio(qemu, offset, value=None, *, read=None, error=False):
    check_memory(qemu, 0x0e000000 + offset, value, read=read, error=error)


def stop_process(proc):
    if proc is None:
        return
    if proc.poll() is None:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
    for stream in (proc.stdin, proc.stdout):
        if stream is not None:
            stream.close()
