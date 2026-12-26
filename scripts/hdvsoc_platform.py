#!/usr/bin/env python3
"""HDVP-AXI Sprint 1 platform address-map model and validation.

Single source of truth: platform/address-map.json.  Stdlib only.
"""
from __future__ import annotations
import copy
import hashlib
import json
import re
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
MAP_PATH = REPO_ROOT / "platform" / "address-map.json"
VALID_SIZES = (1, 2, 4, 8)
U64_MAX = (1 << 64) - 1
# QEMU virt RAM base is fixed at 1 GiB (above PCIe MMIO).  RAM size is
# configurable per platform profile within safe power-of-two bounds; the
# historical default remains 256 MiB for backward compatibility.
SUPPORTED_RAM_BASE = 0x40000000
SUPPORTED_RAM_SIZE = 0x10000000
MIN_RAM_SIZE = 64 * 1024 * 1024
MAX_RAM_SIZE = 1024 * 1024 * 1024
CONFIG_SCHEMA = 2
SUPPORTED_CONFIG_SCHEMAS = (1, 2)
DEFAULT_CPU_MODEL = "cortex-a57"
DEFAULT_CPU_COUNT = 1
MAX_CPU_COUNT = 8
MAX_IRQ_LINES = 8
DEFAULT_IRQ_SIGNAL_BASE = 56
# ABI v3 bridge reserves signal bits 56..63 for per-device IRQ lines;
# generic signals 0..55 must not be used for platform IRQ routing.
IRQ_SIGNAL_BASE_MIN = 56
IRQ_SIGNAL_BASE_MAX = 63
MAX_BRIDGE_SIGNALS = 64
ALLOWED_PROXY_SPI_RANGES = ((48, 111), (176, 255))


class MapError(ValueError):
    pass


def parse_num(v, what="value"):
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        try:
            return int(v, 0)
        except ValueError as exc:
            raise MapError(f"invalid number for {what}: {v!r}") from exc
    raise MapError(f"invalid number for {what}: {v!r}")


def load_config(path: Path | None = None):
    p = Path(path) if path else MAP_PATH
    try:
        return json.loads(p.read_text())
    except (OSError, json.JSONDecodeError) as exc:
        raise MapError(f"cannot read platform config {p}: {exc}") from exc


def normalize_config(cfg):
    """Return a schema-2 normalized copy while accepting legacy schema-1 input."""
    if not isinstance(cfg, dict):
        raise MapError("platform config must be a JSON object")
    schema = cfg.get("schema", 1)
    if schema not in SUPPORTED_CONFIG_SCHEMAS:
        raise MapError("unsupported address-map schema")
    out = copy.deepcopy(cfg)
    out["schema"] = schema
    plat = out.setdefault("platform", {})
    if not isinstance(plat, dict):
        raise MapError("platform section must be an object")
    plat.setdefault("profile", "legacy" if schema == 1 else "default")
    plat.setdefault("description", "")
    inst = plat.setdefault("instance", {})
    if not isinstance(inst, dict):
        raise MapError("platform.instance must be an object")
    inst.setdefault("bridge_size", 4096)
    inst.setdefault("socket_path_limit", 100)
    inst.setdefault("resource_isolation", True)
    q = out.setdefault("qemu", {})
    if not isinstance(q, dict):
        raise MapError("qemu section must be an object")
    q.setdefault("cpu_model", DEFAULT_CPU_MODEL)
    q.setdefault("cpu_count", DEFAULT_CPU_COUNT)
    axi = out.setdefault("axi", {})
    if not isinstance(axi, dict):
        raise MapError("axi section must be an object")
    if "m_addr_bits" not in axi:
        axi["m_addr_bits"] = parse_num(axi.get("addr_bits", 32), "axi.addr_bits")
    axi.setdefault("s_addr_bits", 64)
    axi.setdefault("data_bits", 64)
    axi.setdefault("id_bits", 4)
    irq = out.setdefault("interrupts", {})
    if not isinstance(irq, dict):
        raise MapError("interrupts section must be an object")
    if "lines" not in irq:
        irq["lines"] = [{
            "name": "irq0",
            "spi": irq.get("proxy_spi"),
            "intid": irq.get("vcore_intid"),
            "signal": DEFAULT_IRQ_SIGNAL_BASE,
            "trigger": "level",
            "active_level": "high",
            "enabled": True,
        }]
    else:
        # Normalize optional per-line fields once so validation, QEMU argument
        # generation and render_files share the same contract (PLAT-06).
        if isinstance(irq["lines"], list):
            for line in irq["lines"]:
                if isinstance(line, dict):
                    line.setdefault("trigger", "level")
                    line.setdefault("active_level", "high")
                    line.setdefault("enabled", True)
    return out


def _ranges_by_name(cfg):
    out = {}
    for r in cfg.get("ranges", []):
        name = r.get("name")
        if not name or name in out:
            raise MapError(f"missing/duplicate range name: {name!r}")
        base = parse_num(r.get("base"), f"{name}.base")
        size = parse_num(r.get("size"), f"{name}.size")
        if base < 0 or size <= 0 or base > U64_MAX or size > U64_MAX:
            raise MapError(f"invalid range arithmetic for {name}: base={base:#x} size={size:#x}")
        if base + size - 1 > U64_MAX:
            raise MapError(f"range overflow for {name}: base={base:#x} size={size:#x}")
        if base % 4096 != 0:
            raise MapError(f"range {name} base is not 4KiB aligned: {base:#x}")
        out[name] = dict(r, base=base, size=size, end=base + size - 1)
    return out


def _overlaps(a, b):
    return a["base"] <= b["end"] and b["base"] <= a["end"]


