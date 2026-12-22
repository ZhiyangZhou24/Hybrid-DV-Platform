"""Quantum peer loss, reset and backpressure with real QEMU and UVM."""
import os
from pathlib import Path
import signal
import struct
import subprocess
import tempfile
import time
import unittest

SIM = Path(__file__).resolve().parents[1]
QEMU = os.environ.get("QEMU_BIN", SIM.parents[1] / "qemu/build/qemu-system-aarch64")
SIMV = os.environ.get("VCORE_SIMV", SIM / "simv")


class FaultTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def launch(self, name, args):
        with (self.root / name).open("w") as log:
            proc = subprocess.Popen(args, cwd=SIM, stdout=log, stderr=subprocess.STDOUT,
                                    stdin=subprocess.PIPE)

        def stop():
            proc.stdin.close()
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
        self.addCleanup(stop)
        return proc

    def log(self, name):
        path = self.root / name
        return path.read_text(errors="replace") if path.exists() else ""

    def until(self, check, timeout=15):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            if check():
                return
            time.sleep(.005)
        self.fail(self.log("sv")[-800:] + self.log("cpu")[-500:])

    def start(self, *plusargs, paused=False, stop_sv=False):
        self.shm = self.root / "bridge"
        self.sv = self.launch("sv", ["stdbuf", "-oL", "-eL", SIMV,
                                     "+UVM_TESTNAME=m2_smoke_test", "+CHECK_GUEST_SYNC",
                                     f"+DPI_SHM={self.shm}", *plusargs])
        self.until(lambda: "bridge ready" in self.log("sv"))
        if stop_sv:
            self.sv.send_signal(signal.SIGSTOP)
            os.waitpid(self.sv.pid, os.WUNTRACED)
        q = 100000 if stop_sv else 1000
        self.cpu = self.launch("cpu", [
            QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
            "-m", "256", "-kernel", "guest/guest.elf", "-display", "none",
            "-serial", f"file:{self.root / 'uart'}", "-accel", "tcg,thread=single",
            "-icount", "shift=4,sleep=off", "-global", f"axi-proxy.shm-path={self.shm}",
            "-global", "axi-proxy.sync-mode=quantum", "-global", f"axi-proxy.sync-quantum-ns={q}",
            "-global", "axi-proxy.sync-timeout-ms=1000",
            *(["-S", "-monitor", "stdio"] if paused else ["-monitor", "none"])])
        self.until(lambda: self.shm.read_bytes()[64] & 2)

    def failed(self):
        data = self.shm.read_bytes()
        self.assertEqual(data[64] & 14, 10)
        self.assertEqual(struct.unpack_from("<I", data, 608 + 40)[0], 1)

    def test_sv_killed_after_enqueue(self):
        self.start(stop_sv=True)
        self.until(lambda: struct.unpack_from("<II", self.shm.read_bytes(), 608) == (0, 1))
        self.sv.kill()
        self.sv.wait(timeout=3)
        self.assertEqual(self.cpu.wait(timeout=5), 1, self.log("cpu"))
        self.assertIn("response wait failed", self.log("cpu"))
        self.assertEqual(struct.unpack_from("<QQ", self.shm.read_bytes(), 608 + 24), (1, 1))
        self.failed()

    def test_cpu_killed_after_enqueue(self):
        self.start(stop_sv=True)
        self.until(lambda: struct.unpack_from("<II", self.shm.read_bytes(), 608) == (0, 1))
        self.cpu.kill()
        self.cpu.wait(timeout=3)
        self.sv.send_signal(signal.SIGCONT)
        self.sv.wait(timeout=20)
        self.assertIn("CPU progress timeout", self.log("sv"))
        self.assertEqual(struct.unpack_from("<II", self.shm.read_bytes(), 608), (1, 1))
        self.failed()

    def test_cpu_killed_at_gate(self):
        self.start(paused=True)
        self.until(lambda: struct.unpack_from("<Q", self.shm.read_bytes(), 40)[0] >= 500000)
        self.cpu.kill()
        self.cpu.wait(timeout=3)
        self.sv.wait(timeout=16)
        self.assertIn("CPU progress timeout", self.log("sv"))
        self.failed()

    def test_cpu_reset(self):
        self.start(paused=True)
        self.cpu.stdin.write(b"system_reset\n")
        self.cpu.stdin.flush()
        self.assertEqual(self.cpu.wait(timeout=5), 1, self.log("cpu"))
        self.sv.wait(timeout=5)
        self.assertIn("quantum reset", self.log("cpu"))
        self.failed()

    def expect_abort(self, option, reason):
        self.start(option)
        self.assertEqual(self.cpu.wait(timeout=6), 1, self.log("cpu"))
        self.sv.wait(timeout=5)
        self.assertIn(reason, self.log("sv"))
        self.failed()

    def test_ar_overrun(self):
        self.expect_abort("+VCORE_AR_STALL=400", "MMIO exceeded time budget")

    def test_dut_reset(self):
        self.expect_abort("+VCORE_RESET_ON_AR", "DUT reset requires fresh session")

    def test_within_budget(self):
        self.start("+VCORE_AR_STALL=80")
        self.assertEqual(self.sv.wait(timeout=15), 0, self.log("sv")[-800:])
        self.until(lambda: "[guest] PASS" in self.log("uart"))
        self.assertIn("GUEST_SYNC_MATCH: PASS", self.log("sv"))
        self.assertEqual(self.shm.read_bytes()[64], 6)
        self.cpu.terminate()
        self.cpu.wait(timeout=4)
        report = dict(item.split("=", 1) for item in self.log("cpu").split() if "=" in item)
        # Three reads stalled for 320 ns each among six MMIO accesses.
        self.assertGreaterEqual(float(report["mmio_sv_mean_ns"]), 160)


if __name__ == "__main__":
    unittest.main()
