"""QEMU time mode arguments and smoke-test report validation."""
import os
import re
from pathlib import Path


def parse_time(line):
    fields = line.split()
    if fields[:2] not in (["VCORE_TIME", "mode=observe"], ["VCORE_TIME", "mode=quantum"]):
        raise ValueError("wrong time mode")
    values = {}
    for item in fields[2:]:
        k, v = item.split("=", 1)
        if k in values:
            raise ValueError(f"duplicate time field {k}")
        values[k] = float(v) if "mean" in k else int(v)
    return values


def time_args():
    """Configure one clock owner. Fast and observe retain the existing CPU mode."""
    q = int(os.environ.get("VCORE_QUANTUM_NS", "0"))
    if q:
        if not 1000 <= q <= 1000000:
            raise ValueError("VCORE_QUANTUM_NS must be 1000..1000000")
        return ["-accel", "tcg,thread=single", "-smp", "1",
                "-icount", "shift=4,sleep=off", "-global", "axi-proxy.sync-mode=quantum",
                "-global", f"axi-proxy.sync-quantum-ns={q}"]
    if os.environ.get("VCORE_OBSERVE") == "1":
        return ["-global", "axi-proxy.sync-mode=observe"]
    return []


def check_time_report(path, sim_log, require_irq=False, *, quantum_ns=None):
    if not Path(path).is_file():
        return False, "missing QEMU log"
    lines = [s for s in Path(path).read_text(errors="replace").splitlines()
             if s.startswith("VCORE_TIME ")]
    if not (time_args() if quantum_ns is None else quantum_ns):
        return not lines, "unexpected time report in off mode"
    if len(lines) != 1:
        return False, f"expected one time report, got {len(lines)}"
    try:
        v = parse_time(lines[0])
        q = int(os.environ.get("VCORE_QUANTUM_NS", "0")) if quantum_ns is None else quantum_ns
        if (lines[0].split()[1] == "mode=quantum") != bool(q):
            return False, "wrong reported sync mode"
        # QUANTUM | DONE, with no FAILED bit. The last response may precede
        # the boundary callback by one instruction.
        if q and (v["quantum_ns"] != q or v["sync_flags"] != (2 | 4)
                  or v["q0_ns"] or v["sv0_ns"] or v["grants"] < 0
                  or not 0 <= v["sv_lead_ns"] <= q or v["max_abs_ns"] > q
                  or v["grants"] < v["qemu_ns"] // (q // 2) - 1):
            return False, f"quantum violation: {lines[0]}"
        finish = re.search(r"VCORE_FINISH code=0 txns=(\d+)", sim_log)
        if not finish or v["mmio"] != int(finish[1]) or v["mmio"] < 1:
            return False, "MMIO count differs from SV"
        if not (v["samples"] >= v["mmio"] and 0 < v["sv_pairs"] <= v["mmio"]
                and v["qemu_ns"] >= v["q0_ns"] >= 0
                and v["sv_ns"] > v["sv0_ns"] >= 0):
            return False, "missing or regressing clock samples"
        skew = v["qemu_ns"] - v["q0_ns"] - (v["sv_ns"] - v["sv0_ns"])
        if not (skew == v["skew_ns"] and abs(skew) <= v["max_abs_ns"]
                and 0 <= v["mean_abs_ns"] <= v["max_abs_ns"]
                and 0 <= v["mmio_qemu_mean_ns"] <= v["mmio_qemu_max_ns"]
                and v["mmio_sv_mean_ns"] >= 0
                and 0 <= v["irq_bh_mean_ns"] <= v["irq_bh_max_ns"]
                and v["irq_rises"] >= v["irq_delivered"] >= int(require_irq)):
            return False, "inconsistent time statistics"
    except (ValueError, KeyError, IndexError) as exc:
        return False, f"malformed time report: {exc}"
    print(lines[0])
    return True, ""
