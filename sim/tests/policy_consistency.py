#!/usr/bin/env python3
"""Dynamic Python/C/SV address-policy consistency check (Sprint 1 R3).

All three backends evaluate the shared 72-case vector set from policy_vectors.py:
Python validate_reverse_access, the generated C helper compiled from
shared/hdvsoc_address_map.h, and the generated SV helper compiled/executed by
Verilator from sim/sv/hdvsoc_address_map.svh.
"""
from __future__ import annotations
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
from policy_vectors import POLICY_VECTORS, MMIO_POLICY_VECTORS  # noqa: E402


def find_verilator() -> str | None:
    cand = os.environ.get("VERILATOR") or shutil.which("verilator")
    if cand and os.path.isfile(cand) and os.access(cand, os.X_OK):
        return cand
    return None


def run_c_policy(vectors=POLICY_VECTORS, repo_root=REPO_ROOT):
    with tempfile.TemporaryDirectory(prefix="hdvp-policy-c-") as td:
        td = Path(td)
        src = td / "policy.c"
        lines = [
            "#include <stdio.h>",
            "#include <stdint.h>",
            '#include "hdvsoc_address_map.h"',
            "int main(void) {",
        ]
        for addr, size, _ in vectors:
            lines.append(
                f'    printf("POLICY:%d\\n", hdvsoc_reverse_async_policy_allowed('
                f'UINT64_C(0x{addr:016x}), {size}u));'
            )
        lines += ["    return 0;", "}"]
        src.write_text("\n".join(lines) + "\n")
        exe = td / "policy"
        cmd = ["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
               "-I" + str(repo_root / "shared"), str(src), "-o", str(exe)]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"C policy compile failed: {r.stderr}")
        out = subprocess.check_output([str(exe)], text=True)
        return _parse_policy_lines(out, len(vectors), "C")


def run_sv_policy(vectors=POLICY_VECTORS, verilator=None, repo_root=REPO_ROOT):
    if verilator is None:
        verilator = find_verilator()
    if not verilator:
        raise RuntimeError("VERILATOR is not available (source env.sh or set VERILATOR)")
    with tempfile.TemporaryDirectory(prefix="hdvp-policy-sv-") as td:
        td = Path(td)
        sv = td / "policy_tb.sv"
        lines = [
            "module policy_tb;",
            "`include \"hdvsoc_address_map.svh\"",
            "initial begin",
        ]
        for addr, size, _ in vectors:
            lines.append(
                f'  $display("POLICY:%0d", hdvsoc_reverse_async_policy_allowed('
                f"64'h{addr:016x}, {size}));"
            )
        lines += [
            "  $finish;",
            "end",
            "endmodule",
        ]
        sv.write_text("\n".join(lines) + "\n")
        obj = td / "obj"
        exe = td / "policy_tb"
        cmd = [
            verilator, "--binary", "--timing", "--assert", "-Wno-fatal",
            "--timescale", "1ns/1ps", "--top-module", "policy_tb",
            "--Mdir", str(obj), "-I" + str(repo_root / "sim/sv"),
            str(sv), "-o", str(exe),
        ]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"SV policy compile failed: {r.stdout[-2000:]}\n{r.stderr[-2000:]}")
        run = subprocess.run([str(exe)], capture_output=True, text=True)
        if run.returncode != 0:
            raise RuntimeError(f"SV policy run failed rc={run.returncode}: {run.stdout[-2000:]}\n{run.stderr[-2000:]}")
        return _parse_policy_lines(run.stdout, len(vectors), "SV")


def run_c_mmio_policy(vectors=MMIO_POLICY_VECTORS, repo_root=REPO_ROOT):
    with tempfile.TemporaryDirectory(prefix="hdvp-mmio-c-") as td:
        td = Path(td); src = td / "mmio.c"
        lines = ["#include <stdio.h>", "#include <stdint.h>",
                 '#include "hdvsoc_address_map.h"', "int main(void) {"]
        for addr, size, wr, en, _ in vectors:
            lines.append(
                f'    printf("POLICY:%d\\n", hdvsoc_reverse_mmio_policy_allowed('
                f'UINT64_C(0x{addr:016x}), {size}u, {1 if wr else 0}, {1 if en else 0}));')
        lines += ["    return 0;", "}"]
        src.write_text("\n".join(lines) + "\n")
        exe = td / "mmio"
        cmd = ["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
               "-I" + str(repo_root / "shared"), str(src), "-o", str(exe)]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"C MMIO policy compile failed: {r.stderr}")
        out = subprocess.check_output([str(exe)], text=True)
        return _parse_policy_lines(out, len(vectors), "C-MMIO")


