#!/usr/bin/env python3
"""PLAT-05: real QEMU AXI-19 matrix for offset SPI, single-line, 8-line and
relocated IRQ signal-base configs (generated guest/SV/QEMU all from one config)."""
import copy
import json
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
import hdvsoc_platform as hp  # noqa: E402


def make_case(profile, count, spi_base, sig_base):
    c = hp.load_config(REPO / "platform" / "address-map-alt.json")
    c["name"] = profile
    c["platform"]["profile"] = profile
    c["platform"]["description"] = f"AXI-19 matrix profile {profile}"
    lines = []
    for i in range(count):
        lines.append({
            "name": f"irq{i}",
            "spi": spi_base + i,
            "intid": spi_base + i + 32,
            "signal": sig_base + i,
            "trigger": "edge" if (i % 2 == 1) else "level",
            "active_level": "high",
            "enabled": True,
        })
    c["interrupts"]["lines"] = lines
    c["interrupts"]["proxy_spi"] = spi_base
    c["interrupts"]["vcore_intid"] = spi_base + 32
    c["qemu"]["proxy_irq_spi"] = spi_base
    hp.validate_map(c)
    return c


def main():
    cases = [
        ("matrix-single-spi96-sig60", 1, 96, 60),
        ("matrix-8-spi96-sig56", 8, 96, 56),
        ("matrix-4-reloc-sig57", 4, 48, 57),
    ]
    failed = 0
    with tempfile.TemporaryDirectory(prefix="axi19-matrix-") as td:
        td = Path(td)
        for profile, count, spi_base, sig_base in cases:
            c = make_case(profile, count, spi_base, sig_base)
            cfg = td / f"{profile}.json"
            cfg.write_text(json.dumps(c, indent=2))
            r = subprocess.run(
                [sys.executable, str(REPO / "scripts/platcfg.py"),
                 "--config", str(cfg), "show"],
                capture_output=True, text=True, check=True)
            want = (f"irq_count={count} signals={sig_base}..{sig_base + count - 1}")
            if want not in r.stdout:
                print(f"AXI19_MATRIX_ERROR: platcfg mismatch {profile}: {r.stdout}", file=sys.stderr)
                failed += 1
                continue
            spis = ",".join(str(spi_base + i) for i in range(count))
            r = subprocess.run([str(REPO / "sim/run_axi19_real_irq_verilator.sh"), str(cfg)],
                               capture_output=True, text=True, timeout=120)
            out = r.stdout + r.stderr
            ok = (r.returncode == 0 and
                  f"AXI19_REAL_IRQ_TEST: PASS (profile={profile} irq_count={count} spis={spis}" in out and
                  f"signals={sig_base}..{sig_base + count - 1}" in out and
                  f"GUEST_AXI19_PASS" in out)
            if ok:
                for i in range(count):
                    if f"AXI19_REAL_IRQ_LINE profile={profile} line={i} intid={spi_base + i + 32}" not in out:
                        ok = False
                        break
            if not ok:
                failed += 1
                print(f"AXI19_MATRIX: FAIL {profile} rc={r.returncode}", file=sys.stderr)
                print(out[-6000:], file=sys.stderr)
            else:
                print(f"AXI19_MATRIX: PASS {profile} irq_count={count} spis={spis} "
                      f"signals={sig_base}..{sig_base + count - 1}")
    if failed:
        print(f"AXI19_CONFIG_MATRIX: FAIL failed={failed}", file=sys.stderr)
        return 1
    print(f"AXI19_CONFIG_MATRIX: PASS ({len(cases)} profiles: single/8-line/offset-SPI/relocated-signal)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