def validate_map(cfg):
    """Validate internal consistency, address arithmetic, policies and QEMU facts."""
    cfg = normalize_config(cfg)
    schema = cfg.get("schema")
    if schema not in SUPPORTED_CONFIG_SCHEMAS:
        raise MapError("unsupported address-map schema")
    if not cfg.get("name"):
        raise MapError("address-map name is required")
    if cfg.get("abi_version") != 3:
        raise MapError("first round requires ABI v3")
    ranges = _ranges_by_name(cfg)
    required = {"proxy_window", "guest_ram", "pl011", "gic_dist", "gic_redist",
                "gic_v2m", "secure_ram"}
    missing = sorted(required - ranges.keys())
    if missing:
        raise MapError(f"missing required ranges: {missing}")

    q = cfg.get("qemu", {})
    if q.get("machine") != "virt":
        raise MapError("only QEMU virt is supported in first round")
    if q.get("gic_version") != 3 or q.get("secure") is not False or q.get("gicv2m") is not False:
        raise MapError("supported platform requires virt, gic_version=3, secure=off, gicv2m=off")
    if q.get("smmu") is not False:
        raise MapError("SMMU is out of scope for first round")

    # QEMU field -> range consistency
    mapping = [
        ("proxy_window", "proxy_base", "proxy_size"),
        ("guest_ram", "ram_base", "ram_size"),
        ("pl011", "pl011_base", "pl011_size"),
        ("gic_dist", "gic_dist_base", "gic_dist_size"),
        ("gic_redist", "gic_redist_base", "gic_redist_size"),
        ("gic_v2m", "virt_gic_v2m_base", "virt_gic_v2m_size"),
        ("secure_ram", "virt_secure_mem_base", "virt_secure_mem_size"),
    ]
    for rname, bkey, skey in mapping:
        if parse_num(q.get(bkey), bkey) != ranges[rname]["base"] or \
           parse_num(q.get(skey), skey) != ranges[rname]["size"]:
            raise MapError(f"QEMU field {bkey}/{skey} disagrees with range {rname}")

    # QEMU virt RAM base is fixed at 1 GiB (above PCIe MMIO); size is a
    # power-of-two between 64 MiB and 1 GiB and must match qemu.ram_size.
    ram = ranges["guest_ram"]
    if ram["base"] != SUPPORTED_RAM_BASE:
        raise MapError(
            f"guest_ram base must equal QEMU virt RAM base {SUPPORTED_RAM_BASE:#x} "
            f"(1 GiB, above PCIe MMIO); got {ram['base']:#x}")
    ram_sz = ram["size"]
    if (ram_sz < MIN_RAM_SIZE or ram_sz > MAX_RAM_SIZE or
            (ram_sz & (ram_sz - 1)) != 0):
        raise MapError(
            f"guest_ram size must be a power of two in "
            f"[{MIN_RAM_SIZE:#x}, {MAX_RAM_SIZE:#x}]; got {ram_sz:#x}")
    # Platform CPU / instance configuration
    plat = cfg.get("platform", {})
    cpu_model = q.get("cpu_model")
    if not isinstance(cpu_model, str) or not cpu_model.strip():
        raise MapError("qemu.cpu_model must be a non-empty string")
    cpu_count = q.get("cpu_count")
    if not isinstance(cpu_count, int) or isinstance(cpu_count, bool) or not (1 <= cpu_count <= MAX_CPU_COUNT):
        raise MapError(f"qemu.cpu_count must be an integer in 1..{MAX_CPU_COUNT}; got {cpu_count!r}")
    inst = plat.get("instance", {})
    bs = inst.get("bridge_size")
    if not isinstance(bs, int) or isinstance(bs, bool) or bs < 512:
        raise MapError(f"platform.instance.bridge_size must be an integer >= 512; got {bs!r}")
    spl = inst.get("socket_path_limit")
    if not isinstance(spl, int) or isinstance(spl, bool) or spl < 64:
        raise MapError(f"platform.instance.socket_path_limit must be an integer >= 64; got {spl!r}")

    # Overlap policy: operational ranges never overlap; only the known
    # secure-RAM overlap is tolerated because secure=on is rejected.
    names = sorted(ranges)
    allowed_conditional = {frozenset(("proxy_window", "secure_ram"))}
    for i, a in enumerate(names):
        for b in names[i + 1:]:
            if not _overlaps(ranges[a], ranges[b]):
                continue
            if frozenset((a, b)) in allowed_conditional:
                if ranges[a].get("class") != "incompatible_if_enabled" and \
                   ranges[b].get("class") != "incompatible_if_enabled":
                    raise MapError(f"unexpected conditional overlap {a}/{b}")
                continue
            raise MapError(f"overlapping ranges {a} and {b}")

    if ranges["secure_ram"].get("class") != "incompatible_if_enabled":
        raise MapError("secure_ram must be marked incompatible_if_enabled")
    if ranges["gic_v2m"].get("class") != "incompatible_if_enabled":
        raise MapError("gic_v2m must be marked incompatible_if_enabled")

    # Interrupts: proxy SPI 48 conflicts conditionally with GICv2m MSI base 48..111.
    irq = cfg.get("interrupts", {})
    proxy_spi = irq.get("proxy_spi")
    if proxy_spi != q.get("proxy_irq_spi"):
        raise MapError("interrupt proxy_spi disagrees with qemu.proxy_irq_spi")
    if irq.get("vcore_intid") != 32 + proxy_spi:
        raise MapError("vcore_intid must be SPI+32")
    v2m_start = irq.get("gicv2m_spi_start")
    v2m_count = irq.get("num_gicv2m_spis")
    if v2m_start != q.get("virt_gic_v2m_spi_start") or v2m_count != q.get("num_gicv2m_spis"):
        raise MapError("GICv2m SPI metadata disagrees with qemu fields")
    if not (v2m_start <= proxy_spi < v2m_start + v2m_count):
        raise MapError("expected GICv2m conditional SPI overlap is not reflected by config")
    lines = irq.get("lines")
    if not isinstance(lines, list) or not (1 <= len(lines) <= MAX_IRQ_LINES):
        raise MapError(f"interrupts.lines must contain 1..{MAX_IRQ_LINES} lines")
    seen_names, seen_spis, seen_signals = set(), set(), set()
    base_signal = None
    base_spi = None
    for idx, line in enumerate(lines):
        if not isinstance(line, dict):
            raise MapError(f"interrupts.lines[{idx}] must be an object")
        lname = line.get("name")
        if not isinstance(lname, str) or not lname or lname in seen_names:
            raise MapError(f"interrupts.lines[{idx}].name missing/duplicate: {lname!r}")
        seen_names.add(lname)
        spi = line.get("spi")
        if not isinstance(spi, int) or isinstance(spi, bool):
            raise MapError(f"interrupts.lines[{idx}].spi must be an integer")
        if spi in seen_spis:
            raise MapError(f"interrupts.lines[{idx}].spi duplicate: {spi}")
        seen_spis.add(spi)
        if not any(lo <= spi <= hi for lo, hi in ALLOWED_PROXY_SPI_RANGES):
            raise MapError(f"interrupts.lines[{idx}].spi {spi} outside allowed proxy SPI ranges {ALLOWED_PROXY_SPI_RANGES}")
        if base_spi is None:
            base_spi = spi
        elif spi != base_spi + idx:
            raise MapError(
                f"interrupts.lines[{idx}].spi must be contiguous from line0 SPI {base_spi} "
                f"(QEMU virt connects irq_base+i); got {spi}")
        if any(spi > hi for lo, hi in ALLOWED_PROXY_SPI_RANGES) or            not any(lo <= spi <= hi for lo, hi in ALLOWED_PROXY_SPI_RANGES):
            raise MapError(f"interrupts.lines[{idx}].spi {spi} crosses/outside reserved proxy SPI ranges {ALLOWED_PROXY_SPI_RANGES}")
        intid = line.get("intid")
        if intid != 32 + spi:
            raise MapError(f"interrupts.lines[{idx}].intid must equal SPI+32 ({32 + spi}); got {intid!r}")
        sig = line.get("signal")
        if not isinstance(sig, int) or isinstance(sig, bool) or                 not (IRQ_SIGNAL_BASE_MIN <= sig <= IRQ_SIGNAL_BASE_MAX):
            raise MapError(
                f"interrupts.lines[{idx}].signal must be an integer in ABI reserved IRQ "
                f"signal range {IRQ_SIGNAL_BASE_MIN}..{IRQ_SIGNAL_BASE_MAX}; got {sig!r}")
        if sig in seen_signals:
            raise MapError(f"interrupts.lines[{idx}].signal duplicate: {sig}")
        seen_signals.add(sig)
        if base_signal is None:
            base_signal = sig
        elif sig != base_signal + idx:
            raise MapError(
                f"interrupts.lines[{idx}].signal must be contiguous from line0 signal {base_signal}; got {sig}")
        trig = line.get("trigger", "level")
        if trig not in ("level", "edge"):
            raise MapError(f"interrupts.lines[{idx}].trigger must be level or edge; got {trig!r}")
        if line.get("active_level", "high") != "high":
            raise MapError(f"interrupts.lines[{idx}].active_level must be high")
        if line.get("enabled", True) is not True:
            raise MapError(f"interrupts.lines[{idx}].enabled must be true")
        if idx == 0:
            if spi != proxy_spi:
                raise MapError(f"interrupts.lines[0].spi {spi} must match proxy_spi {proxy_spi}")
            if intid != irq.get("vcore_intid"):
                raise MapError(f"interrupts.lines[0].intid {intid} must match vcore_intid {irq.get('vcore_intid')}")
    if base_signal is None or base_signal + len(lines) - 1 > IRQ_SIGNAL_BASE_MAX:
        raise MapError(
            f"interrupts.lines signals exceed ABI reserved IRQ signal range "
            f"{IRQ_SIGNAL_BASE_MIN}..{IRQ_SIGNAL_BASE_MAX}")

    axi = cfg.get("axi", {})
    if axi.get("ports") != 1 or axi.get("max_outstanding_per_direction") != 1:
        raise MapError("first round supports one port and one outstanding per direction")
    if axi.get("aligned_single_beat") is not True:
        raise MapError("first round supports aligned single-beat only")
    if tuple(axi.get("sizes_bytes", ())) != VALID_SIZES:
        raise MapError("AXI sizes must be 1/2/4/8")
    if parse_num(axi.get("data_bits"), "axi.data_bits") != 64:
        raise MapError("AXI data_bits must be 64")
    if parse_num(axi.get("m_addr_bits"), "axi.m_addr_bits") not in (32, 64):
        raise MapError("AXI m_addr_bits must be 32 or 64")
    if parse_num(axi.get("s_addr_bits"), "axi.s_addr_bits") not in (32, 64):
        raise MapError("AXI s_addr_bits must be 32 or 64")
    if "addr_bits" in axi and parse_num(axi.get("addr_bits"), "axi.addr_bits") != parse_num(axi.get("m_addr_bits"), "axi.m_addr_bits"):
        raise MapError("axi.addr_bits legacy alias must match axi.m_addr_bits")
    id_bits = axi.get("id_bits")
    if not isinstance(id_bits, int) or isinstance(id_bits, bool) or not (1 <= id_bits <= 8):
        raise MapError(f"AXI id_bits must be an integer in 1..8; got {id_bits!r}")
    fwd = axi.get("forward", {})
    if fwd.get("addr_mode") != "proxy_offset" or fwd.get("add_base_to_bfm") is not False:
        raise MapError("forward address mode must default to proxy_offset with add_base_to_bfm=false")
    rev = axi.get("reverse", {})
    if rev.get("addr_mode") != "system_physical":
        raise MapError("reverse address mode must be system_physical")
    if rev.get("allow_mmio_default") is not False or rev.get("allow_proxy_reentry") is not False:
        raise MapError("reverse MMIO default and proxy re-entry must be disabled")
    if rev.get("max_outstanding") != 1 or rev.get("retry") is not False:
        raise MapError("reverse first round is single outstanding with no retry")
    # First-round policy is fixed to guest_ram (default) with optional PL011
    # opt-in. Reject any config change that C/SV/DPI generators cannot
    # represent identically; prevents silent Python/C/SV drift.
    allowed_ram = rev.get("allowed_ram_ranges", [])
    optional_mmio = rev.get("optional_mmio_ranges", [])
    if allowed_ram != ["guest_ram"]:
        raise MapError(f"first-round reverse allowed_ram_ranges must be exactly ['guest_ram'], got {allowed_ram!r}")
    if optional_mmio != ["pl011"]:
        raise MapError(f"first-round reverse optional_mmio_ranges must be exactly ['pl011'], got {optional_mmio!r}")
    for name, r in ranges.items():
        if r.get("kind") == "ram" and name != "guest_ram":
            raise MapError(f"first-round supports only guest_ram as RAM range, unexpected {name}")
        if r.get("kind") == "mmio" and name != "pl011":
            raise MapError(f"first-round supports only pl011 as MMIO range, unexpected {name}")
        want_default = (name == "guest_ram")
        want_opt = (name == "pl011")
        if bool(r.get("reverse_default", False)) != want_default:
            raise MapError(f"reverse_default contradiction for range {name}: must be {str(want_default).lower()}")
        if bool(r.get("reverse_opt_in", False)) != want_opt:
            raise MapError(f"reverse_opt_in contradiction for range {name}: must be {str(want_opt).lower()}")
    if "proxy_window" in allowed_ram or "proxy_window" in optional_mmio:
        raise MapError("proxy window must not be a reverse target")
    # Sprint 2 explicit MMIO opt-in whitelist: fixed safe PL011 UARTIBRD only.
    mmio = rev.get("mmio_opt_in")
    if not isinstance(mmio, dict):
        raise MapError("axi.reverse.mmio_opt_in is required")
    if mmio.get("qemu_property") != "axi-proxy.reverse-mmio":
        raise MapError("mmio_opt_in.qemu_property must be 'axi-proxy.reverse-mmio'")
    if mmio.get("default_enabled") is not False or mmio.get("full_width_only") is not True:
        raise MapError("reverse MMIO must default off and require full-width transfers")
    regs = mmio.get("registers")
    if not isinstance(regs, list) or len(regs) != 1:
        raise MapError("first round MMIO whitelist must contain exactly one register")
    r0 = regs[0]
    want = {
        "name": "pl011_uartibrd",
        "base": parse_num(r0.get("base"), "mmio_opt_in.registers[0].base"),
        "size": parse_num(r0.get("size"), "mmio_opt_in.registers[0].size"),
        "range": "pl011",
        "directions": ["read", "write"],
        "full_width_only": True,
        "opt_in": True,
    }
    if (r0.get("name") != want["name"] or want["base"] != 0x09000024 or
            want["size"] != 4 or r0.get("range") != want["range"] or
            list(r0.get("directions", [])) != want["directions"] or
            r0.get("full_width_only") is not True or r0.get("opt_in") is not True):
        raise MapError("first round MMIO whitelist must be exactly PL011 UARTIBRD 0x09000024/4 read+write full-width opt-in")
    if not (ranges["pl011"]["base"] <= want["base"] and
            want["base"] + want["size"] - 1 <= ranges["pl011"]["end"]):
        raise MapError("MMIO whitelist register must lie inside pl011 range")

    dbg = axi.get("debug", {})
    if dbg.get("handled_by") != "sv_bridge_before_dut":
        raise MapError("debug finish page must be handled by SV bridge before DUT")
    dbase = parse_num(dbg.get("base_offset"), "debug.base_offset")
    dsize = parse_num(dbg.get("size"), "debug.size")
    if dbase < 0 or dsize <= 0 or dbase + dsize > ranges["proxy_window"]["size"]:
        raise MapError("debug page must fit inside proxy window")
    if parse_num(dbg.get("finish_offset"), "debug.finish_offset") >= dsize:
        raise MapError("debug finish offset outside debug page")

    validate_qemu_sources(cfg, ranges)
    return ranges


