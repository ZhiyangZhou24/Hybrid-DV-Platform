#!/usr/bin/env python3
"""check_dpi_protos.py - verify C DPI wrapper prototypes match VCS vc_hdrs.h.

Compares every dpi_bridge_* declaration emitted by VCS against the public
declaration in bridge/dpi_bridge.h after normalizing platform integer typedefs
(uint64_t vs unsigned long long, etc).  Pass a Verilator-generated *__Dpi.h as the optional argument
to check a Verilator build.
"""
import argparse, os, re, sys

HERE = os.path.dirname(os.path.realpath(__file__))
HDR = os.path.join(HERE, "bridge/dpi_bridge.h")
VCS_HDR = os.path.join(HERE, "vc_hdrs.h")


def strip_comments(s):
    return re.sub(r"/\*.*?\*/|//[^\n]*", " ", s, flags=re.S)


def split_params(s):
    out, depth, cur = [], 0, ""
    for ch in s:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def norm_type(t):
    t = strip_comments(t)
    t = re.sub(r"\b(INPUT|OUTPUT|INOUT|extern)\b", " ", t)
    t = t.replace("const", " ")
    t = t.replace("*", " * ")
    toks = t.split()
    # normalize integer type tokens
    j = " ".join(toks)
    j = re.sub(r"\bunsigned long long\b", "u64", j)
    j = re.sub(r"\blong long unsigned( int)?\b", "u64", j)
    j = re.sub(r"\blong long\b", "s64", j)
    j = re.sub(r"\bunsigned int\b", "u32", j)
    j = re.sub(r"\buint64_t\b", "u64", j)
    j = re.sub(r"\bint64_t\b", "s64", j)
    j = re.sub(r"\buint32_t\b", "u32", j)
    j = re.sub(r"\bint32_t\b", "s32", j)
    j = re.sub(r"\bchar\s*\*", "str", j)
    j = re.sub(r"\bsigned int\b", "s32", j)
    j = re.sub(r"\bint\b", "s32", j)
    j = re.sub(r"\bunsigned\b", "u32", j)
    j = j.replace("str *", "str")
    j = j.replace("* str", "str")
    j = j.replace("void *", "void*")
    j = re.sub(r"\s+", " ", j).strip()
    # reattach pointer stars without spaces
    j = j.replace(" *", "*")
    return j


def parse_decls(text, names_prefix="dpi_bridge_"):
    text = strip_comments(text)
    text = "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    text = re.sub(r'extern\s+"C"\s*\{', " ", text)
    decls = {}
    for chunk in text.split(";"):
        m = re.search(r"(dpi_bridge_[A-Za-z0-9_]+)\s*\(([^)]*)\)", chunk, flags=re.S)
        if not m:
            continue
        name, params = m.group(1), m.group(2)
        if not name.startswith(names_prefix):
            continue
        ret_raw = chunk[:m.start()]
        ret_raw = ret_raw.replace("{", " ").replace("}", " ")
        ret = norm_type(ret_raw)
        ps = []
        for p in split_params(params):
            p = p.strip()
            if p in ("", "void"):
                continue
            p = re.sub(r"\[([^\]]*)\]", " *", p).strip()
            p = p.replace("*", " * ")
            toks = p.split()
            if len(toks) >= 2 and re.match(r"^[A-Za-z_][A-Za-z0-9_]*$", toks[-1]):
                toks = toks[:-1]
            ps.append(norm_type(" ".join(toks)))
        decls[name] = (ret, tuple(ps))
    return decls

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("header", nargs="?", default=VCS_HDR)
    header = parser.parse_args().header
    if not os.path.isfile(header):
        print(f"check_dpi_protos: missing generated header {header}")
        return 1
    c_text = open(HDR).read()
    v_text = open(header).read()
    c_decls = parse_decls(c_text)
    v_decls = parse_decls(v_text)
    if not v_decls:
        print("check_dpi_protos: no DPI declarations parsed from generated header")
        return 1
    bad = 0
    for name, sig in sorted(v_decls.items()):
        if name not in c_decls:
            print("FAIL: %s declared in generated header but missing in dpi_bridge.h" % name)
            bad += 1
            continue
        if c_decls[name] != sig:
            print("FAIL: %s prototype mismatch: generated=%s dpi_bridge.h=%s"
                  % (name, sig, c_decls[name]))
            bad += 1
    if bad:
        print("check_dpi_protos: FAIL (%d mismatches)" % bad)
        return 1
    print("check_dpi_protos: PASS (%d DPI declarations match)" % len(v_decls))
    return 0


if __name__ == "__main__":
    sys.exit(main())
