"""P0-B QEMU startup and stalled-peer tests, no RTL simulator required."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest

QEMU = os.environ.get("QEMU_BIN", Path(__file__).resolve().parents[3] /
                      "qemu/build/qemu-system-aarch64")


class QuantumTests(unittest.TestCase):
    def run_proxy(self, *, caps=32, ns=1000, cpus=1, icount=True, timeout=4, extra=(), flags=0):
        # ABI v3 header and an empty slot. No process advances the SV clock.
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "clock"
            header = bytearray(13280)
            struct.pack_into("<6I", header, 0, 0x55564D42, 3, len(header), 8, 1, caps)
            struct.pack_into("<I", header, 64, flags)
            path.write_bytes(header)
            args = [QEMU, "-M", "virt,uvm-proxy=on,gic-version=3", "-cpu", "cortex-a57",
                    "-nodefaults", "-display", "none", "-smp", str(cpus),
                    "-accel", "tcg,thread=single",
                    "-global", f"axi-proxy.shm-path={path}",
                    "-global", "axi-proxy.sync-mode=quantum",
                    "-global", f"axi-proxy.sync-quantum-ns={ns}"]
            args.extend(extra)
            if icount:
                args += ["-icount", "shift=4,sleep=off"]
            result = subprocess.run(args, timeout=timeout, capture_output=True, text=True)
            self.assertEqual(result.returncode, 1, result.stderr)
            return result.stderr, path.read_bytes()

    def test_reject(self):
        for bad in (dict(icount=False), dict(cpus=2), dict(ns=999), dict(ns=1000001)):
            with self.subTest(bad=bad):
                self.assertIn("quantum requires", self.run_proxy(**bad)[0])
        self.assertIn("quantum-capable", self.run_proxy(caps=0)[0])

    def test_poisoned_session(self):
        for flags in (2, 6, 10):
            with self.subTest(flags=flags):
                self.assertIn("needs fresh", self.run_proxy(flags=flags)[0])

    def test_timeout_range(self):
        for ms in (99, 60001):
            args = ["-global", f"axi-proxy.sync-timeout-ms={ms}"]
            self.assertIn("sync-timeout-ms", self.run_proxy(extra=args)[0])

    def test_stalled_peer(self):
        stderr, data = self.run_proxy(timeout=18)
        self.assertIn("quantum failed", stderr)
        cpu, q, flags = struct.unpack_from("<QQI", data, 48)
        self.assertEqual(q, 1000)
        self.assertTrue(flags & 8)
        self.assertGreaterEqual(cpu, 500)
        self.assertLess(cpu, 516)


if __name__ == "__main__":
    unittest.main()
