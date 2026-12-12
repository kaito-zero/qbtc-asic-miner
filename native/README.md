# native/softminer: multi-threaded CPU miner (Rust)

A CPU miner that stands in for an FPGA board. It speaks exactly the same byte protocol as `rtl/host_uart.sv`, over stdin/stdout, so the host software drives it with the same code it uses for an FPGA. Each thread plays the role of one hardware core, and the nonce split is the same as in `rtl/miner_top.sv` (most significant nonce byte + core index).

Uses:

- Validate the **whole path to a real pool** (receive work → hash → submit shares) without a board
- A CPU baseline to compare FPGA and ASIC results against

## Build

Requires Rust (<https://rustup.rs>). The same command works in Windows PowerShell, WSL2 and Linux.

```
cargo build --release --manifest-path native/softminer/Cargo.toml
```

Output: `native/softminer/target/release/qbtc-softminer` (`.exe` on Windows)

## Run

```
# self-test and benchmark
native/softminer/target/release/qbtc-softminer --selftest
native/softminer/target/release/qbtc-softminer --bench --seconds 10

# connect to a pool (the host software starts the miner as a child process)
python host/qbtc_miner.py --native --pool HOST:PORT --address qbtc1...
python host/qbtc_miner.py --native --threads 8 --pool HOST:PORT --address qbtc1...
```

## Measurements

| Machine | Threads | Hashrate | Notes |
|---|---|---|---|
| 2-core x86 server with SHA-NI | 1 | 12.60 MH/s | measured |
| same machine | 2 | 24.84 MH/s | measured |
| Python soft miner (`--sim`) | 1 | 0.69 MH/s | measured, for comparison |

Measure your own machine with `--bench`. Without the SHA extensions (SHA-NI) the CPU is much slower; the `sha-ni:` line of the `--bench` output tells you which case you are in.

## Verification

`python host/test_native.py` (also part of the full suite, `scripts/run_tests.sh`)

- Self-test of the SHA-256 compression function
- Genesis block: reproduces nonce 6759977 and hash `00000039ed259365...`
- 8 random headers × 20,000 nonces + the 2^64 boundary: hit nonces and hashes match the Python model exactly
- Device mode: finds the genesis nonce through the byte protocol; the mock pool accepts every share
- `--check-target`: results reported against the easier target are re-checked and counted by the host, and only those that meet the pool target are submitted
