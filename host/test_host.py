#!/usr/bin/env python3
"""
Tests for the host software. No hardware, pool or node needed:

  * protocol framing and CRC
  * the software miner finds the real mainnet genesis nonce through the
    same byte protocol the hardware speaks
  * a mock pool that follows qbtc-stratum-pool/src/stratum.rs accepts the
    shares the mining loop submits
  * a mock node that applies the checks of /api/submit_block (tip, target,
    proof of work, merkle root, witness commitment) accepts a solo block

Run:  python host/test_host.py
"""
import json
import os
import socketserver
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from qbtc_host import protocol as p          # noqa: E402
from qbtc_host.device import MinerDevice     # noqa: E402
from qbtc_host.miner import Miner            # noqa: E402
from qbtc_host.softminer import SoftMiner    # noqa: E402
from qbtc_host import work as w              # noqa: E402
import qbtc_ref as q                          # noqa: E402


def genesis_job(job_id: int, start: int, cmp_target=None) -> p.Job:
    g = q.genesis_header()
    return p.Job(job_id, g.timestamp, g.previous_hash, g.merkle_root, g.commit_merkle_root,
                 g.target, g.target if cmp_target is None else cmp_target, start)


def test_protocol() -> None:
    # CRC-8/SMBUS check value.
    assert p.crc8(b"123456789") == 0xF4
    job = genesis_job(0x5A, 1234)
    frame = p.encode_job(job)
    assert len(frame) == 1 + 1 + 129 + 1 and frame[0] == 0x51 and frame[1] == 0x01
    assert p.Job.from_payload(frame[2:-1]) == job
    # The job payload is the header in wire order with the nonce cut out.
    hdr = job.header(0).serialize()
    assert frame[3:3 + 104] == hdr[0:104] and frame[107:115] == hdr[112:120]

    # Parser: garbage, a frame split across reads, a corrupted frame, two valid frames.
    parser = p.FrameParser()
    f1 = p.encode_dev_frame(p.T_FOUND, bytes([7]) + (0x1122334455667788).to_bytes(8, "big"))
    f2 = p.encode_dev_frame(p.T_STATUS, bytes([7, 3]) + (123456).to_bytes(7, "big"))
    bad = bytearray(f1)
    bad[5] ^= 0xFF
    stream = b"\x00\xff\x71" + f1[:5]
    assert parser.feed(stream) == []
    msgs = parser.feed(f1[5:] + bytes(bad) + f2)
    assert msgs == [p.Found(7, 0x1122334455667788), p.Status(7, True, True, 123456)], msgs
    assert parser.bad_frames >= 1
    print("ok   protocol framing / CRC / resynchronisation")


def test_softminer_genesis() -> None:
    dev = MinerDevice(SoftMiner(hashes_per_read=500))
    info = dev.ping()
    assert (info.version, info.engine, info.cores) == (1, 1, 1)
    g = q.genesis_header()
    job = genesis_job(1, g.nonce - 1500)
    dev.load_job(job)
    found = []
    for _ in range(50):
        found += dev.poll(0)
        if found:
            break
    assert found and found[0] == p.Found(1, g.nonce), found
    is_share, is_block, digest = job.check(found[0].nonce)
    assert is_share and is_block and digest.hex() == q.GENESIS_HASH_HEX
    st = dev.status()
    assert st.running and st.hash_count >= 1500
    dev.stop()
    assert not dev.status().running
    # A corrupted job frame is rejected and nothing starts.
    sm = SoftMiner()
    frame = bytearray(p.encode_job(job))
    frame[40] ^= 1
    sm.write(bytes(frame))
    assert p.FrameParser().feed(sm.read()) == [p.Ack(p.CMD_JOB, p.ACK_BAD_CRC)]
    print("ok   software miner finds the mainnet genesis nonce (%d) over the byte protocol" % g.nonce)


def test_multicore_offsets() -> None:
    # Core 1 must own the window when the start nonce's top byte is 0xFF.
    g = q.genesis_header()
    dev = MinerDevice(SoftMiner(cores=2, hashes_per_read=1000))
    job = genesis_job(9, (0xFF << 56) | (g.nonce - 300))
    dev.load_job(job)
    found = []
    for _ in range(20):
        found += dev.poll(0)
        if found:
            break
    assert found and found[0].nonce == g.nonce
    print("ok   per-core nonce offsets")


