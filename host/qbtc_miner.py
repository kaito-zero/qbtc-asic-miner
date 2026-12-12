#!/usr/bin/env python3
"""
QBTC hardware miner - host program.

Examples
  # no hardware: multi-threaded native CPU miner (build it first, see native/README.md)
  python host/qbtc_miner.py --native --pool HOST:PORT --address qbtc1...

  # no hardware, no build: slow pure-Python miner (protocol tests only)
  python host/qbtc_miner.py --sim --pool HOST:PORT --address qbtc1...

  # FPGA board on a serial port, pool mining
  python host/qbtc_miner.py --port COM5 --pool HOST:PORT --address qbtc1...

  # FPGA board, solo mining against your own node (start with a local/test network)
  python host/qbtc_miner.py --port /dev/ttyUSB1 --node http://127.0.0.1:12001 --address qbtc1...

  # slow hardware on real jobs: also report (and re-check on the host) everything
  # below an easier local target; only real shares go to the pool
  python host/qbtc_miner.py --port COM5 --pool HOST:PORT --address qbtc1... --check-target 0x0000ffffffffffff
"""
import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from qbtc_host.device import MinerDevice, ProcessLink, SerialLink  # noqa: E402
from qbtc_host.miner import Miner                     # noqa: E402
from qbtc_host.softminer import SoftMiner             # noqa: E402
from qbtc_host.work import NodeSource, StratumSource  # noqa: E402


DEFAULT_NATIVE = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "native", "softminer", "target", "release",
    "qbtc-softminer" + (".exe" if os.name == "nt" else ""))

ENGINES = {0: "iterative", 1: "pipelined", 2: "native software"}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    dev = ap.add_mutually_exclusive_group(required=True)
    dev.add_argument("--port", help="serial port of the miner (COM5, /dev/ttyUSB1, ...)")
    dev.add_argument("--sim", action="store_true", help="use the built-in (slow) Python software miner")
    dev.add_argument("--native", nargs="?", const=DEFAULT_NATIVE, metavar="PATH",
                     help="use the native multi-threaded CPU miner "
                          "(default: native/softminer/target/release/qbtc-softminer)")
    ap.add_argument("--threads", type=int, default=0,
                    help="worker threads for --native (default: all CPU threads)")
    ap.add_argument("--check-target", type=lambda v: int(v, 0), default=None, metavar="HEX",
                    help="also report and re-check results below this easier target "
                         "(hardware bring-up); they are counted, not submitted")
    ap.add_argument("--baud", type=int, default=115200)
    src = ap.add_mutually_exclusive_group(required=True)
    src.add_argument("--pool", metavar="HOST:PORT", help="qbtc-stratum-v1 pool")
    src.add_argument("--node", metavar="URL", help="node REST API, e.g. http://127.0.0.1:12001")
    ap.add_argument("--address", required=True, help="payout address (qbtc1...)")
    ap.add_argument("--seconds", type=float, default=None, help="stop after this many seconds")
    args = ap.parse_args()

    if args.sim:
        link = SoftMiner()
    elif args.native:
        if not os.path.isfile(args.native):
            ap.error("native miner not found at %s - build it with: "
                     "cargo build --release --manifest-path native/softminer/Cargo.toml" % args.native)
        link = ProcessLink([args.native] + (["--threads", str(args.threads)] if args.threads else []))
    else:
        link = SerialLink(args.port, args.baud)
    device = MinerDevice(link)
    info = device.ping()
    print("device: protocol v%d, %s engine, %d core(s)"
          % (info.version, ENGINES.get(info.engine, "unknown"), info.cores))

    if args.pool:
        host, port = args.pool.rsplit(":", 1)
        source = StratumSource(host, int(port), args.address)
    else:
        source = NodeSource(args.node, args.address)

    miner = Miner(device, source, check_target=args.check_target)
    try:
        miner.run(seconds=args.seconds)
    except KeyboardInterrupt:
        pass
    finally:
        source.close()
        link.close()
    print("shares %d, blocks %d, stale %d, hardware errors %d, accepted %d, rejected %d%s"
          % (miner.shares, miner.blocks, miner.stale, miner.hw_errors,
             source.accepted, source.rejected,
             "" if args.check_target is None else ", checked %d" % miner.checked))
    return 0


if __name__ == "__main__":
    sys.exit(main())
