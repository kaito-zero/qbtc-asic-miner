#!/usr/bin/env bash
# Run the complete verification suite and write simulation/logs/test_report.txt.
#
#   scripts/run_tests.sh            everything
#   scripts/run_tests.sh --quick    skip the slowest Icarus run (2-core top level)
#
# Environment:
#   QBTC_UPSTREAM=/path/to/quantum-btc   enables the cross-check against the node's
#                                        own CUDA kernel math (compiled for the CPU)
#   SIMS="icarus verilator"              simulators to use (default: both if installed)
#
# Exit code is non-zero if any step fails.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

QUICK=0
[ "${1:-}" = "--quick" ] && QUICK=1

BUILD=simulation/build
LOGS=simulation/logs
VEC=simulation/vectors
mkdir -p "$BUILD" "$LOGS" "$VEC"

SIMS="${SIMS:-}"
if [ -z "$SIMS" ]; then
  command -v iverilog  >/dev/null 2>&1 && SIMS="$SIMS icarus"
  command -v verilator >/dev/null 2>&1 && SIMS="$SIMS verilator"
fi

REPORT="$LOGS/test_report.txt"
: > "$REPORT"
PASS=0; FAIL=0; SKIP=0

note() { echo "$*" | tee -a "$REPORT"; }

# record <name> <status> <detail>
record() {
  printf '%-44s %-5s %s\n' "$1" "$2" "$3" | tee -a "$REPORT"
  case "$2" in PASS) PASS=$((PASS + 1));; FAIL) FAIL=$((FAIL + 1));; *) SKIP=$((SKIP + 1));; esac
}

# step <name> <command...> : passes when the command exits 0
step() {
  local name="$1"; shift
  local log="$LOGS/$name.log"
  local t0=$SECONDS
  if "$@" > "$log" 2>&1; then
    record "$name" PASS "$(tail -n 1 "$log" | cut -c1-90) ($((SECONDS - t0)) s)"
  else
    record "$name" FAIL "see $log"
  fi
}

# sim_check <name> <log> <t0> : a simulation passes only with an explicit PASS line
sim_check() {
  local name="$1" log="$2" t0="$3"
  if grep -q "TB_RESULT: PASS" "$log" && ! grep -qE "TB_RESULT: FAIL|FAIL" "$log"; then
    record "$name" PASS "$(grep 'TB_RESULT' "$log" | sed 's/TB_RESULT: PASS //' | cut -c1-80) ($((SECONDS - t0)) s)"
  else
    record "$name" FAIL "see $log"
  fi
}

# icarus <name> <tb> [extra iverilog args...]
icarus() {
  local name="icarus_$1" tb="$2"; shift 2
  local log="$LOGS/$name.log" t0=$SECONDS
  { iverilog -g2012 -I "$VEC" -s "$tb" -o "$BUILD/$name.vvp" "$@" -f rtl/files.f \
      bench/sha256_pipeline_naive.sv "testbench/$tb.sv" && vvp -n "$BUILD/$name.vvp"; } > "$log" 2>&1
  sim_check "$name" "$log" "$t0"
}

# verilate <name> <tb> [extra verilator args...]
verilate() {
  local name="verilator_$1" tb="$2"; shift 2
  local log="$LOGS/$name.log" t0=$SECONDS
  rm -rf "$BUILD/$name"
  { verilator --binary --timing -j 2 -Wno-fatal -Wno-TIMESCALEMOD --top-module "$tb" \
      -I"$VEC" "$@" -f rtl/files.f bench/sha256_pipeline_naive.sv "testbench/$tb.sv" \
      --Mdir "$BUILD/$name" -o sim && "$BUILD/$name/sim"; } > "$log" 2>&1
  sim_check "$name" "$log" "$t0"
}

note "QBTC ASIC Miner - verification report"
note "date      : $(date -u '+%Y-%m-%d %H:%M:%S UTC')"
note "python    : $(python3 --version 2>&1)"
command -v iverilog  >/dev/null 2>&1 && note "icarus    : $(iverilog -V 2>&1 | head -n 1)"
command -v verilator >/dev/null 2>&1 && note "verilator : $(verilator --version 2>&1)"
command -v yosys     >/dev/null 2>&1 && note "yosys     : $(yosys -V 2>&1)"
note "simulators: $SIMS"
note "----------------------------------------------------------------------------------"

# ---- software model -------------------------------------------------------
step model_selftest python3 model/qbtc_ref.py
step rtl_constants  python3 scripts/check_consts.py

