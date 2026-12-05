"""Train Nous offline (numpy only): 8 -> 12 ReLU -> 3, softmax cross-entropy, Adam.

Data: ml/data/swaps.csv (real Uniswap v3 USDC/WETH 0.05% swaps, see fetch_swaps.py).
Features are produced by the *integer* feature pipeline (nous_int.step), i.e. exactly what
the reactive contract computes on-chain, then divided by 4096 for the float model.

Labels look into the future (only available offline):
  TOXIC    : the next-10-swap markout moves in the trade's direction by more than K_TOXIC
             trailing sigmas, i.e. the counterparty (LP) was adversely selected.
  VOLATILE : mean |return| over the next 20 swaps is above the 80th percentile of the
             training split (volatility clusters, so the vol-level feature x7 predicts it).
  CALM     : otherwise.
Split is chronological (70 / 15 / 15), no shuffling across the split boundary.

Outputs ml/model.npz and ml/metrics_float.json.
"""
from __future__ import annotations

import csv
import json
import os

import numpy as np

import nous_int as ni

HERE = os.path.dirname(os.path.abspath(__file__))
BLOCK_TIME_MS = 12_000  # Ethereum mainnet
K_TOXIC = 1.5
H_TOXIC = 10
H_VOL = 20
SEED = 7
W_CLIP = 7.9  # int16 Q12 range is +-8
CW_POWER = float(os.environ.get("CW_POWER", "0.75"))  # class-weight softening


def load_rows(path):
    with open(path) as f:
        r = csv.DictReader(f)
        return [(int(x["block"]), int(x["tick"]), int(x["size_wei"]), int(x["liquidity"])) for x in r]


def build(rows):
    st = ni.State()
    X, idx = [], []
    for i, (blk, tick, size, liq) in enumerate(rows):
        x = ni.step(st, tick, size, liq, blk, BLOCK_TIME_MS)
        if x is not None:
            X.append(x)
            idx.append(i)
    ticks = np.array([r[1] for r in rows], dtype=np.float64)
    ret = np.diff(ticks, prepend=ticks[0])
    n = len(rows)
    sig = np.zeros(n)
    win = 200
    c1 = np.cumsum(np.insert(ret, 0, 0))
    c2 = np.cumsum(np.insert(ret**2, 0, 0))
    for i in range(n):
        a = max(0, i - win)
        m = (c1[i] - c1[a]) / max(1, i - a)
        v = (c2[i] - c2[a]) / max(1, i - a) - m * m
        sig[i] = np.sqrt(max(v, 1.0))
    absr = np.abs(ret)
    ca = np.cumsum(np.insert(absr, 0, 0))
    fut_vol = np.full(n, np.nan)
    for i in range(n - H_VOL):
        fut_vol[i] = (ca[i + 1 + H_VOL] - ca[i + 1]) / H_VOL
    y, keep = [], []
    valid = ~np.isnan(fut_vol)
    p80 = np.nanpercentile(fut_vol[: int(0.7 * n)], 80)
    for k, i in enumerate(idx):
        if i + H_TOXIC >= n or not valid[i]:
            continue
        d = np.sign(ret[i])
        markout = d * (ticks[i + H_TOXIC] - ticks[i])
        if d != 0 and markout > K_TOXIC * sig[i] * np.sqrt(H_TOXIC):
            y.append(2)
        elif fut_vol[i] > p80:
            y.append(1)
        else:
            y.append(0)
        keep.append(k)
    X = np.array([X[k] for k in keep], dtype=np.float64) / ni.ONE
    return X, np.array(y), float(p80)


def init(rng):
    W1 = rng.normal(0, np.sqrt(2 / ni.IN), (ni.HID, ni.IN))
    b1 = np.zeros(ni.HID)
    W2 = rng.normal(0, np.sqrt(2 / ni.HID), (ni.OUT, ni.HID))
    b2 = np.zeros(ni.OUT)
    return [W1, b1, W2, b2]


def forward(P, X):
    W1, b1, W2, b2 = P
    z = X @ W1.T + b1
    h = np.maximum(z, 0)
    return z, h, h @ W2.T + b2


