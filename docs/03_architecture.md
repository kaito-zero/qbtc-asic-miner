# 03. Hardware architecture

All numbers come from `asic/reports/SUMMARY.md` (generated from the synthesis reports) and from simulation logs. **[measured]** and **[estimate]** are kept apart. All synthesis numbers are before place and route.

## 1. Translating software intuition into hardware

| On CUDA / CPU | In hardware | What changes |
|---|---|---|
| One thread handles one nonce | One hash in flight inside the pipeline | Thread count = pipeline depth (119). To get more, duplicate the core |
| A 64-round `for` loop | Iterative: one round circuit + a counter. Pipelined: 117 round circuits | Choose whether to unroll the loop in time (iterative) or in space (pipelined) |
| `#pragma unroll` | `generate for` | Not a compiler hint but an actual copy of the circuit |
| Register variables (32 per kernel) | Flip-flops | Not free. About 20 µm² per bit on SKY130; about 45% of the pipelined core's area is flip-flops **[measured]** |
| Fewer instructions = faster | The clock goes up only if the **longest path** of a stage gets shorter | Less logic saves area and power; the clock is set by the single worst path |
| Skipping rounds with an early-reject branch | Skipping does not speed up a pipeline | One result leaves every clock; discarding one midway does not free its slot |
| `build_params()` on the host | `midstate_engine` on the chip | The host only sends the header |
| Kernel parameter bank (`QParams`) | Job-constant registers wired to every stage | They do not travel through pipeline registers |
| Kernel launch unit (upper nonce bits fixed) | The chip increments the upper word and recomputes by itself | No host round trip |
| CPU re-verifies GPU results | Host re-verifies chip results | Same principle |
| Heat lowers the clock and the hashrate | Negative timing slack gives **wrong answers** | It does not slow down, it malfunctions. That is why the host's `hw_errors` counter matters |

## 2. Candidate architectures

Basis: SKY130 high-density cells, typical corner, speed-oriented synthesis recipe, before place and route.

| Architecture | Clocks per hash | Cell area | Stage delay | Hashrate upper bound | Area efficiency | Difficulty to build | Basis |
|---|---|---|---|---|---|---|---|
| **Iterative** (one round reused) | 135 | 0.108 mm² | 3.69 ns | 2.0 MH/s | 18.6 MH/s/mm² | Low | **[measured]** `miner_core_iter` (after the 2026-12-12 storage reduction) |
| **Partially unrolled** (k rounds per clock) | about 135/k | about 0.108 + 0.011×(k−1) mm² | about 3.4×k ns | similar to iterative | slightly worse than iterative | Low | **[estimate]** scaled from the measured single round stage. Not implemented |
| **Fully unrolled** (117 rounds chained, no registers) | 1 | about 1.3 mm² | about 400 ns | about 2.5 MH/s | about 2 MH/s/mm² | Medium | **[estimate]** not implemented |
| **Fully pipelined, generic** | 1 | 3.949 mm² | 3.84 ns | 260 MH/s | 66 MH/s/mm² | Medium | **[measured]** `bench/sha256_pipeline_naive.sv` |
| **Fully pipelined, QBTC-specific** | 1 | 2.435 mm² | 3.90 ns | 256 MH/s | **105 MH/s/mm²** | Medium | **[measured]** `miner_core` |
| **Multi-core** (N of the above) | 1/N | N× | same | N× | same | Limited by power and heat | 2- and 3-core top levels verified in simulation |

How to read it

