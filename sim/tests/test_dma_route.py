"""End-to-end address routing on the OpenTitan DMA host TL-UL port."""
import os
import re
import struct
import tempfile
import unittest
from pathlib import Path

from run_timing import QEMU, SIM, launch, stop, wait_marker
from smoke_checks import check_simv_exit
from time_observe import check_time_report

if os.environ.get("DMA_STANDALONE") == "1":
    # Standalone Verilator route test uses the dedicated model variable.
    SIMV = os.environ.get("DMA_VERILATOR_SIMV") or os.environ.get("DMA_SIMV", SIM / "simv_dma")
else:
    # VCS/UVM route test uses DMA_SIMV from make / --sim-bin-dir, default simv_dma.
    SIMV = os.environ.get("DMA_SIMV", SIM / "simv_dma")
UVM = os.environ.get("DMA_STANDALONE") != "1"
WINDOWS = ["+VCORE_REVERSE", "+TLUL_QRAM_BASE=48000000", "+TLUL_QRAM_SIZE=08000000",
           "+TLUL_MMIO_BASE=09000024", "+TLUL_MMIO_SIZE=4", "+TLUL_LOCAL_BASE=30000000"]


class RouteTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.ram, self.shm, self.sv, self.cpu, self.uart = (
            Path(tmp.name) / name for name in ("ram", "bridge", "sv.log", "cpu.log", "uart"))
        with self.ram.open("wb") as f:
            f.truncate(256 << 20)

    def simulator(self, windows):
        cmd = ["stdbuf", "-oL", "-eL", SIMV, "+UVM_TESTNAME=dma_smoke_test",
               f"+DPI_SHM={self.shm}", f"+DPI_RAM={self.ram}", "+DPI_RAM_BASE=40000000",
               "+DPI_RAM_SIZE=08000000", "+TLUL_ROUTE_TRACE", *windows]
        sim = launch(self.sv, cmd, os.environ)
        self.addCleanup(stop, sim)
        return sim

    def test_invalid_windows(self):
        cases = [
            (WINDOWS[1:], "requires VCORE_REVERSE"),
            (WINDOWS[:-1]+["+TLUL_LOCAL_BASE=48000000"], "overlapping windows"),
            (WINDOWS[:-1]+["+TLUL_LOCAL_BASE=40000000"], "overlapping shared RAM"),
            (WINDOWS[:-1]+["+TLUL_LOCAL_BASE=fffffffc"], "invalid window"),
            (["+TLUL_QRAM_BASE=48000000"], "incomplete QRAM"),
            (WINDOWS[:-1]+["+TLUL_LOCAL_BASE=30000002"], "invalid window"),
        ]
        for args, why in cases:
            with self.subTest(why=why):
                sim = self.simulator(args)
                sim.wait(timeout=10)
                self.assertIn("TL_ROUTE " + why, self.sv.read_text()[-1500:])

    def exercise(self, q, extend=False):
        windows = WINDOWS.copy()
        if extend:
            # Admit 0x50000000 to the QEMU window, but QEMU has no RAM there.
            windows[2] = "+TLUL_QRAM_SIZE=08000004"
        sim = self.simulator(windows)
        wait_marker(sim, self.sv, "bridge ready", 15)
        cmd = [QEMU, "-M", "virt,uvm-proxy=on,gic-version=3,memory-backend=ram",
               "-object", f"memory-backend-file,id=ram,size=256M,mem-path={self.ram},share=on",
               "-m", "256", "-cpu", "cortex-a57", "-serial", f"file:{self.uart}",
               "-display", "none", "-monitor", "none", "-kernel", "guest/dma_route.elf",
               "-global", f"axi-proxy.shm-path={self.shm}", "-global", "axi-proxy.reverse=on",
               "-global", "axi-proxy.reverse-mmio=on"]
        if q:
            cmd += ["-accel", "tcg,thread=single", "-icount", "shift=4,sleep=off",
                    "-global", "axi-proxy.sync-mode=quantum",
                    "-global", f"axi-proxy.sync-quantum-ns={q}"]
        guest = launch(self.cpu, cmd, os.environ)
        self.addCleanup(stop, guest)
        try:
            sim.wait(timeout=45)
            wait_marker(guest, self.uart, "DMA ROUTE PASS", 3)
        finally:
            stop(guest)
            log = self.sv.read_text(errors="replace")
            print("\n".join(l for l in log.splitlines() if "TL_ROUTE " in l or "VCORE_FINISH" in l))
            print(self.cpu.read_text()[-600:])
        self.assertEqual(guest.returncode, 0)
        ok, why = check_simv_exit(log, sim.returncode, True, uvm=UVM)
        self.assertTrue(ok, why)
        ok, why = check_time_report(self.cpu, log, quantum_ns=q)
        self.assertTrue(ok, why)
        rows = re.findall(r"TL_ROUTE path=(\w+) addr=(\w+) wr=(\d) mask=(\w) err=(\d)", log)
        # Verify the exact route of each beat. CPU readback alone cannot
        # distinguish a QEMU access from an accidental direct mapping.
        def beat(path, addr, wr, mask="f", err=0):
            return path, f"{addr:08x}", str(wr), mask, str(err)

        src, dst, hi, last, reg = 0x40100000, 0x40200000, 0x48000000, 0x30000ffc, 0x09000024
        read = beat("shared", src, 0)
        write = beat("shared", dst, 1)
        self.assertEqual(rows, [
            read, beat("shared", hi-4, 1), beat("shared", src+4, 0), beat("qram", hi, 1),
            beat("shared", hi-4, 0), write, beat("qram", hi, 0), beat("shared", dst+4, 1),
            read, beat("qram", hi+8, 1, "2"), read, beat("qram", hi+8, 1, "c"),
            read, beat("qram", hi+12, 1, "7"),
            beat("qram", hi+8, 0), beat("local", last, 1), beat("local", last, 0), write,
            read, beat("mmio", reg, 1), beat("mmio", reg, 0), write,
            read, beat("mmio", reg, 1, "1", 1), beat("reject", reg+4, 0, err=1),
            beat("reject", last+4, 0, err=1), read,
            beat("qram" if extend else "reject", 0x50000000, 1, err=1),
            beat("reject", 0x40a00000, 0, err=1), beat("qram", hi, 0), write])
        # The three-byte tail is split into three scalar writes.
        count = 11 + int(extend)
        self.assertEqual(struct.unpack_from("<4I", self.shm.read_bytes(), 608+7*1584), (count,)*4)

    def test_qemu_decode_error(self):
        self.exercise(0, extend=True)

    def test_async(self):
        self.exercise(0)

    def test_quantum(self):
        self.exercise(1000)


if __name__ == "__main__":
    unittest.main()