def validate_qemu_sources(cfg, ranges=None):
    """Cross-check config against actual pinned QEMU virt source/patch/debug SV."""
    cfg = normalize_config(cfg)
    if ranges is None:
        ranges = _ranges_by_name(cfg)
    q = cfg.get("qemu", {})
    virt = REPO_ROOT / "third_party/qemu/hw/arm/virt.c"
    vh = REPO_ROOT / "third_party/qemu/include/hw/arm/virt.h"
    patch = REPO_ROOT / "patches/qemu.patch"
    for p in (virt, vh, patch):
        if not p.is_file():
            raise MapError(f"missing QEMU source/patch for layout validation: {p}")
    vtext = virt.read_text()
    vhtext = vh.read_text()
    ptext = patch.read_text()

    def memmap(name):
        m = re.search(r"\[VIRT_" + re.escape(name) + r"\]\s*=\s*\{\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*\}", vtext)
        if not m:
            raise MapError(f"QEMU virt.c missing memmap VIRT_{name}")
        return int(m.group(1), 16), int(m.group(2), 16)

    checks = {
        "proxy_window": memmap("SECURE_MEM"),  # secure RAM location (conditional conflict)
        "guest_ram": None,
        "pl011": memmap("UART0"),
        "gic_dist": memmap("GIC_DIST"),
        "gic_redist": memmap("GIC_REDIST"),
        "gic_v2m": memmap("GIC_V2M"),
        "secure_ram": memmap("SECURE_MEM"),
    }
    # Verify QEMU virt RAM base and reject overlap with PCIe MMIO/PIO/ECAM.
    m = re.search(r"\[VIRT_MEM\]\s*=\s*\{\s*GiB\s*,\s*[^}]+\}", vtext)
    if not m:
        raise MapError("QEMU virt.c VIRT_MEM layout unexpected")
    if ranges["guest_ram"]["base"] != (1 << 30):
        raise MapError(
            f"guest_ram base {ranges['guest_ram']['base']:#x} does not match "
            f"QEMU virt VIRT_MEM base {1 << 30:#x} (GiB)")
    ram_sz = ranges["guest_ram"]["size"]
    if ram_sz < MIN_RAM_SIZE or ram_sz > MAX_RAM_SIZE or (ram_sz & (ram_sz - 1)) != 0:
        raise MapError(
            f"guest_ram size {ram_sz:#x} must be a power of two in "
            f"[{MIN_RAM_SIZE:#x}, {MAX_RAM_SIZE:#x}]")
    for pcie_name in ("PCIE_MMIO", "PCIE_PIO", "PCIE_ECAM"):
        pb, ps = memmap(pcie_name)
        pe = pb + ps - 1
        if ranges["guest_ram"]["base"] <= pe and pb <= ranges["guest_ram"]["end"]:
            raise MapError(
                f"guest_ram {ranges['guest_ram']['base']:#x}..{ranges['guest_ram']['end']:#x} "
                f"overlaps QEMU VIRT_{pcie_name} {pb:#x}..{pe:#x}")
    for rname, val in checks.items():
        if val is None:
            continue
        if rname == "proxy_window":
            # proxy_window is defined by patches/qemu.patch, not VIRT_SECURE_MEM
            continue
        if val != (ranges[rname]["base"], ranges[rname]["size"]):
            raise MapError(f"QEMU virt.c {rname} layout {val} != config {(ranges[rname]['base'], ranges[rname]['size'])}")
    # secure RAM values also checked against qemu.* config in validate_map; keep explicit check:
    if memmap("SECURE_MEM") != (ranges["secure_ram"]["base"], ranges["secure_ram"]["size"]):
        raise MapError("QEMU VIRT_SECURE_MEM disagrees with secure_ram")
    if not re.search(r"static\s+void\s+create_secure_ram\s*\(", vtext) or \
       "memory_region_add_subregion(secure_sysmem" not in vtext:
        raise MapError("QEMU virt.c create_secure_ram secure-view mapping not found")
    if not re.search(r"static\s+void\s+create_v2m\s*\(", vtext) or \
       'qdev_prop_set_uint32(dev, "base-spi", irq)' not in vtext or \
       'qdev_prop_set_uint32(dev, "num-spi", NUM_GICV2M_SPIS)' not in vtext:
        raise MapError("QEMU virt.c create_v2m GICv2m MSI mapping not found")
    m = re.search(r"\[VIRT_GIC_V2M\]\s*=\s*(\d+)", vtext)
    if not m or int(m.group(1)) != ranges["gic_v2m"].get("spi_start", q.get("virt_gic_v2m_spi_start")):
        if not m or int(m.group(1)) != q.get("virt_gic_v2m_spi_start"):
            raise MapError("QEMU virt.c VIRT_GIC_V2M irqmap mismatch")
    m = re.search(r"#define\s+NUM_GICV2M_SPIS\s+(\d+)", vhtext)
    if not m or int(m.group(1)) != q.get("num_gicv2m_spis"):
        raise MapError("QEMU virt.h NUM_GICV2M_SPIS mismatch")

    # Proxy window comes from patches/qemu.patch; require exact values and injection.
    for macro, key in (("VIRT_UVM_PROXY_BASE", "proxy_base"),
                       ("VIRT_UVM_PROXY_SIZE", "proxy_size")):
        m = re.search(r"#define\s+" + macro + r"\s+(0x[0-9a-fA-F]+)ULL", ptext)
        if not m or int(m.group(1), 16) != parse_num(q.get(key), key):
            raise MapError(f"patches/qemu.patch {macro} mismatch for {key}")
    m = re.search(r"#define\s+VIRT_UVM_PROXY_IRQ\s+(\d+)", ptext)
    # VIRT_UVM_PROXY_IRQ is the QEMU default (SPI48); non-default configs pass
    # uvm-proxy-irq-base via qemu_machine_string and are checked there.
    if not m or int(m.group(1)) != 48:
        raise MapError("patches/qemu.patch VIRT_UVM_PROXY_IRQ default mismatch (expected 48)")
    if q["proxy_irq_spi"] != 48 and \
       f"uvm-proxy-irq-base={q['proxy_irq_spi']}" not in qemu_machine_string(cfg):
        raise MapError("QEMU machine args missing uvm-proxy-irq-base for non-default proxy SPI")
    if q["proxy_irq_spi"] == 48 and len(cfg["interrupts"]["lines"]) == 1 and \
       "uvm-proxy-irq-base=" in qemu_machine_string(cfg):
        raise MapError("QEMU machine args unexpectedly override default uvm-proxy-irq-base")
    if "create_uvm_proxy" not in ptext or "memory_region_enable_lockless_io" not in ptext:
        raise MapError("patches/qemu.patch missing axi-proxy wiring")
    if not (ranges["proxy_window"]["base"] <= ranges["secure_ram"]["base"] and
            ranges["secure_ram"]["end"] >= ranges["proxy_window"]["end"]):
        raise MapError("proxy window vs VIRT_SECURE_MEM conditional overlap not reflected")

    # Debug finish page in SV bridge must agree with generated config (preserve it).
    vcore = (REPO_ROOT / "sim/sv/vcore_mmio.svh").read_text()
    if not re.search(r"64'h100", vcore) or "debug_access" not in vcore:
        raise MapError("vcore_mmio debug page size/handler missing")
    dpi_sv = (REPO_ROOT / "sim/sv/dpi_bridge.sv").read_text()
    if not re.search(r"debug_base\s*=\s*64'h[0-9a-fA-F_]*F000", dpi_sv):
        raise MapError("dpi_bridge.sv debug_base default does not match 0xF000")


