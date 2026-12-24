#!/usr/bin/env python3
"""CORE-R1-03 static check for UVM time-zero startup, delayed init/READY
handshake, compile list and DPI link command.

Real VCS dynamic run remains BLOCKED when the tool is unavailable; this check
prevents regressions in ordering/ready/config wiring that the R1 review found.
"""
import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TB = ROOT / "sim/vcs/axi_soc_uvm_tb.sv"
CTRL = ROOT / "sim/vcs/axi_core_ctrl_if.sv"
FLIST = ROOT / "sim/vcs/axi_core_vcs.f"
SCRIPT = ROOT / "sim/vcs/verify_vcs_axi_core.sh"


def initial_blocks(text):
    """Return (body, start_index) for each 'initial begin ... end' block."""
    blocks = []
    for m in re.finditer(r"\binitial\s+begin\b", text):
        i = m.end()
        depth = 1
        j = i
        while j < len(text) and depth:
            if text.startswith("begin", j) and (j == 0 or not (text[j - 1].isalnum() or text[j - 1] == "_")):
                depth += 1
                j += 5
                continue
            if text.startswith("end", j) and (j == 0 or not (text[j - 1].isalnum() or text[j - 1] == "_")):
                depth -= 1
                j += 3
                continue
            j += 1
        if depth == 0:
            blocks.append((text[i:j - 3], m.start()))
    return blocks


def check_sources(tb_text=None, ctrl_text=None, flist_text=None, script_text=None):
    tb = TB.read_text() if tb_text is None else tb_text
    ctrl = CTRL.read_text() if ctrl_text is None else ctrl_text
    flist = FLIST.read_text() if flist_text is None else flist_text
    script = SCRIPT.read_text() if script_text is None else script_text
    errors = []
    blocks = initial_blocks(tb)
    timezero = [b for b, _ in blocks if "run_test(" in b]
    delayed = [b for b, _ in blocks if "dpi_bridge_ready" in b or "AXI_CORE_UVM_READY" in b]
    if len(timezero) != 1:
        errors.append(f"expected exactly one initial block with run_test, found {len(timezero)}")
    else:
        b = timezero[0]
        if "uvm_config_db" not in b or "::set" not in b:
            errors.append("run_test block does not set uvm_config_db before run_test")
        ri = b.find("run_test(")
        si = b.find("uvm_config_db")
        if not (0 <= si < ri):
            errors.append("uvm_config_db::set must precede run_test in time-zero block")
        pre = b[:ri]
        if re.search(r"(^|[;\s])(#\s*\d|@\s*\(|wait\s*\(|fork\b)", pre):
            errors.append("timing control before run_test() in time-zero initial block")
    if len(delayed) != 1:
        errors.append(f"expected one delayed init/READY initial block, found {len(delayed)}")
    else:
        b = delayed[0]
        for needle in ("dpi_bridge_attach", "dpi_bridge_reverse_enable",
                       "dpi_bridge_ready", "ctrl.init_done", "AXI_CORE_UVM_READY"):
            if needle not in b:
                errors.append(f"delayed init block missing {needle}")
        if not re.search(r"(#\s*\d|@\s*\(|repeat\s*\()", b):
            errors.append("delayed init block has no explicit delay before enable/ready")
        if "run_test(" in b:
            errors.append("delayed init block must be independent of run_test()")
    if "ctrl.init_done = 1'b1" not in tb:
        errors.append("testbench never raises ctrl.init_done")
    if "ctrl.init_done" not in tb.split("class axi_core_uvm_test", 1)[-1].split("endclass", 1)[0]:
        errors.append("UVM test does not wait on ctrl.init_done")
    if "logic        init_done" not in ctrl and "logic init_done" not in ctrl:
        errors.append("axi_core_ctrl_if missing init_done")
    if "uvm_config_db#(virtual axi_core_ctrl_if)::set" not in tb:
        errors.append("missing uvm_config_db set for ctrl_vif")
    # Compile list and DPI link/startup command.
    for req in ("axi_core_ctrl_if.sv", "qemu_soc_if.sv", "qemu_soc.sv",
                "axi_bidir_dut.sv", "axi_soc_uvm_tb.sv"):
        if req not in flist:
            errors.append(f"axi_core_vcs.f missing {req}")
    for req in ("uvm_pkg.sv", "-f sim/vcs/axi_core_vcs.f", "sim/bridge/dpi_bridge.c",
                "+UVM_TESTNAME=axi_core_uvm_test", "axi_core_vcs_peer.c",
                "AXI_CORE_UVM_READY"):
        if req not in script:
            errors.append(f"verify_vcs_axi_core.sh missing {req}")
    if "check_uvm_startup_static.py" not in script:
        errors.append("verify_vcs_axi_core.sh does not invoke static startup checker")
    return errors


def self_test():
    tb = TB.read_text()
    tz = re.search(r"initial\s+begin\s*:?\s*uvm_time_zero_start.*?\bend\b", tb, re.S)
    if not tz:
        return ["self-test: time-zero initial block not found"]
    # Mutation 1: add a #4 delay before run_test -> must be rejected.
    mt = tb.replace("uvm_config_db#(virtual axi_core_ctrl_if)::set(null, \"*\", \"ctrl_vif\", ctrl);\n    run_test(",
                    "uvm_config_db#(virtual axi_core_ctrl_if)::set(null, \"*\", \"ctrl_vif\", ctrl);\n    #4;\n    run_test(", 1)
    if not check_sources(tb_text=mt):
        return ["self-test: mutation #4-before-run_test was not rejected"]
    # Mutation 2: remove init_done raise -> delayed init/ready handshake broken.
    mt2 = tb.replace("ctrl.init_done = 1'b1;\n", "", 1)
    if not check_sources(tb_text=mt2):
        return ["self-test: mutation missing init_done raise was not rejected"]
    # Mutation 3: remove DPI source from VCS script -> link command broken.
    script = SCRIPT.read_text()
    mt3 = script.replace("sim/bridge/dpi_bridge.c", "sim/bridge/missing.c")
    if not check_sources(script_text=mt3):
        return ["self-test: mutation missing dpi_bridge.c was not rejected"]
    print("VCS_AXI_CORE_STATIC_SELFTEST: PASS (3/3 mutations rejected)")
    return []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--self-test", action="store_true")
    args = ap.parse_args()
    errs = check_sources()
    if errs:
        for e in errs:
            print("VCS_AXI_CORE_STATIC_ERROR: " + e, file=sys.stderr)
        return 1
    print("VCS_AXI_CORE_STATIC: PASS (time-zero config_db/run_test, delayed init/READY init_done handshake, compile list + DPI link)")
    if args.self_test:
        errs = self_test()
        if errs:
            for e in errs:
                print("VCS_AXI_CORE_STATIC_ERROR: " + e, file=sys.stderr)
            return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
