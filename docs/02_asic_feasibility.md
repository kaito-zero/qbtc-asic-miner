# 02. ASIC feasibility

The conclusions first.

| Question | Answer |
|---|---|
| Can a QBTC-specific ASIC be built? | **Yes.** The PoW is plain SHA-256 and uses no memory. The RTL already works and is verified against the real genesis block |
| Can an individual get a real chip made? | **Yes.** 130/180 nm open-PDK shuttles are open to individuals (roughly €1,000–$15,000, 5–6 months) |
| Would that chip be economically competitive? | **Not as a 130 nm shuttle chip.** It should beat old GPUs on energy, but its purchase cost per hash is likely higher than a current GPU's |
| The biggest risk | **A change to the PoW or header rules.** The chip is fixed to the header layout and becomes useless if the rules change |

Measured and estimated values are kept apart below. **[measured]** means obtained by running the tools in this project, **[public]** means an external figure with a source, **[estimate]** means calculated or inferred.

## 1. Technical feasibility

- Algorithm: only the SHA-256 compression function, i.e. 32-bit additions, rotations and logic operations. There is no memory dependence (as in scrypt or RandomX), which makes it the best possible fit for an ASIC.
- The header layout helps an ASIC. Block 3 is constant, so the whole message schedule of the second compression disappears. **[measured]** 39.7% less cell area than a generic pipeline with the same function (SKY130 mapping, 3.949 → 2.381 mm²).
- Existing Bitcoin ASICs appear structurally unable to hash this header (`docs/01`, section 7, **[estimate]**). If so, QBTC's current competition is GPUs.

## 2. Current measurements

SKY130 (sky130_fd_sc_hd, typical 1.8 V 25 °C), Yosys 0.33 + ABC, **before place and route**.

| Block | Cells | Flip-flops | Cell area | Register-to-register logic delay |
|---|---|---|---|---|
| Iterative mining core `miner_core_iter` | 15,893 | 1,951 | 0.108 mm² | 3.69 ns |
| Pipelined mining core `miner_core` | 287,311 | 55,014 | 2.435 mm² | 3.90 ns |
| Top level (one pipelined core + UART) | 295,559 | 56,880 | 2.536 mm² | 4.07 ns |

- The 3.9 ns delay assumes zero wire delay, no clock tree and the typical corner. The naive 256 MHz it implies is an **upper bound**; after place and route it will be clearly lower. By how much has not been measured for the pipelined core yet.
- The pipelined core produces one hash per clock, so its hashrate equals its clock frequency.
- The iterative core has been taken through place and route for Tiny Tapeout (`asic/tinytapeout/README.md`): about 86 MHz at the typical corner, about 44 MHz at the slow corner.
- Full tables and raw reports: `asic/reports/SUMMARY.md`, `asic/reports/*.rpt`.

## 3. What to expect at 130 nm

Old 130 nm Bitcoin ASICs are a realistic reference point.

| Chip | Process | Die | Hashrate | Efficiency | Source |
|---|---|---|---|---|---|
| ASICMiner BE100 (Block Erupter, 2012–13) | 130 nm | 4.66 × 4.66 mm | 336 MH/s (SHA-256d) | about 130 MH/J (2.55 W USB stick) | **[public]** Bitcoin Wiki |
| Avalon gen 1 | 110 nm | 16.13 mm² | about 275–282 MH/s | — | **[public]** Bitcoin Wiki, bitcointalk |

So a 130 nm chip built by a professional team managed **0.34 GH/s on a die of about 22 mm², about 7.5 J/GH**. At 117 rounds per hash, QBTC is about as much work as SHA-256d (about 125 rounds).

Putting this project's numbers on the same scale **[estimate]**:

- One pipelined core is 2.4 mm² of cells, about 4.9 mm² at 50% placement density.
- The chipIgnite (Caravel) user area is about 10 mm², so one or two cores.
- Assuming 100–150 MHz after routing, that is 0.1–0.3 GH/s per chip, the same order as the BE100.
- Power: the BE100 ran its core at 1.05 V and reached about 6–8 J/GH. SKY130 standard cells are a 1.8 V process, so the same work costs (1.8/1.05)² ≈ 2.9× the energy. Without lowering the voltage this could be **about 20 J/GH, several watts per chip**. Whether the Caravel package and power grid can handle that needs separate checking. **No power analysis has been done for the pipelined chip yet.**

