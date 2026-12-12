#!/usr/bin/env python3
"""
Tests for the native CPU miner (native/softminer) against the Python model.

  * self-test of the compression function
  * --scan finds the mainnet genesis nonce and reproduces the genesis hash
  * --scan over random headers returns exactly the model's hits and hashes
  * device mode, through the same byte protocol as the hardware:
      - finds the genesis nonce
      - mines against the mock pool (mock of qbtc-stratum-pool/src/stratum.rs)
      - --check-target: easier local results are re-checked but never submitted

Build first:  cargo build --release --manifest-path native/softminer/Cargo.toml
Run:          python host/test_native.py [path/to/qbtc-softminer]
"""
import os
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from qbtc_host import protocol as p                 # noqa: E402
from qbtc_host import work as w                     # noqa: E402
from qbtc_host.device import MinerDevice, ProcessLink  # noqa: E402
from qbtc_host.miner import Miner                   # noqa: E402
import qbtc_ref as q                                 # noqa: E402
from test_host import MockPool, genesis_job         # noqa: E402

BIN = sys.argv[1] if len(sys.argv) > 1 else os.path.join(
    HERE, "..", "native", "softminer", "target", "release",
    "qbtc-softminer" + (".exe" if os.name == "nt" else ""))


def run(*args: str) -> str:
    return subprocess.run([BIN, *args], check=True, capture_output=True, text=True).stdout


def scan(header: q.Header, start: int, count: int, target: int):
    out = run("--scan", header.serialize().hex(), "%x" % start, "%x" % count, "%x" % target)
    hits = []
    for line in out.split():
        if len(line) == 16:
            hits.append([int(line, 16)])
        else:
            hits[-1].append(line)
    return [(n, h) for n, h in hits]


def test_selftest() -> None:
    out = run("--selftest")
    assert "FAIL" not in out, out
    print("ok   self-test (sha256 compression)")


def test_scan_genesis() -> None:
    g = q.genesis_header()
    hits = scan(g, 6759977 - 3000, 6000, g.target)
    assert hits == [(6759977, q.GENESIS_HASH_HEX)], hits
    print("ok   --scan finds the genesis nonce 6759977, hash %s..." % q.GENESIS_HASH_HEX[:24])


def test_scan_vs_model() -> None:
    rng = q._xorshift(0x5EED_CAFE)
    total = 0
    for _ in range(8):
        h = q.random_header(rng)
        start = next(rng) & 0xFFFF_FFFF_FFFF_FFFF
        start = start if start < (1 << 64) - 30000 else start - 30000
        target = 0x003F_FFFF_FFFF_FFFF            # ~1 hit per 1024 nonces
        native = scan(h, start, 20000, target)
        model = [(n, h.with_nonce(n).pow_hash().hex()) for n in q.scan(h, start, 20000, target)]
        assert native == model, (len(native), len(model))
        total += len(model)
    # A nonce window that wraps around 2^64 (top byte 0xFF -> 0x00).
    h = q.random_header(rng)
    native = scan(h, (1 << 64) - 5000, 10000, 0x00FF_FFFF_FFFF_FFFF)
    model = [(n, h.with_nonce(n).pow_hash().hex())
             for n in q.scan(h, (1 << 64) - 5000, 10000, 0x00FF_FFFF_FFFF_FFFF)]
    assert native == model
    print("ok   --scan == model on 8 random headers x 20000 nonces + a 2^64 wrap (%d hits)"
          % (total + len(model)))


def test_device_genesis() -> None:
    link = ProcessLink([BIN, "--threads", "2"])
    try:
        dev = MinerDevice(link)
        info = dev.ping()
        assert (info.version, info.engine, info.cores) == (1, 2, 2), info
        dev.load_job(genesis_job(7, 6759977 - 200000))
        found = []
        deadline = time.monotonic() + 30
        while not found and time.monotonic() < deadline:
            found = dev.poll(0.1)
        st = dev.status()
        dev.stop()
    finally:
        link.close()
    assert [(f.job_id, f.nonce) for f in found] == [(7, 6759977)], found
    assert st.job_id == 7 and st.hash_count >= 200000, st
    print("ok   device mode finds the genesis nonce over the byte protocol (%d hashes counted)"
          % st.hash_count)


def _pool_run(pool, check_target=None, max_shares=20, seconds=30):
    threading.Thread(target=pool.serve_forever, daemon=True).start()
    link = ProcessLink([BIN, "--threads", "2"])
    try:
        source = w.StratumSource("127.0.0.1", pool.server_address[1], "qbtc1testaddress")
        miner = Miner(MinerDevice(link), source, log=lambda s: None, status_interval=1.0,
                      check_target=check_target)
        miner.run(seconds=seconds, max_shares=max_shares)
        deadline = time.monotonic() + 3
        while source.accepted < miner.shares + 2 and time.monotonic() < deadline:
            source._pump()
        source.close()
    finally:
        link.close()
        pool.shutdown()
        pool.server_close()
    return miner, source


def test_device_pool() -> None:
    rng = q._xorshift(0xBEEF)
    base = q.random_header(rng)
    header = q.Header(base.timestamp, base.previous_hash, base.merkle_root,
                      base.commit_merkle_root, 0, 0x0000_0000_0FFF_FFFF)
    # Share target = network target x 2^22 ~ 2^50: one share per ~16k hashes.
    pool = MockPool(header, height=4242, multiplier=1 << 22)
    miner, source = _pool_run(pool, max_shares=40)
    assert miner.shares >= 40 and miner.hw_errors == 0, (miner.shares, miner.hw_errors)
    assert len(pool.shares) + len(pool.blocks) == miner.shares and pool.low == 0
    assert source.rejected == 0
    print("ok   device mode vs mock pool: %d shares submitted, %d accepted, 0 rejected"
          % (miner.shares, len(pool.shares) + len(pool.blocks)))


def test_check_target() -> None:
    rng = q._xorshift(0xF00D)
    base = q.random_header(rng)
    header = q.Header(base.timestamp, base.previous_hash, base.merkle_root,
                      base.commit_merkle_root, 0, 0x0000_0000_0FFF_FFFF)
    # Pool share target ~2^-22 per hash, easy local target ~2^-14 per hash: about
    # 1 in 256 of the locally reported results is also a real share.
    pool = MockPool(header, height=777, multiplier=1 << 14)
    miner, source = _pool_run(pool, check_target=0x0003_FFFF_FFFF_FFFF, max_shares=None,
                              seconds=4)
    assert miner.checked > 100 and miner.shares >= 1 and miner.hw_errors == 0, \
        (miner.checked, miner.shares, miner.hw_errors)
    assert pool.low == 0 and len(pool.shares) + len(pool.blocks) == miner.shares
    print("ok   --check-target: %d local results re-checked on the host, %d real share(s) "
          "submitted, 0 low-difficulty submits" % (miner.checked, miner.shares))


if __name__ == "__main__":
    if not os.path.isfile(BIN):
        print("SKIP native miner not built (%s)" % BIN)
        sys.exit(0)
    test_selftest()
    test_scan_genesis()
    test_scan_vs_model()
    test_device_genesis()
    test_device_pool()
    test_check_target()
    print("native miner tests OK")
