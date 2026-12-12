#!/usr/bin/env python3
"""
Cross-check the reference model against the node's own CUDA kernel math.

Usage: check_cuda_ref.py <path/to/cuda_cpu_harness> [number of random jobs]

The harness (model/cuda_ref/cuda_cpu_harness.cpp) is the upstream
build_params()/pow_hash<>() code compiled for the CPU. For every job this
script compares
  * the 64-bit hash prefix from pow_hash<false>            vs hashlib
  * the hit decision of pow_hash<true> + kernel comparison vs prefix <= target
"""
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "model"))
import qbtc_ref as q  # noqa: E402


def main() -> int:
    harness = sys.argv[1]
    count = int(sys.argv[2]) if len(sys.argv) > 2 else 5000
    g = q.genesis_header()
    rng = q._xorshift(0x9E3779B97F4A7C15)
    jobs = [(g, g.target)]
    for i in range(count):
        h = q.random_header(rng)
        # Mix of compare targets so that both the hit and the early-reject path run.
        tgt = [h.target, 1 << 62, 1 << 60, 0xFFFFFFFF, (1 << 63) + 12345][i % 5]
        jobs.append((h, tgt))
    stdin = "".join("%s %d\n" % (h.serialize().hex(), t) for h, t in jobs)
    out = subprocess.run([harness], input=stdin, capture_output=True, text=True, check=True)
    lines = out.stdout.split("\n")
    bad = hits = 0
    for (h, t), line in zip(jobs, lines):
        prefix, hit = line.split()
        expect_hit = int(h.pow_prefix() <= t)
        hits += expect_hit
        if int(prefix, 16) != h.pow_prefix() or int(hit) != expect_hit:
            bad += 1
    print("upstream CUDA kernel math vs reference model: %d jobs, %d hits, %d mismatches"
          % (len(jobs), hits, bad))
    print("genesis through the CUDA kernel math: prefix=%s hit=%s" % tuple(lines[0].split()))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
