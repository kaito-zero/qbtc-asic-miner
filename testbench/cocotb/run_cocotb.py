#!/usr/bin/env python3
"""
Run the cocotb host-link test with Icarus Verilog for both engines.

    pip install cocotb
    python testbench/cocotb/run_cocotb.py

(cocotb 2.x needs Verilator >= 5.036 for its Verilator backend, so Icarus is
used here.)
"""
import os
import sys

from cocotb_tools.runner import get_runner

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))


def main() -> int:
    with open(os.path.join(ROOT, "rtl", "files.f")) as f:
        sources = [os.path.join(ROOT, line.strip()) for line in f if line.strip()]
    failed = 0
    for engine in (0, 1):
        build_dir = os.path.join(ROOT, "simulation", "build", "cocotb_engine%d" % engine)
        runner = get_runner("icarus")
        runner.build(
            sources=sources,
            hdl_toplevel="miner_top",
            parameters={"CLK_HZ": 800, "BAUD": 100, "NUM_CORES": 1, "ENGINE": engine},
            build_args=["-g2012"],
            timescale=("1ns", "1ps"),     # the RTL carries no `timescale of its own
            build_dir=build_dir,
            always=True,
        )
        results = runner.test(
            hdl_toplevel="miner_top",
            test_module="test_host_link",
            test_dir=HERE,
            build_dir=build_dir,
            results_xml=os.path.join(build_dir, "results.xml"),
            extra_env={"QBTC_ENGINE": str(engine)},
        )
        with open(results) as f:
            xml = f.read()
        bad = xml.count("<failure") + xml.count("<error")
        print("cocotb host link, engine=%d: %s" % (engine, "PASS" if bad == 0 else "FAIL"))
        failed += bad
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
