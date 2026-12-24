#!/usr/bin/env python3
"""HDVP-AXI Sprint 1 AXI-02 platform address map tests (stdlib only)."""
import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import hdvsoc_platform as hp  # noqa: E402
import policy_consistency as pc  # noqa: E402
from policy_vectors import POLICY_VECTORS, MMIO_POLICY_VECTORS  # noqa: E402


class PlatformAddressTests(unittest.TestCase):
    def setUp(self):
        self.cfg = hp.load_config()
        hp.validate_map(self.cfg)

    def test_generated_artifacts_and_qemu_layout(self):
        r = subprocess.run([sys.executable, str(REPO / "scripts/gen-address-map.py"), "--check"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        files = hp.render_files(self.cfg)
        for rel, content in files.items():
            self.assertTrue((REPO / rel).is_file(), rel)
            self.assertEqual((REPO / rel).read_text(), content, rel)
        # Compile the generated C header in a tiny translation unit.
        with tempfile.TemporaryDirectory() as td:
            c = Path(td) / "map.c"
            c.write_text('#include "hdvsoc_address_map.h"\n'
                         'int main(void){return hdvsoc_ranges[0].base == HDVSOC_PROXY_BASE ? 0 : 1;}\n')
            cc = subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                                 "-I" + str(REPO / "shared"), "-c", str(c), "-o", str(Path(td) / "map.o")],
                                capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, cc.stderr)
        # Parse actual QEMU virt facts and verify conditional conflicts are documented.
        vtext = (REPO / "third_party/qemu/hw/arm/virt.c").read_text()
        self.assertIn("[VIRT_SECURE_MEM] =         { 0x0e000000, 0x01000000 }", vtext)
        self.assertIn("[VIRT_GIC_V2M] =            { 0x08020000, 0x00001000 }", vtext)
        self.assertIn('[VIRT_GIC_V2M] = 48', vtext)
        self.assertIn("create_secure_ram", vtext)
        self.assertIn("create_v2m", vtext)
        self.assertIn("VIRT_UVM_PROXY_BASE    0x0e000000ULL", (REPO / "patches/qemu.patch").read_text())
        self.assertIn("VIRT_UVM_PROXY_SIZE    0x00010000ULL", (REPO / "patches/qemu.patch").read_text())
        self.assertIn("VIRT_UVM_PROXY_IRQ     48", (REPO / "patches/qemu.patch").read_text())
        self.assertIn('hdvsoc,debug-offset = <0xf000>', (REPO / "docs/generated/hdvsoc-address-map.dtsi").read_text())

    def test_map_validation_rejects_bad_maps(self):
        def rejects(mut):
            c = copy.deepcopy(self.cfg); mut(c)
            with self.assertRaises(hp.MapError):
                hp.validate_map(c)
        rejects(lambda c: c["ranges"][1].__setitem__("size", "0xffffffffffffffff"))
        rejects(lambda c: c["ranges"].append({
            "name": "overlap_ram", "base": "0x40000000", "size": "0x1000",
            "kind": "mmio", "class": "operational"}))
        rejects(lambda c: c["qemu"].__setitem__("secure", True))
        rejects(lambda c: c["qemu"].__setitem__("proxy_size", "0x20000"))
        rejects(lambda c: c["ranges"].pop())
        rejects(lambda c: c["axi"]["reverse"].__setitem__("allow_mmio_default", True))
        rejects(lambda c: c["axi"]["debug"].__setitem__("base_offset", "0xff80"))
        # Fixed first-round whitelist/default flags: mutations must be rejected,
        # never silently rendered differently from Python/C/SV policy.
        rejects(lambda c: c["axi"]["reverse"].__setitem__("allowed_ram_ranges", []))
        rejects(lambda c: c["axi"]["reverse"].__setitem__("allowed_ram_ranges", ["guest_ram", "pl011"]))
        rejects(lambda c: c["axi"]["reverse"].__setitem__("optional_mmio_ranges", []))
        def flip_default(c):
            for r in c["ranges"]:
                if r["name"] == "guest_ram": r["reverse_default"] = False
        def flip_opt(c):
            for r in c["ranges"]:
                if r["name"] == "pl011": r["reverse_opt_in"] = False
        rejects(flip_default)
        rejects(flip_opt)
        # RAM placement/size is fixed to QEMU virt 1 GiB + 256 MiB (-m 256).
        def set_ram(c, base=None, size=None):
            if base is not None:
                c["qemu"]["ram_base"] = base
            if size is not None:
                c["qemu"]["ram_size"] = size
            for r in c["ranges"]:
                if r["name"] == "guest_ram":
                    if base is not None: r["base"] = base
                    if size is not None: r["size"] = size
        rejects(lambda c: set_ram(c, base="0x10000000"))
        rejects(lambda c: set_ram(c, base="0x80000000"))
        rejects(lambda c: set_ram(c, size="0x20000000"))
        rejects(lambda c: set_ram(c, size="0x08000000"))
        rejects(lambda c: set_ram(c, size="0x00001000"))
        # Explicit MMIO whitelist is fixed: mutations must be rejected.
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"].__setitem__("qemu_property", "other"))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"].__setitem__("default_enabled", True))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"].__setitem__("full_width_only", False))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"].__setitem__("registers", []))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"]["registers"][0].__setitem__("base", "0x09000000"))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"]["registers"][0].__setitem__("size", "0x2"))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"]["registers"][0].__setitem__("directions", ["read"]))
        rejects(lambda c: c["axi"]["reverse"]["mmio_opt_in"]["registers"][0].__setitem__("full_width_only", False))
        # Direct QEMU-source validator also rejects wrong base and bad size.
        for mut in (lambda c: set_ram(c, base="0x10000000"),
                    lambda c: set_ram(c, size="0x20000000")):
            c = copy.deepcopy(self.cfg); mut(c)
            with self.assertRaises(hp.MapError):
                hp.validate_qemu_sources(c)

    def test_invalid_ram_config_rejected_before_generator_writes(self):
        before = {rel: (REPO / rel).read_text()
                  for rel in ("shared/hdvsoc_address_map.h", "sim/sv/hdvsoc_address_map.svh",
                              "sim/guest/hdvsoc_address_map.h", "docs/address-map.md")}
        for base, size, needle in (
                ("0x10000000", None, "guest_ram base"),
                ("0x80000000", None, "guest_ram base"),
                (None, "0x20000000", "guest_ram size")):
            c = copy.deepcopy(self.cfg)
            if base:
                c["qemu"]["ram_base"] = base
                next(r for r in c["ranges"] if r["name"] == "guest_ram")["base"] = base
            if size:
                c["qemu"]["ram_size"] = size
                next(r for r in c["ranges"] if r["name"] == "guest_ram")["size"] = size
            with tempfile.TemporaryDirectory() as td:
                cfgp = Path(td) / "bad-map.json"
                cfgp.write_text(json.dumps(c))
                for mode in ("--check", "--write"):
                    r = subprocess.run(
                        [sys.executable, str(REPO / "scripts/gen-address-map.py"),
                         mode, "--config", str(cfgp)],
                        capture_output=True, text=True)
                    self.assertNotEqual(r.returncode, 0, f"{mode} accepted bad RAM {base}/{size}")
                    self.assertIn(needle, r.stderr)
        # Guard also validates a supplied config before printing SUPPORTED.
        c = copy.deepcopy(self.cfg)
        c["qemu"]["ram_base"] = "0x10000000"
        next(r for r in c["ranges"] if r["name"] == "guest_ram")["base"] = "0x10000000"
        with tempfile.TemporaryDirectory() as td:
            cfgp = Path(td) / "bad-map.json"
            cfgp.write_text(json.dumps(c))
            g = subprocess.run(
                [sys.executable, str(REPO / "scripts/qemu-platform-guard.py"),
                 "--config", str(cfgp)],
                capture_output=True, text=True)
            self.assertNotEqual(g.returncode, 0)
            self.assertIn("guest_ram base", g.stderr)
            self.assertNotIn("SUPPORTED", g.stdout)
        for rel, content in before.items():
            self.assertEqual((REPO / rel).read_text(), content, f"{rel} changed by rejected config")

    def test_forward_and_debug_page_policy(self):
        c = self.cfg
        self.assertEqual(hp.validate_forward_access(c, 0x0, 4)[:2], (True, "dut"))
        self.assertEqual(hp.validate_forward_access(c, 0x0f000, 4)[:2], (True, "debug_sv"))
        self.assertEqual(hp.validate_forward_access(c, 0x0f0fc, 4)[:2], (True, "debug_sv"))
        self.assertFalse(hp.validate_forward_access(c, 0x0f0fe, 4)[0])
        self.assertFalse(hp.validate_forward_access(c, 0x10000, 1)[0])
        self.assertFalse(hp.validate_forward_access(c, 0x0fffc, 8)[0])
        self.assertFalse(hp.validate_forward_access(c, 0x2, 4)[0])
        self.assertFalse(hp.validate_forward_access(c, (1 << 64) - 4, 8)[0])

    def test_generated_python_c_sv_policy_vector_match(self):
        # 72 shared vectors (same set as independent review policy.sv):
        # Python policy and generated C helper must match expected + each other.
        expected = [bool(e) for _, _, e in POLICY_VECTORS]
        py = [hp.validate_reverse_access(self.cfg, a, s, False)[0]
              for a, s, _ in POLICY_VECTORS]
        self.assertEqual(len(POLICY_VECTORS), 72)
        self.assertEqual(py, expected)
        c_out = pc.run_c_policy(POLICY_VECTORS)
        self.assertEqual(c_out, expected)
        self.assertEqual(py, c_out)
        sv = (REPO / "sim/sv/hdvsoc_address_map.svh").read_text()
        self.assertIn("function automatic bit hdvsoc_reverse_async_policy_allowed", sv)
        self.assertIn("HDVSOC_REVERSE_ASYNC_ALLOW_MMIO_DEFAULT", sv)
        csrc = (REPO / "sim/bridge/dpi_bridge.c").read_text()
        self.assertIn("hdvsoc_reverse_async_policy_allowed", csrc)
        self.assertIn('hdvsoc_address_map.h', csrc)

    def test_generated_policy_sv_dynamic_match(self):
        # Formal dynamic SV check; `make policy-consistency` runs the same
        # helper without skipping when Verilator is unavailable.
        v = pc.find_verilator()
        if not v:
            self.skipTest("VERILATOR unavailable; run make policy-consistency in env.sh environment")
        expected = [bool(e) for _, _, e in POLICY_VECTORS]
        sv_out = pc.run_sv_policy(POLICY_VECTORS, v)
        self.assertEqual(sv_out, expected)

    def test_mmio_policy_python_c_sv_and_safety(self):
        c = self.cfg
        expected = [bool(e) for _, _, _, _, e in MMIO_POLICY_VECTORS]
        py = pc.python_mmio_policy(MMIO_POLICY_VECTORS, c)
        self.assertEqual(py, expected)
        self.assertEqual(pc.run_c_mmio_policy(MMIO_POLICY_VECTORS), expected)
        v = pc.find_verilator()
        if not v:
            self.skipTest("VERILATOR unavailable; run make policy-consistency")
        self.assertEqual(pc.run_sv_mmio_policy(MMIO_POLICY_VECTORS, v), expected)
        # Unified API checks: default RAM only; explicit UARTIBRD opt-in.
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x40000000, 4, 0),
                         (True, "OKAY", "guest_ram RAM"))
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x09000024, 4, 0, False)[0], False)
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x09000024, 4, 0, True)[0], True)
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x09000024, 4, 1, True)[0], True)
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x09000024, 4, 1, True,
                                                        wstrb_complete=False)[0], False)
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x09000028, 4, 0, True)[0], False)
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x0e000000, 4, 0, True)[0], False)
        self.assertEqual(hp.validate_axi_reverse_access(c, 0x50000000, 4, 0, True)[0], False)

    def test_reverse_access_policy(self):
        c = self.cfg
        self.assertEqual(hp.validate_reverse_access(c, 0x40000000, 8, False), (True, "OKAY", "guest_ram RAM"))
        self.assertEqual(hp.validate_reverse_access(c, 0x4ffffff8, 8, True), (True, "OKAY", "guest_ram RAM"))
        self.assertEqual(hp.validate_reverse_access(c, 0x40000000, 1, False)[0], True)
        self.assertEqual(hp.validate_reverse_access(c, 0x4ffffffc, 4, False)[0], True)
        self.assertFalse(hp.validate_reverse_access(c, 0x50000000, 8, False)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x50000000, 1, False)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x4ffffffc, 8, False)[0])
        # PCIe MMIO/PIO/ECAM and wrong RAM bases are never reverse-allowed.
        for bad_addr in (0x10000000, 0x3efefffc, 0x3f000000, 0x80000000):
            self.assertFalse(hp.validate_reverse_access(c, bad_addr, 4, False)[0],
                             f"accepted non-RAM address {bad_addr:#x}")
        self.assertFalse(hp.validate_reverse_access(c, (1 << 64) - 1, 8, False)[0])
        # Any overlap with proxy window is re-entry, including partial overlap.
        self.assertFalse(hp.validate_reverse_access(c, 0x0e000000, 4, False)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x0dfffffc, 8, False)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x0e00f000, 4, False)[0])
        # PL011 reverse MMIO is off by default, allowed only explicit opt-in.
        self.assertFalse(hp.validate_reverse_access(c, 0x09000000, 4, False)[0])
        self.assertEqual(hp.validate_reverse_access(c, 0x09000000, 4, False, allow_mmio=True)[0], True)
        self.assertFalse(hp.validate_reverse_access(c, 0x09001000, 4, False, allow_mmio=True)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x08000000, 4, False)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x09000002, 4, False)[0])
        self.assertFalse(hp.validate_reverse_access(c, 0x09000000, 3, False)[0])

    def test_qemu_platform_guard(self):
        guard = [sys.executable, str(REPO / "scripts/qemu-platform-guard.py")]
        ok = subprocess.run(guard, capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("SUPPORTED", ok.stdout)
        bad_cases = [
            (["--secure", "on"], "VIRT_SECURE_MEM"),
            (["--gic-version", "2"], "GICv2m"),
            (["--gicv2m", "on"], "SPI 48"),
            (["--proxy-size", "0x20000"], "proxy size"),
            (["--proxy-base", "0x0e010000"], "proxy base"),
            (["--proxy-irq", "49"], "proxy IRQ"),
            (["--smmu", "on"], "SMMU"),
            (["--reverse-mmio", "on"], "reverse MMIO"),
            (["--ram-base", "0x10000000"], "RAM base"),
            (["--ram-base", "0x80000000"], "RAM base"),
            (["--ram-size", "0x20000000"], "RAM size"),
            (["--ram-size", "0x08000000"], "RAM size"),
        ]
        for args, needle in bad_cases:
            r = subprocess.run(guard + args, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0, f"accepted incompatible config {args}")
            self.assertIn(needle, r.stderr, f"missing rejection reason for {args}: {r.stderr}")

    def test_supported_launchers_explicit_config(self):
        # Existing first-round launchers must select the supported GICv3
        # non-secure config explicitly and not enable reverse writes to MMIO.
        for rel in ["sim/dma_smoke.py", "sim/ddr_share_test.py",
                    "sim/tests/test_reverse.py", "sim/tests/test_quantum.py",
                    "sim/tests/test_quantum_faults.py", "linux-driver/run_linux_dma_test.sh"]:
            s = (REPO / rel).read_text()
            self.assertIn("gic-version=3", s, rel)
            self.assertNotIn("secure=on", s, rel)
            self.assertNotIn("gicv2m", s, rel)
        # AXI-06 root reverse transport test must not require VCS/SIMV.
        mk = (REPO / "Makefile").read_text()
        self.assertIn("reverse-transport:", mk)
        self.assertIn("reverse-async:", mk)


if __name__ == "__main__":
    unittest.main()
