# 05. Verification log

Principle: every value the hardware produces is compared against a software reference model. The reference model itself is checked two independent ways: against real chain data and against the node's existing implementation.

## 1. Chain of evidence

```
 genesis constants in the node source ──▶ reference model (model/qbtc_ref.py, hashlib) ──▶ genesis hash = checkpoint in the source
 the node's CUDA kernel math ──────────▶ compiled for the CPU ──────────────────────────▶ matches the model on 5,001 cases
                                       │
                                       ▼  test vectors (scripts/gen_vectors.py)
 RTL ── Icarus Verilog ─┐
 RTL ── Verilator ──────┼──▶ exhaustive comparison against the vectors
 Yosys netlist ─────────┘
 host Python code ── cocotb ──▶ the RTL's UART pins
```

- Why the reference model is right: building the transactions from the constants in `Block::genesis()` (motto, address, timestamp, nonce 6759977, target), then bincode serialization → txid/witness hashes → Merkle roots → 120-byte header → SHA-256 gives `00000039ed259365a978de048e4c3d22a75e07573035e00ef4d0f1ea1b934402`. This equals the height-0 checkpoint in `src/consensus/mod.rs`.
- Agreement with the existing implementation: the device-independent part of `cuda/qbtc_sha256_miner.cu` (`build_params`, `pow_hash<>`) is cut out, compiled for the CPU and compared with the reference model. The upstream file is not copied into this project; it is read from the upstream repository at build time (`QBTC_UPSTREAM`).

## 2. Tests and results

2026-12-12, Icarus Verilog 12.0 / Verilator 5.020 / Yosys 0.33 / cocotb 2.1.0 / Rust 1.97. Raw output: `docs/test_report.txt`.

| Level | Test | What it checks | Result |
|---|---|---|---|
| Model | `model_selftest` | SHA-256 implementation vs hashlib, genesis checkpoint, 2,000 random headers | Pass |
| Model | `cuda_kernel_crosscheck` | The node's CUDA kernel math vs the model, 5,001 cases (including the early-reject path) | Pass |
| RTL constants | `rtl_constants` | 64 K values, 64 block-3 K+W values, masks, IV | Pass |
| Lint | `lint_pipeline`, `lint_iterative` | Zero Verilator `-Wall` warnings | Pass |
| Unit | `tb_sha256_core` | FIPS 180-4 examples, boundary lengths, the three genesis blocks, 24 random cases (41 vectors) | Pass on both simulators |
| Integration | `tb_header_hash` | Header fields → three compressions → full 256-bit digest (32 headers). **The RTL reproduces the genesis hash** | Pass |
| Unit | `tb_sha256_pipeline` | 64-bit prefix from precomputation + pipeline (33 vectors × 4 nonces), 119-clock latency, flush, `restart_hi` | Pass |
| System | `tb_miner_core` (pipelined) | 10 jobs; the list of hits in each range matches the model exactly | Pass |
| System | `tb_miner_core` (iterative) | Same 10 jobs | Pass |
| System | `tb_miner_core -DLONG` | Four ranges of 120k–150k nonces, 570k nonces in total, 18 hits matched exactly | Pass (Verilator) |
| System | `tb_miner_core -DPREEMPT` | A new job is loaded on top of another running job, at 10 different moments (0, 1, 65–67, 133–134, 200–202 clocks), so it arrives in every state of the core. Hit lists match the model exactly | Pass (iterative: both simulators; pipelined: Verilator) |
| Top level | `tb_miner_top` | Through the UART pins only: PING/JOB/STATUS/STOP, CRC errors, resync after noise, per-core nonce offsets. Four engine/core-count combinations | Pass |
| Netlist | `gls.sh iterative` | System test + preemption test on the **gate-level** netlist synthesized by Yosys | Pass (rerun 2026-12-12) |
| Netlist | `gls.sh pipeline` | System test + preemption test on the **word-level** netlist synthesized by Yosys | Pass (rerun 2026-12-12) |
| Host | `host/test_host.py` | Frames/CRC, soft miner, mock pool, mock node | Pass |
| Host ↔ RTL | cocotb | Frames produced by the real host code drive the RTL; the host re-hashes the nonces that come back | Pass (both engines) |
| Native | `native_build`, `native_vs_model` | Rust miner: 216 hits over 8 random headers × 20k nonces and a 64-bit wrap match the model, device-mode genesis, all mock-pool shares accepted, `--check-target` | Pass |
| Chip | `tt_rtl_in_sync` | The Tiny Tapeout project's RTL copies equal the originals in `rtl/` | Pass |

`run_tests.sh` total: **34 passed, 0 failed, 0 skipped** (2026-12-12, with `QBTC_UPSTREAM` set, full mode). The netlist simulations (`gls.sh`) and the chip checks below are run separately and are not part of this total.

### Tiny Tapeout chip (2026-12-12)

Checks on the layout of one iterative core + UART placed and routed in SKY130 8×2 tiles. Details in `asic/tinytapeout/README.md`.

| Check | What it checks | Result |
|---|---|---|
| Chip test, RTL (`project/test`, cocotb + Icarus) | Drives the UART pin bit by bit: PING → INFO, genesis job → FOUND (nonce 6759977, hash matches) → STATUS → STOP | Pass |
| Same test, post-layout netlist | Simulates the actual cell connections of the layout with the SKY130 standard-cell models | Pass. Matches the RTL down to the STATUS hash count (866). 17.4 ms simulated in 33 minutes |
| Magic DRC, Netgen LVS | Design rules; layout ↔ netlist | 0 violations; match |
| Static timing analysis (OpenROAD, 9 corners) | Hold in every corner, setup at the typical corner | Pass (setup at the slow corner only up to about 44 MHz) |
| Tiny Tapeout precheck (19 items) | KLayout FEOL/BEOL DRC, grid, pins, boundary, power pins, forbidden layers, cell names and more | All pass (`asic/tinytapeout/results/precheck/`) |

