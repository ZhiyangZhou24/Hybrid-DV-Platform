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
        # Configurable power-of-two RAM sizes in [64MiB, 1GiB] are valid;
        # non-power-of-two / out-of-range sizes are rejected.
        rejects(lambda c: set_ram(c, size="0x30000000"))
        rejects(lambda c: set_ram(c, size="0x00001000"))
        rejects(lambda c: set_ram(c, size="0x80000000"))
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
                    lambda c: set_ram(c, size="0x30000000")):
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
                (None, "0x30000000", "guest_ram size")):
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

    def test_unified_platform_config_generation_and_validation(self):
        default = hp.normalize_config(hp.load_config())
        self.assertEqual(default["schema"], 2)
        self.assertEqual(default["qemu"]["cpu_count"], 1)
        self.assertEqual(default["qemu"]["cpu_model"], "cortex-a57")
        self.assertEqual(hp.parse_num(default["qemu"]["ram_size"]), 0x10000000)
        self.assertEqual(default["axi"]["id_bits"], 4)
        self.assertEqual(default["axi"]["m_addr_bits"], 32)
        self.assertEqual(default["axi"]["s_addr_bits"], 64)
        self.assertEqual(len(default["interrupts"]["lines"]), 1)
        self.assertEqual(hp.qemu_platform_args(default),
                         ["-machine", "virt,uvm-proxy=on,gic-version=3",
                          "-cpu", "cortex-a57", "-smp", "1", "-m", "256",
                          "-global", "axi-proxy.irq-line=56"])
        # Legacy schema-1 input without new sections stays readable/compatible.
        legacy = copy.deepcopy(default)
        legacy["schema"] = 1
        legacy.pop("platform", None)
        legacy["qemu"].pop("cpu_model", None)
        legacy["qemu"].pop("cpu_count", None)
        legacy["axi"].pop("m_addr_bits", None)
        legacy["axi"].pop("s_addr_bits", None)
        legacy["axi"].pop("data_bits", None)
        legacy["axi"].pop("id_bits", None)
        legacy["interrupts"].pop("lines", None)
        hp.validate_map(legacy)
        self.assertEqual(hp.qemu_platform_args(legacy)[5], "1")

        alt_path = REPO / "platform" / "address-map-alt.json"
        alt = hp.load_config(alt_path)
        hp.validate_map(alt)
        nalt = hp.normalize_config(alt)
        self.assertEqual(nalt["qemu"]["cpu_count"], 2)
        self.assertEqual(hp.parse_num(nalt["qemu"]["ram_size"]), 0x08000000)
        self.assertEqual(nalt["axi"]["id_bits"], 8)
        self.assertEqual(len(nalt["interrupts"]["lines"]), 4)
        self.assertEqual(hp.qemu_machine_string(nalt),
                         "virt,uvm-proxy=on,gic-version=3,uvm-proxy-num-irqs=4,uvm-proxy-irq-base=48")
        self.assertEqual(hp.qemu_platform_args(nalt)[4:8], ["-smp", "2", "-m", "128"])
        self.assertEqual(hp.qemu_platform_args(nalt)[8:10],
                         ["-global", "axi-proxy.irq-line=56"])
        self.assertEqual(hp.qemu_platform_args(nalt)[-2:], ["-global", "axi-proxy.irq-edge-mask=10"])
        self.assertEqual([ln["trigger"] for ln in nalt["interrupts"]["lines"]],
                         ["level", "edge", "level", "edge"])
        self.assertNotEqual(hp.config_sha256(default), hp.config_sha256(nalt))

        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            w = subprocess.run([sys.executable, str(REPO / "scripts/gen-address-map.py"),
                                "--write", "--config", str(alt_path), "--out-root", str(td)],
                               capture_output=True, text=True)
            self.assertEqual(w.returncode, 0, w.stdout + w.stderr)
            chk = subprocess.run([sys.executable, str(REPO / "scripts/gen-address-map.py"),
                                  "--check", "--config", str(alt_path), "--out-root", str(td)],
                                 capture_output=True, text=True)
            self.assertEqual(chk.returncode, 0, chk.stdout + chk.stderr)
            rendered = hp.render_files(alt)
            for rel, content in rendered.items():
                out = td / rel
                self.assertTrue(out.is_file(), rel)
                self.assertEqual(out.read_text(), content, rel)
            self.assertIn("hdvsoc,irq-count = <4>", (td / "docs/generated/hdvsoc-address-map.dtsi").read_text())
            self.assertIn("interrupts = <0 0x30 4>, <0 0x31 1>, <0 0x32 4>, <0 0x33 1>",
                          (td / "docs/generated/hdvsoc-address-map.dtsi").read_text())
            self.assertIn("hdvsoc_irq_lines[HDVSOC_IRQ_COUNT]", (td / "shared/hdvsoc_platform_config.h").read_text())
            self.assertIn("localparam int HDVSOC_AXI_ID_BITS = 8;",
                          (td / "sim/sv/hdvsoc_platform_config.svh").read_text())
            import json as _json
            pj = _json.loads((td / "docs/generated/hdvsoc-platform-config.json").read_text())
            self.assertEqual(pj["sv_platform_params"]["cpu_count"], 2)
            self.assertEqual(pj["sv_platform_params"]["id_bits"], 8)
            self.assertEqual(pj["sv_platform_params"]["irq_spis"], [48, 49, 50, 51])
            self.assertEqual(pj["sv_platform_params"]["irq_edges"], [False, True, False, True])
            # Compile generated C headers for alt config.
            csrc = td / "plat.c"
            csrc.write_text('#include "hdvsoc_platform_config.h"\n'
                            '#include "hdvsoc_address_map.h"\n'
                            'int main(void){return (HDVSOC_CPU_COUNT==2 && HDVSOC_AXI_ID_BITS==8 && '
                            'HDVSOC_IRQ_COUNT==4 && hdvsoc_irq_lines[1].spi==49 && '
                            'HDVSOC_RAM_SIZE==0x08000000ull) ? 0 : 1;}\n')
            cc = subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                                 "-I" + str(td / "shared"), str(csrc), "-o", str(td / "plat")],
                                capture_output=True, text=True)
            self.assertEqual(cc.returncode, 0, cc.stderr)
            run = subprocess.run([str(td / "plat")])
            self.assertEqual(run.returncode, 0)
        # CLI emits launcher args from the same source.
        cli = subprocess.run([sys.executable, str(REPO / "scripts/platcfg.py"),
                              "--config", str(alt_path), "qemu-args"],
                             capture_output=True, text=True)
        self.assertEqual(cli.returncode, 0, cli.stderr)
        self.assertEqual(cli.stdout.splitlines(),
                         ["-machine", "virt,uvm-proxy=on,gic-version=3,uvm-proxy-num-irqs=4,uvm-proxy-irq-base=48",
                          "-cpu", "cortex-a57", "-smp", "2", "-m", "128",
                          "-global", "axi-proxy.irq-line=56",
                          "-global", "axi-proxy.irq-edge-mask=10"])
        show = subprocess.run([sys.executable, str(REPO / "scripts/platcfg.py"),
                               "--config", str(alt_path), "show"],
                              capture_output=True, text=True)
        self.assertIn("profile=alt-4irq-2cpu-128m-id8", show.stdout)
        self.assertIn("irq_count=4 signals=56..59", show.stdout)

        # Reject conflicting/out-of-range unified config mutations.
        def bad(mut):
            c = copy.deepcopy(alt); mut(c)
            with self.assertRaises(hp.MapError):
                hp.validate_map(c)
        bad(lambda c: c["qemu"].__setitem__("cpu_count", 0))
        bad(lambda c: c["qemu"].__setitem__("cpu_count", 9))
        bad(lambda c: c["qemu"].__setitem__("cpu_model", ""))
        bad(lambda c: c["axi"].__setitem__("id_bits", 9))
        bad(lambda c: c["axi"].__setitem__("m_addr_bits", 16))
        bad(lambda c: c["axi"].__setitem__("data_bits", 32))
        bad(lambda c: c["platform"]["instance"].__setitem__("bridge_size", 0))
        bad(lambda c: c["interrupts"]["lines"][1].__setitem__("name", "irq0"))
        bad(lambda c: c["interrupts"]["lines"][1].__setitem__("spi", 48))
        bad(lambda c: c["interrupts"]["lines"][1].__setitem__("spi", 112))
        bad(lambda c: c["interrupts"]["lines"][1].__setitem__("signal", 60))
        bad(lambda c: c["interrupts"]["lines"][1].__setitem__("trigger", "pulse"))
        bad(lambda c: c["interrupts"]["lines"][1].__setitem__("active_level", "low"))
        bad(lambda c: c["interrupts"]["lines"][0].__setitem__("spi", 49))
        bad(lambda c: c["interrupts"]["lines"].extend(
            [dict(c["interrupts"]["lines"][1], name=f"x{i}", spi=50+i, intid=82+i, signal=58+i)
             for i in range(8)]))
        # Guard accepts alt config with matching args and rejects mismatches.
        guard = [sys.executable, str(REPO / "scripts/qemu-platform-guard.py"),
                 "--config", str(alt_path)]
        ok = subprocess.run(guard + ["--ram-size", "0x08000000", "--cpu-count", "2"],
                            capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        self.assertIn("profile=alt-4irq-2cpu-128m-id8", ok.stdout)
        for args, needle in (
                (["--ram-size", "0x10000000"], "RAM size"),
                (["--cpu-count", "1"], "CPU count"),
                (["--cpu-model", "cortex-a72"], "CPU model"),
                (["--proxy-irq", "49"], "proxy IRQ"),
                (["--irq-signal-base", "57"], "IRQ signal base")):
            r = subprocess.run(guard + args, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0, f"accepted {args}")
            self.assertIn(needle, r.stderr, f"missing {needle} for {args}: {r.stderr}")

    def test_irq_mapping_signal_dtsi_and_guest_consistency(self):
        """PLAT-01/02/04/06: SPI continuity, reserved IRQ signals, DTSI flags,
        normalized defaults and DTB parse."""
        import subprocess
        alt = hp.load_config(REPO / "platform" / "address-map-alt.json")

        def set_spi_lines(cfg, base_spi, count=None):
            lines = cfg["interrupts"]["lines"]
            if count is not None:
                tmpl = copy.deepcopy(lines[0])
                lines[:] = [copy.deepcopy(tmpl) for _ in range(count)]
                for i, ln in enumerate(lines):
                    ln["name"] = f"irq{i}"
            for i, ln in enumerate(lines):
                ln["spi"] = base_spi + i
                ln["intid"] = base_spi + i + 32
            cfg["interrupts"]["proxy_spi"] = base_spi
            cfg["interrupts"]["vcore_intid"] = base_spi + 32
            cfg["qemu"]["proxy_irq_spi"] = base_spi

        # SPI mapping must be contiguous from line0 (QEMU connects base+i).
        for bad_lines in (
                [(48, 80), (48, 81), (50, 82), (51, 83)],  # hole after line0
                [(48, 80), (50, 82), (49, 81), (51, 83)],  # swapped lines 1/2
                [(48, 80), (49, 81), (50, 82), (52, 84)]): # hole at last
            c = copy.deepcopy(alt)
            for ln, (spi, intid) in zip(c["interrupts"]["lines"], bad_lines):
                ln["spi"] = spi
                ln["intid"] = intid
            with self.assertRaises(hp.MapError):
                hp.validate_map(c)
        # Crossing reserved platform-bus window (112..175) is rejected.
        c = copy.deepcopy(alt)
        set_spi_lines(c, 108, count=5)
        # line0 == proxy_spi 108; 108..112 crosses 112 into reserved gap.
        with self.assertRaises(hp.MapError):
            hp.validate_map(c)
        # Offset SPI range 96..99 is valid (INTID 128..131) and passed to QEMU.
        c = copy.deepcopy(alt)
        set_spi_lines(c, 96)
        hp.validate_map(c)
        self.assertIn("uvm-proxy-irq-base=96", hp.qemu_machine_string(c))
        self.assertEqual(hp.qemu_platform_args(c)[9], "axi-proxy.irq-line=56")
        rendered = hp.render_files(c)
        dtsi = rendered["docs/generated/hdvsoc-address-map.dtsi"]
        self.assertIn("<0 0x60 4>, <0 0x61 1>, <0 0x62 4>, <0 0x63 1>", dtsi)
        # Single-line and 8-line profiles: validate/generate/compile.
        for count, base_spi, base_sig in ((1, 48, 56), (1, 96, 60), (8, 48, 56), (8, 96, 56)):
            c = copy.deepcopy(alt)
            set_spi_lines(c, base_spi, count=count)
            for i, ln in enumerate(c["interrupts"]["lines"]):
                ln["signal"] = base_sig + i
                ln["trigger"] = "edge" if (i % 2 == 1) else "level"
            c["interrupts"]["proxy_spi"] = base_spi
            c["interrupts"]["vcore_intid"] = base_spi + 32
            c["qemu"]["proxy_irq_spi"] = base_spi
            hp.validate_map(c)
            rendered = hp.render_files(c)
            dtsi = rendered["docs/generated/hdvsoc-address-map.dtsi"]
            expected_cells = ", ".join(
                f"<0 0x{base_spi + i:x} {1 if i % 2 == 1 else 4}>"
                for i in range(count))
            self.assertIn(f"interrupts = {expected_cells};", dtsi)
            self.assertIn(f"hdvsoc,irq-count = <{count}>;", dtsi)
            self.assertIn(f"irq_signal_base\": {base_sig}", rendered["docs/generated/hdvsoc-platform-config.json"])
            self.assertTrue(f"#define HDVSOC_IRQ_COUNT {count}u" in rendered["shared/hdvsoc_platform_config.h"])
            if base_spi != 48 or count != 1:
                self.assertIn(f"uvm-proxy-irq-base={base_spi}", hp.qemu_machine_string(c))
                self.assertIn(f"axi-proxy.irq-line={base_sig}", " ".join(hp.qemu_platform_args(c)))
            else:
                self.assertEqual(hp.qemu_machine_string(c),
                                 "virt,uvm-proxy=on,gic-version=3")
            with tempfile.TemporaryDirectory() as td:
                td = Path(td)
                cfgp = td / "cfg.json"
                cfgp.write_text(json.dumps(c))
                w = subprocess.run([sys.executable, str(REPO / "scripts/gen-address-map.py"),
                                    "--write", "--config", str(cfgp), "--out-root", str(td)],
                                   capture_output=True, text=True)
                self.assertEqual(w.returncode, 0, w.stderr)
                csrc = td / "guest_cfg.c"
                csrc.write_text('#include "hdvsoc_platform_config.h"\n'
                                'int main(void){return (HDVSOC_IRQ_COUNT == ' + str(count) +
                                ' && HDVSOC_IRQ_SIGNAL_BASE == ' + str(base_sig) +
                                ' && hdvsoc_irq_lines[0].spi == ' + str(base_spi) +
                                ') ? 0 : 1;}\n')
                cc = subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                                     "-I" + str(td / "shared"), str(csrc), "-o", str(td / "guest_cfg")],
                                    capture_output=True, text=True)
                self.assertEqual(cc.returncode, 0, cc.stderr)
                run = subprocess.run([str(td / "guest_cfg")])
                self.assertEqual(run.returncode, 0)
                # Compile DTSI to actual DTB and parse interrupt cells/flags.
                dtc = __import__("shutil").which("dtc")
                if dtc:
                    dtb = td / "map.dtb"
                    dtsi_path = td / "docs/generated/hdvsoc-address-map.dtsi"
                    full_dts = td / "map.dts"
                    full_dts.write_text("/dts-v1/;\n" + dtsi_path.read_text())
                    conv = subprocess.run([dtc, "-I", "dts", "-O", "dtb",
                                           "-o", str(dtb), str(full_dts)],
                                          capture_output=True, text=True)
                    self.assertEqual(conv.returncode, 0, conv.stderr)
                    dts = subprocess.run([dtc, "-I", "dtb", "-O", "dts", str(dtb)],
                                         capture_output=True, text=True)
                    self.assertEqual(dts.returncode, 0, dts.stderr)
                    # Re-parse the decompiled DTB text to verify actual flags.
                    import re as _re
                    m = _re.search(r"interrupts\s*=\s*<([^>]*)>;", dts.stdout)
                    self.assertIsNotNone(m, dts.stdout)
                    cells = [int(x, 0) for x in m.group(1).replace(",", " ").split()]
                    self.assertEqual(len(cells), 3 * count)
                    for i in range(count):
                        self.assertEqual(cells[3*i], 0)
                        self.assertEqual(cells[3*i+1], base_spi + i)
                        self.assertEqual(cells[3*i+2], 1 if i % 2 == 1 else 4)
        # Signal base relocation within reserved 56..63 works end-to-end;
        # values in generic 0..55 or outside 63 are rejected.
        c = copy.deepcopy(alt)
        for i, ln in enumerate(c["interrupts"]["lines"]):
            ln["signal"] = 57 + i
        hp.validate_map(c)
        self.assertEqual(hp.sv_platform_params(c)["irq_signal_base"], 57)
        self.assertEqual(hp.qemu_platform_args(c)[9], "axi-proxy.irq-line=57")
        self.assertIn("hdvsoc,irq-signals = <57 58 59 60>",
                      hp.render_files(c)["docs/generated/hdvsoc-address-map.dtsi"])
        for bad_base in (0, 55, 61, 64):
            c = copy.deepcopy(alt)
            for i, ln in enumerate(c["interrupts"]["lines"]):
                ln["signal"] = bad_base + i
            with self.assertRaises(hp.MapError):
                hp.validate_map(c)
        # Optional fields missing: normalized defaults, consistent CLI/render.
        c = copy.deepcopy(alt)
        del c["interrupts"]["lines"][0]["trigger"]
        del c["interrupts"]["lines"][0]["active_level"]
        del c["interrupts"]["lines"][0]["enabled"]
        n = hp.normalize_config(c)
        self.assertEqual(n["interrupts"]["lines"][0]["trigger"], "level")
        self.assertEqual(n["interrupts"]["lines"][0]["active_level"], "high")
        self.assertIs(n["interrupts"]["lines"][0]["enabled"], True)
        hp.validate_map(c)
        self.assertIn("axi-proxy.irq-line=56", " ".join(hp.qemu_platform_args(c)))
        self.assertIn("axi-proxy.irq-edge-mask=10", " ".join(hp.qemu_platform_args(c)))
        with tempfile.TemporaryDirectory() as td:
            cfgp = Path(td) / "missing_trigger.json"
            cfgp.write_text(json.dumps(c))
            r = subprocess.run([sys.executable, str(REPO / "scripts/platcfg.py"),
                                "--config", str(cfgp), "qemu-args"],
                               capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("Traceback", r.stderr)
            rendered = hp.render_files(c)
            self.assertIn("<0 0x30 4>", rendered["docs/generated/hdvsoc-address-map.dtsi"])
            # Missing required field gives clean MapError/CLI diagnostics.
            bad = copy.deepcopy(c)
            del bad["interrupts"]["lines"][0]["spi"]
            badp = Path(td) / "missing_spi.json"
            badp.write_text(json.dumps(bad))
            with self.assertRaises(hp.MapError):
                hp.validate_map(bad)
            r = subprocess.run([sys.executable, str(REPO / "scripts/platcfg.py"),
                                "--config", str(badp), "qemu-args"],
                               capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("interrupts.lines[0].spi", r.stderr)
            self.assertNotIn("Traceback", r.stderr)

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
            (["--cpu-count", "2"], "CPU count"),
            (["--cpu-model", "cortex-a72"], "CPU model"),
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
