"""
Software stand-in for the miner hardware.

It speaks the same byte protocol as rtl/host_uart.sv and produces the same
FOUND frames the hardware would (same nonce order, per-core start offsets),
only much slower. Use it to develop and test the host side without a board:

    python host/qbtc_miner.py --sim --pool HOST:PORT --address qbtc1...
"""
from __future__ import annotations

from typing import List, Optional

from . import protocol as p

MASK64 = 0xFFFFFFFFFFFFFFFF


class SoftMiner:
    """Byte-level emulation of miner_top. write() = UART RX, read() = UART TX."""

    def __init__(self, engine: int = 1, cores: int = 1, hashes_per_read: int = 2000) -> None:
        self.engine = engine
        self.cores = cores
        self.hashes_per_read = hashes_per_read
        self._rx = bytearray()
        self._tx = bytearray()
        self._job: Optional[p.Job] = None
        self._job_id = 0
        self._nonces: List[int] = []
        self._hash_count = 0
        self._running = False

    # -- link interface -------------------------------------------------------
    def write(self, data: bytes) -> None:
        self._rx += data
        self._parse()

    def read(self, timeout: float = 0.0) -> bytes:
        self._work(self.hashes_per_read)
        out = bytes(self._tx)
        self._tx.clear()
        return out

    def close(self) -> None:
        pass

    # -- device behaviour ------------------------------------------------------
    def _send(self, ftype: int, payload: bytes) -> None:
        self._tx += p.encode_dev_frame(ftype, payload.ljust(9, b"\x00"))

    def _parse(self) -> None:
        while self._rx:
            if self._rx[0] != p.SOF_HOST:
                del self._rx[:1]
                continue
            if len(self._rx) < 2:
                return
            cmd = self._rx[1]
            if cmd == p.CMD_JOB:
                plen = p.JOB_PAYLOAD_LEN
            elif cmd in (p.CMD_STOP, p.CMD_STATUS, p.CMD_PING):
                plen = 0
            else:
                self._send(p.T_ACK, bytes([cmd, p.ACK_UNKNOWN_CMD]))
                del self._rx[:2]
                continue
            if len(self._rx) < 3 + plen:
                return
            body = bytes(self._rx[1:2 + plen])
            crc = self._rx[2 + plen]
            del self._rx[:3 + plen]
            if p.crc8(body) != crc:
                self._send(p.T_ACK, bytes([cmd, p.ACK_BAD_CRC]))
                continue
            if cmd == p.CMD_JOB:
                job = p.Job.from_payload(body[1:])
                self._job = job
                self._job_id = job.job_id
                # Same per-core slicing as miner_top: top byte + core index.
                self._nonces = [(((job.start_nonce >> 56) + i) & 0xFF) << 56
                                | (job.start_nonce & 0x00FFFFFFFFFFFFFF)
                                for i in range(self.cores)]
                self._hash_count = 0
                self._running = True
                self._send(p.T_ACK, bytes([cmd, p.ACK_OK]))
            elif cmd == p.CMD_STOP:
                self._running = False
                self._send(p.T_ACK, bytes([cmd, p.ACK_OK]))
            elif cmd == p.CMD_STATUS:
                flags = 1 if self._running else 0
                self._send(p.T_STATUS, bytes([self._job_id, flags])
                           + (self._hash_count & ((1 << 56) - 1)).to_bytes(7, "big"))
            else:
                self._send(p.T_INFO, bytes([1, self.engine, self.cores]))

    def _work(self, budget: int) -> None:
        if not self._running or self._job is None:
            return
        job = self._job
        per_core = max(1, budget // self.cores)
        for _ in range(per_core):
            for c in range(self.cores):
                n = self._nonces[c]
                if job.header(n).pow_prefix() <= job.cmp_target:
                    self._send(p.T_FOUND, bytes([self._job_id]) + n.to_bytes(8, "big"))
                self._nonces[c] = (n + 1) & MASK64
            self._hash_count += self.cores