# ----------------------------------------------------------------------------
# Mock pool: same message handling as qbtc-stratum-pool/src/stratum.rs
# ----------------------------------------------------------------------------
class MockPool(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(self, header: q.Header, height: int, multiplier: int):
        super().__init__(("127.0.0.1", 0), MockPoolHandler)
        self.header = header
        self.height = height
        self.pool_target = min(header.target * multiplier, (1 << 64) - 1)
        self.shares = []
        self.blocks = []
        self.low = 0


class MockPoolHandler(socketserver.StreamRequestHandler):
    def handle(self):
        srv = self.server
        authorized = False
        for raw in self.rfile:
            req = json.loads(raw)
            method, params, rid = req["method"], req["params"], req.get("id")
            if method == "mining.subscribe":
                self._reply(rid, ["qbtc-stratum-v1", "session"])
            elif method == "mining.authorize":
                authorized = True
                self._reply(rid, True)
                h = srv.header
                notify = {"id": None, "method": "mining.notify", "params": [
                    srv.height, h.previous_hash.hex(), h.merkle_root.hex(),
                    h.commit_merkle_root.hex(), h.timestamp, h.target, srv.pool_target]}
                self.wfile.write((json.dumps(notify) + "\n").encode())
            elif method == "mining.submit":
                if not authorized or len(params) < 3 or params[1] != srv.height:
                    continue                       # the real gateway silently ignores these
                prefix = srv.header.with_nonce(int(params[2])).pow_prefix()
                if prefix <= srv.header.target:
                    srv.blocks.append(int(params[2]))
                    self._reply(rid, True)
                elif prefix <= srv.pool_target:
                    srv.shares.append(int(params[2]))
                    self._reply(rid, True)
                else:
                    srv.low += 1
                    self._reply(rid, None, "Low difficulty share")

    def _reply(self, rid, result, error=None):
        self.wfile.write((json.dumps({"id": rid, "result": result, "error": error}) + "\n").encode())


def test_stratum_loop() -> None:
    # A header with an easy share target so that shares show up within milliseconds.
    rng = q._xorshift(0xC0FFEE)
    base = q.random_header(rng)
    header = q.Header(base.timestamp, base.previous_hash, base.merkle_root,
                      base.commit_merkle_root, 0, 0x0000_0000_0FFF_FFFF)
    pool = MockPool(header, height=31337, multiplier=1 << 30)   # share target ~2^58
    threading.Thread(target=pool.serve_forever, daemon=True).start()
    try:
        source = w.StratumSource("127.0.0.1", pool.server_address[1], "qbtc1testaddress")
        miner = Miner(MinerDevice(SoftMiner(hashes_per_read=400)), source, log=lambda s: None)
        miner.run(seconds=20, max_shares=5)
        deadline = time.monotonic() + 3
        while source.accepted < miner.shares + 2 and time.monotonic() < deadline:
            source._pump()            # collect the pool's answers (2 extra: subscribe, authorize)
        source.close()
    finally:
        pool.shutdown()
        pool.server_close()
    assert miner.shares >= 5 and miner.hw_errors == 0, (miner.shares, miner.hw_errors)
    assert len(pool.shares) + len(pool.blocks) == miner.shares and pool.low == 0
    assert source.rejected == 0
    print("ok   stratum loop: %d shares submitted, %d accepted by the mock pool, 0 rejected"
          % (miner.shares, len(pool.shares) + len(pool.blocks)))


# ----------------------------------------------------------------------------
# Mock node: the checks of api_submit_block in src/rpc.rs
# ----------------------------------------------------------------------------
def tx_to_json(tx: q.Transaction):
    return {
        "inputs": [{"previous_output_hash": list(i.previous_output_hash), "vout": i.vout}
                   for i in tx.inputs],
        "outputs": [{"value": o.value, "public_key_hash": list(o.public_key_hash),
                     "recovery": None if o.recovery is None else
                     {"recovery_hash": list(o.recovery[0]), "recovery_delay": o.recovery[1]}}
                    for o in tx.outputs],
        "witnesses": [{"signature": list(x.signature), "public_key": list(x.public_key)}
                      for x in tx.witnesses],
    }


class MockNode(HTTPServer):
    def __init__(self, tip_hash: bytes, height: int, target: int, txs):
        super().__init__(("127.0.0.1", 0), MockNodeHandler)
        self.tip_hash, self.height, self.target, self.txs = tip_hash, height, target, txs
        self.accepted = []
        self.reasons = []


class MockNodeHandler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        srv = self.server
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/api/get_block_template":
            out = {"previous_hash": srv.tip_hash.hex(), "current_height": srv.height,
                   "target": srv.target, "transactions": [tx_to_json(t) for t in srv.txs]}
        elif self.path == "/api/submit_block":
            blk = body["block"]
            hd = blk["header"]
            header = q.Header(hd["timestamp"], bytes(hd["previous_hash"]), bytes(hd["merkle_root"]),
                              bytes(hd["commit_merkle_root"]), hd["nonce"], hd["target"])
            txs = [w.tx_from_json(t) for t in blk["transactions"]]
            reason = None
            if header.previous_hash != srv.tip_hash:
                reason = "Rejected: Orphan block or invalid tip"
            elif header.target != srv.target:
                reason = "Consensus Violation: declared target does not match the required target."
            elif not header.meets_target(srv.target):
                reason = "Consensus Violation: insufficient proof-of-work."
            elif q.merkle_root(t.txid() for t in txs) != header.merkle_root:
                reason = "Rejected: merkle root mismatch"
            elif q.merkle_root(t.witness_hash() for t in txs) != header.commit_merkle_root:
                reason = "Rejected: witness commitment mismatch"
            if reason is None:
                srv.accepted.append(header)
                srv.tip_hash = header.pow_hash()      # the chain moves on
                srv.height += 1
                out = {"success": True, "message": "Block accepted and broadcasted",
                       "tx_hash": header.pow_hash().hex()}
            else:
                srv.reasons.append(reason)
                out = {"success": False, "message": reason, "tx_hash": None}
        else:
            out = None
        data = json.dumps(out).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


def test_solo_loop() -> None:
    # JSON <-> transaction round trip on the real genesis transaction.
    motto = b"17/May/2026: The quantum age dawns. The 21,000,000 truth shines eternal."
    founder = b"qbtc1tpv0e2s92eurft7z5v3l592l2m8a8cy0hdg967mcr3pk3pwh026qpkn68x"
    gtx = q.Transaction((q.TxIn(b"\x00" * 32, 0xFFFFFFFF),), (q.TxOut(50_0000_0000, b"\x00" * 32),),
                        (q.TxWitness(motto, founder),))
    merkle, commit, _ = w.roots_from_template([tx_to_json(gtx)])
    g = q.genesis_header()
    assert merkle == g.merkle_root and commit == g.commit_merkle_root

    # A template shaped like api_get_block_template's: coinbase first, then a spend.
    coinbase = q.Transaction((q.TxIn(b"\x00" * 32, 4242),), (q.TxOut(50_0000_0000, b"\x11" * 32),),
                             (q.TxWitness(b"", b""),))
    spend = q.Transaction((q.TxIn(b"\x22" * 32, 1),),
                          (q.TxOut(123, b"\x33" * 32, (b"\x44" * 32, 4320)), q.TxOut(5, b"\x55" * 32)),
                          (q.TxWitness(b"\x66" * 3309, b"\x77" * 1952),))
    node = MockNode(tip_hash=b"\xab" * 32, height=4242, target=(1 << 50) - 1, txs=[coinbase, spend])
    threading.Thread(target=node.serve_forever, daemon=True).start()
    try:
        source = w.NodeSource("http://127.0.0.1:%d" % node.server_address[1], "qbtc1test",
                              poll_seconds=0.05, token="")
        miner = Miner(MinerDevice(SoftMiner(hashes_per_read=2000)), source, log=lambda s: None)
        miner.run(seconds=120, max_shares=2)
    finally:
        node.shutdown()
        node.server_close()
    # Every nonce the loop submitted was a real block for its template. A second
    # nonce for a template whose tip has already moved is rejected as an orphan,
    # exactly like the real node does.
    assert miner.blocks >= 2 and miner.hw_errors == 0, (miner.blocks, node.reasons)
    assert len(node.accepted) >= 1 and source.accepted == len(node.accepted)
    assert all("Orphan" in r for r in node.reasons), node.reasons
    assert node.accepted[0].previous_hash == b"\xab" * 32
    if len(node.accepted) > 1:      # the second block must build on the first
        assert node.accepted[1].previous_hash == node.accepted[0].pow_hash()
    print("ok   solo loop: mock node accepted %d block(s), first hash %s..."
          % (len(node.accepted), node.accepted[0].pow_hash().hex()[:24]))


if __name__ == "__main__":
    test_protocol()
    test_softminer_genesis()
    test_multicore_offsets()
    test_stratum_loop()
    test_solo_loop()
    print("host tests OK")
