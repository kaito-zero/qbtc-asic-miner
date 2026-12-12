#!/usr/bin/env python3
"""
QBTC proof-of-work reference model.

This file is the software "golden model" that every RTL block in this project
is checked against. It mirrors the consensus code of the official node
(https://github.com/Q-Jack-core/quantum-btc, analysed at commit cf2c93a):

  * src/block.rs        Block::calculate_hash()      header layout + SHA-256
  * src/consensus/mod.rs ConsensusEngine::verify_proof_of_work()
  * src/miner.rs        CpuPowHasher                 midstate split
  * cuda/qbtc_sha256_miner.cu  build_params/pow_hash round-level split
  * src/transaction.rs  calculate_id / calculate_witness_hash (bincode 1.3)
  * src/crypto/merkle.rs build_merkle_root

SHA-256 is implemented here from FIPS 180-4 (so that intermediate states can
be exported for the hardware) and is cross-checked against hashlib in the
self-test at the bottom of the file.
"""
from __future__ import annotations

import hashlib
import struct
from dataclasses import dataclass, replace
from typing import Iterable, List, Sequence, Tuple

MASK32 = 0xFFFFFFFF

# ----------------------------------------------------------------------------
# SHA-256 primitives (FIPS 180-4)
# ----------------------------------------------------------------------------
K: Tuple[int, ...] = (
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
)

IV: Tuple[int, ...] = (
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
)


def rotr(x: int, n: int) -> int:
    return ((x >> n) | (x << (32 - n))) & MASK32


def ch(e: int, f: int, g: int) -> int:
    return (e & f) ^ (~e & MASK32 & g)


def maj(a: int, b: int, c: int) -> int:
    return (a & b) ^ (a & c) ^ (b & c)


def bsig0(a: int) -> int:
    return rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)


def bsig1(e: int) -> int:
    return rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)


def ssig0(x: int) -> int:
    return rotr(x, 7) ^ rotr(x, 18) ^ (x >> 3)


def ssig1(x: int) -> int:
    return rotr(x, 17) ^ rotr(x, 19) ^ (x >> 10)


def expand(w16: Sequence[int]) -> List[int]:
    """Message schedule: 16 input words -> 64 round words."""
    w = list(w16)
    assert len(w) == 16
    for t in range(16, 64):
        w.append((ssig1(w[t - 2]) + w[t - 7] + ssig0(w[t - 15]) + w[t - 16]) & MASK32)
    return w


def sha_round(state: Sequence[int], kw: int) -> Tuple[int, ...]:
    """One SHA-256 round. kw = (K[t] + W[t]) mod 2^32."""
    a, b, c, d, e, f, g, h = state
    t1 = (h + bsig1(e) + ch(e, f, g) + kw) & MASK32
    t2 = (bsig0(a) + maj(a, b, c)) & MASK32
    return ((t1 + t2) & MASK32, a, b, c, (d + t1) & MASK32, e, f, g)


def rounds(state: Sequence[int], w: Sequence[int], first: int, last: int) -> Tuple[int, ...]:
    """Run rounds first..last inclusive, WITHOUT the feed-forward addition."""
    s = tuple(state)
    for t in range(first, last + 1):
        s = sha_round(s, (K[t] + w[t]) & MASK32)
    return s


def compress(cv: Sequence[int], w16: Sequence[int]) -> Tuple[int, ...]:
    """Full compression function: 64 rounds + feed-forward."""
    s = rounds(cv, expand(w16), 0, 63)
    return tuple((x + y) & MASK32 for x, y in zip(cv, s))


