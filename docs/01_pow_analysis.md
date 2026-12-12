# 01. QBTC proof-of-work analysis

Sources analysed

| Repository | Commit | Date |
|---|---|---|
| `Q-Jack-core/quantum-btc` | `cf2c93a3f2ed356f55d24d92480a7bd60c3b6470` (main, after tag v2.7.0) | 2026-12-08 |
| `Q-Jack-core/qbtc-stratum-pool` | `5ab0d9f559214c07985bdd27cfb9519ed051f61e` | 2026-10-12 |

Everything below was checked by reading the source at these commits. Anything that is an estimate is marked as one.

## 1. Consensus rules in brief

```
hash   = SHA-256( header[0..120] )                 // single SHA-256, not SHA-256d
prefix = u64::from_be_bytes( hash[0..8] )
valid  = prefix <= target                          // target is a u64
```

| Item | Value | Source (file: function/lines) |
|---|---|---|
| Hash | Single SHA-256 of the 120-byte header | `src/block.rs`: `Block::calculate_hash()` 195–210 |
| Check | First 8 bytes of the hash (BE) ≤ target | `src/consensus/mod.rs`: `verify_proof_of_work()` 134–141 |
| Target check | The target in the header must **exactly equal** the ASERT value | `verify_block_target_and_pow()` 117–131 |
| Target limits | Consensus limit `0x0000_00FF_FFFF_FFFF`, ASERT runtime limit `0x0000_0000_FFFF_FFFF` | `consensus/mod.rs:15`, `consensus/asert.rs:78` |
| Difficulty adjustment | Every block, ASERTi3-2d, 600 s target spacing, 43,200 s half-life | `consensus/asert.rs:8–12` |
| Timestamp | Greater than MTP-11, at most now + 3600 s | `verify_timestamp()` 63–104 |
| Block work | `u64::MAX / target` | `block.rs`: `get_block_proof()` 81–87 |

Three conclusions matter for hardware.

1. **Only the first 64 bits of the digest are compared.** That is two SHA-256 state words, H0 and H1. The other six words are not needed to decide a hit.
2. **At current difficulty the upper 32 bits of the target are zero** (the ASERT limit is `0xFFFF_FFFF`). So a hit needs H0 = 0 and H1 ≤ target[31:0]. A pool's share target can be larger than this (section 5), so the comparator still compares all 64 bits.
3. The target sits inside the header and is **part of the hash input**. Unlike Bitcoin (where nBits is a compressed encoding), the comparison value and a hashed field are the same thing.

## 2. The 120-byte header

This is the exact order in which `Block::calculate_hash()` fills a stack buffer. No serde/bincode serialization is involved.

| Bytes | Field | Format |
|---|---|---|
| 0..8 | `timestamp` | u64, big-endian |
| 8..40 | `previous_hash` | 32 raw bytes |
| 40..72 | `merkle_root` | 32 raw bytes |
| 72..104 | `commit_merkle_root` | 32 raw bytes (witness Merkle root) |
| 104..112 | `nonce` | u64, big-endian |
| 112..120 | `target` | u64, big-endian |

The same layout appears in `INTEGRATION.md` lines 115–124 and in `build_header_120()` in `src/gpu_miner.rs`.

- **Nonce:** 64 bits at bytes 104..112, big-endian. Size, position and byte order all differ from Bitcoin (32 bits, little-endian, at the end of the header).
- **Two Merkle roots:** `merkle_root` is the Merkle root of txids (= SHA-256(bincode(inputs, outputs))); `commit_merkle_root` is the Merkle root of witness hashes (= SHA-256(bincode(whole tx))). Both use single-SHA-256 pair hashing and duplicate the last element when the count is odd (`src/crypto/merkle.rs`). Mining hardware only receives these values.

## 3. SHA-256 block split: where the hardware design starts

120 bytes plus padding (one 0x80 byte and an 8-byte length) need 129 bytes, so the message is **three** 64-byte blocks.

```
block 1 = header bytes 0..63      timestamp | prev_hash | merkle_root[0..24]
block 2 = header bytes 64..119    merkle_root[24..32] | commit_root | nonce | target | 0x80 | 0×7
block 3 = 0×56 | 0x00000000000003C0  (message length 960 bits)
```