def validate_forward_access(cfg, offset, size, add_base_to_bfm=None):
    """Return (ok, action, reason). offset is relative unless add_base_to_bfm."""
    cfg = normalize_config(cfg)
    if size not in VALID_SIZES or offset < 0 or offset > U64_MAX:
        return False, "DECERR", "invalid size/offset"
    if offset % size != 0:
        return False, "DECERR", "unaligned forward access"
    if offset > U64_MAX - (size - 1):
        return False, "DECERR", "forward access overflows 64-bit address"
    ranges = _ranges_by_name(cfg)
    proxy = ranges["proxy_window"]
    if offset + size > proxy["size"]:
        return False, "DECERR", "forward access outside proxy window"
    dbg = cfg["axi"]["debug"]
    dbase = parse_num(dbg["base_offset"], "debug.base_offset")
    dsize = parse_num(dbg["size"], "debug.size")
    if offset < dbase + dsize and offset + size > dbase:
        if offset >= dbase and offset + size <= dbase + dsize:
            return True, "debug_sv", "SV debug/finish page handled before DUT"
        return False, "DECERR", "forward access crosses debug page boundary"
    return True, "dut", "proxy offset"


def validate_reverse_access(cfg, addr, size, is_write, allow_mmio=False):
    """Return (ok, resp, reason) for a reverse system-physical access."""
    cfg = normalize_config(cfg)
    if size not in VALID_SIZES or addr < 0 or addr > U64_MAX:
        return False, "DECERR", "invalid size/address"
    if addr % size != 0:
        return False, "DECERR", "unaligned reverse access"
    if addr > U64_MAX - (size - 1):
        return False, "DECERR", "reverse access overflows 64-bit address"
    ranges = _ranges_by_name(cfg)
    proxy = ranges["proxy_window"]
    end = addr + size - 1
    # Any overlap (including partial) with the proxy window is re-entry -> DECERR.
    if addr <= proxy["end"] and end >= proxy["base"]:
        return False, "DECERR", "reverse access overlaps/re-enters proxy window"
    # Require the entire access to be within exactly one registered range.
    for r in ranges.values():
        if r.get("class") == "incompatible_if_enabled":
            continue
        if addr >= r["base"] and end <= r["end"]:
            if r["kind"] == "ram":
                if r["name"] in cfg["axi"]["reverse"]["allowed_ram_ranges"]:
                    return True, "OKAY", f"{r['name']} RAM"
                return False, "DECERR", f"RAM range not allowed: {r['name']}"
            if r["kind"] == "mmio":
                if allow_mmio and r["name"] in cfg["axi"]["reverse"]["optional_mmio_ranges"]:
                    return True, "OKAY", f"{r['name']} opt-in MMIO"
                return False, "DECERR", f"reverse MMIO disabled: {r['name']}"
            return False, "DECERR", f"reverse target not allowed: {r['name']}"
    # Distinguish partial crossing/other ranges for diagnostics.
    if any(addr <= r["end"] and end >= r["base"] for r in ranges.values()
           if r.get("class") != "incompatible_if_enabled"):
        return False, "DECERR", "reverse access crosses range boundary"
    return False, "DECERR", "reverse address unmapped"


def validate_axi_reverse_access(cfg, addr, size, is_write, mmio_enabled=False,
                                wstrb_complete=True):
    """Sprint 2 unified AXI reverse policy (RAM + explicit MMIO whitelist).

    Returns (ok, resp, reason).  This is the policy mirrored by generated
    C/SV helpers and QEMU axi-proxy reverse_tick.
    """
    cfg = normalize_config(cfg)
    if size not in VALID_SIZES or addr < 0 or addr > U64_MAX:
        return False, "DECERR", "invalid size/address"
    if is_write not in (0, 1, False, True):
        return False, "DECERR", "invalid direction"
    if addr % size != 0:
        return False, "DECERR", "unaligned reverse access"
    if addr > U64_MAX - (size - 1):
        return False, "DECERR", "reverse access overflows 64-bit address"
    ranges = _ranges_by_name(cfg)
    proxy = ranges["proxy_window"]
    end = addr + size - 1
    if addr <= proxy["end"] and end >= proxy["base"]:
        return False, "DECERR", "reverse access overlaps/re-enters proxy window"
    ram = ranges["guest_ram"]
    if addr >= ram["base"] and end <= ram["end"]:
        if is_write and not wstrb_complete:
            return False, "DECERR", "partial write mask unsupported"
        return True, "OKAY", "guest_ram RAM"
    if is_write and not wstrb_complete:
        return False, "DECERR", "partial write mask unsupported"
    mmio = cfg["axi"]["reverse"]["mmio_opt_in"]
    if mmio_enabled:
        direction = "write" if is_write else "read"
        for reg in mmio["registers"]:
            rb = parse_num(reg["base"], "mmio base")
            rs = parse_num(reg["size"], "mmio size")
            if addr == rb and size == rs and direction in reg.get("directions", []):
                if is_write and reg.get("full_width_only", True) and not wstrb_complete:
                    return False, "DECERR", "partial MMIO write mask unsupported"
                return True, "OKAY", f"{reg['name']} opt-in MMIO"
    if any(addr <= r["end"] and end >= r["base"] for r in ranges.values()
           if r["kind"] == "mmio"):
        return False, "DECERR", "reverse MMIO disabled" if not mmio_enabled else "MMIO address not in explicit whitelist"
    if any(addr <= r["end"] and end >= r["base"] for r in ranges.values()
           if r.get("class") != "incompatible_if_enabled"):
        return False, "DECERR", "reverse target not allowed or crosses range boundary"
    return False, "DECERR", "reverse address unmapped"


