# 04. Host interface and host software

## 1. Why UART

| Option | Pros | Cons | Decision |
|---|---|---|---|
| UART | Every FPGA board has a USB-UART, two pins, usable as-is on Tiny Tapeout and Caravel GPIOs | Slow (115,200 bps ≈ 11.5 kB/s) | **Used in v1** |
| SPI | Fast, the host supplies the clock | Needs an adapter to connect to a PC | Add at the multi-chip board stage |
| Wishbone | Connects directly to the Caravel management SoC | On-chip bus only | Add in the chipIgnite wrapper |

The miner receives one job (132 bytes) and only occasionally returns a nonce (12 bytes), so the link does not limit the hashrate. A FOUND frame takes about 1 ms at 115,200 bps, so it is enough to pick a share target that keeps shares below a few hundred per second.

Compared with CUDA, this protocol corresponds to a call to `qbtc_cuda_mine_on(h120, target, start, ...)`. The difference is that the call never returns; found nonces arrive asynchronously.

## 2. Frame format

RTL: `rtl/host_uart.sv` / host: `host/qbtc_host/protocol.py`

```
host → device :  0x51 | CMD  | payload         | CRC8(CMD..payload)
device → host :  0x71 | TYPE | 9-byte payload  | CRC8(TYPE..payload)      (always 12 bytes)
```

CRC8: polynomial 0x07, initial value 0x00, MSB first (`crc8("123456789") = 0xF4`).

### Host → device

| CMD | Name | Payload |
|---|---|---|
| 0x01 | JOB | 129 bytes (below) |
| 0x02 | STOP | none |
| 0x03 | STATUS | none |
| 0x04 | PING | none |

JOB payload: every field is in header wire order (big-endian). Fields 2–6 are the 120-byte header minus its 8 nonce bytes.

| Offset | Length | Field |
|---|---|---|
| 0 | 1 | job_id (echoed in FOUND frames) |
| 1 | 8 | timestamp |
| 9 | 32 | previous_hash |
| 41 | 32 | merkle_root |
| 73 | 32 | commit_merkle_root |
| 105 | 8 | header target: the network target that is hashed |
| 113 | 8 | compare target: the hit threshold. Equal to the header target when solo mining, the share target when pool mining |
| 121 | 8 | start_nonce |

### Device → host

| TYPE | Name | Payload (9 bytes) |
|---|---|---|
| 0x81 | FOUND | job_id(1) nonce(8) |
| 0x82 | STATUS | job_id(1) flags(1) hash_count(7). flags bit0 = running, bit1 = results lost (FIFO overflow) |
| 0x83 | ACK | cmd(1) status(1) 0(7). status 0 = OK, 1 = CRC error, 2 = unknown command |
| 0x84 | INFO | version(1) engine(1) cores(1) 0(6). engine 0 = iterative RTL, 1 = pipelined RTL, 2 = software (native CPU miner) |

### Rules

- On JOB, the device drops the current job and the FIFO and starts the new job. If the CRC is wrong it only sends a NAK and changes nothing.
- With several cores, core i starts at `start_nonce` with i added to its most significant byte.
- FOUND is a **candidate**. The host must always re-hash the header to confirm it (`Job.check()`).
- If input stops for about 100 byte times in the middle of a frame, the parser returns to its idle state.

## 3. Host software

```
host/
  qbtc_miner.py           command-line program
  qbtc_host/protocol.py   frame encoding/decoding, Job
  qbtc_host/device.py     serial link, process link (CPU miner), request/response
  qbtc_host/softminer.py  software miner that mimics the hardware
  qbtc_host/work.py       work sources: Stratum pool, node REST
  qbtc_host/miner.py      mining loop
  test_host.py            tests
  test_native.py          tests for the CPU miner (native/softminer)
  fetch_vectors.py        turns real blocks from your node into test vectors
```

```bash
# No hardware: Rust CPU miner + pool (build steps in native/README.md)
python host/qbtc_miner.py --native --pool HOST:PORT --address qbtc1...

# No hardware and no build: Python miner (slow, for exercising the protocol)
python host/qbtc_miner.py --sim --pool HOST:PORT --address qbtc1...

# Validate a slow board on real work: have it also report an easier target and
# re-check everything on the host (only real shares go to the pool)
python host/qbtc_miner.py --port COM5 --pool HOST:PORT --address qbtc1... --check-target 0x0000ffffffffffff

# FPGA board + pool
python host/qbtc_miner.py --port COM5 --pool HOST:PORT --address qbtc1...

# FPGA board + your own node (solo). Start on a local or test network
python host/qbtc_miner.py --port /dev/ttyUSB1 --node http://127.0.0.1:12001 --address qbtc1...
```

What the mining loop does

1. When the work source delivers a new job, it increments job_id and sends JOB with a random start_nonce.
2. When FOUND arrives, the host re-hashes it. A result that does not meet the target given to the device is counted as a `hardware error` and dropped. With `--check-target`, the device's reporting target is the easier of the pool target and that value, and results that miss the pool target are only counted as `checked`. A non-zero error counter points to timing violations or overheating.
3. Only nonces that pass are submitted to the pool or node.
4. Every 5 seconds it reads the hash counter with STATUS and computes the hashrate.

## 4. Verification status

| Item | Status |
|---|---|
| Frame encoding, parser, CRC | `host/test_host.py` passes |
| Byte compatibility between host code and RTL | cocotb drives the RTL's UART pins with the real host code; the genesis nonce comes back |
| Stratum loop | All shares accepted by a mock pool that follows the rules in `stratum.rs` |
| Solo loop | Block accepted by a mock node that applies the checks of `api_submit_block` (tip, target, PoW, Merkle, witness commitment) |
| **Live pool and node** | **Not yet tested** |
| **Real serial port** | **Not yet tested** (no board yet) |

What to check first on a real pool: whether the gateway accepts the `mining.submit` nonce as a JSON integer (`as_u64()` in the source), and whether a new notify arrives when vardiff changes `pool_target`.
