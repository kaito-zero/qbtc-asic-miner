#!/usr/bin/env python3
"""
Check the constant tables in rtl/qbtc_pkg.sv against the software model.

The RTL keeps K[t] and the folded block-3 constants K[t]+W3[t] as literal
tables. This script parses them back out of the SystemVerilog source and
compares every entry with model/qbtc_ref.py, so a typo in a table cannot hide.
"""
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "model"))
import qbtc_ref as q  # noqa: E402


def parse_table(src: str, func: str) -> dict:
    body = src[src.index("function automatic logic [31:0] %s(" % func):]
    body = body[:body.index("endfunction")]
    table = {}
    for m in re.finditer(r"6'd(\d+)\s*:\s*%s\s*=\s*32'h([0-9a-fA-F]{8});" % func, body):
        table[int(m.group(1))] = int(m.group(2), 16)
    m = re.search(r"default\s*:\s*%s\s*=\s*32'h([0-9a-fA-F]{8});" % func, body)
    if m:
        table[63] = int(m.group(1), 16)
    return table


def main() -> int:
    with open(os.path.join(HERE, "..", "rtl", "qbtc_pkg.sv")) as f:
        src = f.read()
    errors = 0
    for func, ref in (("sha256_k", q.K), ("blk3_kw", q.BLOCK3_KW)):
        table = parse_table(src, func)
        if sorted(table) != list(range(64)):
            print("FAIL %s: expected 64 entries, found %d" % (func, len(table)))
            errors += 1
            continue
        bad = [t for t in range(64) if table[t] != ref[t]]
        if bad:
            print("FAIL %s: mismatch at t = %s" % (func, bad))
            errors += 1
        else:
            print("ok   %s: 64 entries match the model" % func)

    m = re.search(r"BLK2_DYN_MASK\s*=\s*64'h([0-9A-Fa-f_]+);", src)
    mask = int(m.group(1).replace("_", ""), 16) if m else None
    if mask != q.BLK2_DYN_MASK:
        print("FAIL BLK2_DYN_MASK: rtl %s, model %x" % (m.group(1) if m else None, q.BLK2_DYN_MASK))
        errors += 1
    else:
        print("ok   BLK2_DYN_MASK = 0x%016x (same as WVAR_MASK in the CUDA kernel)" % mask)

    m = re.search(r"SHA256_IV\s*=\s*\{([^}]*)\}", src, re.S)
    iv = tuple(int(x, 16) for x in re.findall(r"32'h([0-9a-fA-F]{8})", m.group(1))) if m else ()
    if iv != q.IV:
        print("FAIL SHA256_IV")
        errors += 1
    else:
        print("ok   SHA256_IV")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