def validate_qemu_config(cfg, *, machine="virt", gic_version=3, secure=False,
                         gicv2m=False, proxy_base=None, proxy_size=None,
                         proxy_irq=None, smmu=False, reverse=True,
                         reverse_mmio=False, ram_base=None, ram_size=None,
                         cpu_model=None, cpu_count=None, irq_signal_base=None):
    """Explicit launcher config guard; returns list of error strings."""
    cfg = normalize_config(cfg)
    errors = []
    q = cfg["qemu"]
    ranges = _ranges_by_name(cfg)
    if machine != q["machine"]:
        errors.append(f"unsupported machine {machine!r}; supported config is virt")
    if gic_version != q["gic_version"]:
        if gic_version == 2:
            errors.append("incompatible gic-version=2: GICv2m MSI SPI 48..111 overlaps proxy SPI 48")
        else:
            errors.append(f"unsupported gic-version={gic_version}; requires GICv3")
    if secure or secure == 1:
        errors.append("incompatible secure=on: VIRT_SECURE_MEM 0x0e000000..0x0f000000 overlaps proxy window 0x0e000000..0x0e010000")
    if gicv2m or gicv2m == 1:
        errors.append("incompatible gicv2m=on: MSI SPI 48..111 overlaps proxy IRQ SPI 48")
    if smmu or smmu == 1:
        errors.append("unsupported SMMU/IOMMU in current platform")
    pb = ranges["proxy_window"]["base"] if proxy_base is None else parse_num(proxy_base, "proxy_base")
    ps = ranges["proxy_window"]["size"] if proxy_size is None else parse_num(proxy_size, "proxy_size")
    pi = q["proxy_irq_spi"] if proxy_irq is None else int(proxy_irq, 0) if isinstance(proxy_irq, str) else proxy_irq
    if pb != parse_num(q["proxy_base"]):
        errors.append(f"proxy base {pb:#x} does not match supported {parse_num(q['proxy_base']):#x}")
    if ps != parse_num(q["proxy_size"]):
        errors.append(f"proxy size {ps:#x} does not match supported {parse_num(q['proxy_size']):#x}")
    if pi != q["proxy_irq_spi"]:
        errors.append(f"proxy IRQ SPI {pi} does not match supported {q['proxy_irq_spi']}")
    rb = parse_num(q["ram_base"], "ram_base") if ram_base is None else parse_num(ram_base, "ram_base")
    rs = parse_num(q["ram_size"], "ram_size") if ram_size is None else parse_num(ram_size, "ram_size")
    if rb != parse_num(q["ram_base"]) or rb != SUPPORTED_RAM_BASE:
        errors.append(
            f"RAM base {rb:#x} does not match QEMU virt RAM base "
            f"{SUPPORTED_RAM_BASE:#x} (1 GiB, above PCIe MMIO)")
    cfg_rs = parse_num(q["ram_size"], "ram_size")
    if rs != cfg_rs or rs < MIN_RAM_SIZE or rs > MAX_RAM_SIZE or (rs & (rs - 1)) != 0:
        errors.append(
            f"RAM size {rs:#x} does not match supported config {cfg_rs:#x} "
            f"(power-of-two in [{MIN_RAM_SIZE:#x}, {MAX_RAM_SIZE:#x}])")
    cm = q["cpu_model"] if cpu_model is None else str(cpu_model)
    if cm != q["cpu_model"]:
        errors.append(f"CPU model {cm!r} does not match supported {q['cpu_model']!r}")
    cc = q["cpu_count"] if cpu_count is None else int(cpu_count)
    if cc != q["cpu_count"] or not (1 <= cc <= MAX_CPU_COUNT):
        errors.append(f"CPU count {cc} does not match supported {q['cpu_count']} (1..{MAX_CPU_COUNT})")
    if irq_signal_base is not None:
        want_sig = cfg["interrupts"]["lines"][0]["signal"]
        got_sig = parse_num(irq_signal_base, "irq_signal_base")
        if got_sig != want_sig or not (
                IRQ_SIGNAL_BASE_MIN <= got_sig <= IRQ_SIGNAL_BASE_MAX):
            errors.append(
                f"IRQ signal base {got_sig} does not match config {want_sig} "
                f"(ABI reserved range {IRQ_SIGNAL_BASE_MIN}..{IRQ_SIGNAL_BASE_MAX})")
    if reverse_mmio:
        errors.append("reverse MMIO must be explicitly opted in by BFM/test policy; default launcher keeps it off")
    return errors


