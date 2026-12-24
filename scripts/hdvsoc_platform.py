#!/usr/bin/env python3
"""HDVP-AXI Sprint 1 platform address-map model and validation.

Single source of truth: platform/address-map.json.  Stdlib only.
"""
from __future__ import annotations
import json
import re
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
MAP_PATH = REPO_ROOT / "platform" / "address-map.json"
VALID_SIZES = (1, 2, 4, 8)
U64_MAX = (1 << 64) - 1
# First-round supported QEMU virt RAM placement (see third_party/qemu virt.c
# VIRT_MEM = GiB and every Sprint 1 launcher using -m 256).
SUPPORTED_RAM_BASE = 0x40000000
SUPPORTED_RAM_SIZE = 0x10000000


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
    if cfg.get("schema") != 1:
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

    # First-round RAM placement is fixed: QEMU virt places RAM at 1 GiB
    # (above PCIe MMIO 0x10000000..0x3efeffff) and all supported launchers
    # use -m 256.  Reject any config that moves RAM into PCIe MMIO, beyond
    # the 256 MiB actual RAM range, or changes its size.
    if ranges["guest_ram"]["base"] != SUPPORTED_RAM_BASE:
        raise MapError(
            f"first-round guest_ram base must equal QEMU virt RAM base {SUPPORTED_RAM_BASE:#x} "
            f"(1 GiB, above PCIe MMIO); got {ranges['guest_ram']['base']:#x}")
    if ranges["guest_ram"]["size"] != SUPPORTED_RAM_SIZE:
        raise MapError(
            f"first-round guest_ram size must be {SUPPORTED_RAM_SIZE:#x} "
            f"(256 MiB, matching launcher -m 256); got {ranges['guest_ram']['size']:#x}")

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

    axi = cfg.get("axi", {})
    if axi.get("ports") != 1 or axi.get("max_outstanding_per_direction") != 1:
        raise MapError("first round supports one port and one outstanding per direction")
    if axi.get("aligned_single_beat") is not True:
        raise MapError("first round supports aligned single-beat only")
    if tuple(axi.get("sizes_bytes", ())) != VALID_SIZES:
        raise MapError("AXI sizes must be 1/2/4/8")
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
    if ranges["guest_ram"]["size"] != SUPPORTED_RAM_SIZE:
        raise MapError(
            f"guest_ram size {ranges['guest_ram']['size']:#x} != supported "
            f"{SUPPORTED_RAM_SIZE:#x} (256 MiB)")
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
    if not m or int(m.group(1)) != q.get("proxy_irq_spi"):
        raise MapError("patches/qemu.patch VIRT_UVM_PROXY_IRQ mismatch")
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
                         reverse_mmio=False, ram_base=None, ram_size=None):
    """Explicit first-round launcher config guard; returns list of error strings."""
    errors = []
    q = cfg["qemu"]
    ranges = _ranges_by_name(cfg)
    if machine != q["machine"]:
        errors.append(f"unsupported machine {machine!r}; supported first-round config is virt")
    if gic_version != q["gic_version"]:
        if gic_version == 2:
            errors.append("incompatible gic-version=2: GICv2m MSI SPI 48..111 overlaps proxy SPI 48")
        else:
            errors.append(f"unsupported gic-version={gic_version}; first round requires GICv3")
    if secure or secure == 1:
        errors.append("incompatible secure=on: VIRT_SECURE_MEM 0x0e000000..0x0f000000 overlaps proxy window 0x0e000000..0x0e010000")
    if gicv2m or gicv2m == 1:
        errors.append("incompatible gicv2m=on: MSI SPI 48..111 overlaps proxy IRQ SPI 48")
    if smmu or smmu == 1:
        errors.append("unsupported SMMU/IOMMU in first round")
    pb = ranges["proxy_window"]["base"] if proxy_base is None else parse_num(proxy_base, "proxy_base")
    ps = ranges["proxy_window"]["size"] if proxy_size is None else parse_num(proxy_size, "proxy_size")
    pi = q["proxy_irq_spi"] if proxy_irq is None else int(proxy_irq, 0) if isinstance(proxy_irq, str) else proxy_irq
    if pb != q["proxy_base_int"] if "proxy_base_int" in q else pb != parse_num(q["proxy_base"]):
        errors.append(f"proxy base {pb:#x} does not match supported {parse_num(q['proxy_base']):#x}")
    if ps != parse_num(q["proxy_size"]):
        errors.append(f"proxy size {ps:#x} does not match supported {parse_num(q['proxy_size']):#x}")
    if pi != q["proxy_irq_spi"]:
        errors.append(f"proxy IRQ SPI {pi} does not match supported {q['proxy_irq_spi']}")
    rb = parse_num(q["ram_base"], "ram_base") if ram_base is None else parse_num(ram_base, "ram_base")
    rs = parse_num(q["ram_size"], "ram_size") if ram_size is None else parse_num(ram_size, "ram_size")
    if rb != parse_num(q["ram_base"]) or rb != SUPPORTED_RAM_BASE:
        errors.append(
            f"RAM base {rb:#x} does not match supported QEMU virt RAM base "
            f"{SUPPORTED_RAM_BASE:#x} (1 GiB, above PCIe MMIO)")
    if rs != parse_num(q["ram_size"]) or rs != SUPPORTED_RAM_SIZE:
        errors.append(
            f"RAM size {rs:#x} does not match supported {SUPPORTED_RAM_SIZE:#x} "
            f"(256 MiB matching -m 256)")
    if reverse_mmio:
        errors.append("reverse MMIO must be explicitly opted in by BFM/test policy; default launcher keeps it off")
    return errors


def render_files(cfg):
    """Render deterministic generated C/SV/guest/DTSI/readable table content."""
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

    dtsi = f'''/* Generated from platform/address-map.json. Do not edit. */
/* Supported first round: QEMU virt, GICv3, secure=off, gicv2m=off. */
/ {{
    hdvsoc_proxy: vcore-proxy@e000000 {{
        compatible = "hdvp,vcore-proxy";
        reg = <0x0 0x{proxy["base"]:#x} 0x0 0x{proxy["size"]:#x}>;
        interrupts = <0 0x{irq["proxy_spi"]:x} 4>;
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
    return {
        "shared/hdvsoc_address_map.h": c_header,
        "sim/sv/hdvsoc_address_map.svh": sv_header,
        "sim/guest/hdvsoc_address_map.h": guest_header,
        "docs/generated/hdvsoc-address-map.dtsi": dtsi,
        "docs/address-map.md": md,
    }
