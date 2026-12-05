"""Self-checks for the offline Nous pipeline. No pytest needed:

    ml/.venv/bin/python ml/test_nous.py

Exits nonzero on the first failing check group (all groups are run, failures are summarized).
Read-only: writes nothing (quantize.main() is NOT called, its logic is re-run in memory).
"""
from __future__ import annotations

import json
import os
import re
import sys
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)

import numpy as np  # noqa: E402

import nous_int as ni  # noqa: E402

INT16_MIN, INT16_MAX = -32768, 32767
CALM, VOLATILE, TOXIC = 0, 1, 2


def _load_params():
    return json.load(open(os.path.join(HERE, "params_q12.json")))


def _pack(params):
    return b"".join(int(v).to_bytes(2, "big", signed=True) for v in params)


def _keccak(b: bytes) -> str:
    from Crypto.Hash import keccak

    h = keccak.new(digest_bits=256)
    h.update(b)
    return "0x" + h.hexdigest()


# --------------------------------------------------------------------------------------------
# 1. tdiv == Solidity int256 `/` (truncate toward zero), all sign combinations
# --------------------------------------------------------------------------------------------
def test_tdiv():
    cases = [
        # (a, b, solidity a / b)
        (7, 2, 3),
        (-7, 2, -3),
        (7, -2, -3),
        (-7, -2, 3),
        (6, 3, 2),
        (-6, 3, -2),
        (6, -3, -2),
        (-6, -3, 2),
        (0, 5, 0),
        (0, -5, 0),
        (1, 4096, 0),
        (-1, 4096, 0),  # floor would give -1
        (-4095, 4096, 0),
        (-4097, 4096, -1),
        (4095, -4096, 0),
        (-819200, 100, -8192),
        (-204 * 100 - 1, 100, -204),
    ]
    for a, b, want in cases:
        got = ni.tdiv(a, b)
        assert got == want, f"tdiv({a},{b}) = {got}, Solidity gives {want}"
    # property check against the definition: q*b + r == a, |r| < |b|, sign(r) in {0, sign(a)}
    rng = np.random.default_rng(1)
    for _ in range(5000):
        a = int(rng.integers(-(1 << 40), 1 << 40))
        b = int(rng.integers(1, 1 << 20)) * (1 if rng.integers(2) else -1)
        q = ni.tdiv(a, b)
        r = a - q * b
        assert abs(r) < abs(b), (a, b, q)
        assert r == 0 or (r > 0) == (a > 0), f"remainder sign wrong for tdiv({a},{b})"
        assert q == int(a / b) or abs(a) > (1 << 52), (a, b)  # float trunc agrees in safe range
    # contrast with Python floor division and with `>>` (which floors, like Solidity SAR)
    assert (-7) // 2 == -4 and ni.tdiv(-7, 2) == -3
    assert (-1) >> 12 == -1, "Python >> must floor like Solidity int256 >>"


# --------------------------------------------------------------------------------------------
# 2. classify reproduces golden.json logits
# --------------------------------------------------------------------------------------------
def test_golden():
    g = json.load(open(os.path.join(HERE, "golden.json")))
    params = _load_params()
    vecs = g["vectors"]
    assert len(vecs) > 0
    classes = set()
    for i, v in enumerate(vecs):
        assert len(v["x"]) == ni.IN, f"vector {i} has {len(v['x'])} features"
        cls, logits = ni.classify(params, v["x"])
        assert logits == v["logits"], f"vector {i}: logits {logits} != golden {v['logits']}"
        assert cls == v["cls"], f"vector {i}: cls {cls} != golden {v['cls']}"
        # argmax tie rule: strict '>' so lower index wins ties
        assert cls == max(range(3), key=lambda k: (logits[k], -k))
        classes.add(cls)
    test_golden.n = len(vecs)
    test_golden.classes = sorted(classes)
    assert g["weights_hash"] == open(os.path.join(HERE, "WEIGHTS_HASH")).read().strip()


# --------------------------------------------------------------------------------------------
# 3. quantize gate: int vs float argmax agreement on the held-out split >= 0.98
# --------------------------------------------------------------------------------------------
def test_quantize_gate():
    model = np.load(os.path.join(HERE, "model.npz"))
    split = np.load(os.path.join(HERE, "data", "split.npz"))
    Xte = split["Xte"]
    W1, b1, W2, b2 = (model[k] for k in ("W1", "b1", "W2", "b2"))
    assert W1.shape == (ni.HID, ni.IN) and W2.shape == (ni.OUT, ni.HID)
    flat = np.concatenate([W1.ravel(), b1, W2.ravel(), b2])
    q = np.round(flat * ni.ONE).astype(np.int64)
    assert q.min() >= INT16_MIN and q.max() <= INT16_MAX
    params = [int(v) for v in q]
    # the committed params must be exactly the quantization of the committed model
    assert params == _load_params(), "params_q12.json is not round(model.npz * 4096)"
    pf = (np.maximum(Xte @ W1.T + b1, 0) @ W2.T + b2).argmax(1)
    xi = np.rint(Xte * ni.ONE).astype(np.int64)
    assert np.array_equal(xi.astype(np.float64) / ni.ONE, Xte.astype(np.float64)), "features not exact Q12"
    pi = np.array([ni.classify(params, [int(v) for v in row])[0] for row in xi])
    agree = float((pf == pi).mean())
    test_quantize_gate.agree = agree
    test_quantize_gate.n = len(Xte)
    assert agree >= 0.98, f"int vs float agreement {agree:.4f} < 0.98"
    m = json.load(open(os.path.join(HERE, "metrics.json")))
    assert abs(m["int_vs_float_agreement"] - agree) < 1e-12, (m["int_vs_float_agreement"], agree)