### Cases covered by the system test

| Job | Purpose |
|---|---|
| Genesis, solo | The only hit in the range is the real genesis nonce |
| Genesis, pool mode | Header target ≠ compare target |
| `nonce_lo` wrap | The upper word changes mid-range → drain and recompute. Vectors chosen with hits on both sides of the boundary |
| Two boundary cases | `prefix == target` is a hit, `target − 1` is not |
| 64-bit nonce wrap | `0xFFFF…FF → 0` |
| Four random jobs | Random down to the header target |

### Measured behaviour

| Item | Value |
|---|---|
| `sha256_core` start → done | 66 clocks |
| Pipeline latency | 119 clocks |
| Pipelined engine, 300-nonce range | 300 clocks (one hash per clock) |
| Same range including a `nonce_lo` wrap | 491 clocks (+191: drain and recompute) |
| Iterative engine | 135 clocks per hash (40,366 clocks for 300 hashes). Unchanged by the 2026-12-12 storage reduction |

## 3. What is not verified

Listed openly. Everything below is **unverified**.

| Item | Why | When |
|---|---|---|
| Live pool and node | Not tried yet | First step, with `--native` or `--sim` |
| Real blocks other than genesis | The explorer returned no data | Collect from your own node with `host/fetch_vectors.py` |
| Real FPGA operation | No board yet | FPGA stage |
| Post-layout timing of the pipelined core | Only the iterative chip has been placed and routed; the pipelined core does not fit on Tiny Tapeout | When a larger die is used |
| Power | Tool estimates only (11–17.5 mW for the iterative chip, depending on the assumed data toggle rate). Not measured | After the chip arrives |
| Real silicon behaviour and maximum clock | No chip yet | After the Tiny Tapeout chip arrives |
| Gate-level simulation of the pipelined core | 260k-gate netlist: the Verilator build needs more than 8 GB, Icarus takes hours | On a machine with more RAM, `GLS_LEVEL=gates` |
| Formal equivalence (RTL ↔ netlist) | LVS only checks layout against netlist. RTL against netlist is checked by simulation only | Yosys `eqy` if needed |
| Slew warnings | 288 at tt and up to 2,721 at ss on the iterative chip. Not part of signoff, but still there | When high-fanout signals are split in RTL |
| CDC, glitches during reset, real UART noise | Single-clock design; the only CDC is the UART input synchronizer | FPGA stage |

## 4. Tool issues found during development

Kept here because this is where someone new to hardware loses the most time.

| # | Problem | Symptom | Fix |
|---|---|---|---|
| 1 | **Yosys 0.33 cannot resolve hierarchical references to signals declared inside a generate-if block** | Both simulators pass, but synthesis prints a single warning ("implicitly declared"), substitutes a 1-bit wire and produces a **wrong circuit** | Declare the signals at the loop-block level. The synthesis script now treats this warning as an error. This is why netlist simulation was added |
| 2 | Yosys 0.33 cannot parse multi-dimensional packed arrays on ports | Syntax error | Flat vectors + `[32*i +: 32]` |
| 3 | Icarus rejects an array driven partly by `assign` and partly by `always_ff` | Elaboration error | `wire` arrays between stages, separate registers per block |
| 4 | Icarus is very slow with thousands of part-selects into a 100k-bit vector | Same test 104 s → 12 s | Separate signals per word |
| 5 | Verilator treats comments starting with `// Verilator ...` as directives | Error | Reworded the comments |
| 6 | The default (area-oriented) ABC script leaves 32-bit adders as ripple-carry | 13 ns per round stage | Added a delay-oriented recipe (3.4 ns), `RECIPE=speed` |
| 7 | Yosys `abc -D` has no `stime`, and the `dret` alias does not work | No delay figures | Pass the script explicitly, use `dretime` |
| 8 | Coarse Yosys synthesis leaves `$macc` cells, so the netlist cannot be simulated | Unresolved module | A separate pass order for the word-level netlist |
| 9 | Hold repair during placement inserted 4,313 delay buffers to meet a 0.1 ns margin | 79% utilization, detailed placement failure (DPL-0036) | Zero hold margin at placement; repair hold after global routing |
| 10 | The resizer used slow delay cells as fanout buffers | Setup −3.2 ns at the ss corner, about 6 ns on one path | Added three delay-cell types to the excluded-cell list |
| 11 | Delay-oriented synthesis with GF180 cells crashes the Yosys ABC `buffer` command (both 0.33 and 0.62) | No report | Use the area-recipe result and mark the old delay report STALE |
| 12 | The OpenROAD power report assumes no data toggling by default | Power is only a lower bound | Recomputed with assumed toggle rates of 5/10/20%, labelled as estimates |

Issue 1 is especially important. "Simulation passes" does not mean "the chip is right". The simulators and the synthesis tool each parse the same source on their own, so the synthesized result has to be simulated again.

## 5. Running it again

```bash
make test                                      # about 10 minutes on 2 cores
QBTC_UPSTREAM=~/quantum-btc make test          # include the CUDA kernel cross-check
make gls                                       # about 1 minute per core type
```

Layout generation and checks for the Tiny Tapeout chip are described in `asic/tinytapeout/README.md`, section 5.

The vectors are generated from a fixed seed, so the results are reproducible.
