"""Quantize the float model to int16 Q12 and check it against the integer simulation.

The integer path (nous_int.classify) is the exact arithmetic of Nous.sol. Gate: argmax
agreement with the float model >= 98% on the held-out test split. Writes ml/metrics.json
(float + integer confusion matrices, agreement) and ml/params_q12.json.
"""
from __future__ import annotations

import json
import os
import sys

import numpy as np

import nous_int as ni
from train import confusion, macro_f1, balanced_acc

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = 0.98


def quantize(model) -> list[int]:
    flat = np.concatenate([model["W1"].ravel(), model["b1"], model["W2"].ravel(), model["b2"]])
    q = np.round(flat * ni.ONE).astype(np.int64)
    assert q.min() >= -32768 and q.max() <= 32767, "weight out of int16 range"
    return [int(v) for v in q]


def main():
    model = np.load(os.path.join(HERE, "model.npz"))
    split = np.load(os.path.join(HERE, "data", "split.npz"))
    Xte, yte = split["Xte"], split["yte"]
    params = quantize(model)
    W1, b1, W2, b2 = (model[k] for k in ("W1", "b1", "W2", "b2"))
    pf = (np.maximum(Xte @ W1.T + b1, 0) @ W2.T + b2).argmax(1)
    xi = np.rint(Xte * ni.ONE).astype(np.int64)  # features were integers / 4096, so this is exact
    pi = np.array([ni.classify(params, [int(v) for v in row])[0] for row in xi])
    agree = float((pf == pi).mean())
    out = json.load(open(os.path.join(HERE, "metrics_float.json")))
    out.update(
        {
            "int_vs_float_agreement": agree,
            "int_test_accuracy": float((pi == yte).mean()),
            "int_test_macro_f1": macro_f1(yte, pi),
            "int_test_balanced_accuracy": balanced_acc(yte, pi),
            "confusion_test_int": confusion(yte, pi).tolist(),
            "gate": GATE,
        }
    )
    json.dump(out, open(os.path.join(HERE, "metrics.json"), "w"), indent=2)
    json.dump(params, open(os.path.join(HERE, "params_q12.json"), "w"))
    print(f"agreement int vs float: {agree:.4%}  int acc {out['int_test_accuracy']:.3f}")
    if agree < GATE:
        sys.exit(f"FAIL: agreement {agree:.4f} < {GATE}")


if __name__ == "__main__":
    main()
