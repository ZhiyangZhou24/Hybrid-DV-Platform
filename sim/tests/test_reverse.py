"""P0-E real SV master accesses while a CPU write is awaiting B."""
from pathlib import Path
import os
import re
import struct
import tempfile
import unittest
from run_timing import QEMU, SIMV, launch, stop, wait_marker
from smoke_checks import check_simv_exit
from time_observe import check_time_report


class ReverseTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.shm, self.sv, self.cpu, self.uart = (
            self.root / name for name in ("bridge", "sv.log", "cpu.log", "uart"))

    def start(self, q=0, enable=True, reverse=True):
        sim = launch(self.sv, ["stdbuf", "-oL", "-eL", SIMV, "+UVM_TESTNAME=m2_smoke_test",
                               f"+DPI_SHM={self.shm}"] + (["+VCORE_REVERSE"] if enable else []),
                     os.environ)
        self.addCleanup(stop, sim)
        wait_marker(sim, self.sv, "bridge ready", 20)
        cmd = [QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
               "-m", "256", "-display", "none", "-monitor", "none", "-serial", f"file:{self.uart}",
               "-kernel", "guest/reverse.elf", "-global", f"axi-proxy.shm-path={self.shm}",
               "-global", "axi-proxy.reverse=" + ("on" if reverse else "off"),
               "-global", "axi-proxy.reverse-mmio=" + ("on" if reverse else "off")]
        if q:
            cmd += ["-accel", "tcg,thread=single", "-icount", "shift=4,sleep=off",
                    "-global", "axi-proxy.sync-mode=quantum",
                    "-global", f"axi-proxy.sync-quantum-ns={q}"]
        guest = launch(self.cpu, cmd, os.environ)
        self.addCleanup(stop, guest)
        return sim, guest

    def exercise(self, q):
        sim, guest = self.start(q)
        try:
            sim.wait(timeout=16)
            wait_marker(guest, self.uart, "REVERSE PASS", 3)
        except Exception:
            print(self.cpu.read_text()[-800:], self.sv.read_text()[-1200:])
            raise
        stop(guest)
        self.assertEqual(guest.returncode, 0, self.cpu.read_text())
        log = self.sv.read_text()
        ok, why = check_simv_exit(log, sim.returncode, True)
        self.assertTrue(ok, why)
        ok, why = check_time_report(self.cpu, log, quantum_ns=q)
        self.assertTrue(ok, why)
        responses = re.findall(r"VCORE_REVERSE .*?resp=(\d+)", log)
        self.assertEqual(responses, ["0"]*10 + ["3"]*4 + ["0"]*32)
        self.assertIn("VCORE_FINISH code=0 txns=231 ", log)
        # Two invalid local beats never entered slot 7.
        d = self.shm.read_bytes()
        self.assertEqual(struct.unpack_from("<4I", d, 608 + 7*1584), (44,)*4)

    def test_async(self):
        self.exercise(0)

    def test_quantum(self):
        self.exercise(1000)

    def test_missing_qemu_opt_in(self):
        _, guest = self.start(reverse=False)
        self.assertEqual(guest.wait(timeout=5), 1)
        self.assertIn("reverse-capable SV", self.cpu.read_text())

    def test_missing_capability(self):
        _, guest = self.start(enable=False)
        self.assertEqual(guest.wait(timeout=5), 1)
        self.assertIn("reverse-capable SV", self.cpu.read_text())


if __name__ == "__main__":
    unittest.main()