- "Hashrate upper bound" is simply `1 / stage delay`. Wire delay and the clock tree will bring it down; by how much is only known after an OpenROAD place-and-route run.
- The generic row's area is the pipeline alone; the QBTC row is the whole mining core including precomputation and control. Pipeline against pipeline it is 3.949 vs 2.381 mm² (section 3).
- Power has not been analysed for these architectures, hence no power column. Only the small Tiny Tapeout chip has a tool estimate (`asic/tinytapeout/README.md`).
- Why the iterative core is about 5.6× worse in area efficiency: one hash holds the state, the schedule window and the job registers (1,951 FFs) for 135 clocks. On 2026-12-12 the duplicated storage (the SHA core's input staging registers, a copy of the chaining value and a copy of block 1, 1,536 FFs in total) was removed, down from 3,486 FFs (`asic/tinytapeout/README.md`, section 3).
- Results for a real placed-and-routed chip (Tiny Tapeout 8×2 tiles, one iterative core + UART) are in `asic/tinytapeout/README.md`: about 86 MHz maximum at the typical corner.
- Partial unrolling wins in exactly one case: **when the clock is limited by something other than the logic.** On Tiny Tapeout the pads limit the clock to about 66 MHz while one round stage takes 3.4 ns. There, putting 2–4 rounds in each clock raises the hashrate by the same factor.
- Fully unrolled (no registers) has a 117-round combinational path and loses on every measure. It is not considered further.

Effect of the synthesis recipe **[measured]**: with the same RTL and the same library, changing only the ABC script moves one round stage from 13.3 ns (area-oriented) to 3.4 ns (delay-oriented), at 22% more area. The area-oriented script leaves the 32-bit adders as ripple-carry. In an open-source flow, **the choice of synthesis script matters as much as the choice of architecture.**

### By process **[measured]**, one pipelined mining core

| Process / library | Voltage | Cell area | Stage delay | Notes |
|---|---|---|---|---|
| SKY130 `sky130_fd_sc_hd` | 1.8 V | 2.435 mm² | 3.90 ns | chipIgnite, Tiny Tapeout |
| IHP SG13G2 `sg13g2_stdcell` | 1.2 V | 5.068 mm² | 3.30 ns | Larger cells; the lower voltage helps power |
| GF180MCU `gf180mcu_fd_sc_mcu7t5v0` | 3.3 V | 8.447 mm² | 13.15 ns | wafer.space. 3.5× the area, 3.4× the delay |

## 3. The chosen initial architecture

**The pipelined engine is the main engine; the iterative engine is the reference and the small-area option.** Both have the same ports and are swapped with the `ENGINE` parameter of `miner_top`.

```
                         miner_top
  UART RX ─▶ host_uart ─ job ─┬─▶ miner_core[0] ─┐
  UART TX ◀─ (frames, CRC8)   ├─▶ miner_core[1] ─┼─▶ arbiter ─▶ result_fifo ─▶ host_uart
                              └─▶ ...           ─┘

  miner_core (pipelined engine)
  ┌──────────────────────────────────────────────────────────────────────────────┐
  │ job registers ─▶ qbtc_header ─▶ block1, block2                               │
  │                    │                                                         │
  │                    ▼                                                         │
  │            midstate_engine ── midstate, state11, W16/17/19/21/23 (job consts)│
  │            (one sha256_core,        │                                        │
  │             132 clocks per job)     ▼                                        │
  │ nonce_generator ─ nonce_lo ─▶ sha256_pipeline ─ prefix ─▶ target_comparator ─▶ found
  │   (+1 every clock)             block 2: rounds 11..63 (53 stages)            │
  │                                + chaining add (1 stage)                      │
  │                                block 3: rounds 0..63 (64 stages, K+W consts) │
  │                                + H0/H1 add (1 stage)       tail counter ─ nonce
  └──────────────────────────────────────────────────────────────────────────────┘
```

### Sequence of operation

1. When a JOB frame arrives, the job registers are loaded and the pipeline is flushed.
2. `midstate_engine` runs the iterative core twice. Pass 1: block 1 → midstate. Pass 2: runs block 2 and captures the state just before round 11 and W16, W17, W19, W21, W23. 132 clocks in total.
3. From then on one `nonce_lo` enters every clock, and from 119 clocks later one hash prefix leaves every clock.
4. If `prefix <= cmp_target`, the comparator pushes the nonce into the FIFO. Nonces do not travel down the pipeline; a tail counter that counts outputs recovers them.
5. When `nonce_lo` reaches `0xFFFFFFFF`, the core waits for the pipeline to drain (121 clocks), increments `nonce_hi` and reruns pass 2 only (66 clocks). That costs about 190 clocks every 2³² hashes, which is negligible.

### What the QBTC-specific structure saves **[measured]**

| | Generic pipeline | QBTC-specific | Difference |
|---|---|---|---|
| Round stages | 128 | 117 | rounds 0..10 of block 2 removed |
| Flip-flops | 106,242 | 51,063 | −52% |
| Cells (SKY130) | 413,001 | 280,292 | −32% |
| Cell area (SKY130) | 3.949 mm² | 2.381 mm² | **−39.7%** |
| Stage delay | 3.84 ns | 3.84 ns | same |

Where the savings come from: all of block 3's schedule registers and expansion logic, the registers of the nonce-independent schedule words in block 2, the chaining delay lines for digest words 2..7, and the nonce delay line.

The "generic pipeline" used for comparison is a two-compression structure that ignores the header layout entirely. A well-tuned Bitcoin SHA-256d pipeline would sit between the two.

## 4. Modules

| File | Role | Key points |
|---|---|---|
| `rtl/qbtc_pkg.sv` | SHA-256 functions, K constants, block-3 K+W constants | The constant tables are checked against the model by `scripts/check_consts.py` |
| `rtl/sha256_core.sv` | Iterative compression function | 66 clocks. A tap port that exposes intermediate state, a `restart` input that is accepted mid-computation, and `HOLD_CV=0` to drop the chaining-value copy |
| `rtl/qbtc_header.sv` | Header fields → message blocks | Wiring only. If the header layout changes, only this file changes |
| `rtl/midstate_engine.sv` | Per-job precomputation | The equivalent of `build_params()` in the CUDA miner |
| `rtl/sha256_pipeline.sv` | 117-stage pipeline | 119-clock latency |
| `rtl/nonce_generator.sv` | Nonce counter | 32/64-bit |
| `rtl/target_comparator.sv` | `prefix <= target` | Full 64-bit comparison |
| `rtl/miner_core.sv` | Pipelined engine | Includes upper-word rollover |
| `rtl/miner_core_iter.sv` | Iterative engine | 135 clocks per hash |
| `rtl/result_fifo.sv` | Result FIFO | Overflow flag |
| `rtl/uart_rx.sv`, `uart_tx.sv`, `host_uart.sv` | Host link | `docs/04` |
| `rtl/miner_top.sv` | Top level | N cores, per-core nonce offset |
| `bench/` | For comparison and measurement | Not part of the miner |

## 5. Next optimization candidates (not done yet)

With correctness verified, these can now be attempted. Every effect below is an **[estimate]** to be confirmed by synthesis.

| Item | Details | Expected |
|---|---|---|
| Adder structure | The worst path of a round is two 32-bit additions. Specify a CSA tree + parallel-prefix adder directly in RTL | Shorter stage delay. Likely the biggest win |
| K+W pre-addition | Add the next stage's `h + K + W` one stage early | One addition removed from the worst path |
| Delay lines | H0/H1 chaining values, 64 bits × 64 stages, plus valid bits | Absorbed into shift-register LUTs on FPGAs (Xilinx synthesis: FFs 56,880 → 39,057 **[measured]**). On an ASIC they can become latch arrays |
| Partial precomputation of round 11 | The `a11/e11` trick of the CUDA kernel | Saves one stage (about 1%) |
| Precomputed schedule partial sums | The `wc[]` trick of the CUDA kernel | Saves about 15 adders |
| Clock gating, low voltage | Power | Decide after power analysis |
| Latch-based pipeline | Two-phase latches instead of flip-flops | Large potential since 45% of the area is FFs, but hard to do in an open-source flow |

## 6. Differences from a Bitcoin ASIC

The structural comparison is in `docs/01`, section 7. From a design point of view: a Bitcoin pipeline needs two schedule circuits because the second compression has a variable message, while QBTC needs only one. With the same process and the same design effort, a QBTC core is smaller.