# --------------------------------------------------------------------------------------------
# 4. params shape/range, packed hash == WEIGHTS_HASH == Weights.sol
# --------------------------------------------------------------------------------------------
def test_params_and_hash():
    params = _load_params()
    assert ni.N_PARAMS == 147
    assert len(params) == 147, len(params)
    assert all(isinstance(p, int) for p in params)
    assert all(INT16_MIN <= p <= INT16_MAX for p in params), (min(params), max(params))
    packed = _pack(params)
    assert len(packed) == 294
    h = _keccak(packed)
    want = open(os.path.join(HERE, "WEIGHTS_HASH")).read().strip()
    assert h == want, f"keccak(packed) {h} != WEIGHTS_HASH {want}"
    test_params_and_hash.hash = h
    sol_path = os.path.join(ROOT, "src", "nous", "Weights.sol")
    if os.path.exists(sol_path):
        sol = open(sol_path).read()
        m = re.search(r'hex"([0-9a-fA-F]*)"', sol)
        assert m and bytes.fromhex(m.group(1)) == packed, "Weights.sol PACKED != params_q12.json"
        m = re.search(r"HASH\s*=\s*(0x[0-9a-fA-F]{64})", sol)
        assert m and m.group(1).lower() == h, "Weights.sol HASH != WEIGHTS_HASH"
    # unpack round-trip
    W1, b1, W2, b2 = ni.unpack(params)
    assert [v for row in W1 for v in row] + b1 + [v for row in W2 for v in row] + b2 == params


# --------------------------------------------------------------------------------------------
# 5. vote() hysteresis: 2 consecutive votes to leave CALM, 3 to return to CALM
# --------------------------------------------------------------------------------------------
def test_vote():
    s = ni.State()
    assert s.regime == CALM
    # one non-calm vote is not enough
    assert ni.vote(s, TOXIC) == CALM
    # a CALM vote in between resets the counter
    assert ni.vote(s, CALM) == CALM and s.votes == 0
    assert ni.vote(s, TOXIC) == CALM
    assert ni.vote(s, TOXIC) == TOXIC, "2 votes must leave CALM"
    assert s.votes == 0
    # returning to CALM needs 3
    assert ni.vote(s, CALM) == TOXIC
    assert ni.vote(s, CALM) == TOXIC
    assert ni.vote(s, CALM) == CALM, "3 votes must return to CALM"

    # interleaved different non-calm classes restart the count
    s = ni.State()
    assert ni.vote(s, VOLATILE) == CALM
    assert ni.vote(s, TOXIC) == CALM  # pending switches, votes=1
    assert ni.vote(s, VOLATILE) == CALM
    assert ni.vote(s, VOLATILE) == VOLATILE

    # non-calm -> other non-calm takes 2
    assert ni.vote(s, TOXIC) == VOLATILE
    assert ni.vote(s, TOXIC) == TOXIC

    # a vote equal to the current regime resets votes but keeps pending; CALM streak 2 then
    # a TOXIC (current regime) vote then 1 more CALM must NOT flip (counter was reset)
    assert ni.vote(s, CALM) == TOXIC
    assert ni.vote(s, CALM) == TOXIC
    assert ni.vote(s, TOXIC) == TOXIC and s.votes == 0
    assert ni.vote(s, CALM) == TOXIC  # pending==CALM still, votes=1
    assert ni.vote(s, CALM) == TOXIC
    assert ni.vote(s, CALM) == CALM

    # one off-regime blip never flips anything
    s = ni.State()
    for raw in [TOXIC, CALM, VOLATILE, CALM, TOXIC, CALM]:
        assert ni.vote(s, raw) == CALM


TESTS = [test_tdiv, test_golden, test_quantize_gate, test_params_and_hash, test_vote]


def main() -> int:
    failed = []
    for t in TESTS:
        try:
            t()
            print(f"PASS {t.__name__}")
        except Exception:  # noqa: BLE001
            failed.append(t.__name__)
            print(f"FAIL {t.__name__}")
            traceback.print_exc()
    if not failed:
        print(
            f"golden vectors: {getattr(test_golden, 'n', '?')} (classes {getattr(test_golden, 'classes', '?')}); "
            f"int-vs-float agreement: {getattr(test_quantize_gate, 'agree', float('nan')):.6f} "
            f"on {getattr(test_quantize_gate, 'n', '?')} test rows; hash {getattr(test_params_and_hash, 'hash', '?')}"
        )
    print(f"{len(TESTS) - len(failed)}/{len(TESTS)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
