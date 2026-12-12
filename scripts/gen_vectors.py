#!/usr/bin/env python3
"""
Generate the test vectors used by the SystemVerilog testbenches.

Every expected value comes from model/qbtc_ref.py, i.e. from hashlib's
SHA-256 applied to the header layout of the official node. The first vector of
each file is the real mainnet genesis block.

Output (plain hex, one vector per line, read with $readmemh):

  sha256_compress.hex  cv(256) block(512) expected_cv(256)
  headers.hex          header(960) digest(256)
  pipeline.hex         header(960) prefix(nonce_lo+0..3)(4 x 64)
  jobs.hex             small scan jobs for both engines
  jobs_long.hex        long scan jobs (fast simulators only)
  vectors.svh          vector counts as SystemVerilog localparams

Job line layout (1600 bits):
  timestamp(64) prev(256) merkle(256) commit(256) hdr_target(64) cmp_target(64)
  start_nonce(64) scan_count(32) n_hits(32) hit_nonce[0..7](8 x 64)
"""
from __future__ import annotations

import argparse
import hashlib
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
import qbtc_ref as q  # noqa: E402

MASK64 = 0xFFFFFFFFFFFFFFFF
MAX_HITS = 8


def hx(value: int, bits: int) -> str:
    return "%0*x" % (bits // 4, value)


def pad_blocks(msg: bytes):
    m = msg + b"\x80"
    m += b"\x00" * ((56 - len(m) % 64) % 64)
    m += struct.pack(">Q", len(msg) * 8)
    return [m[i:i + 64] for i in range(0, len(m), 64)]


def gen_compress(rng) -> list[str]:
    lines = []

    def add(cv, block: bytes):
        out = q.compress(cv, q.words_be(block))
        lines.append(q.state_bytes(cv).hex() + block.hex() + q.state_bytes(out).hex())
        return out

    # FIPS 180-4 examples and boundary lengths, chained block by block.
    for msg in (b"abc", b"",
                b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
                b"a" * 55, b"a" * 56, b"a" * 64, b"a" * 119, b"a" * 120):
        cv = q.IV
        for blk in pad_blocks(msg):
            cv = add(cv, blk)
        assert q.state_bytes(cv) == hashlib.sha256(msg).digest()

    # Genesis header, three chained blocks.
    cv = q.IV
    for blk in pad_blocks(q.genesis_header().serialize()):
        cv = add(cv, blk)
    assert q.state_bytes(cv).hex() == q.GENESIS_HASH_HEX

    # Random chaining values and blocks.
    for _ in range(24):
        cv = tuple(next(rng) & q.MASK32 for _ in range(8))
        blk = b"".join(struct.pack(">Q", next(rng)) for _ in range(8))
        add(cv, blk)
    return lines


def gen_headers(rng) -> list[str]:
    hdrs = [q.genesis_header()]
    g = q.genesis_header()
    # Same block, neighbouring nonces (must NOT reproduce the genesis hash).
    hdrs += [g.with_nonce(g.nonce - 1), g.with_nonce(g.nonce + 1)]
    # Extreme field values.
    hdrs.append(q.Header(0, b"\x00" * 32, b"\x00" * 32, b"\x00" * 32, 0, 0))
    hdrs.append(q.Header(MASK64, b"\xff" * 32, b"\xff" * 32, b"\xff" * 32, MASK64, MASK64))
    # One distinct byte value per position: any byte swap changes the digest.
    raw = bytes(range(1, 121))
    hdrs.append(q.Header.parse(raw))
    hdrs += [q.random_header(rng) for _ in range(26)]
    return [h.serialize().hex() + h.pow_hash().hex() for h in hdrs]


def gen_pipeline(rng) -> list[str]:
    hdrs = [q.genesis_header()]
    g = q.genesis_header()
    hdrs.append(g.with_nonce(g.nonce - 3))                    # genesis nonce is the 4th candidate
    hdrs.append(q.random_header(rng).with_nonce(0xFFFFFFFE))  # nonce_lo wraps inside the burst
    r = q.random_header(rng)
    hdrs.append(r.with_nonce((0xDEADBEEF << 32) | 0xFFFFFFFD))
    # Same header, different high nonce word: the testbench uses the
    # "restart_hi" path of the precompute engine for this one.
    hdrs.append(r.with_nonce((0x12345678 << 32) | 5))
    hdrs.append(q.random_header(rng).with_nonce(0))
    hdrs.append(q.Header(MASK64, b"\xff" * 32, b"\xff" * 32, b"\xff" * 32, MASK64, MASK64))
    hdrs += [q.random_header(rng) for _ in range(26)]
    lines = []
    for h in hdrs:
        hi = h.nonce >> 32
        lo = h.nonce & q.MASK32
        line = h.serialize().hex()
        for i in range(4):
            # The pipeline only sweeps the low word; the high word is a job constant.
            n = (hi << 32) | ((lo + i) & q.MASK32)
            line += hx(h.with_nonce(n).pow_prefix(), 64)
        lines.append(line)
    return lines


def job_line(h: q.Header, cmp_target: int, start: int, count: int) -> str:
    hits = q.scan(h, start, count, cmp_target)
    if len(hits) > MAX_HITS:
        raise ValueError("too many hits (%d) for a vector line" % len(hits))
    line = (hx(h.timestamp, 64) + h.previous_hash.hex() + h.merkle_root.hex()
            + h.commit_merkle_root.hex() + hx(h.target, 64) + hx(cmp_target, 64)
            + hx(start, 64) + hx(count, 32) + hx(len(hits), 32))
    for i in range(MAX_HITS):
        line += hx(hits[i] if i < len(hits) else 0, 64)
    assert len(line) == 400
    return line


def easy_target(h: q.Header, start: int, count: int, lo: int = 2, hi: int = MAX_HITS) -> int:
    """Largest power-of-two-minus-one target that yields lo..hi hits in the window."""
    for shift in range(62, 30, -1):
        tgt = (1 << shift) - 1
        n = len(q.scan(h, start, count, tgt))
        if lo <= n <= hi:
            return tgt
    raise RuntimeError("no suitable target found")


def gen_jobs(rng, scan: int) -> list[str]:
    lines = []
    g = q.genesis_header()

    # 1. Mainnet genesis, solo mining: header target == compare target.
    #    The only hit in the window must be the real genesis nonce.
    start = g.nonce - scan // 2
    line = job_line(g, g.target, start, scan)
    assert q.scan(g, start, scan, g.target) == [g.nonce]
    lines.append(line)

    # 2. Genesis header in pool mode: header keeps the network target, the
    #    compare target is an easier share target.
    lines.append(job_line(g, easy_target(g, 0, scan), 0, scan))

    # 3. nonce_lo wrap: the window straddles 0x....FFFFFFFF -> 0x....00000000,
    #    so nonce_hi changes (and W10 with it) in the middle of the scan.
    while True:
        h = q.random_header(rng)
        hi = next(rng) & q.MASK32
        start = (hi << 32) | (0x1_0000_0000 - scan // 3)
        try:
            tgt = easy_target(h, start, scan, lo=4)
        except RuntimeError:
            continue
        hits = q.scan(h, start, scan, tgt)
        boundary = (hi + 1) << 32
        if any(n < boundary for n in hits) and any(n >= boundary for n in hits):
            lines.append(job_line(h, tgt, start, scan))
            break

    # 4/5. Exact boundary of the comparison: prefix == target hits,
    #      prefix == target + 1 does not.
    h = q.random_header(rng)
    start = next(rng)
    prefixes = [(h.with_nonce((start + i) & MASK64).pow_prefix(), (start + i) & MASK64)
                for i in range(scan)]
    pmin, nmin = min(prefixes)
    lines.append(job_line(h, pmin, start, scan))
    assert q.scan(h, start, scan, pmin) == [nmin]
    lines.append(job_line(h, pmin - 1, start, scan))
    assert q.scan(h, start, scan, pmin - 1) == []

    # 6. Wrap of the full 64-bit nonce (0xFFFF...FF -> 0).
    while True:
        h = q.random_header(rng)
        start = (MASK64 + 1 - scan // 2) & MASK64
        try:
            tgt = easy_target(h, start, scan, lo=3)
        except RuntimeError:
            continue
        hits = q.scan(h, start, scan, tgt)
        if any(n > (1 << 63) for n in hits) and any(n < (1 << 32) for n in hits):
            lines.append(job_line(h, tgt, start, scan))
            break

    # 7.. Random headers with random 64-bit header targets and easy share targets.
    for _ in range(4):
        h = q.random_header(rng)
        start = next(rng)
        lines.append(job_line(h, easy_target(h, start, scan), start, scan))
    return lines


def gen_jobs_long(rng) -> list[str]:
    lines = []
    g = q.genesis_header()
    # Genesis nonce found after 100k candidates.
    lines.append(job_line(g, g.target, g.nonce - 100_000, 120_000))
    # Long sweeps across a nonce_lo wrap with a handful of hits.
    for _ in range(3):
        h = q.random_header(rng)
        hi = next(rng) & q.MASK32
        start = (hi << 32) | (0x1_0000_0000 - 60_000)
        lines.append(job_line(h, easy_target(h, start, 150_000, lo=3), start, 150_000))
    return lines


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                  "..", "simulation", "vectors"))
    ap.add_argument("--scan", type=int, default=300, help="window of the small scan jobs")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)

    q.selftest(verbose=False)
    rng = q._xorshift(0x0123456789ABCDEF)   # fixed seed: vectors are reproducible

    files = {
        "sha256_compress.hex": gen_compress(rng),
        "headers.hex": gen_headers(rng),
        "pipeline.hex": gen_pipeline(rng),
        "jobs.hex": gen_jobs(rng, args.scan),
        "jobs_long.hex": gen_jobs_long(rng),
    }
    for name, lines in files.items():
        with open(os.path.join(args.out, name), "w") as f:
            f.write("\n".join(lines) + "\n")
        print("%-22s %3d vectors" % (name, len(lines)))

    # Vector counts for the testbenches ($readmemh needs exact array sizes).
    with open(os.path.join(args.out, "vectors.svh"), "w") as f:
        f.write("// Generated by scripts/gen_vectors.py - do not edit.\n")
        for name, lines in files.items():
            f.write("localparam int N_%s = %d;\n" % (name[:-4].upper(), len(lines)))
    print("vectors.svh written")


if __name__ == "__main__":
    main()
