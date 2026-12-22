#!/usr/bin/env python3
"""qemu_smp_overlap_test.py - real 2-vCPU QEMU concurrent axi-proxy access."""
import os, signal, socket, subprocess, sys, tempfile, time

HERE = os.path.dirname(os.path.realpath(__file__))
SIM_DIR = os.path.dirname(HERE)
QEMU = os.environ.get(
    "QEMU_BIN",
    os.path.abspath(os.path.join(SIM_DIR, "../../qemu/build/qemu-system-aarch64")))
GUEST = os.environ.get("SMP_GUEST", os.path.join(SIM_DIR, "guest/smp_overlap.elf"))
RESP = os.environ.get("SMP_RESPONDER", os.path.join(SIM_DIR, "tests/smp_responder"))
_tag = "%d_%d" % (os.getpid(), time.time_ns())
_run_dir = tempfile.mkdtemp(prefix="vcore_smp_overlap_")
SHM = "/dev/shm/vcore_smp_shm_" + _tag
UART_LOG = os.path.join(_run_dir, "uart.log")
RESP_LOG = os.path.join(_run_dir, "responder.log")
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
    for p in (SHM, UART_LOG, RESP_LOG, QEMU_LOG):
        try: os.unlink(p)
        except FileNotFoundError: pass
    for p in (GUEST, RESP, QEMU):
        if not os.path.exists(p):
            print("FAIL: missing %s (run make guest/smp_overlap.elf tests/smp_responder)" % p)
            return 1

    resp = subprocess.Popen([RESP, SHM],
                            stdout=open(RESP_LOG, "w"), stderr=subprocess.STDOUT)
    qemu = None
    ok = True
    try:
        if wait_log(RESP_LOG, ["SMP_RESPONDER_READY", "SMP_RESPONDER: FAIL"], 5) is None:
            raise RuntimeError("responder did not become ready")
        qemu = subprocess.Popen(
            [QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
             "-m", "256", "-smp", "2", "-accel", "tcg,thread=multi",
             "-kernel", GUEST, "-serial", "file:" + UART_LOG,
             "-display", "none", "-monitor", "none",
             "-global", "driver=axi-proxy,property=shm-path,value=" + SHM],
            stdout=open(QEMU_LOG, "w"), stderr=subprocess.STDOUT)
        txt = wait_log(UART_LOG, ["SMP PASS", "SMP FAIL"], 20)
        if txt is None:
            print("FAIL: timeout waiting for SMP guest result"); ok = False
        elif "SMP PASS" not in txt:
            print("FAIL: guest reported SMP FAIL"); ok = False
        rtxt = wait_log(RESP_LOG, ["SMP_RESPONDER: PASS", "SMP_RESPONDER: FAIL"], 10)
        if rtxt is None or "SMP_RESPONDER: PASS" not in rtxt:
            print("FAIL: responder failed or timed out"); ok = False
        if not ok:
            if txt: print("--- uart ---\n" + txt)
            if rtxt: print("--- responder ---\n" + rtxt)
    except Exception as e:
        print("FAIL: exception: %s" % e); ok = False
    finally:
        if qemu is not None and qemu.poll() is None:
            qemu.terminate()
            try: qemu.wait(timeout=2)
            except subprocess.TimeoutExpired: qemu.kill()
        try:
            resp.wait(timeout=2)
        except subprocess.TimeoutExpired:
            resp.kill()
        try: os.unlink(SHM)
        except FileNotFoundError: pass
    if ok:
        import shutil; shutil.rmtree(_run_dir, ignore_errors=True)
        print("QEMU_SMP_OVERLAP: PASS")
    else:
        print("logs in", _run_dir)
        print("QEMU_SMP_OVERLAP: FAIL")
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
