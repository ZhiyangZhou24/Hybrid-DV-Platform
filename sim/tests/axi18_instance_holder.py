#!/usr/bin/env python3
"""AXI-18 test holder: initialize an isolated simulation instance, publish
per-instance signatures, hold its locks/socket, and clean up on stop request.
SIGKILL leaves stale files intentionally to test abnormal exit + restart."""
import argparse
import json
import os
import signal
import sys
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
import axi_instance  # noqa: E402


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--name", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--signature", required=True)
    ap.add_argument("--ready-file", required=True)
    ap.add_argument("--bridge")
    ap.add_argument("--ram")
    ap.add_argument("--socket")
    ap.add_argument("--log-dir")
    ap.add_argument("--hold-seconds", type=float, default=30.0)
    args = ap.parse_args()
    stop = {"flag": False}

    def _sig(_s, _f):
        stop["flag"] = True
    signal.signal(signal.SIGTERM, _sig)
    signal.signal(signal.SIGINT, _sig)

    ready = Path(args.ready_file)
    stop_file = ready.with_suffix(ready.suffix + ".stop")
    done_file = ready.with_suffix(ready.suffix + ".done")
    try:
        cfg = axi_instance.InstanceConfig.build(
            args.name, args.root, bridge=args.bridge, ram=args.ram,
            socket_path=args.socket, log_dir=args.log_dir,
            signature=args.signature)
        cfg.initialize(signature=args.signature)
    except Exception as exc:
        print(f"AXI18_HOLDER_ERROR: {exc}", file=sys.stderr)
        return 2
    manifest = json.loads(cfg.manifest_path.read_text())
    ready.write_text(json.dumps({
        "status": "ready", "pid": os.getpid(), "name": cfg.name,
        "signature": cfg.signature, "config": cfg.to_dict(),
        "manifest": manifest,
    }, indent=2, sort_keys=True) + "\n")
    end = time.monotonic() + args.hold_seconds
    while not stop["flag"] and not stop_file.exists() and time.monotonic() < end:
        time.sleep(0.01)
    cfg.cleanup()
    done_file.write_text(json.dumps({
        "status": "cleaned", "name": args.name, "signature": args.signature,
        "clean": True,
    }) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
