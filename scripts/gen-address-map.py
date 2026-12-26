#!/usr/bin/env python3
"""Generate or check HDVP platform address-map artifacts."""
import argparse
import sys
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hdvsoc_platform as p  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    g = ap.add_mutually_exclusive_group(required=True)
    g.add_argument("--write", action="store_true")
    g.add_argument("--check", action="store_true")
    ap.add_argument("--config", type=Path, default=p.MAP_PATH)
    ap.add_argument("--out-root", type=Path, default=p.REPO_ROOT,
                    help="root directory for generated artifacts (default repo root)")
    a = ap.parse_args()
    try:
        cfg = p.load_config(a.config)
        p.validate_map(cfg)
        files = p.render_files(cfg)
    except p.MapError as exc:
        print(f"ADDRESS_MAP: FAIL ({exc})", file=sys.stderr)
        return 1
    out_root = a.out_root.resolve()
    if a.write:
        for rel, content in files.items():
            out = out_root / rel
            out.parent.mkdir(parents=True, exist_ok=True)
            out.write_text(content)
            print(f"wrote {rel}")
        print(f"ADDRESS_MAP: OK ({len(files)} files, root={out_root})")
        return 0
    bad = 0
    for rel, content in files.items():
        out = out_root / rel
        if not out.is_file():
            print(f"missing generated file: {rel}", file=sys.stderr); bad += 1
        elif out.read_text() != content:
            print(f"generated file drift: {rel} (run scripts/gen-address-map.py --write)", file=sys.stderr); bad += 1
    if bad:
        print(f"ADDRESS_MAP: FAIL ({bad} drift/missing)")
        return 1
    print(f"ADDRESS_MAP: PASS ({len(files)} files, config validated against QEMU virt layout)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
