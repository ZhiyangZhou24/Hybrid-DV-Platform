"""Negative controls for simulator verdicts and DMA error propagation."""
import sys
import tempfile
from unittest.mock import patch
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from time_observe import check_time_report
from smoke_checks import check_dma_guard, check_simv_exit


class VerdictTests(unittest.TestCase):
    def test_exit(self):
        good = "VCORE_FINISH code=0 txns=6 sim_time=123\n"
        summary = "UVM_ERROR :    0\nUVM_FATAL :    0\n"
        log = good + summary
        self.assertTrue(check_simv_exit(log, 0, True)[0])
        self.assertTrue(check_simv_exit(good, 0, True, uvm=False)[0])
        self.assertFalse(check_simv_exit(log, 23, True)[0])
        self.assertFalse(check_simv_exit(log, 0, False)[0])
        for bad in (good, summary, good + log, log + summary,
                    good.replace("code=0", "code=1") + log,
                    log + summary.replace("FATAL :    0", "FATAL :    1"),
                    log.replace("code=0", "code=0x1"),
                    log.replace("code=0", "code=-1"),
                    log.replace("ERROR :    0", "ERROR :    1"),
                    log.replace("FATAL :    0", "FATAL :    0 invalid")):
            with self.subTest(bad=bad):
                self.assertFalse(check_simv_exit(bad, 0, True)[0])

    @patch.dict("os.environ", {"VCORE_OBSERVE": "1", "VCORE_QUANTUM_NS": "0"})
    def test_observe(self):
        sim = "VCORE_FINISH code=0 txns=2 sim_time=30000"
        report = ("VCORE_TIME mode=observe samples=3 qemu_ns=20 sv_ns=30 "
                  "q0_ns=10 sv0_ns=15 skew_ns=-5 max_abs_ns=5 mean_abs_ns=2.5 "
                  "mmio=2 mmio_qemu_mean_ns=4.5 mmio_qemu_max_ns=7 "
                  "sv_pairs=2 mmio_sv_mean_ns=3 irq_rises=1 irq_delivered=1 "
                  "irq_bh_mean_ns=1.0 irq_bh_max_ns=1\n")
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "qemu.log"
            path.write_text(report)
            self.assertTrue(check_time_report(path, sim, True)[0])
            with patch.dict("os.environ", {"VCORE_OBSERVE": "0"}):
                self.assertFalse(check_time_report(path, sim)[0])
            with patch.dict("os.environ", {"VCORE_QUANTUM_NS": "1000"}):
                quantum = report.replace("mode=observe", "mode=quantum quantum_ns=1000 "
                                         "sync_flags=6 grants=2 sv_lead_ns=505")
                quantum = quantum.replace("q0_ns=10 sv0_ns=15", "q0_ns=0 sv0_ns=0")
                quantum = quantum.replace("qemu_ns=20 sv_ns=30", "qemu_ns=1020 sv_ns=1025")
                path.write_text(quantum)
                self.assertTrue(check_time_report(path, sim, True)[0])
                for bad in (quantum.replace("flags=6", "flags=10"),
                            quantum.replace("lead_ns=505", "lead_ns=1001"),
                            quantum.replace("max_abs_ns=5", "max_abs_ns=1001"),
                            quantum.replace("grants=2", "grants=0"),
                            quantum.replace("quantum_ns=1000", "quantum_ns=5000")):
                    path.write_text(bad)
                    self.assertFalse(check_time_report(path, sim)[0])
            for bad in ("", report * 2, report.replace("=-5", "=5"),
                        report.replace("samples=3", "samples=0"),
                        report.replace("mmio=2", "mmio=1"),
                        report.replace("irq_delivered=1", "irq_delivered=0"),
                        report.replace("sv_pairs=2", "sv_pairs=bad")):
                path.write_text(bad)
                self.assertFalse(check_time_report(path, sim, True)[0])

    def test_dma(self):
        lines = [
            f"UVM_INFO [DPI_BR] t=5 seq={i} {op} addr=0x{addr:08x} size=4 "
            f"wdata=0x{wd:x} -> rdata=0x0 resp=3\n"
            for i, (op, addr, wd) in enumerate([
                ("RD", 0x200, 0), ("RD", 0x244, 0), ("WR", 0x244, 0x80000100),
                ("RD", 0x238, 0), ("WR", 0x238, 0xaa)], 1)
        ]
        log = "".join(lines)
        self.assertTrue(check_dma_guard(log)[0])
        for line in lines:
            for replacement in ("", line + line, line.replace("resp=3", "resp=0"),
                                line.replace("resp=3", "resp=2")):
                with self.subTest(line=line, replacement=replacement):
                    self.assertFalse(check_dma_guard(log.replace(line, replacement))[0])
        self.assertFalse(check_dma_guard(log + lines[-1].replace("0238", "f004"))[0])


if __name__ == "__main__":
    if unittest.main(exit=False).result.wasSuccessful():
        print("SMOKE_CHECKS: PASS")
    else:
        sys.exit(1)
