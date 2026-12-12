# 06. Development environment and how to run things

Every tool here is free and open source. No hardware purchase is needed up to this stage.

## 1. Versions used for verification

| Tool | Version | Purpose | Software analogy |
|---|---|---|---|
| Icarus Verilog | 12.0 | Simulator (interpreted) | Debug build: slow but runs immediately |
| Verilator | 5.020 | Simulator (compiles RTL to C++), lint | Release build + static analyser |
| Yosys | 0.33 | Logic synthesis | Compiler: turns RTL into a list of gates (a netlist) |
| cocotb | 2.1.0 | Testbenches written in Python | Driving hardware from pytest |
| GTKWave | any | Waveform viewer | A time-travel debugger for every signal |
| Python | 3.10 or later | Reference model, vector generation, host software | |

The three tools support different subsets of SystemVerilog. The RTL uses only constructs all three accept (details in `docs/05_verification.md`, section 4).

## 2. Installation

### Windows: WSL2 + Ubuntu 24.04 (recommended)

The Ubuntu 24.04 package versions match the table above exactly.

```powershell
# PowerShell (administrator)
wsl --install -d Ubuntu-24.04
```

```bash
# Ubuntu shell
sudo apt update
sudo apt install -y build-essential git make python3 python3-pip python3-venv \
                    iverilog verilator yosys gtkwave

python3 -m venv ~/qbtc-venv && source ~/qbtc-venv/bin/activate
pip install cocotb pyserial

# Rust (to build the CPU miner in native/softminer)
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
```

To use it directly on Windows, install Rust with the installer from <https://rustup.rs> and build in PowerShell with
`cargo build --release --manifest-path native\softminer\Cargo.toml`.

A folder such as `D:\qbtc-asic-miner` appears in WSL as `/mnt/d/qbtc-asic-miner`. File I/O on Windows drives is slow, so if you run simulations often, copy the tree to the Linux side (`cp -r /mnt/d/qbtc-asic-miner ~/`) and work there.

### Alternative: OSS CAD Suite (native Windows / Linux / macOS)

Ships Yosys, nextpnr, Icarus, Verilator, GTKWave, cocotb and openFPGALoader in one bundle. Convenient once nextpnr is needed at the FPGA stage.

- Download: <https://github.com/YosysHQ/oss-cad-suite-build/releases>
- Linux/macOS: unpack and `source oss-cad-suite/environment`
- Windows: unpack and run `start.bat`

The bundle has newer versions than the table above. The tests should still pass, but only the versions in the table have been verified for this project. The `Makefile` and shell scripts assume bash, so native Windows needs Git Bash or MSYS2.

### Needed later for the ASIC stage (no need to install now)

| Tool | Purpose |
|---|---|
| LibreLane (successor of OpenLane) | Full RTL → GDSII flow; runs OpenROAD, Magic, KLayout and Netgen together |
| PDKs: sky130A, gf180mcuD, ihp-sg13g2 | Process data |

Follow the Nix / Docker / AppImage instructions in the official documentation (<https://librelane.readthedocs.io>). On Windows, Docker inside WSL2 is the simplest. The exact commands used for the Tiny Tapeout chip are in `asic/tinytapeout/README.md`.

## 3. Running

```bash
cd qbtc-asic-miner

bash scripts/run_tests.sh           # full verification: model, lint, Icarus, Verilator, host, cocotb
bash scripts/run_tests.sh --quick   # without the single slowest Icarus run
bash scripts/gls.sh iterative       # the same tests on the synthesized gate-level netlist
bash scripts/gls.sh pipeline        # the pipelined core on a word-level netlist
```

The `Makefile` wraps the same scripts:

```bash
make test      # = bash scripts/run_tests.sh
make lint      # Verilator lint only
make synth     # Yosys synthesis reports (technology-independent gate counts)
make wave      # iterative core waveform → gtkwave simulation/build/tb_miner_core.vcd
```

To also cross-check against the node's CUDA kernel math, point the scripts at a checkout of the QBTC repository:

```bash
git clone https://github.com/Q-Jack-core/quantum-btc ~/quantum-btc
QBTC_UPSTREAM=~/quantum-btc bash scripts/run_tests.sh
```

Results go to `simulation/logs/test_report.txt`; individual logs are `<name>.log` in the same folder.

### Running a single test

```bash
# Icarus
iverilog -g2012 -I simulation/vectors -s tb_miner_core -o /tmp/t.vvp \
    -f rtl/files.f bench/sha256_pipeline_naive.sv testbench/tb_miner_core.sv && vvp -n /tmp/t.vvp

# Verilator
verilator --binary --timing -Wno-fatal --top-module tb_miner_core -Isimulation/vectors \
    -f rtl/files.f bench/sha256_pipeline_naive.sv testbench/tb_miner_core.sv --Mdir /tmp/vl -o sim && /tmp/vl/sim
```

Optional macros: `-DITER` (iterative engine), `-DLONG` (ranges of 100k+ nonces, Verilator recommended), `-DPREEMPT` (load each job over a running one), `-DNAIVE` (generic pipeline for comparison), `-DTB_ENGINE=0|1 -DTB_CORES=n` (top-level test).

### Synthesis

```bash
scripts/synth.sh miner_core generic                        # technology-independent gate count
RECIPE=speed scripts/synth.sh miner_core <liberty file>    # standard-cell mapping + area + delay
scripts/timing_estimate.sh <liberty file>                  # delay of one pipeline stage
scripts/fpga_resources.sh ecp5 1                           # FPGA LUT/FF counts
```

Liberty files come with the PDKs. Before installing a PDK you can take just the timing libraries from `flow/platforms/<process>/lib/` in the OpenROAD-flow-scripts repository (the reports in this project were made that way).

## 4. Common problems

| Symptom | Cause / fix |
|---|---|
| `vectors.svh` missing | Run `python3 scripts/gen_vectors.py` first. `run_tests.sh` does this automatically |
| Icarus is slow on the pipeline tests | Expected. It is an interpreter and manages a few hundred clocks per second on a 50k-FF design. Run long tests with Verilator |
| cocotb: `Unable to accurately represent 10(ns)` | The RTL has no `timescale`. `run_cocotb.py` passes `timescale=("1ns","1ps")` to fix this |
| Verilator reports a comment as an error | Comments starting with `// Verilator ...` are parsed as directives. Do not start a comment with that word |
| Out of memory in gate-level simulation | Building the gate-level netlist of the pipelined core (about 260k gates) with Verilator needs more than 8 GB. Use the default word-level netlist |
