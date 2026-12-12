#!/usr/bin/env bash
# Netlist simulation: synthesise a miner core with Yosys, then run the normal
# system testbench on what Yosys produced instead of on the RTL.
#
#   scripts/gls.sh iterative            miner_core_iter, gate-level netlist
#   scripts/gls.sh pipeline             miner_core, word-level netlist (default)
#   GLS_LEVEL=gates scripts/gls.sh pipeline
#                                       miner_core, gate-level netlist
#                                       (~260k gates: needs >8 GB RAM with Verilator,
#                                        or hours with Icarus)
#
# Why this exists: simulators and the synthesis tool each have their own
# SystemVerilog front end. During development Yosys silently mis-elaborated a
# construct that both simulators accepted (see docs/05_verification.md).
# Running the same vectors on the synthesised netlist catches that class of
# problem. "word-level" stops Yosys before the mapping to single gates; it
# covers the front end, elaboration and coarse optimisation, which is where
# such mismatches come from, at a fraction of the simulation cost.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

case "${1:-pipeline}" in
  pipeline)  TOP=miner_core;      DEF="";       LEVEL="${GLS_LEVEL:-word}" ;;
  iterative) TOP=miner_core_iter; DEF="-DITER"; LEVEL="${GLS_LEVEL:-gates}" ;;
  *) echo "usage: $0 pipeline|iterative" >&2; exit 2 ;;
esac

BUILD=simulation/build
LOGS=simulation/logs
mkdir -p "$BUILD/synth" "$LOGS"
NET="$BUILD/${TOP}_${LEVEL}.v"
LOG="$LOGS/gls_${TOP}_${LEVEL}.log"
FILES="$(tr '\n' ' ' < rtl/files.f)"

echo "synthesising $TOP ($LEVEL-level netlist) ..."
if [ "$LEVEL" = gates ]; then
  NETLIST="$NET" TAG=gls REPORT_DIR="$BUILD/synth" bash scripts/synth.sh "$TOP" generic
  EXPR="-noexpr"
else
  yosys -q -l "$BUILD/synth/${TOP}_word.log" -p "
    read_verilog -sv $FILES
    hierarchy -check -top $TOP
    proc
    flatten
    opt_expr
    opt_clean
    opt -nodffe -nosdff
    wreduce
    opt
    opt_clean -purge
    write_verilog -noattr $NET"
  if grep -qiE "^ERROR|is implicitly declared" "$BUILD/synth/${TOP}_word.log"; then
    echo "synthesis log contains errors or implicit declarations" >&2; exit 1
  fi
fi

# Behavioural models of Yosys' internal cell types.
DATDIR=""
for d in "$(yosys-config --datdir 2>/dev/null || true)" /usr/share/yosys /usr/local/share/yosys \
         "$(dirname "$(command -v yosys)")/../share/yosys"; do
  if [ -n "$d" ] && [ -f "$d/simcells.v" ]; then DATDIR="$d"; break; fi
done
[ -n "$DATDIR" ] || { echo "yosys data directory (simcells.v) not found" >&2; exit 1; }

# Two runs on the same netlist: the normal job sequence, and PREEMPT, where
# every job is loaded on top of a running decoy job (exercises the restart path
# of the iterative core and the flush path of the pipeline).
run_tb () {  # $1 = log suffix, remaining arguments = extra defines
  local tag="$1"; shift
  local mdir="$BUILD/gls_${TOP}_${LEVEL}${tag}"
  local log="$LOGS/gls_${TOP}_${LEVEL}${tag}.log"
  echo "simulating $NET ($(wc -l < "$NET") lines) ${*:-} ..."
  rm -rf "$mdir"
  verilator --binary --timing -j 2 -Wno-fatal -Wno-TIMESCALEMOD --top-module tb_miner_core \
    -Isimulation/vectors $DEF "$@" "$DATDIR/simcells.v" "$NET" rtl/qbtc_pkg.sv testbench/tb_miner_core.sv \
    --Mdir "$mdir" -o sim > "${mdir}_build.log" 2>&1
  "$mdir/sim" | tee "$log" | grep -E "TB_RESULT|FAIL" || true
  grep -q "TB_RESULT: PASS" "$log"
}
run_tb ""
run_tb "_preempt" -DPREEMPT
