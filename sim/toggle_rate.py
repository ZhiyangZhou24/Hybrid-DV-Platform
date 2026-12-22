#!/usr/bin/env python3
"""Parse a VCD dump of the DUT hierarchy and report toggle rate.

The script is intended for RTL-level DUT activity analysis in the cosim
environment.  It counts 0<->1 bit transitions per signal and normalizes them by
the number of rising edges detected on a named clock (default: aclk).

Usage:
    toggle_rate.py dut.vcd [--clock aclk] [--top 20] [--json out.json]
"""
import argparse
import json
import sys
from collections import defaultdict


class VarInfo:
    __slots__ = ("name", "width", "toggles", "is_clock", "scope")

    def __init__(self, name, width, scope, is_clock=False):
        self.name = name
        self.width = width
        self.scope = scope
        self.toggles = 0
        self.is_clock = is_clock


def norm_bits(value, width):
    v = value.lower()
    if len(v) < width:
        pad = "x" if any(c in v for c in "xz") else "0"
        v = pad * (width - len(v)) + v
    elif len(v) > width:
        v = v[-width:]
    return v


def count_bit_toggles(old, new):
    if old is None or new is None:
        return 0, 0
    n = 0
    known = 0
    for a, b in zip(old, new):
        if a in "01" and b in "01":
            known += 1
            if a != b:
                n += 1
    return n, known


