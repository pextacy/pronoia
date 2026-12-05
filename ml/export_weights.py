"""Emit src/nous/Weights.sol, ml/golden.json and ml/WEIGHTS_HASH from ml/params_q12.json.

Packing: int16 big-endian, order W1[12][8] row-major, b1[12], W2[3][12], b2[3].
WEIGHTS_HASH = keccak256(packed bytes), identical to Weights.HASH on-chain.

golden.json holds feature vectors produced by the integer feature pipeline from a real swap
sequence plus the scripted demo sequences, with the exact logits nous_int computes; the Forge
parity test replays them through Nous.sol and requires equality (invariant I5).

golden.json["trace"] holds raw swaps (tick, size, liq, block, blockTimeMs; big ints as decimal
strings) with the expected Features.step output, ok flag, raw class, logits and post-vote regime.
A row with "reset": true starts a fresh Features.State. test/NousParity.t.sol replays it through
Features.step + Nous.classify + Features.vote end to end.
"""
from __future__ import annotations

import csv
import json
import os

from Crypto.Hash import keccak

import nous_int as ni

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def pack(params):
    return b"".join(int(v).to_bytes(2, "big", signed=True) for v in params)


def k256(b: bytes) -> str:
    h = keccak.new(digest_bits=256)
    h.update(b)
    return "0x" + h.hexdigest()


def golden_vectors(params, n_real=96):
    vecs = []
    with open(os.path.join(HERE, "data", "swaps.csv")) as f:
        rows = list(csv.DictReader(f))
    st = ni.State()
    for r in rows[-(n_real + 1) :]:
        x = ni.step(st, int(r["tick"]), int(r["size_wei"]), int(r["liquidity"]), int(r["block"]), 12_000)
        if x is not None:
            vecs.append(x)
    # adversarial / edge vectors: clamps, zeros, extremes
    E = 16 * ni.ONE
    vecs += [
        [0] * 8,
        [81920, E, E, 40960, 8192, 163840, 4096, E],
        [-81920, E, E, 0, -8192, -163840, -4096, E],
        [4096, 4096, 4096, 4096, 4096, 4096, 4096, 4096],
        [-1, 1, 2, 3, -4, 5, -6, 7],
    ]
    out = []
    for x in vecs:
        cls, logits = ni.classify(params, x)
        out.append({"x": x, "logits": logits, "cls": cls})
    return out


# (first csv row, count): a real window with all three regimes and transitions, and one with
# frequent liquidity changes and same-block swaps.
REAL_WINDOWS = [(69350, 50), (91570, 15)]

# Replay-style simulated pool (1 s blocks): (tick, size, liq, dBlock). Crosses tick 0, clamps
# r at +-2000, zero sizes, zero/changing liquidity, same-block swaps, a dt>600 s gap, a burst.
SIM = [
    (40, 0, 5_000_000_000_000_000_000, 0),
    (38, 0, 5_000_000_000_000_000_000, 1),
    (-3, 2_000_000_000_000_000_000, 5_000_000_000_000_000_000, 1),
    (-5, 1_500_000_000_000_000_000, 5_000_000_000_000_000_000, 0),
    (-1, 900_000_000_000_000_000, 5_200_000_000_000_000_000, 4),
    (2, 1_100_000_000_000_000_000, 5_200_000_000_000_000_000, 6),
    (-150, 60_000_000_000_000_000_000, 5_200_000_000_000_000_000, 2),
    (-320, 80_000_000_000_000_000_000, 5_200_000_000_000_000_000, 2),
    (-500, 95_000_000_000_000_000_000, 4_000_000_000_000_000_000, 2),
    (-2900, 400_000_000_000_000_000_000, 4_000_000_000_000_000_000, 2),
    (-900, 300_000_000_000_000_000_000, 4_000_000_000_000_000_000, 0),
    (-3100, 500_000_000_000_000_000_000, 1_000_000_000_000_000_000, 1),
    (-3150, 0, 1_000_000_000_000_000_000, 1),
    (-3140, 1_000_000_000_000_000, 0, 3),
    (-3135, 2_000_000_000_000_000, 0, 5),
    (-3130, 1_500_000_000_000_000, 8_000_000_000_000_000_000, 7),
    (-3128, 1_200_000_000_000_000, 8_000_000_000_000_000_000, 6),
    (-3131, 1_300_000_000_000_000, 8_000_000_000_000_000_000, 5),
    (-3129, 1_100_000_000_000_000, 8_000_000_000_000_000_000, 8),
    (-3127, 1_000_000_000_000_000, 8_000_000_000_000_000_000, 700),
    (-3126, 1_000_000_000_000_000, 8_000_000_000_000_000_000, 6),
    (-3128, 900_000_000_000_000, 8_000_000_000_000_000_000, 7),
    (-3125, 950_000_000_000_000, 8_000_000_000_000_000_000, 5),
]


def golden_trace(params):
    segs = []
    with open(os.path.join(HERE, "data", "swaps.csv")) as f:
        rows = list(csv.DictReader(f))
    for start, n in REAL_WINDOWS:
        segs.append([(int(r["tick"]), int(r["size_wei"]), int(r["liquidity"]), int(r["block"]), 12_000)
                     for r in rows[start : start + n]])
    blk, sim = 5_000_000, []
    for tick, size, liq, db in SIM:
        blk += db
        sim.append((tick, size, liq, blk, 1_000))
    segs.append(sim)

    out = []
    for seg in segs:
        st = ni.State()
        for i, (tick, size, liq, block, bt) in enumerate(seg):
            x = ni.step(st, tick, size, liq, block, bt)
            ok = x is not None
            cls, logits = ni.classify(params, x) if ok else (0, [0, 0, 0])
            regime = ni.vote(st, cls) if ok else st.regime
            out.append({
                "reset": i == 0,
                "tick": str(tick), "size": str(size), "liq": str(liq),
                "block": str(block), "blockTimeMs": str(bt),
                "ok": ok, "x": x if ok else [0] * 8, "logits": logits, "cls": cls, "regime": regime,
            })
    return out


def main():
    params = json.load(open(os.path.join(HERE, "params_q12.json")))
    packed = pack(params)
    h = k256(packed)
    sol = f"""// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Weights
/// @notice GENERATED by ml/export_weights.py, do not edit. Nous MLP 8 -> 12 -> 3, int16 Q12,
///         big-endian, order W1[12][8], b1[12], W2[3][12], b2[3] ({len(params)} values).
///         Trained offline on real Uniswap v3 swaps (see ml/metrics.json).
library Weights {{
    bytes internal constant PACKED =
        hex"{packed.hex()}";
    /// @notice keccak256(PACKED), pinned in docs and checked by the test suite.
    bytes32 internal constant HASH = {h};
}}
"""
    open(os.path.join(ROOT, "src", "nous", "Weights.sol"), "w").write(sol)
    open(os.path.join(HERE, "WEIGHTS_HASH"), "w").write(h + "\n")
    json.dump({"weights_hash": h, "vectors": golden_vectors(params), "trace": golden_trace(params)}, open(os.path.join(HERE, "golden.json"), "w"))
    print("WEIGHTS_HASH", h)


if __name__ == "__main__":
    main()