def train(X, y, Xv, yv, epochs=80, lr=3e-3, batch=512, l2=1e-4, seed=SEED):
    rng = np.random.default_rng(seed)
    P = init(rng)
    m = [np.zeros_like(p) for p in P]
    v = [np.zeros_like(p) for p in P]
    counts = np.bincount(y, minlength=3).astype(float)
    cw = (counts.sum() / (3 * np.maximum(counts, 1))) ** CW_POWER  # softened: fewer false TOXIC alarms
    t = 0
    best = (-1, None)
    for ep in range(epochs):
        perm = rng.permutation(len(X))
        for s in range(0, len(X), batch):
            b = perm[s : s + batch]
            xb, yb = X[b], y[b]
            z, h, lo = forward(P, xb)
            lo = lo - lo.max(1, keepdims=True)
            pr = np.exp(lo)
            pr /= pr.sum(1, keepdims=True)
            w = cw[yb]
            g = pr.copy()
            g[np.arange(len(b)), yb] -= 1
            g *= (w / w.sum())[:, None]
            gW2 = g.T @ h + l2 * P[2]
            gb2 = g.sum(0)
            gh = g @ P[2]
            gz = gh * (z > 0)
            gW1 = gz.T @ xb + l2 * P[0]
            gb1 = gz.sum(0)
            t += 1
            for i, gr in enumerate([gW1, gb1, gW2, gb2]):
                m[i] = 0.9 * m[i] + 0.1 * gr
                v[i] = 0.999 * v[i] + 0.001 * gr * gr
                mh = m[i] / (1 - 0.9**t)
                vh = v[i] / (1 - 0.999**t)
                P[i] = np.clip(P[i] - lr * mh / (np.sqrt(vh) + 1e-8), -W_CLIP, W_CLIP)
        bal = macro_f1(yv, predict(P, Xv))
        if bal > best[0]:
            best = (bal, [p.copy() for p in P])
        if ep % 10 == 0:
            print(f"epoch {ep:3d}  val macro-F1 {bal:.3f}")
    return best[1]


def predict(P, X):
    return forward(P, X)[2].argmax(1)


def confusion(y, p):
    c = np.zeros((3, 3), dtype=int)
    for a, b in zip(y, p):
        c[a, b] += 1
    return c


def macro_f1(y, p):
    c = confusion(y, p)
    f = []
    for i in range(3):
        tp = c[i, i]
        prec = tp / max(1, c[:, i].sum())
        rec = tp / max(1, c[i].sum())
        f.append(0 if tp == 0 else 2 * prec * rec / (prec + rec))
    return float(np.mean(f))


def balanced_acc(y, p):
    c = confusion(y, p)
    return float(np.mean([c[i, i] / max(1, c[i].sum()) for i in range(3)]))


def main():
    rows = load_rows(os.path.join(HERE, "data", "swaps.csv"))
    X, y, p80 = build(rows)
    n = len(X)
    a, b = int(0.7 * n), int(0.85 * n)
    Xtr, ytr, Xva, yva, Xte, yte = X[:a], y[:a], X[a:b], y[a:b], X[b:], y[b:]
    print("samples", n, "class counts", np.bincount(y, minlength=3).tolist())
    print("feature mean", np.round(Xtr.mean(0), 3).tolist())
    print("feature std ", np.round(Xtr.std(0), 3).tolist())
    P = train(Xtr, ytr, Xva, yva)
    pte = predict(P, Xte)
    cm = confusion(yte, pte)
    acc = float((pte == yte).mean())
    base = float(np.bincount(yte, minlength=3).max() / len(yte))
    out = {
        "samples": n,
        "class_counts": np.bincount(y, minlength=3).tolist(),
        "test_accuracy": acc,
        "test_balanced_accuracy": balanced_acc(yte, pte),
        "test_macro_f1": macro_f1(yte, pte),
        "class_weight_power": CW_POWER,
        "majority_class_baseline": base,
        "confusion_test": cm.tolist(),
        "labels": {"0": "CALM", "1": "VOLATILE", "2": "TOXIC"},
        "label_rules": {
            "TOXIC": f"sign(r_t) * (tick[t+{H_TOXIC}] - tick[t]) > {K_TOXIC} * sigma_200 * sqrt({H_TOXIC})",
            "VOLATILE": f"mean |r| over next {H_VOL} swaps > 80th percentile of the training split ({p80:.2f} ticks)",
        },
    }
    print(json.dumps(out, indent=2))
    np.savez(os.path.join(HERE, "model.npz"), W1=P[0], b1=P[1], W2=P[2], b2=P[3])
    np.savez(os.path.join(HERE, "data", "split.npz"), Xte=Xte, yte=yte)
    with open(os.path.join(HERE, "metrics_float.json"), "w") as f:
        json.dump(out, f, indent=2)


if __name__ == "__main__":
    main()