def parse_vcd(path, clock_name="aclk", top=20):
    vars_by_code = {}
    values = {}
    scope_stack = []
    timescale = None
    in_timescale = False
    cur_time = 0
    max_time = 0
    clock_code = None
    clock_edges = 0
    clock_rise_times = []
    clock_old = None
    seen_value = set()
    mtime = 0

    with open(path, "r", errors="replace") as f:
        for raw in f:
            line = raw.strip()
            if not line:
                continue
            if in_timescale:
                if line == "$end":
                    in_timescale = False
                else:
                    timescale = (timescale or "") + " " + line
                continue
            if line.startswith("$"):
                if line.startswith("$timescale"):
                    rest = line[len("$timescale"):].replace("$end", "").strip()
                    if rest:
                        timescale = rest
                    else:
                        in_timescale = True
                        timescale = ""
                elif line.startswith("$scope"):
                    parts = line.split()
                    if len(parts) >= 3:
                        scope_stack.append(parts[2])
                elif line.startswith("$upscope"):
                    if scope_stack:
                        scope_stack.pop()
                elif line.startswith("$var"):
                    parts = line.split()
                    # $var <type> <width> <code> <reference> [bitrange] $end
                    if len(parts) >= 5:
                        try:
                            width = int(parts[2])
                        except ValueError:
                            width = 1
                        code = parts[3]
                        ref = parts[4]
                        full = ".".join(scope_stack + [ref]) if scope_stack else ref
                        is_clock = (ref == clock_name) or full.endswith("." + clock_name) \
                                   or ref in ("clk_i", "clk_o", "clk")
                        vi = VarInfo(full, width, ".".join(scope_stack), is_clock)
                        if code in vars_by_code:
                            # Keep first mapping; VCD codes are unique in practice.
                            pass
                        else:
                            vars_by_code[code] = vi
                        if is_clock and clock_code is None:
                            clock_code = code
                # ignore $date/$version/$comment/$dumpvars/$end
                continue
            if line.startswith("#"):
                try:
                    t = int(line[1:])
                    cur_time = t
                    if t > max_time:
                        max_time = t
                except ValueError:
                    pass
                continue
            if line.startswith("$"):
                continue

            # Value change line: scalar (<0/1/x/z><code>) or vector (b<val> <code>)
            if line[0] in "01xXzZ":
                value = line[0].lower()
                code = line[1:].strip()
            elif line[0] in "bB":
                parts = line.split()
                if len(parts) < 2:
                    continue
                value = parts[0][1:].lower()
                code = parts[1]
            else:
                continue

            vi = vars_by_code.get(code)
            if vi is None:
                continue
            v_norm = norm_bits(value, vi.width)
            old = values.get(code)
            if old is None:
                values[code] = v_norm
                seen_value.add(code)
                if code == clock_code:
                    clock_old = v_norm
                continue
            if v_norm == old:
                continue
            ntog, _ = count_bit_toggles(old, v_norm)
            if ntog:
                vi.toggles += ntog
                if code == clock_code:
                    if clock_old == "0" and v_norm == "1":
                        clock_edges += 1
                        clock_rise_times.append(cur_time)
            elif code == clock_code:
                if clock_old == "0" and v_norm == "1":
                    clock_edges += 1
                    clock_rise_times.append(cur_time)
            values[code] = v_norm
            if code == clock_code:
                clock_old = v_norm

    return {
        "vcd": path,
        "timescale": timescale,
        "max_time_ticks": max_time,
        "clock": clock_name,
        "clock_code": clock_code,
        "clock_found": clock_code is not None,
        "clock_rising_edges": clock_edges,
        "clock_period_ticks": (
            (clock_rise_times[-1] - clock_rise_times[0]) / (len(clock_rise_times) - 1)
            if len(clock_rise_times) >= 2 else None
        ),
        "total_vars": len(vars_by_code),
        "total_bits": sum(v.width for v in vars_by_code.values()),
        "toggled_vars": sum(1 for v in vars_by_code.values() if v.toggles > 0),
        "total_bit_toggles": sum(v.toggles for v in vars_by_code.values()),
        "clk_bit_toggles": vars_by_code[clock_code].toggles if clock_code else 0,
        "data_bit_toggles": sum(v.toggles for v in vars_by_code.values()
                                if not v.is_clock),
        "vars": vars_by_code,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("vcd")
    ap.add_argument("--clock", default="aclk")
    ap.add_argument("--top", type=int, default=20)
    ap.add_argument("--json", default=None)
    args = ap.parse_args()

    data = parse_vcd(args.vcd, args.clock, args.top)
    cycles = data["clock_rising_edges"]
    total = data["total_bit_toggles"]
    data_tog = data["data_bit_toggles"]
    vars_ = data["vars"]

    # The parser above counts clock edges in the clock transition path; it also
    # handles initial values.  Recompute top signals excluding clock.
    ranked = sorted(
        (v for v in vars_.values() if not v.is_clock and v.toggles > 0),
        key=lambda v: v.toggles, reverse=True
    )
    top_signals = []
    for v in ranked[:args.top]:
        top_signals.append({
            "name": v.name,
            "width": v.width,
            "bit_toggles": v.toggles,
            "toggle_rate_per_cycle": (v.toggles / cycles) if cycles else None,
        })

    result = {
        "vcd": data["vcd"],
        "timescale": data["timescale"],
        "max_time_ticks": data["max_time_ticks"],
        "clock": data["clock"],
        "clock_found": data["clock_found"],
        "clock_rising_edges": cycles,
        "clock_period_ticks": data["clock_period_ticks"],
        "total_vars": data["total_vars"],
        "total_bits": data["total_bits"],
        "toggled_vars": data["toggled_vars"],
        "total_bit_toggles": total,
        "clock_bit_toggles": data["clk_bit_toggles"],
        "data_bit_toggles": data_tog,
        "toggle_rate_bits_per_cycle": (total / cycles) if cycles else None,
        "data_toggle_rate_bits_per_cycle": (data_tog / cycles) if cycles else None,
        "average_data_toggle_rate_per_bit_per_cycle":
            (data_tog / (cycles * data["total_bits"]))
            if cycles and data["total_bits"] else None,
        "top_signals": top_signals,
    }

    print(f"VCD: {args.vcd}")
    print(f"clock: {args.clock} found={data['clock_found']} "
          f"rising_edges={cycles} period_ticks={data['clock_period_ticks']} "
          f"timescale={data['timescale']}")
    print(f"vars={data['total_vars']} bits={data['total_bits']} "
          f"toggled_vars={data['toggled_vars']}")
    print(f"bit_toggles: total={total} data={data_tog} "
          f"clock={data['clk_bit_toggles']}")
    if cycles:
        print(f"toggle_rate: total={total/cycles:.3f} bits/cycle  "
              f"data={data_tog/cycles:.3f} bits/cycle  "
              f"avg_data_per_bit={result['average_data_toggle_rate_per_bit_per_cycle']:.5f}/cycle")
    print(f"top {len(top_signals)} non-clock signals:")
    for s in top_signals:
        r = f"{s['toggle_rate_per_cycle']:.3f}" if s["toggle_rate_per_cycle"] is not None else "n/a"
        print(f"  {s['bit_toggles']:9d} toggles  {r:>8} /cyc  [{s['width']:3d}b] {s['name']}")

    if args.json:
        with open(args.json, "w") as f:
            json.dump(result, f, indent=2)
            f.write("\n")
        print(f"wrote {args.json}")


if __name__ == "__main__":
    main()