CU="${QBTC_UPSTREAM:-}/cuda/qbtc_sha256_miner.cu"
if [ -n "${QBTC_UPSTREAM:-}" ] && [ -f "$CU" ]; then
  cuda_ref() {
    awk '/^\/\/ Per-device state\./{exit} {print}' "$CU" > "$BUILD/qbtc_kernel_part.inc" &&
    g++ -std=c++17 -O2 -Wno-unknown-pragmas -I "$BUILD" -o "$BUILD/cuda_cpu_harness" \
        model/cuda_ref/cuda_cpu_harness.cpp &&
    python3 scripts/check_cuda_ref.py "$BUILD/cuda_cpu_harness" 5000
  }
  step cuda_kernel_crosscheck cuda_ref
else
  record cuda_kernel_crosscheck SKIP "set QBTC_UPSTREAM=<quantum-btc checkout> to enable"
fi

step gen_vectors python3 scripts/gen_vectors.py

# ---- lint ------------------------------------------------------------------
if command -v verilator >/dev/null 2>&1; then
  step lint_pipeline  verilator --lint-only -Wall --top-module miner_top -GENGINE=1 -GNUM_CORES=2 -f rtl/files.f
  step lint_iterative verilator --lint-only -Wall --top-module miner_top -GENGINE=0 -GNUM_CORES=2 -f rtl/files.f
fi

# ---- simulation ------------------------------------------------------------
for sim in $SIMS; do
  case "$sim" in
    icarus)
      icarus sha256_core         tb_sha256_core
      icarus header_hash         tb_header_hash
      icarus pipeline            tb_sha256_pipeline
      icarus pipeline_naive      tb_sha256_pipeline -DNAIVE
      icarus miner_core_pipe     tb_miner_core
      icarus miner_core_iter     tb_miner_core -DITER
      icarus miner_core_iter_preempt tb_miner_core -DITER -DPREEMPT
      icarus top_iter_1core      tb_miner_top -DTB_ENGINE=0 -DTB_CORES=1
      icarus top_pipe_1core      tb_miner_top -DTB_ENGINE=1 -DTB_CORES=1
      if [ "$QUICK" = 0 ]; then
        icarus top_pipe_2core    tb_miner_top -DTB_ENGINE=1 -DTB_CORES=2
      else
        record icarus_top_pipe_2core SKIP "--quick"
      fi
      ;;
    verilator)
      verilate sha256_core       tb_sha256_core
      verilate header_hash       tb_header_hash
      verilate pipeline          tb_sha256_pipeline
      verilate pipeline_naive    tb_sha256_pipeline -DNAIVE
      verilate miner_core_pipe   tb_miner_core
      verilate miner_core_iter   tb_miner_core -DITER
      verilate miner_core_iter_preempt tb_miner_core -DITER -DPREEMPT
      verilate miner_core_pipe_preempt tb_miner_core -DPREEMPT
      verilate miner_core_long   tb_miner_core -DLONG
      verilate top_iter_1core    tb_miner_top -DTB_ENGINE=0 -DTB_CORES=1
      verilate top_pipe_1core    tb_miner_top -DTB_ENGINE=1 -DTB_CORES=1
      verilate top_pipe_2core    tb_miner_top -DTB_ENGINE=1 -DTB_CORES=2
      verilate top_iter_3core    tb_miner_top -DTB_ENGINE=0 -DTB_CORES=3
      ;;
  esac
done

# ---- host software ---------------------------------------------------------
step tt_rtl_in_sync bash asic/tinytapeout/sync_rtl.sh --check
step host_software python3 host/test_host.py

# Native multi-threaded CPU miner (Rust): built here, checked against the model.
if command -v cargo >/dev/null 2>&1; then
  step native_build cargo build --release --manifest-path native/softminer/Cargo.toml
  step native_vs_model python3 host/test_native.py
else
  record native_vs_model SKIP "install Rust (https://rustup.rs) to enable"
fi

# Real host code against the RTL through the simulated UART pins.
if python3 -c "import cocotb" >/dev/null 2>&1 && command -v iverilog >/dev/null 2>&1; then
  cocotb_link() { python3 testbench/cocotb/run_cocotb.py 2>&1 | grep -E "cocotb host link|re-hash" ; test "${PIPESTATUS[0]}" = 0; }
  step cocotb_host_vs_rtl cocotb_link
else
  record cocotb_host_vs_rtl SKIP "pip install cocotb to enable"
fi

note "----------------------------------------------------------------------------------"
note "passed: $PASS   failed: $FAIL   skipped: $SKIP"
[ "$FAIL" = 0 ]