def run_sv_mmio_policy(vectors=MMIO_POLICY_VECTORS, verilator=None, repo_root=REPO_ROOT):
    if verilator is None:
        verilator = find_verilator()
    if not verilator:
        raise RuntimeError("VERILATOR is not available (source env.sh or set VERILATOR)")
    with tempfile.TemporaryDirectory(prefix="hdvp-mmio-sv-") as td:
        td = Path(td); sv = td / "mmio_tb.sv"
        lines = ["module mmio_tb;", "`include \"hdvsoc_address_map.svh\"", "initial begin"]
        for addr, size, wr, en, _ in vectors:
            lines.append(
                f'  $display("POLICY:%0d", hdvsoc_reverse_mmio_policy_allowed('
                f"64'h{addr:016x}, {size}, {1 if wr else 0}, {1 if en else 0}));")
        lines += ["  $finish;", "end", "endmodule"]
        sv.write_text("\n".join(lines) + "\n")
        obj = td / "obj"; exe = td / "mmio_tb"
        cmd = [verilator, "--binary", "--timing", "--assert", "-Wno-fatal",
               "--timescale", "1ns/1ps", "--top-module", "mmio_tb",
               "--Mdir", str(obj), "-I" + str(repo_root / "sim/sv"),
               str(sv), "-o", str(exe)]
        r = subprocess.run(cmd, capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(f"SV MMIO policy compile failed: {r.stdout[-2000:]}\n{r.stderr[-2000:]}")
        run = subprocess.run([str(exe)], capture_output=True, text=True)
        if run.returncode != 0:
            raise RuntimeError(f"SV MMIO policy run failed rc={run.returncode}: {run.stdout[-2000:]}")
        return _parse_policy_lines(run.stdout, len(vectors), "SV-MMIO")


def python_mmio_policy(vectors, cfg):
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
    import hdvsoc_platform as hp  # noqa: E402
    return [hp.validate_axi_reverse_access(cfg, addr, size, wr,
                                           mmio_enabled=en)[0]
            for addr, size, wr, en, _ in vectors]


def _parse_policy_lines(text, count, backend):
    vals = []
    for line in text.splitlines():
        m = re.fullmatch(r"POLICY:([01])", line.strip())
        if m:
            vals.append(m.group(1) == "1")
    if len(vals) != count:
        raise RuntimeError(f"{backend} policy returned {len(vals)} results, expected {count}; output={text[-1000:]!r}")
    return vals


def python_policy(vectors, cfg):
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
    import hdvsoc_platform as hp  # noqa: E402
    return [hp.validate_reverse_access(cfg, addr, size, False)[0]
            for addr, size, _ in vectors]


def main():
    sys.path.insert(0, str(REPO_ROOT / "scripts"))
    import hdvsoc_platform as hp  # noqa: E402
    try:
        cfg = hp.load_config()
        hp.validate_map(cfg)
        expected = [bool(e) for _, _, e in POLICY_VECTORS]
        py = python_policy(POLICY_VECTORS, cfg)
        c = run_c_policy(POLICY_VECTORS)
        sv = run_sv_policy(POLICY_VECTORS)
        m_exp = [bool(e) for _, _, _, _, e in MMIO_POLICY_VECTORS]
        m_py = python_mmio_policy(MMIO_POLICY_VECTORS, cfg)
        m_c = run_c_mmio_policy(MMIO_POLICY_VECTORS)
        m_sv = run_sv_mmio_policy(MMIO_POLICY_VECTORS)
    except Exception as exc:  # report clean failure for formal regression
        print(f"POLICY_CONSISTENCY: FAIL ({exc})", file=sys.stderr)
        return 1
    ok = True
    for (addr, size, exp), p, cv, svv in zip(POLICY_VECTORS, py, c, sv):
        if not (p == cv == svv == exp):
            ok = False
            print(f"POLICY_CONSISTENCY: MISMATCH RAM addr=0x{addr:x} size={size} "
                  f"expected={int(exp)} python={int(p)} c={int(cv)} sv={int(svv)}",
                  file=sys.stderr)
    for (addr, size, wr, en, exp), p, cv, svv in zip(MMIO_POLICY_VECTORS, m_py, m_c, m_sv):
        if not (p == cv == svv == exp):
            ok = False
            print(f"POLICY_CONSISTENCY: MISMATCH MMIO addr=0x{addr:x} size={size} "
                  f"write={int(wr)} enabled={int(en)} expected={int(exp)} "
                  f"python={int(p)} c={int(cv)} sv={int(svv)}", file=sys.stderr)
    if not ok:
        return 1
    print(f"POLICY_CONSISTENCY: PASS ({len(POLICY_VECTORS)} RAM + "
          f"{len(MMIO_POLICY_VECTORS)} MMIO vectors: Python=C=SV=expected)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
