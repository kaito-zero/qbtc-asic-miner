# LibreLane configs (drafts)

The files in this folder are **drafts that have never been run**. The chip that has actually been taken through LibreLane is the Tiny Tapeout project in `asic/tinytapeout/`.

| File | Target |
|---|---|
| `qbtc_asic_iter.sv`, `config_iter.json` | One iterative core + UART. Small and quick, a first run to learn the flow |
| `qbtc_asic_pipe.sv`, `config_pipe.json` | One pipelined core + UART |

Both RTL wrappers have been checked with Yosys through elaboration and SKY130 mapping (they have the same contents as `miner_top`, so the `miner_top_*` numbers in `asic/reports` apply directly).

On a first run

1. Follow the installation guide in the LibreLane documentation (Nix / Docker / AppImage): <https://librelane.readthedocs.io>
2. Check the keys in `config_iter.json` against the LibreLane variable list. Only long-standing OpenLane-family keys are used here. The working config of the Tiny Tapeout chip (`asic/tinytapeout/project/src/config.json`) is a tested reference.
3. Start with the iterative core. In the reports, look at: worst post-routing slack (setup/hold), power, final area and density, DRC/LVS violation counts.
4. For the pipelined core, start at a 12 ns clock and 35% density, then tighten based on the slack.

Things to know

- Synthesis strategy: in this project's measurements the delay of one round stage varied between 13.3 ns and 3.4 ns depending on the ABC script (`docs/03`). Pick a delay-oriented strategy in LibreLane's synthesis strategy variable.
- The RTL uses SystemVerilog package functions. They are known to read correctly with Yosys `read_verilog -sv` (0.33 and 0.62). Check again if the flow uses a different front end.
- If the paths from the job constants (`midstate`, `block2`, `w16..w23`) to every pipeline stage show up as worst paths, consider multicycle constraints. These values do not change while mining.
- Expect hold-buffer problems on the first run; see `asic/tinytapeout/README.md`, section 4 for what worked on the Tiny Tapeout chip.
