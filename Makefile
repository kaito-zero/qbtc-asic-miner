# QBTC ASIC Miner - convenience targets (Linux / WSL2 / macOS).
#
#   make test         full verification suite (model, lint, Icarus, Verilator, host, cocotb)
#   make quick        same without the slowest Icarus run
#   make lint         Verilator lint only
#   make vectors      regenerate test vectors from the reference model
#   make gls          netlist simulation of both miner cores
#   make synth        technology-independent synthesis reports
#   make synth-sky130 SKY130_LIB=/path/to/sky130_fd_sc_hd__tt_025C_1v80.lib
#   make wave         iterative core test with a VCD dump for GTKWave
#
# Every target is a thin wrapper; the scripts in scripts/ can be run directly
# with bash as well. Set QBTC_UPSTREAM=/path/to/quantum-btc to include the
# cross-check against the node's CUDA kernel math.

SHELL := /bin/bash

.PHONY: test quick lint vectors gls synth synth-sky130 wave clean

test:
	bash scripts/run_tests.sh

quick:
	bash scripts/run_tests.sh --quick

lint:
	verilator --lint-only -Wall --top-module miner_top -GENGINE=1 -GNUM_CORES=2 -f rtl/files.f
	verilator --lint-only -Wall --top-module miner_top -GENGINE=0 -GNUM_CORES=2 -f rtl/files.f

vectors:
	python3 scripts/gen_vectors.py

gls:
	bash scripts/gls.sh iterative
	bash scripts/gls.sh pipeline

synth:
	bash scripts/synth.sh sha256_core generic
	bash scripts/synth.sh miner_core_iter generic
	bash scripts/synth.sh sha256_pipeline generic
	bash scripts/synth.sh miner_core generic
	EXTRA_SV=bench/sha256_pipeline_naive.sv bash scripts/synth.sh sha256_pipeline_naive generic

synth-sky130: export RECIPE = speed
synth-sky130:
	@test -n "$(SKY130_LIB)" || (echo "set SKY130_LIB=<liberty file>"; exit 1)
	bash scripts/synth.sh sha256_core $(SKY130_LIB)
	bash scripts/synth.sh miner_core_iter $(SKY130_LIB)
	bash scripts/synth.sh sha256_pipeline $(SKY130_LIB)
	bash scripts/synth.sh miner_core $(SKY130_LIB)

wave:
	mkdir -p simulation/build
	iverilog -g2012 -DITER -DDUMP_VCD -I simulation/vectors -s tb_miner_core \
	  -o simulation/build/wave.vvp -f rtl/files.f testbench/tb_miner_core.sv
	vvp -n simulation/build/wave.vvp | tail -n 3
	@echo "view with: gtkwave simulation/build/tb_miner_core.vcd"

clean:
	rm -rf simulation/build simulation/logs
