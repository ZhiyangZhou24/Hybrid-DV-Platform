"""Common verdicts for QEMU/RTL smoke tests. These functions have no side effects."""
import re


def check_simv_exit(log, rc, exited_naturally, *, uvm=True):
    if not exited_naturally:
        return False, "simulator did not exit naturally"
    if rc != 0:
        return False, f"simulator exit code {rc} (expected 0)"
    finishes = [line.strip() for line in log.splitlines() if "VCORE_FINISH" in line]
    if len(finishes) != 1 or not re.fullmatch(
            r"VCORE_FINISH\s+code=0(?:\s+txns=\d+\s+sim_time=\d+)?", finishes[0]):
        return False, f"expected one successful VCORE_FINISH, got {finishes!r}"
    if uvm:
        for name in ("UVM_ERROR", "UVM_FATAL"):
            counts = re.findall(rf"^[ \t]*{name}[ \t]*:[ \t]*(.*)$", log, re.M)
            if [s.strip() for s in counts] != ["0"]:
                return False, f"expected one zero {name} summary, got {counts!r}"
    return True, ""


# Match only completed transfers, logged after the AXI B or R handshake.
_BUS_RESULT = re.compile(
    r"\bseq=(\d+)\s+(RD|WR) addr=0x([0-9a-f]+) size=(\d+) wdata=0x([0-9a-f]+)"
    r" -> rdata=0x\w+ resp=(\d+)\s*$", re.I | re.M)


def check_dma_guard(log):
    expected = [
        ("RD", 0x200, 4, 0, 3),
        ("RD", 0x244, 4, 0, 3),
        ("WR", 0x244, 4, 0x80000100, 3),
        ("RD", 0x238, 4, 0, 3),
        ("WR", 0x238, 4, 0xaa, 3),
    ]
    actual = []
    for _, op, addr, size, data, resp in _BUS_RESULT.findall(log):
        offset = int(addr, 16)
        if offset >= 0x200:
            actual.append((op, offset, int(size), int(data, 16), int(resp)))
    if actual != expected:
        return False, f"DMA guard expected {expected!r}, saw {actual!r}"
    return True, ""
