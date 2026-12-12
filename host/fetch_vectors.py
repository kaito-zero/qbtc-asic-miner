#!/usr/bin/env python3
"""
Pull real blocks from your own QBTC node and turn them into test vectors.

    python host/fetch_vectors.py --node http://127.0.0.1:12001 --from 30000 --count 50

For every block the header is rebuilt from the fields /api/get_block returns
and hashed with the reference model. Two independent checks are made:

  1. proof of work: hash prefix <= the block's own target
  2. chain link:    hash == previous_hash of the next block

If both hold for real chain data, the header layout in model/qbtc_ref.py (and
therefore the expected values in every RTL test) matches the live network.

The blocks are appended to simulation/vectors/chain_headers.hex in the same
format as headers.hex (header(960) digest(256)), and the current difficulty
is printed as an estimated network hash rate.

This script was written against the response format in src/rpc.rs
(get_block_by_height) and exercised against a mock server with that format.
It has not been run against a live node: the development environment had no
access to one. Treat the first real run as a test of the script itself.
"""
import argparse
import json
import os
import sys
import urllib.request

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "model"))
import qbtc_ref as q  # noqa: E402


def get_block(url: str, height: int, token):
    req = urllib.request.Request(url.rstrip("/") + "/api/get_block",
                                 data=json.dumps({"height": height}).encode(),
                                 headers={"Content-Type": "application/json"})
    if token:
        req.add_header("Authorization", token)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read())


def to_header(b) -> q.Header:
    return q.Header(int(b["timestamp"]), bytes.fromhex(b["previous_hash"]),
                    bytes.fromhex(b["merkle_root"]), bytes.fromhex(b["commit_merkle_root"]),
                    int(b["nonce"]), int(b["target"]))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--node", default="http://127.0.0.1:12001")
    ap.add_argument("--from", dest="start", type=int, required=True, help="first block height")
    ap.add_argument("--count", type=int, default=20)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                                  "..", "simulation", "vectors", "chain_headers.hex"))
    args = ap.parse_args()
    token = os.environ.get("QBTC_RPC_TOKEN")

    blocks = []
    for h in range(args.start, args.start + args.count + 1):
        b = get_block(args.node, h, token)
        if b is None:
            break
        blocks.append(b)
    if len(blocks) < 2:
        print("need at least two consecutive blocks; is the node synced to that height?")
        return 1

    lines = []
    bad = 0
    for cur, nxt in zip(blocks, blocks[1:]):
        hdr = to_header(cur)
        digest = hdr.pow_hash()
        pow_ok = hdr.meets_target()
        link_ok = digest.hex() == nxt["previous_hash"]
        if not (pow_ok and link_ok):
            bad += 1
            print("MISMATCH at height %d: pow_ok=%s link_ok=%s" % (cur["height"], pow_ok, link_ok))
        lines.append(hdr.serialize().hex() + digest.hex())

    with open(args.out, "w") as f:
        f.write("\n".join(lines) + "\n")

    last = to_header(blocks[-2])
    span = blocks[-1]["timestamp"] - blocks[0]["timestamp"]
    avg = span / (len(blocks) - 1)
    hashes_per_block = (1 << 64) / (last.target + 1)
    print("%d headers checked, %d mismatches -> %s" % (len(lines), bad, args.out))
    print("latest target 0x%016x  => %.3e hashes per block" % (last.target, hashes_per_block))
    print("network hash rate ~ %.1f GH/s at the 600 s schedule, ~ %.1f GH/s at the observed %.0f s spacing"
          % (hashes_per_block / 600 / 1e9, hashes_per_block / max(avg, 1) / 1e9, avg))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
