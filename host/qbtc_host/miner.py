"""The mining loop: work source <-> hardware."""
from __future__ import annotations

import secrets
import time
from typing import Callable, Optional

from . import protocol as p
from .device import MinerDevice
from .work import Work


class Miner:
    def __init__(self, device: MinerDevice, source, log: Callable[[str], None] = print,
                 status_interval: float = 5.0, check_target: Optional[int] = None) -> None:
        self.device = device
        self.source = source
        self.log = log
        self.status_interval = status_interval
        self.work: Optional[Work] = None
        self.job: Optional[p.Job] = None
        self.job_id = 0
        self.shares = 0
        self.blocks = 0
        self.stale = 0
        self.hw_errors = 0          # nonces the hardware reported that fail the host re-hash
        # Optional easier threshold for checking slow hardware on real jobs: the
        # device reports everything below max(share target, check_target), the host
        # re-hashes all of it, submits only real shares and counts the rest here.
        self.check_target = check_target
        self.checked = 0
        self.hashrate = 0.0

    def _start(self, work: Work) -> None:
        self.job_id = (self.job_id + 1) & 0xFF
        self.work = work
        report = work.cmp_target if self.check_target is None else max(work.cmp_target,
                                                                        self.check_target)
        self.job = p.Job(self.job_id, work.timestamp, work.previous_hash, work.merkle_root,
                         work.commit_merkle_root, work.hdr_target, report,
                         secrets.randbits(64))
        self.device.load_job(self.job)
        self.log("job %3d  height %d  network target 0x%016x  share target 0x%016x"
                 % (self.job_id, work.height, work.hdr_target, work.cmp_target))

    def step(self) -> None:
        work = self.source.poll()
        if work is not None:
            self._start(work)
        for found in self.device.poll():
            if self.job is None or found.job_id != self.job.job_id:
                self.stale += 1
                continue
            reported, is_block, digest = self.job.check(found.nonce)
            if not reported:
                self.hw_errors += 1
                self.log("HARDWARE ERROR: nonce %016x does not meet the reported target" % found.nonce)
                continue
            if int.from_bytes(digest[:8], "big") > self.work.cmp_target:
                self.checked += 1       # correct result, but below the pool's share target
                continue
            self.shares += 1
            self.blocks += int(is_block)
            self.source.submit(self.work, found.nonce)
            self.log("%s nonce %016x  hash %s" % ("BLOCK" if is_block else "share",
                                                 found.nonce, digest.hex()))

    def run(self, seconds: Optional[float] = None, max_shares: Optional[int] = None) -> None:
        t_end = None if seconds is None else time.monotonic() + seconds
        t_stat = time.monotonic()
        last = None
        try:
            while (t_end is None or time.monotonic() < t_end) and \
                    (max_shares is None or self.shares < max_shares):
                self.step()
                now = time.monotonic()
                if self.job is not None and now - t_stat >= self.status_interval:
                    st = self.device.status()
                    if last is not None and st.job_id == last[0] and st.hash_count >= last[1]:
                        self.hashrate = (st.hash_count - last[1]) / (now - last[2])
                        self.log("%.3f MH/s  shares %d  blocks %d  stale %d  hw errors %d%s%s"
                                 % (self.hashrate / 1e6, self.shares, self.blocks, self.stale,
                                    self.hw_errors,
                                    "" if self.check_target is None else "  checked %d" % self.checked,
                                    "  RESULT FIFO OVERFLOW" if st.overflow else ""))
                    last = (st.job_id, st.hash_count, now)
                    t_stat = now
        finally:
            try:
                self.device.stop()
            except Exception:       # the link may already be gone
                pass
