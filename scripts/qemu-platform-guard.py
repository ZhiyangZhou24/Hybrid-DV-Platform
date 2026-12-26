#!/usr/bin/env python3
"""Unified HDVP platform config guard.

Validates a selected unified platform config (QEMU virt/GICv3, secure=off,
GICv2m=off, configurable CPU/RAM/AXI/IRQ/instance fields) against launcher
arguments; incompatible/conflicting/out-of-range combinations are rejected
with concrete reasons before generation or QEMU startup.
"""
import argparse
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hdvsoc_platform as p  # noqa: E402


def _bool(v):
    s = str(v).lower()
    if s in ("1", "on", "true", "yes"):
        return True
    if s in ("0", "off", "false", "no"):
        return False
    raise argparse.ArgumentTypeError(f"expected off/on/0/1, got {v!r}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--machine", default="virt")
    ap.add_argument("--gic-version", type=int, default=3)
    ap.add_argument("--secure", type=_bool, default=False)
    ap.add_argument("--gicv2m", type=_bool, default=False)
    ap.add_argument("--smmu", type=_bool, default=False)
    ap.add_argument("--proxy-base", default="0x0e000000")
    ap.add_argument("--proxy-size", default="0x00010000")
    ap.add_argument("--proxy-irq", type=lambda x: int(x, 0), default=None)
    ap.add_argument("--reverse", type=_bool, default=True)
    ap.add_argument("--reverse-mmio", type=_bool, default=False)
    ap.add_argument("--ram-base", default=None)
    ap.add_argument("--ram-size", default=None)
    ap.add_argument("--cpu-model", default=None)
    ap.add_argument("--cpu-count", type=int, default=None)
    ap.add_argument("--irq-signal-base", default=None)
    ap.add_argument("--config", type=Path, default=None)
    a = ap.parse_args()
    try:
        cfg = p.load_config(a.config) if a.config else p.load_config()
        p.validate_map(cfg)
        errors = p.validate_qemu_config(
            cfg, machine=a.machine, gic_version=a.gic_version, secure=a.secure,
            gicv2m=a.gicv2m, proxy_base=a.proxy_base, proxy_size=a.proxy_size,
            proxy_irq=a.proxy_irq, smmu=a.smmu, reverse=a.reverse,
            reverse_mmio=a.reverse_mmio, ram_base=a.ram_base, ram_size=a.ram_size,
            cpu_model=a.cpu_model, cpu_count=a.cpu_count,
            irq_signal_base=a.irq_signal_base)
    except p.MapError as exc:
        print(f"PLATFORM_CONFIG: FAIL ({exc})", file=sys.stderr)
        return 2
    if errors:
        for e in errors:
            print(f"PLATFORM_CONFIG: REJECT: {e}", file=sys.stderr)
        return 2
    q = cfg["qemu"]
    ncfg = p.normalize_config(cfg)
    print(f"PLATFORM_CONFIG: SUPPORTED profile={ncfg['platform']['profile']} "
          f"machine={a.machine} gic-version={a.gic_version} secure=off gicv2m=off "
          f"cpu={q['cpu_model']}x{q['cpu_count']} "
          f"proxy=0x{p.parse_num(q['proxy_base']):08x}/0x{p.parse_num(q['proxy_size']):x} "
          f"spi={q['proxy_irq_spi']} ram=0x{p.parse_num(q['ram_base']):08x}/0x{p.parse_num(q['ram_size']):x} "
          f"axi-id={ncfg['axi']['id_bits']} irq-lines={len(ncfg['interrupts']['lines'])} "
          f"irq-signal-base={ncfg['interrupts']['lines'][0]['signal']} "
          f"reverse={'on' if a.reverse else 'off'} reverse_mmio=off")
    return 0


if __name__ == "__main__":
    sys.exit(main())