The 16 words of block 2:

| Word | Contents | Changes during a nonce sweep |
|---|---|---|
| W0, W1 | last 8 bytes of merkle_root | fixed |
| W2..W9 | commit_merkle_root | fixed |
| W10 | upper 32 bits of the nonce | once every 2³² hashes |
| **W11** | **lower 32 bits of the nonce** | **every hash** |
| W12, W13 | target | fixed |
| W14 | `0x80000000` (padding) | constant |
| W15 | 0 | constant |

Consequences:

| Property | Meaning | Matching code in the existing miner |
|---|---|---|
| Block 1 is fixed per job | The midstate is computed once | `src/miner.rs`: `CpuPowHasher::new()` |
| Rounds 0..10 of block 2 do not read W11 | The state just before round 11 can be precomputed | `cuda/qbtc_sha256_miner.cu`: `build_params()` line 179 |
| Expanded words W16, W17, W19, W21, W23 do not depend on W11 | They are job constants | same file, `WVAR_MASK = 0xffffffffff540800` |
| The block-3 message is identical for every header | The whole message schedule is constant, so K[t]+W[t] folds into constants | same file, `KW3[]` |
| Only H0 and H1 decide a hit | H1 is final right after round 62 of block 3 | early reject in `pow_hash<true>` |

So one hash really costs **53 rounds of block 2 + 64 rounds of block 3 = 117 rounds**, not three full compressions. This number sets the stage count of `rtl/sha256_pipeline.sv`.

## 4. Existing CPU and CUDA miners

**CPU (`src/miner.rs`)**

- Per-thread nonce start: `thread_id × 10¹⁵` (line 319); each thread scans its own range linearly.
- Every 262,144-nonce chunk, the timestamp is refreshed to the current time and the midstate is recomputed (lines 362–376).
- `CpuPowHasher::hash_nonce()` is only a pre-filter; nonces that pass are verified again with `verify_proof_of_work()`.

**CUDA (`cuda/qbtc_sha256_miner.cu`, `src/gpu_miner.rs`)**

- One kernel launch covers only a range with fixed upper 32 nonce bits. The host builds and passes, with `build_params()`, rounds 0..10, the nonce-independent part of round 11 (`a11`, `e11`), nonce-independent partial schedule sums (`wc[]`), and the `K+W` constants (`kw[]`, `KW3[]`).
- The timestamp is fixed per job (`run_gpu_mine_loop_on()` line 179).
- Nonces reported by the GPU are submitted only after the CPU re-checks them with `verify_proof_of_work()`.
- Documented measurement: about 785 MH/s sustained on a GTX 1060 3GB with a 120 W board power limit (`docs/GPU_MINING.md`).

The hardware in this project follows the same principle: the chip reports candidate nonces, and the host re-hashes them and submits only confirmed ones.

## 5. How work is distributed

**Node REST API (`src/rpc.rs`, default `127.0.0.1:12001`)**

| Endpoint | Request | Response |
|---|---|---|
| `POST /api/get_block_template` | `{ "miner_address": "qbtc1..." }` | `{ previous_hash, current_height, target, transactions }`, with the coinbase at index 0 |
| `POST /api/submit_block` | `{ "block": { header, transactions } }` | `{ success, message, tx_hash }` |
| `POST /api/get_block` | `{ "height": n }` | the six header fields + a transaction summary |

The template has no Merkle roots and no timestamp. The miner computes both Merkle roots from the transactions and chooses the timestamp. That is why the host software (`host/qbtc_host/work.py`) implements bincode 1.3 serialization and the Merkle computation. The implementation is verified by reproducing the genesis hash from the genesis constants in the source.

**Stratum gateway (`qbtc-stratum-pool/src/stratum.rs`)**: line-delimited JSON

| Message | Contents |
|---|---|
| `mining.subscribe` | reply `["qbtc-stratum-v1", session_id]` |
| `mining.authorize` | `params[0]` = payout address |
| `mining.notify` | `[height, prev_hex, merkle_hex, commit_hex, timestamp, mainnet_target, pool_target]` |
| `mining.submit` | `[_, job_id(=height), nonce]`, the nonce as a JSON integer (u64) |