def words_be(data: bytes) -> List[int]:
    assert len(data) % 4 == 0
    return list(struct.unpack(">%dI" % (len(data) // 4), data))


def state_bytes(state: Sequence[int]) -> bytes:
    return struct.pack(">8I", *state)


def sha256_own(data: bytes) -> bytes:
    """Plain SHA-256 built from compress(); used to self-check the primitives."""
    bitlen = len(data) * 8
    msg = data + b"\x80"
    msg += b"\x00" * ((56 - len(msg) % 64) % 64)
    msg += struct.pack(">Q", bitlen)
    s = IV
    for off in range(0, len(msg), 64):
        s = compress(s, words_be(msg[off:off + 64]))
    return state_bytes(s)


# ----------------------------------------------------------------------------
# QBTC block header (src/block.rs, Block::calculate_hash)
# ----------------------------------------------------------------------------
HEADER_LEN = 120

# Block 3 of the padded 120-byte message is constant:
# 56 zero bytes followed by the 64-bit big-endian bit length (960 = 0x3C0).
BLOCK3_W16: Tuple[int, ...] = tuple([0] * 15 + [HEADER_LEN * 8])
BLOCK3_W: Tuple[int, ...] = tuple(expand(BLOCK3_W16))
BLOCK3_KW: Tuple[int, ...] = tuple((K[t] + BLOCK3_W[t]) & MASK32 for t in range(64))

# Index sets for the block-2 message schedule when only W11 (nonce low word)
# changes per hash. Same definition as wvar_mask() in the CUDA kernel.
def _dyn_mask() -> int:
    m = 1 << 11
    for i in range(16, 64):
        if ((m >> (i - 2)) | (m >> (i - 7)) | (m >> (i - 15)) | (m >> (i - 16))) & 1:
            m |= 1 << i
    return m


BLK2_DYN_MASK: int = _dyn_mask()          # bit i set <=> W[i] depends on nonce_lo
assert BLK2_DYN_MASK == 0xFFFFFFFFFF540800  # WVAR_MASK in qbtc_sha256_miner.cu
BLK2_STATIC_EXPANDED: Tuple[int, ...] = tuple(
    i for i in range(16, 64) if not (BLK2_DYN_MASK >> i) & 1)   # (16, 17, 19, 21, 23)


@dataclass(frozen=True)
class Header:
    timestamp: int            # u64, big-endian on the wire
    previous_hash: bytes      # 32 raw bytes
    merkle_root: bytes        # 32 raw bytes
    commit_merkle_root: bytes  # 32 raw bytes
    nonce: int                # u64, big-endian on the wire
    target: int               # u64, big-endian on the wire

    def __post_init__(self) -> None:
        assert 0 <= self.timestamp < 1 << 64
        assert 0 <= self.nonce < 1 << 64
        assert 0 <= self.target < 1 << 64
        assert len(self.previous_hash) == 32
        assert len(self.merkle_root) == 32
        assert len(self.commit_merkle_root) == 32

    def serialize(self) -> bytes:
        """timestamp(8) | prev(32) | merkle(32) | commit(32) | nonce(8) | target(8)"""
        out = (struct.pack(">Q", self.timestamp) + self.previous_hash + self.merkle_root
               + self.commit_merkle_root + struct.pack(">Q", self.nonce)
               + struct.pack(">Q", self.target))
        assert len(out) == HEADER_LEN
        return out

    @staticmethod
    def parse(raw: bytes) -> "Header":
        assert len(raw) == HEADER_LEN
        return Header(
            timestamp=struct.unpack(">Q", raw[0:8])[0],
            previous_hash=raw[8:40],
            merkle_root=raw[40:72],
            commit_merkle_root=raw[72:104],
            nonce=struct.unpack(">Q", raw[104:112])[0],
            target=struct.unpack(">Q", raw[112:120])[0],
        )

    def with_nonce(self, nonce: int) -> "Header":
        return replace(self, nonce=nonce & 0xFFFFFFFFFFFFFFFF)

    # -- consensus ------------------------------------------------------------
    def pow_hash(self) -> bytes:
        """Authoritative PoW hash: single SHA-256 of the 120-byte header."""
        return hashlib.sha256(self.serialize()).digest()

    def pow_prefix(self) -> int:
        """u64::from_be_bytes(hash[0..8])"""
        return int.from_bytes(self.pow_hash()[0:8], "big")

    def meets_target(self, target: int | None = None) -> bool:
        """verify_proof_of_work(): hash_prefix <= target"""
        return self.pow_prefix() <= (self.target if target is None else target)

    # -- hardware view --------------------------------------------------------
    def block1_words(self) -> List[int]:
        """Bytes 0..63: timestamp | prev_hash | merkle_root[0..24] (job constant)."""
        return words_be(self.serialize()[0:64])

    def block2_words(self) -> List[int]:
        """Bytes 64..119 + padding.

        W0..W1   merkle_root[24..32]
        W2..W9   commit_merkle_root
        W10      nonce[63:32]
        W11      nonce[31:0]
        W12      target[63:32]
        W13      target[31:0]
        W14      0x80000000 (padding start)
        W15      0x00000000
        """
        tail = self.serialize()[64:120] + b"\x80" + b"\x00" * 7
        return words_be(tail)

    def midstate(self) -> Tuple[int, ...]:
        """SHA-256 chaining value after block 1."""
        return compress(IV, self.block1_words())


@dataclass(frozen=True)
class JobPrecompute:
    """Everything the hash pipeline needs that does not depend on nonce_lo."""
    midstate: Tuple[int, ...]       # chaining value after block 1
    state11: Tuple[int, ...]        # working state after block-2 rounds 0..10
    w_static: Tuple[int, ...]       # 64 entries; valid where the word is static


def precompute(header: Header) -> JobPrecompute:
    """Per-job, per-nonce_hi precomputation (mirrors rtl/midstate_engine.sv)."""
    mid = header.midstate()
    w = expand(replace(header, nonce=header.nonce & ~MASK32).block2_words())
    st11 = rounds(mid, w, 0, 10)
    w_static = tuple(0 if (BLK2_DYN_MASK >> i) & 1 else w[i] for i in range(64))
    return JobPrecompute(mid, st11, w_static)


def hash_from_precompute(pre: JobPrecompute, nonce_lo: int) -> Tuple[int, ...]:
    """Finish the hash the way the pipeline does; returns the 8 digest words."""
    w = list(pre.w_static)
    w[11] = nonce_lo & MASK32
    for t in range(16, 64):
        if (BLK2_DYN_MASK >> t) & 1:
            w[t] = (ssig1(w[t - 2]) + w[t - 7] + ssig0(w[t - 15]) + w[t - 16]) & MASK32
    s = rounds(pre.state11, w, 11, 63)
    cv2 = tuple((x + y) & MASK32 for x, y in zip(pre.midstate, s))
    s3 = cv2
    for t in range(64):
        s3 = sha_round(s3, BLOCK3_KW[t])
    return tuple((x + y) & MASK32 for x, y in zip(cv2, s3))


def scan(header: Header, start: int, count: int, target: int | None = None) -> List[int]:
    """Return every nonce in [start, start+count) whose hash meets the target."""
    tgt = header.target if target is None else target
    hits = []
    for i in range(count):
        n = (start + i) & 0xFFFFFFFFFFFFFFFF
        if header.with_nonce(n).pow_prefix() <= tgt:
            hits.append(n)
    return hits


# ----------------------------------------------------------------------------
# Transactions, merkle roots, genesis (for real-chain test vectors)
# ----------------------------------------------------------------------------
@dataclass(frozen=True)
class TxIn:
    previous_output_hash: bytes
    vout: int


@dataclass(frozen=True)
class TxOut:
    value: int
    public_key_hash: bytes
    recovery: Tuple[bytes, int] | None = None   # (recovery_hash, recovery_delay)


@dataclass(frozen=True)
class TxWitness:
    signature: bytes
    public_key: bytes


@dataclass(frozen=True)
class Transaction:
    inputs: Tuple[TxIn, ...]
    outputs: Tuple[TxOut, ...]
    witnesses: Tuple[TxWitness, ...]

    # bincode 1.3 default config: little-endian fixed-width integers,
    # u64 length prefix for Vec, 1-byte tag for Option, raw bytes for [u8; 32].
    def _core(self) -> bytes:
        out = struct.pack("<Q", len(self.inputs))
        for i in self.inputs:
            out += i.previous_output_hash + struct.pack("<I", i.vout)
        out += struct.pack("<Q", len(self.outputs))
        for o in self.outputs:
            out += struct.pack("<Q", o.value) + o.public_key_hash
            if o.recovery is None:
                out += b"\x00"
            else:
                out += b"\x01" + o.recovery[0] + struct.pack("<Q", o.recovery[1])
        return out

    def _witness(self) -> bytes:
        out = struct.pack("<Q", len(self.witnesses))
        for w in self.witnesses:
            out += struct.pack("<Q", len(w.signature)) + w.signature
            out += struct.pack("<Q", len(w.public_key)) + w.public_key
        return out

    def txid(self) -> bytes:
        return hashlib.sha256(self._core()).digest()

    def witness_hash(self) -> bytes:
        return hashlib.sha256(self._core() + self._witness()).digest()


def merkle_root(hashes: Iterable[bytes]) -> bytes:
    level = list(hashes)
    if not level:
        return b"\x00" * 32
    while len(level) > 1:
        if len(level) % 2:
            level.append(level[-1])
        level = [hashlib.sha256(level[i] + level[i + 1]).digest() for i in range(0, len(level), 2)]
    return level[0]


GENESIS_HASH_HEX = "00000039ed259365a978de048e4c3d22a75e07573035e00ef4d0f1ea1b934402"


def genesis_header() -> Header:
    """Rebuild the mainnet genesis header from the constants in Block::genesis()."""
    motto = b"17/May/2026: The quantum age dawns. The 21,000,000 truth shines eternal."
    founder = b"qbtc1tpv0e2s92eurft7z5v3l592l2m8a8cy0hdg967mcr3pk3pwh026qpkn68x"
    tx = Transaction(
        inputs=(TxIn(b"\x00" * 32, 0xFFFFFFFF),),
        outputs=(TxOut(50_0000_0000, b"\x00" * 32, None),),
        witnesses=(TxWitness(motto, founder),),
    )
    return Header(
        timestamp=1778976000,
        previous_hash=b"\x00" * 32,
        merkle_root=merkle_root([tx.txid()]),
        commit_merkle_root=merkle_root([tx.witness_hash()]),
        nonce=6759977,
        target=1099511627775,
    )


# ----------------------------------------------------------------------------
# Self-test
# ----------------------------------------------------------------------------
def _xorshift(seed: int):
    state = seed
    while True:
        state ^= (state << 13) & 0xFFFFFFFFFFFFFFFF
        state ^= state >> 7
        state ^= (state << 17) & 0xFFFFFFFFFFFFFFFF
        yield state


def random_header(rng) -> Header:
    def b32() -> bytes:
        return b"".join(struct.pack(">Q", next(rng)) for _ in range(4))
    return Header(next(rng), b32(), b32(), b32(), next(rng), next(rng))


def selftest(verbose: bool = True) -> None:
    # 1. primitives vs hashlib
    for msg in (b"", b"abc", b"a" * 55, b"a" * 56, b"a" * 64, b"a" * 119, b"a" * 120, b"a" * 1000):
        assert sha256_own(msg) == hashlib.sha256(msg).digest(), len(msg)

    # 2. genesis block reproduces the hard-coded mainnet checkpoint
    g = genesis_header()
    assert g.pow_hash().hex() == GENESIS_HASH_HEX, g.pow_hash().hex()
    assert g.meets_target()

    # 3. block-split paths agree with plain SHA-256 on random headers
    rng = _xorshift(0x243F6A8885A308D3)   # same seed as the Rust unit test
    for _ in range(2000):
        h = random_header(rng)
        ref = h.pow_hash()
        cv2 = compress(h.midstate(), h.block2_words())
        assert state_bytes(compress(cv2, BLOCK3_W16)) == ref
        pre = precompute(h)
        assert state_bytes(hash_from_precompute(pre, h.nonce & MASK32)) == ref

    if verbose:
        print("genesis header :", g.serialize().hex())
        print("genesis hash   :", g.pow_hash().hex())
        print("genesis prefix : 0x%016x <= target 0x%016x" % (g.pow_prefix(), g.target))
        print("static expanded block-2 words:", BLK2_STATIC_EXPANDED)
        print("selftest OK (sha256 primitives, genesis checkpoint, 2000 random headers)")


if __name__ == "__main__":
    selftest()