def config_sha256(cfg):
    cfg = normalize_config(cfg)
    return hashlib.sha256(json.dumps(cfg, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def qemu_machine_string(cfg):
    cfg = normalize_config(cfg)
    q = cfg["qemu"]
    lines = cfg["interrupts"]["lines"]
    base = f"{q['machine']},uvm-proxy=on,gic-version={q['gic_version']}"
    if len(lines) != 1 or lines[0]["spi"] != 48:
        base += f",uvm-proxy-num-irqs={len(lines)},uvm-proxy-irq-base={lines[0]['spi']}"
    return base


def qemu_cpu_args(cfg):
    cfg = normalize_config(cfg)
    q = cfg["qemu"]
    return ["-cpu", q["cpu_model"], "-smp", str(q["cpu_count"]),
            "-m", str(parse_num(q["ram_size"], "ram_size") // (1024 * 1024))]


def qemu_platform_args(cfg):
    cfg = normalize_config(cfg)
    lines = cfg["interrupts"]["lines"]
    args = ["-machine", qemu_machine_string(cfg), *qemu_cpu_args(cfg),
            "-global", f"axi-proxy.irq-line={lines[0]['signal']}"]
    edge_mask = 0
    for idx, ln in enumerate(lines):
        if ln["trigger"] == "edge":
            edge_mask |= 1 << idx
    if edge_mask:
        args += ["-global", f"axi-proxy.irq-edge-mask={edge_mask}"]
    return args


def sv_platform_params(cfg):
    cfg = normalize_config(cfg)
    q = cfg["qemu"]
    axi = cfg["axi"]
    lines = cfg["interrupts"]["lines"]
    return {
        "profile": cfg["platform"]["profile"],
        "cpu_count": q["cpu_count"],
        "cpu_model": q["cpu_model"],
        "ram_base": parse_num(q["ram_base"], "ram_base"),
        "ram_size": parse_num(q["ram_size"], "ram_size"),
        "m_addr_bits": parse_num(axi["m_addr_bits"], "axi.m_addr_bits"),
        "s_addr_bits": parse_num(axi["s_addr_bits"], "axi.s_addr_bits"),
        "data_bits": parse_num(axi["data_bits"], "axi.data_bits"),
        "id_bits": axi["id_bits"],
        "irq_count": len(lines),
        "irq_signal_base": lines[0]["signal"],
        "irq_spis": [ln["spi"] for ln in lines],
        "irq_intids": [ln["intid"] for ln in lines],
        "irq_edges": [ln["trigger"] == "edge" for ln in lines],
    }


def sv_platform_plusargs(cfg):
    p = sv_platform_params(cfg)
    return [
        f"+PLATFORM_PROFILE={p['profile']}",
        f"+EXPECT_CPU_COUNT={p['cpu_count']}",
        f"+EXPECT_AXI_ID_BITS={p['id_bits']}",
        f"+EXPECT_IRQ_COUNT={p['irq_count']}",
        f"+EXPECT_IRQ_SIGNAL_BASE={p['irq_signal_base']}",
    ]

def render_files(cfg):
    """Render deterministic generated C/SV/guest/DTSI/JSON/readable table content."""
    cfg = normalize_config(cfg)
    ranges = _ranges_by_name(cfg)
    q = cfg["qemu"]
    irq = cfg["interrupts"]
    axi = cfg["axi"]
    dbg = axi["debug"]
    proxy = ranges["proxy_window"]
    ram = ranges["guest_ram"]
    pl011 = ranges["pl011"]
    order = ["proxy_window", "guest_ram", "pl011", "gic_dist", "gic_redist", "gic_v2m", "secure_ram"]
    kind_code = {"proxy": 1, "ram": 2, "mmio": 3, "gic": 4, "gic_v2m": 5, "secure_ram": 6}
    flag_code = []
    for name in order:
        r = ranges[name]
        fl = 0
        if r.get("reverse_default"):
            fl |= 1
        if r.get("reverse_opt_in"):
            fl |= 2
        if r.get("class") == "incompatible_if_enabled":
            fl |= 4
        flag_code.append((name, kind_code[r["kind"]], fl))

    c_header = f'''/* Generated from platform/address-map.json by scripts/gen-address-map.py. Do not edit. */
#ifndef HDVSOC_ADDRESS_MAP_H
#define HDVSOC_ADDRESS_MAP_H
#include <stdint.h>
#define HDVSOC_PLATFORM_NAME "{cfg["name"]}"
#define HDVSOC_ABI_VERSION {cfg["abi_version"]}u
#define HDVSOC_PROXY_BASE UINT64_C({proxy["base"]:#018x})
#define HDVSOC_PROXY_SIZE UINT64_C({proxy["size"]:#018x})
#define HDVSOC_PROXY_IRQ_SPI {irq["proxy_spi"]}u
#define HDVSOC_PROXY_INTID {irq["vcore_intid"]}u
#define HDVSOC_DEBUG_BASE_OFFSET UINT64_C({parse_num(dbg["base_offset"]):#018x})
#define HDVSOC_DEBUG_SIZE UINT64_C({parse_num(dbg["size"]):#018x})
#define HDVSOC_DEBUG_FINISH_OFFSET UINT64_C({parse_num(dbg["finish_offset"]):#018x})
#define HDVSOC_RAM_BASE UINT64_C({ram["base"]:#018x})
#define HDVSOC_RAM_SIZE UINT64_C({ram["size"]:#018x})
#define HDVSOC_PL011_BASE UINT64_C({pl011["base"]:#018x})
#define HDVSOC_PL011_SIZE UINT64_C({pl011["size"]:#018x})
#define HDVSOC_FORWARD_ADDR_MODE_OFFSET 1u
#define HDVSOC_FORWARD_ADD_BASE_TO_BFM 0u
#define HDVSOC_REVERSE_ADDR_MODE_SYSTEM_PHYSICAL 1u
#define HDVSOC_REVERSE_MMIO_DEFAULT 0u
#define HDVSOC_REVERSE_ALLOW_PROXY_REENTRY 0u
#define HDVSOC_MAX_OUTSTANDING_PER_DIRECTION {axi["max_outstanding_per_direction"]}u
#define HDVSOC_ALIGNED_SINGLE_BEAT 1u
#define HDVSOC_DEBUG_PAGE_BEFORE_DUT 1u
#define HDVSOC_RANGE_COUNT {len(order)}u
enum {{ HDVSOC_RANGE_KIND_PROXY=1, HDVSOC_RANGE_KIND_RAM=2, HDVSOC_RANGE_KIND_MMIO=3,
       HDVSOC_RANGE_KIND_GIC=4, HDVSOC_RANGE_KIND_GIC_V2M=5, HDVSOC_RANGE_KIND_SECURE_RAM=6 }};
enum {{ HDVSOC_RANGE_FLAG_REVERSE_DEFAULT=1u, HDVSOC_RANGE_FLAG_REVERSE_OPT_IN=2u,
       HDVSOC_RANGE_FLAG_INCOMPATIBLE_IF_ENABLED=4u }};
typedef struct HDVSocRange {{
    const char *name;
    uint64_t base;
    uint64_t size;
    uint8_t kind;
    uint8_t flags;
}} HDVSocRange;
static const HDVSocRange hdvsoc_ranges[HDVSOC_RANGE_COUNT] = {{
'''
    for name, kind, fl in flag_code:
        r = ranges[name]
        c_header += f'    {{"{name}", UINT64_C({r["base"]:#018x}), UINT64_C({r["size"]:#018x}), {kind}u, {fl}u}},\n'
    c_header += '};\n'
    c_header += (
        "#define HDVSOC_REVERSE_ASYNC_ALLOWED_RAM_ONLY 1u\n"
        f"#define HDVSOC_REVERSE_ASYNC_RAM_BASE UINT64_C({ram['base']:#018x})\n"
        f"#define HDVSOC_REVERSE_ASYNC_RAM_SIZE UINT64_C({ram['size']:#018x})\n"
        "#define HDVSOC_REVERSE_ASYNC_ALLOW_MMIO_DEFAULT 0u\n"
        "static inline int hdvsoc_reverse_async_policy_allowed(uint64_t addr, uint32_t size)\n"
        "{\n"
        "    uint64_t end_addr;\n"
        "    if (size != 1u && size != 2u && size != 4u && size != 8u) return 0;\n"
        "    if ((addr & ((uint64_t)size - 1u)) != 0u) return 0;\n"
        "    if (addr > UINT64_MAX - ((uint64_t)size - 1u)) return 0;\n"
        "    end_addr = addr + (uint64_t)size - 1u;\n"
        "    if (addr <= HDVSOC_PROXY_BASE + HDVSOC_PROXY_SIZE - 1u &&\n"
        "        end_addr >= HDVSOC_PROXY_BASE) return 0;\n"
        "    if (addr >= HDVSOC_REVERSE_ASYNC_RAM_BASE &&\n"
        "        end_addr <= HDVSOC_REVERSE_ASYNC_RAM_BASE + HDVSOC_REVERSE_ASYNC_RAM_SIZE - 1u)\n"
        "        return 1;\n"
        "    return 0;\n"
        "}\n"
        f"#define HDVSOC_REVERSE_MMIO_COUNT {len(axi['reverse']['mmio_opt_in']['registers'])}u\n"
        f"#define HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE UINT64_C({parse_num(axi['reverse']['mmio_opt_in']['registers'][0]['base']):#018x})\n"
        f"#define HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE UINT64_C({parse_num(axi['reverse']['mmio_opt_in']['registers'][0]['size']):#018x})\n"
        "static inline int hdvsoc_reverse_mmio_policy_allowed(uint64_t addr, uint32_t size, int is_write, int mmio_enabled)\n"
        "{\n"
        "    if (!mmio_enabled) return 0;\n"
        "    if (is_write != 0 && is_write != 1) return 0;\n"
        "    if (size != (uint32_t)HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE) return 0;\n"
        "    if (addr == HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE) return 1;\n"
        "    return 0;\n"
        "}\n"
        "#endif /* HDVSOC_ADDRESS_MAP_H */\n"
    )

    sv_header = f'''// Generated from platform/address-map.json by scripts/gen-address-map.py. Do not edit.
`ifndef HDVSOC_ADDRESS_MAP_SVH
`define HDVSOC_ADDRESS_MAP_SVH
localparam string HDVSOC_PLATFORM_NAME = "{cfg["name"]}";
localparam int HDVSOC_ABI_VERSION = {cfg["abi_version"]};
localparam longint unsigned HDVSOC_PROXY_BASE = 64'h{proxy["base"]:016x};
localparam longint unsigned HDVSOC_PROXY_SIZE = 64'h{proxy["size"]:016x};
localparam int HDVSOC_PROXY_IRQ_SPI = {irq["proxy_spi"]};
localparam int HDVSOC_PROXY_INTID = {irq["vcore_intid"]};
localparam longint unsigned HDVSOC_DEBUG_BASE_OFFSET = 64'h{parse_num(dbg["base_offset"]):016x};
localparam longint unsigned HDVSOC_DEBUG_SIZE = 64'h{parse_num(dbg["size"]):016x};
localparam longint unsigned HDVSOC_DEBUG_FINISH_OFFSET = 64'h{parse_num(dbg["finish_offset"]):016x};
localparam longint unsigned HDVSOC_RAM_BASE = 64'h{ram["base"]:016x};
localparam longint unsigned HDVSOC_RAM_SIZE = 64'h{ram["size"]:016x};
localparam longint unsigned HDVSOC_PL011_BASE = 64'h{pl011["base"]:016x};
localparam longint unsigned HDVSOC_PL011_SIZE = 64'h{pl011["size"]:016x};
localparam int HDVSOC_MAX_OUTSTANDING_PER_DIRECTION = {axi["max_outstanding_per_direction"]};
localparam bit HDVSOC_FORWARD_ADDR_OFFSET = 1'b1;
localparam bit HDVSOC_FORWARD_ADD_BASE_TO_BFM = 1'b0;
localparam bit HDVSOC_REVERSE_ADDR_SYSTEM_PHYSICAL = 1'b1;
localparam bit HDVSOC_REVERSE_MMIO_DEFAULT = 1'b0;
localparam bit HDVSOC_DEBUG_PAGE_BEFORE_DUT = 1'b1;
localparam bit HDVSOC_REVERSE_ASYNC_ALLOWED_RAM_ONLY = 1'b1;
localparam bit HDVSOC_REVERSE_ASYNC_ALLOW_MMIO_DEFAULT = 1'b0;
function automatic bit hdvsoc_reverse_async_policy_allowed(
    input longint unsigned addr, input int size);
  longint unsigned end_addr;
  if (!(size == 1 || size == 2 || size == 4 || size == 8)) return 1'b0;
  if ((addr & (longint'(size) - 1)) != 0) return 1'b0;
  if (addr > 64'hffff_ffff_ffff_ffff - (longint'(size) - 1)) return 1'b0;
  end_addr = addr + longint'(size) - 1;
  if (addr <= HDVSOC_PROXY_BASE + HDVSOC_PROXY_SIZE - 1 &&
      end_addr >= HDVSOC_PROXY_BASE) return 1'b0;
  if (addr >= HDVSOC_RAM_BASE &&
      end_addr <= HDVSOC_RAM_BASE + HDVSOC_RAM_SIZE - 1) return 1'b1;
  return 1'b0;
endfunction
localparam longint unsigned HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE = 64'h{parse_num(axi["reverse"]["mmio_opt_in"]["registers"][0]["base"]):016x};
localparam int HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE = {parse_num(axi["reverse"]["mmio_opt_in"]["registers"][0]["size"])};
function automatic bit hdvsoc_reverse_mmio_policy_allowed(
    input longint unsigned addr, input int size, input bit is_write,
    input bit mmio_enabled);
  if (!mmio_enabled) return 1'b0;
  if (size != HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_SIZE) return 1'b0;
  if (addr != HDVSOC_REVERSE_MMIO_PL011_UARTIBRD_BASE) return 1'b0;
  return 1'b1;
endfunction
`endif
'''
    guest_header = c_header.replace('HDVSOC_ADDRESS_MAP_H', 'HDVSOC_GUEST_ADDRESS_MAP_H').replace('Generated from platform/address-map.json by scripts/gen-address-map.py. Do not edit.', 'Generated guest copy from platform/address-map.json. Do not edit.')

    irq_lines = irq["lines"]
    irq_cells = ", ".join(
        f"<0 0x{ln['spi']:x} {1 if ln['trigger'] == 'edge' else 4}>"
        for ln in irq_lines)
    irq_signals = " ".join(str(ln["signal"]) for ln in irq_lines)
    irq_names = " ".join(ln["name"] for ln in irq_lines)
    irq_triggers = " ".join(ln["trigger"] for ln in irq_lines)
    dtsi = f'''/* Generated from platform config ({cfg["name"]}). Do not edit. */
/* Profile: {cfg["platform"]["profile"]}; QEMU virt, GICv3, secure=off, gicv2m=off. */
/ {{
    hdvsoc_proxy: vcore-proxy@e000000 {{
        compatible = "hdvp,vcore-proxy";
        reg = <0x0 0x{proxy["base"]:x} 0x0 0x{proxy["size"]:x}>;
        interrupts = {irq_cells};
        hdvsoc,platform-profile = "{cfg["platform"]["profile"]}";
        hdvsoc,cpu-count = <{q["cpu_count"]}>;
        hdvsoc,cpu-model = "{q["cpu_model"]}";
        hdvsoc,axi-m-addr-bits = <{axi["m_addr_bits"]}>;
        hdvsoc,axi-s-addr-bits = <{axi["s_addr_bits"]}>;
        hdvsoc,axi-data-bits = <{axi["data_bits"]}>;
        hdvsoc,axi-id-bits = <{axi["id_bits"]}>;
        hdvsoc,irq-count = <{len(irq_lines)}>;
        hdvsoc,irq-names = "{irq_names}";
        hdvsoc,irq-signals = <{irq_signals}>;
        hdvsoc,irq-triggers = "{irq_triggers}";
        hdvsoc,forward-addr-mode = "proxy-offset";
        hdvsoc,forward-add-base-to-bfm = <0>;
        hdvsoc,reverse-addr-mode = "system-physical";
        hdvsoc,reverse-mmio-default = <0>;
        hdvsoc,debug-offset = <0x{parse_num(dbg["base_offset"]):x}>;
        hdvsoc,debug-size = <0x{parse_num(dbg["size"]):x}>;
        status = "okay";
    }};
}};
'''
    md = f'''# HDVP 平台地址表（生成文档）

由 `platform/address-map.json` 经 `scripts/gen-address-map.py` 生成，不要手工编辑。

平台：`{cfg["name"]}`；ABI v3；支持配置：QEMU virt、GICv3、secure=off、GICv2m=off、单端口、每方向最多一笔、对齐单拍 1/2/4/8 字节。
正向地址默认向 SV 发送**代理窗口偏移**（`add_base_to_bfm=false`）；反向地址是 **QEMU 系统物理地址**。debug/finish 页在 SV 桥中先于 DUT 截获，不转发给外设。

## 地址区间

| 名称 | 基址 | 大小 | 结束（闭） | 类型 | 类别 | 反向默认/说明 |
|---|---:|---:|---:|---|---|---|
'''
    for name in order:
        r = ranges[name]
        extra = r.get("note", "")
        md += f'| `{name}` | `{r["base"]:#x}` | `{r["size"]:#x}` | `{r["end"]:#x}` | {r["kind"]} | {r["class"]} | {extra} |\n'
    md += f'''
## 中断与调试页

- proxy IRQ: SPI {irq["proxy_spi"]}（GIC INTID {irq["vcore_intid"]}，即 {irq["proxy_spi"]}+32）。
- debug/finish 页：偏移 `{parse_num(dbg["base_offset"]):#x}`，大小 `{parse_num(dbg["size"]):#x}`，finish 寄存器偏移 `{parse_num(dbg["finish_offset"]):#x}`，SV 桥在 DUT 前处理。
- 生成 C 头：`shared/hdvsoc_address_map.h`、`sim/guest/hdvsoc_address_map.h`；SV：`sim/sv/hdvsoc_address_map.svh`；DTSI：`docs/generated/hdvsoc-address-map.dtsi`。

## 条件性不兼容与拒绝规则

- `VIRT_SECURE_MEM`（`{ranges["secure_ram"]["base"]:#x}`，大小 `{ranges["secure_ram"]["size"]:#x}`）与 proxy 窗口 `{proxy["base"]:#x}`/`{proxy["size"]:#x}` 数值重叠；`secure=on` 使用独立安全视图，首版明确拒绝。
- `VIRT_GIC_V2M`（`{ranges["gic_v2m"]["base"]:#x}`，大小 `{ranges["gic_v2m"]["size"]:#x}`）MSI SPI 范围 {irq["gicv2m_spi_start"]}..{irq["gicv2m_spi_start"]+irq["num_gicv2m_spis"]-1} 包含 proxy SPI {irq["proxy_spi"]}；GICv2/GICv2m 配置首版明确拒绝。
- 拒绝区间重叠、长度/地址溢出、跨越区间边界、部分覆盖、以及对 proxy 窗口任意一字节的回访（reverse re-entry -> DECERR）；反向 MMIO（PL011）默认关闭，只能显式 opt-in。
- 首版配置白名单固定为 `guest_ram`（`reverse_default=true`）与可选 `pl011`（`reverse_default=false`/`reverse_opt_in=true`）；生成器拒绝其他白名单、额外 RAM/MMIO 区间或矛盾的 `reverse_default` 标志，确保 Python/C/SV 策略一致。
- 首版 RAM 固定为 QEMU virt 1 GiB 基址 `{ranges["guest_ram"]["base"]:#x}`、大小 `{ranges["guest_ram"]["size"]:#x}`（256 MiB，与启动参数 `-m 256` 绑定）；错误 RAM 基址/大小、与 QEMU `VIRT_PCIE_MMIO`/`VIRT_PCIE_PIO`/`VIRT_PCIE_ECAM` 重叠、以及超出 RAM 末尾（`{ranges["guest_ram"]["end"]:#x}` 之后）的反向访问均拒绝。
- Sprint 2 AXI-07/08 MMIO 默认关闭（QEMU 属性 `{axi["reverse"]["mmio_opt_in"]["qemu_property"]}=off`）；显式 opt-in 后仅允许白名单寄存器 `pl011_uartibrd`（`{parse_num(axi["reverse"]["mmio_opt_in"]["registers"][0]["base"]):#x}`，大小 `{parse_num(axi["reverse"]["mmio_opt_in"]["registers"][0]["size"]):#x}`，读/写，全宽度；其他 PL011/UART/GIC/PCIe 地址仍返回 DECERR）。
'''
    plat = cfg["platform"]
    ram_mib = parse_num(q["ram_size"], "ram_size") // (1024 * 1024)
    irq_count = len(irq_lines)
    irq_sig_base = irq_lines[0]["signal"]
    edge_mask = 0
    for idx, ln in enumerate(irq_lines):
        if ln["trigger"] == "edge":
            edge_mask |= 1 << idx
    platform_c_h = f'''/* Generated from platform config ({cfg["name"]}) by scripts/gen-address-map.py. Do not edit. */
#ifndef HDVSOC_PLATFORM_CONFIG_H
#define HDVSOC_PLATFORM_CONFIG_H
#include <stdint.h>
#define HDVSOC_PLATFORM_CONFIG_SCHEMA 1u
#define HDVSOC_PLATFORM_PROFILE "{plat["profile"]}"
#define HDVSOC_CPU_MODEL "{q["cpu_model"]}"
#define HDVSOC_CPU_COUNT {q["cpu_count"]}u
#define HDVSOC_RAM_SIZE_MIB {ram_mib}u
#define HDVSOC_AXI_M_ADDR_BITS {axi["m_addr_bits"]}u
#define HDVSOC_AXI_S_ADDR_BITS {axi["s_addr_bits"]}u
#define HDVSOC_AXI_DATA_BITS {axi["data_bits"]}u
#define HDVSOC_AXI_ID_BITS {axi["id_bits"]}u
#define HDVSOC_BRIDGE_SIZE {plat["instance"]["bridge_size"]}u
#define HDVSOC_SOCKET_PATH_LIMIT {plat["instance"]["socket_path_limit"]}u
#define HDVSOC_IRQ_COUNT {irq_count}u
#define HDVSOC_IRQ_SIGNAL_BASE {irq_sig_base}u
#define HDVSOC_IRQ_EDGE_MASK 0x{edge_mask:x}u
typedef struct HDVSocIrqLine {{
    const char *name;
    uint32_t spi;
    uint32_t intid;
    uint32_t signal;
    uint8_t trigger_edge;
}} HDVSocIrqLine;
static const HDVSocIrqLine hdvsoc_irq_lines[HDVSOC_IRQ_COUNT] = {{
'''
    for ln in irq_lines:
        platform_c_h += (f'    {{"{ln["name"]}", {ln["spi"]}u, {ln["intid"]}u, '
                         f'{ln["signal"]}u, {1 if ln["trigger"] == "edge" else 0}u}},\n')
    platform_c_h += "};\n#endif /* HDVSOC_PLATFORM_CONFIG_H */\n"
    platform_sv_h = f'''// Generated from platform config ({cfg["name"]}) by scripts/gen-address-map.py. Do not edit.
`ifndef HDVSOC_PLATFORM_CONFIG_SVH
`define HDVSOC_PLATFORM_CONFIG_SVH
localparam string HDVSOC_PLATFORM_PROFILE = "{plat["profile"]}";
localparam string HDVSOC_CPU_MODEL = "{q["cpu_model"]}";
localparam int HDVSOC_CPU_COUNT = {q["cpu_count"]};
localparam int HDVSOC_RAM_SIZE_MIB = {ram_mib};
localparam int HDVSOC_AXI_M_ADDR_BITS = {axi["m_addr_bits"]};
localparam int HDVSOC_AXI_S_ADDR_BITS = {axi["s_addr_bits"]};
localparam int HDVSOC_AXI_DATA_BITS = {axi["data_bits"]};
localparam int HDVSOC_AXI_ID_BITS = {axi["id_bits"]};
localparam int HDVSOC_IRQ_COUNT = {irq_count};
localparam int HDVSOC_IRQ_SIGNAL_BASE = {irq_sig_base};
localparam int HDVSOC_IRQ_EDGE_MASK = {edge_mask};
function automatic int hdvsoc_irq_spi(input int idx);
  case (idx)
'''
    for idx, ln in enumerate(irq_lines):
        platform_sv_h += f'    {idx}: return {ln["spi"]};\n'
    platform_sv_h += f'''    default: return -1;
  endcase
endfunction
function automatic int hdvsoc_irq_intid(input int idx);
  case (idx)
'''
    for idx, ln in enumerate(irq_lines):
        platform_sv_h += f'    {idx}: return {ln["intid"]};\n'
    platform_sv_h += '''    default: return -1;
  endcase
endfunction
function automatic int hdvsoc_irq_signal(input int idx);
  if (idx < 0 || idx >= HDVSOC_IRQ_COUNT) return -1;
  return HDVSOC_IRQ_SIGNAL_BASE + idx;
endfunction
function automatic bit hdvsoc_irq_is_edge(input int idx);
  if (idx < 0 || idx >= HDVSOC_IRQ_COUNT) return 1'b0;
  return ((HDVSOC_IRQ_EDGE_MASK >> idx) & 1) != 0;
endfunction
`endif
'''
    derived = {
        "format": "hdvp-platform-config-v1",
        "name": cfg["name"],
        "profile": plat["profile"],
        "config_schema": CONFIG_SCHEMA,
        "config_sha256": config_sha256(cfg),
        "qemu_machine": qemu_machine_string(cfg),
        "qemu_platform_args": qemu_platform_args(cfg),
        "qemu_cpu_args": qemu_cpu_args(cfg),
        "sv_platform_params": sv_platform_params(cfg),
        "irq_lines": irq_lines,
        "generated_files": [
            "shared/hdvsoc_address_map.h",
            "sim/sv/hdvsoc_address_map.svh",
            "sim/guest/hdvsoc_address_map.h",
            "shared/hdvsoc_platform_config.h",
            "sim/sv/hdvsoc_platform_config.svh",
            "docs/generated/hdvsoc-address-map.dtsi",
            "docs/generated/hdvsoc-platform-config.json",
            "docs/address-map.md",
        ],
    }
    platform_json = json.dumps(derived, indent=2, sort_keys=True) + "\n"
    old_plat_line = (f"平台：`{cfg['name']}`；ABI v3；支持配置：QEMU virt、GICv3、secure=off、GICv2m=off、"
                     "单端口、每方向最多一笔、对齐单拍 1/2/4/8 字节。")
    new_plat_line = (
        f"平台：`{cfg['name']}`（profile `{plat['profile']}`）；ABI v3；QEMU virt、GICv3、secure=off、GICv2m=off；"
        f"CPU `{q['cpu_model']}` x{q['cpu_count']}；RAM `{ram_mib}` MiB；AXI M/S 地址位宽 "
        f"{axi['m_addr_bits']}/{axi['s_addr_bits']}，数据 {axi['data_bits']}，ID {axi['id_bits']}；"
        f"IRQ {irq_count} 路（SPI {irq_lines[0]['spi']}..{irq_lines[-1]['spi']}）。"
        "支持配置：单端口、每方向最多一笔、对齐单拍 1/2/4/8 字节。"
    )
    md = md.replace(old_plat_line, new_plat_line)
    if new_plat_line not in md:
        md = md.replace("# HDVP 平台地址表（生成文档）",
                        "# HDVP 平台地址表（生成文档）\n\n" + new_plat_line, 1)
    md += f"""
## 统一配置派生信息（{plat['profile']}）

- CPU：`{q['cpu_model']}` × {q['cpu_count']}。
- RAM：`{parse_num(q['ram_base']):#x}` / `{parse_num(q['ram_size']):#x}`（{ram_mib} MiB）。
- AXI：M 地址 {axi['m_addr_bits']} 位，S 地址 {axi['s_addr_bits']} 位，数据 {axi['data_bits']} 位，ID {axi['id_bits']} 位。
- 实例默认资源：bridge_size={plat['instance']['bridge_size']}，socket_path_limit={plat['instance']['socket_path_limit']}。
- 中断线路：

| 名称 | SPI | INTID | bridge signal | 触发 |
|---|---:|---:|---:|---|
""" + "".join(f"| `{ln['name']}` | {ln['spi']} | {ln['intid']} | {ln['signal']} | {ln['trigger']} |\n" for ln in irq_lines) + f"""
- 派生 QEMU 参数：`{' '.join(qemu_platform_args(cfg))}`。
- 机器可读配置：`docs/generated/hdvsoc-platform-config.json`；C/SV 配置头：`shared/hdvsoc_platform_config.h`、`sim/sv/hdvsoc_platform_config.svh`。
"""
    return {
        "shared/hdvsoc_address_map.h": c_header,
        "sim/sv/hdvsoc_address_map.svh": sv_header,
        "sim/guest/hdvsoc_address_map.h": guest_header,
        "shared/hdvsoc_platform_config.h": platform_c_h,
        "sim/sv/hdvsoc_platform_config.svh": platform_sv_h,
        "docs/generated/hdvsoc-address-map.dtsi": dtsi,
        "docs/generated/hdvsoc-platform-config.json": platform_json,
        "docs/address-map.md": md,
    }