- The pool fixes the timestamp and the Merkle roots. The only thing a miner can vary is the 64-bit nonce. There is no extranonce, so miners should each pick a random starting point to avoid overlapping nonce ranges.
- `pool_target = mainnet_target × multiplier`. A share is valid when `prefix <= pool_target`.
- **The target hashed into the header is `mainnet_target`; the comparison uses `pool_target`.** Because they differ, the hardware keeps separate "header target" and "compare target" registers (`job_hdr_target`, `job_cmp_target`).
- If the job id does not match the current height, the gateway silently ignores the submission.

## 6. Work the hardware can remove or precompute

| Operation | Handling | In this project |
|---|---|---|
| Block-1 compression | Once per job | on-chip `midstate_engine` |
| Block-2 rounds 0..10 | Once per job (recomputed when the upper nonce word changes) | `midstate_engine` → `state11` |
| Nonce-independent block-2 schedule words | Wired, no pipeline registers | `wstat[]` in `sha256_pipeline` |
| Block-3 message schedule | Constant at synthesis time | `qbtc_pkg::blk3_kw()` |
| Digest words 2..7 | Not computed | removed by synthesis as unused logic |
| Carrying the nonce down the pipeline | Recovered by counting outputs | tail counter in `miner_core` |
| Nonce-independent part of round 11, partial schedule sums | In the CUDA kernel, not yet in hardware v1 | future optimization |

## 7. Structural differences from a Bitcoin ASIC

| | Bitcoin | QBTC |
|---|---|---|
| Hash | SHA-256d (double) | SHA-256 (single) |
| Header | 80 bytes → 2 blocks | 120 bytes → 3 blocks |
| Nonce | 32-bit LE at the end of the header (W3 of block 2) | 64-bit BE, W10/W11 of block 2 |
| Second compression | Variable input (the first hash), fixed IV | **Constant** input (padding block), variable initial state |
| Words that decide a hit | towards the last word (H7) | the first words (H0, H1) |
| Rounds per nonce | about 61 + 61 (optimized) | 53 + 64 |

A Bitcoin ASIC hard-wires "midstate + 12-byte header tail → double hash → check H7". Because of the differences above, such a circuit cannot hash a QBTC header. This is an **inference** from the structure; it has not been tested on any particular commercial chip.

## 8. Issues and warning signs found during the analysis

1. **Documentation mismatch.** `docs/GPU_MINING.md` line 3 says "SHA-256d proof of work", but the consensus code (`block.rs`, `consensus/mod.rs`) and `INTEGRATION.md` line 18 use single SHA-256. The code is authoritative.
2. **Possible PoW change.** `hash_with_genesis_key()` in `src/crypto/kmac256.rs` is not called anywhere at the moment, but its comment says it exists "to differentiate the network PoW from standard SHA-256 ASIC operations". This suggests the developers have considered a PoW change aimed at ASICs. Take it into account before spending money on an ASIC (`docs/02_asic_feasibility.md`).
3. **Hard-fork history.** The consensus rules have already changed several times: `CONSENSUS_HARDFORK_V2_HEIGHT = 21,500`, `WITNESS_COMMITMENT_ACTIVATION_HEIGHT = 25,000`, a special case for block 1938 (`src/config.rs`, `consensus/mod.rs`). If the header layout changes, this chip becomes unusable.

## 9. Network hashrate (estimate)

The official explorer returned no data when queried, so there is no measured value. Bounding it from a checkpoint hash in the source:

- The prefix of the height-30,000 checkpoint hash is `0x0000000000013919` = 80,153. The target is at least this value.
- The prefix is uniform on [0, target], so the median estimate of the target is about 2× the prefix, with a 90% interval of about 1.05× to 20×.
- Expected hashes per block = 2⁶⁴ / target. At 600 s per block this gives **about 19–370 GH/s, median about 190 GH/s.**

This is a single sample, so the error is large. For an accurate value, read a recent target from your own node with `/api/get_block` and compute `2^64 / target / 600` (`host/fetch_vectors.py` prints the target as well).
