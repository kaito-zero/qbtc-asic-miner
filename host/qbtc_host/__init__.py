"""Host-side software for the QBTC miner hardware (FPGA or ASIC)."""
import os
import sys

# The header layout and hashing rules live in exactly one place: model/qbtc_ref.py.
_MODEL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "model")
if _MODEL not in sys.path:
    sys.path.insert(0, _MODEL)
