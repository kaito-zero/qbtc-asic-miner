"""
Work sources: where block headers come from and where results go.

Two sources, both taken from the official code base:

  StratumSource  the JSON-lines protocol of Q-Jack-core/qbtc-stratum-pool
                 (src/stratum.rs: subscribe / authorize / notify / submit)
  NodeSource     solo mining against a node's REST API
                 (src/rpc.rs: /api/get_block_template, /api/submit_block)

A source hands out `Work` objects; the miner loop turns them into hardware
jobs and calls `submit()` with every nonce that survived the host re-check.
"""
from __future__ import annotations

import json
import os
import socket
import time
import urllib.request
from dataclasses import dataclass
from typing import Any, Dict, List, Optional

import qbtc_ref as q


@dataclass(frozen=True)
class Work:
    height: int
    timestamp: int
    previous_hash: bytes
    merkle_root: bytes
    commit_merkle_root: bytes
    hdr_target: int          # network target, part of the header
    cmp_target: int          # share target (pool) or the network target (solo)
    context: Any = None      # source-private data (e.g. the template's transactions)


# ----------------------------------------------------------------------------
# Stratum (qbtc-stratum-v1)
# ----------------------------------------------------------------------------
class StratumSource:
    def __init__(self, host: str, port: int, address: str, timeout: float = 10.0) -> None:
        self.address = address
        self._sock = socket.create_connection((host, port), timeout=timeout)
        self._sock.settimeout(0.05)
        self._buf = b""
        self._next_id = 1
        self._work: Optional[Work] = None
        self._fresh = False
        self.accepted = 0
        self.rejected = 0
        self._send("mining.subscribe", [])
        self._send("mining.authorize", [address])

    def _send(self, method: str, params: List[Any]) -> int:
        msg_id = self._next_id
        self._next_id += 1
        line = json.dumps({"id": msg_id, "method": method, "params": params}) + "\n"
        self._sock.sendall(line.encode())
        return msg_id

    def _pump(self) -> None:
        try:
            data = self._sock.recv(65536)
            if not data:
                raise ConnectionError("pool closed the connection")
            self._buf += data
        except socket.timeout:
            pass
        while b"\n" in self._buf:
            line, self._buf = self._buf.split(b"\n", 1)
            if not line.strip():
                continue
            msg = json.loads(line)
            if msg.get("method") == "mining.notify":
                # [height, prev_hex, merkle_hex, commit_hex, timestamp, mainnet_target, pool_target]
                h, prev, merkle, commit, ts, net_t, pool_t = msg["params"][:7]
                self._work = Work(int(h), int(ts), bytes.fromhex(prev), bytes.fromhex(merkle),
                                  bytes.fromhex(commit), int(net_t), int(pool_t))
                self._fresh = True
            elif "result" in msg or "error" in msg:
                if msg.get("result") is True:
                    self.accepted += 1
                elif msg.get("error") is not None:
                    self.rejected += 1

    def poll(self) -> Optional[Work]:
        """Return new work if the pool announced any since the last call."""
        self._pump()
        if self._fresh:
            self._fresh = False
            return self._work
        return None

    def submit(self, work: Work, nonce: int) -> None:
        # stratum.rs reads params[1] as the job id (= height) and params[2] as the nonce.
        self._send("mining.submit", [self.address, work.height, nonce])

    def close(self) -> None:
        self._sock.close()


# ----------------------------------------------------------------------------
# Solo mining against a node
# ----------------------------------------------------------------------------
def tx_from_json(tx: Dict[str, Any]) -> q.Transaction:
    """serde_json layout of src/transaction.rs (byte arrays are lists of ints)."""
    def rec(r):
        return None if r is None else (bytes(r["recovery_hash"]), int(r["recovery_delay"]))
    return q.Transaction(
        inputs=tuple(q.TxIn(bytes(i["previous_output_hash"]), int(i["vout"])) for i in tx["inputs"]),
        outputs=tuple(q.TxOut(int(o["value"]), bytes(o["public_key_hash"]), rec(o.get("recovery")))
                      for o in tx["outputs"]),
        witnesses=tuple(q.TxWitness(bytes(w["signature"]), bytes(w["public_key"]))
                        for w in tx["witnesses"]),
    )


def roots_from_template(transactions: List[Dict[str, Any]]):
    """merkle_root and commit_merkle_root exactly as Block::new() builds them."""
    seen = set()
    txs = []
    kept = []
    for raw in transactions:
        tx = tx_from_json(raw)
        if tx.txid() in seen:        # Block::new() drops repeated txids
            continue
        seen.add(tx.txid())
        txs.append(tx)
        kept.append(raw)
    return (q.merkle_root(t.txid() for t in txs),
            q.merkle_root(t.witness_hash() for t in txs), kept)


class NodeSource:
    def __init__(self, url: str, address: str, poll_seconds: float = 1.5,
                 token: Optional[str] = None) -> None:
        self.url = url.rstrip("/")
        self.address = address
        self.poll_seconds = poll_seconds
        self.token = token if token is not None else os.environ.get("QBTC_RPC_TOKEN")
        self._last_poll = 0.0
        self._tip = None
        self.accepted = 0
        self.rejected = 0
        self.last_message = ""

    def _post(self, path: str, body: Dict[str, Any]) -> Any:
        req = urllib.request.Request(self.url + path, data=json.dumps(body).encode(),
                                     headers={"Content-Type": "application/json"})
        if self.token:
            req.add_header("Authorization", self.token)
        with urllib.request.urlopen(req, timeout=5) as resp:
            return json.loads(resp.read())

    def poll(self) -> Optional[Work]:
        now = time.monotonic()
        if now - self._last_poll < self.poll_seconds:
            return None
        self._last_poll = now
        tpl = self._post("/api/get_block_template", {"miner_address": self.address})
        if tpl is None:
            return None
        tip = (tpl["current_height"], tpl["previous_hash"])
        if tip == self._tip:
            return None
        self._tip = tip
        merkle, commit, kept = roots_from_template(tpl["transactions"])
        target = int(tpl["target"])
        return Work(int(tpl["current_height"]), int(time.time()),
                    bytes.fromhex(tpl["previous_hash"]), merkle, commit, target, target,
                    context=kept)

    def submit(self, work: Work, nonce: int) -> None:
        block = {
            "header": {
                "timestamp": work.timestamp,
                "previous_hash": list(work.previous_hash),
                "merkle_root": list(work.merkle_root),
                "commit_merkle_root": list(work.commit_merkle_root),
                "nonce": nonce,
                "target": work.hdr_target,
            },
            "transactions": work.context,
        }
        res = self._post("/api/submit_block", {"block": block})
        self.last_message = str(res.get("message", ""))
        self._last_poll = 0.0        # the tip has probably moved: ask for a new template now
        if res.get("success"):
            self.accepted += 1
        else:
            self.rejected += 1

    def close(self) -> None:
        pass
