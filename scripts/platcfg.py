#!/usr/bin/env python3
"""Emit normalized platform config values for launchers/tests (single source)."""
import argparse
import json
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hdvsoc_platform as hp  # noqa: E402


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--config", type=Path, default=hp.MAP_PATH)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("qemu-args", help="print qemu platform args, one per line")
    sub.add_parser("sv-plusargs", help="print SV platform plusargs, one per line")
    sub.add_parser("json", help="print generated-style normalized JSON")
    sub.add_parser("show", help="print human summary")
    sub.add_parser("check", help="validate config")
    sub.add_parser("irq-map", help="print IRQ map lines as name spi intid signal trigger")
    a = ap.parse_args()
    try:
        cfg = hp.load_config(a.config)
        hp.validate_map(cfg)
    except hp.MapError as exc:
        print(f"PLATFORM_CONFIG: FAIL ({exc})", file=sys.stderr)
        return 2
    n = hp.normalize_config(cfg)
    if a.cmd == "qemu-args":
        for x in hp.qemu_platform_args(n):
            print(x)
    elif a.cmd == "sv-plusargs":
        for x in hp.sv_platform_plusargs(n):
            print(x)
    elif a.cmd == "json":
        print(json.dumps(n, indent=2, sort_keys=True))
    elif a.cmd == "irq-map":
        for ln in n["interrupts"]["lines"]:
            print(f"{ln['name']} {ln['spi']} {ln['intid']} {ln['signal']} {ln['trigger']}")
    elif a.cmd == "show":
        p = hp.sv_platform_params(n)
        print(f"profile={p['profile']} name={n['name']} sha256={hp.config_sha256(n)}")
        print("qemu_args=" + " ".join(hp.qemu_platform_args(n)))
        print(f"cpu={p['cpu_model']}x{p['cpu_count']} ram={p['ram_base']:#x}/{p['ram_size']:#x} "
              f"axi m/s={p['m_addr_bits']}/{p['s_addr_bits']} data={p['data_bits']} id={p['id_bits']} "
              f"irq_count={p['irq_count']} signals={p['irq_signal_base']}..{p['irq_signal_base']+p['irq_count']-1}")
    elif a.cmd == "check":
        print(f"PLATFORM_CONFIG: PASS profile={n['platform']['profile']} "
              f"sha256={hp.config_sha256(n)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
