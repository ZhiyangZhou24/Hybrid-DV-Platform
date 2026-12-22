"""Negative controls for the P0-D verdicts, no simulator required."""
import unittest
from run_timing import check_driver, check_interval


class TimingChecks(unittest.TestCase):
    def test_interval(self):
        log = "VCORE_FINISH code=0 txns=258 sim_time=0\n"
        for i in range(256):
            log += f"TIMING_CPU id={i} ns={1000*i}\nTIMING_DUT id={i} ns={1000*i+20}\n"
        row = {"quantum_ns": 1000}
        check_interval(log, row)
        self.assertEqual(row["max_abs_error_ns"], 0)
        for bad in (log.replace("CPU id=1 ns=1000", "CPU id=1 ns=992"),
                    log.replace("DUT id=255 ", "DUT id=254 "),
                    log.replace("DUT id=255 ns=255020", "DUT id=255 ns=258020")):
            with self.assertRaises(ValueError):
                check_interval(bad, row)

    def test_driver(self):
        uart = "TIMING_POLL ready=1 timeout=1\nTIMING_WATCHDOG count=1\nTIMING_BURST count=2\n"
        log = "TIMING_FEED ns=0\nTIMING_FEED ns=20000\nTIMING_EXPIRE ns=52000\n"
        for op, data, val in (("WR", 1000, 0), ("RD", 0, 0), ("RD", 0, 1),
                              ("WR", 8000, 0), ("RD", 0, 0)):
            log += f"{op} addr=0x00000058 size=4 wdata=0x{data:x} -> rdata=0x{val:x} resp=0\n"
        log += "".join(f"t={i*4000} irq -> {1-i%2}\n" for i in range(18))
        row = {"report": dict(irq_rises=9, irq_delivered=2, irq_recovered=8)}
        check_driver(log, uart, row)
        for bad in (log.replace("ns=52000", "ns=32000"), log.replace("rdata=0x1", "rdata=0x0"),
                    log.replace("t=68000 ", "t=69000 ")):
            with self.assertRaises(ValueError):
                check_driver(bad, uart, row)
        row["report"]["irq_delivered"] = 3
        with self.assertRaises(ValueError):
            check_driver(log, uart, row)


if __name__ == "__main__":
    unittest.main()