## 4. The competition is GPUs

| Device | QBTC hashrate | Power | Energy | Purchase cost per GH/s | Basis |
|---|---|---|---|---|---|
| GTX 1060 3GB | 0.785 GH/s | 120 W | about 153 J/GH | — | **[public]** measured, `docs/GPU_MINING.md` in the QBTC repository |
| RTX 4090 | about 10 GH/s | about 450 W | about 45 J/GH | about $200 | **[estimate]** hashcat SHA2-256 at 22.1 GH/s **[public]**, scaled by the round ratio (117/64). Not measured with a QBTC kernel |
| One SKY130 shuttle chip | 0.1–0.3 GH/s | several W | about 8–20 J/GH | $500–1,500 | **[estimate]** section 3. chipIgnite $14,950 for 100 chips **[public]** |
| FPGA (Arty A7-100T, one core) | 1 MH/s per MHz of clock | several W (not measured) | — | $1,500 or more (board $299, assuming 100–200 MHz) | Frequency known only after place and route. `docs/07` |

How to read it

- **Against a GTX 1060:** a shuttle chip should be several times more energy efficient.
- **Against a current GPU:** similar or slightly better energy, but 2–7× worse purchase cost per hash. A GPU can be resold; a chip cannot.
- So **a 130 nm shuttle ASIC is worth it as a demonstration ("a working QBTC-specific chip exists"), not as an investment for mining income.**

Scale against the network **[estimate]**: the network hashrate is estimated at tens to hundreds of GH/s (`docs/01`, section 9, large error). Even 100 working chips would be 10–30 GH/s. That is a meaningful share at today's size, but it would quickly be diluted if the "hashrate surge" mentioned in the QBTC README continues.

## 5. Distance to a commercially competitive ASIC

| | Demonstration (this project's route) | Commercial |
|---|---|---|
| Process | 130–180 nm open PDK | 28 nm or below, realistically 7–5 nm |
| Design style | Standard cells + open-source automatic place and route | Full-custom datapath, latch-based pipeline, low-voltage operation |
| Tools | Yosys, OpenROAD (free) | Commercial EDA (hundreds of thousands of dollars per year and up) |
| Fabrication cost | €1,000–$15,000 | Millions of dollars for masks alone |
| Energy efficiency | about 10–20 J/GH **[estimate]** | Current Bitcoin machines 0.01–0.02 J/GH **[public]**, about 1,000× apart |
| Around the chip | QFN package, evaluation board | Dedicated hash boards, multi-kW power and cooling, firmware |

Moving the same RTL to a leading-edge process is a capital problem, not a design problem. If the coin ever became valuable enough to justify that capital, the first to do it would most likely be an existing Bitcoin ASIC maker.

## 6. Risks

| Risk | Details | Mitigation |
|---|---|---|
| **PoW change** | `kmac256.rs` contains a KMAC hash "to differentiate from standard SHA-256 ASICs" as dead code, a sign the developers have considered countering ASICs | Check the position of the developers and the community before tape-out. Up to the FPGA stage, the loss is limited to the price of a board |
| **Header or consensus change** | There have already been several hard forks. Moving a single field makes the chip useless | The header layout is kept in one file, `qbtc_header.sv`. An FPGA can be re-synthesized; an ASIC cannot |
| Design errors | A chip cannot be fixed after it arrives | Three-way verification (reference model, two simulators, netlist), and FPGA validation first, without exception |
| Missing timing or power targets | Frequency and power after routing are unknown for the pipelined core | No performance promises before an OpenROAD place-and-route run and power report |
| Schedule | 5–6 months from shuttle deadline to chip delivery | Difficulty and price change in the meantime |
| Profitability | Depends on coin price, difficulty and electricity cost | This document is not investment advice. Use the numbers only as inputs for your own judgment |

## 7. Recommendations

1. **Going as far as an FPGA is clearly worthwhile.** It costs one board, and the RTL, host software and verification all carry over to the ASIC stage.
2. **Take the cheapest route to a first ASIC.** Put the iterative core on Tiny Tapeout and get "my own chip that computes QBTC hashes" first (about €1,100 + board, `docs/08`).
3. **Decide on a chipIgnite or wafer.space run of the pipelined core** only after an FPGA has earned real pool shares, and after checking the PoW-change risk.
