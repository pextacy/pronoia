"""Bit-exact integer model of Nous: src/nous/Features.sol + src/nous/Nous.sol.

Every operation mirrors the Solidity:
  * Solidity `/` on int256 truncates toward zero  -> tdiv()
  * Solidity `>>` on int256 floors                -> Python >> (also floors)
If you change the Solidity, change this file; the golden-vector test (test/NousParity.t.sol)
fails on any drift.
"""
from __future__ import annotations

from dataclasses import dataclass

ONE = 4096
IN, HID, OUT = 8, 12, 3
N_PARAMS = HID * IN + HID + OUT * HID + OUT  # 147


def tdiv(a: int, b: int) -> int:
    q = abs(a) // abs(b)
    return q if (a >= 0) == (b > 0) else -q


def clamp(x: int, lo: int, hi: int) -> int:
    return lo if x < lo else (hi if x > hi else x)


@dataclass
class State:
    init: bool = False
    last_tick: int = 0
    last_r: int = 0
    streak: int = 0
    regime: int = 0
    pending: int = 0
    votes: int = 0
    last_block: int = 0
    ema_abs_r: int = 0
    ema_size: int = 0
    last_liq: int = 0


def step(s: State, tick: int, size: int, liq: int, block: int, block_time_ms: int):
    """Returns the 8 Q12 features, or None for the first swap (Features.step ok=false)."""
    if not s.init:
        s.init = True
        s.last_tick = tick
        s.last_block = block
        s.ema_abs_r = 10 * ONE
        s.ema_size = 1 if size == 0 else size
        s.last_liq = liq
        return None

    r = clamp(tick - s.last_tick, -2000, 2000)
    ema_abs_r, ema_size = s.ema_abs_r, s.ema_size
    d_blocks = block - s.last_block if block > s.last_block else 0
    dt = min(d_blocks * block_time_ms // 1000, 600)

    streak = s.streak
    if r > 0:
        streak = streak + 1 if streak > 0 else 1
    elif r < 0:
        streak = streak - 1 if streak < 0 else -1
    streak = clamp(streak, -8, 8)

    dL = 0 if s.last_liq == 0 else tdiv((liq - s.last_liq) * ONE, s.last_liq)

    x = [
        tdiv(r * ONE, 100),
        clamp(tdiv(abs(r) * ONE * ONE, ema_abs_r if ema_abs_r > ONE else ONE), 0, 16 * ONE),
        clamp(tdiv(size * ONE, ema_size if ema_size > 1 else 1), 0, 16 * ONE),
        tdiv(dt * ONE, 60),
        tdiv(streak * ONE, 4),
        tdiv(clamp(r - s.last_r, -4000, 4000) * ONE, 100),
        clamp(dL, -ONE, ONE),
        clamp(tdiv(ema_abs_r, 10), 0, 16 * ONE),
    ]

    ema_abs_r = ema_abs_r + ((abs(r) * ONE - ema_abs_r) >> 4)
    ema_size = ema_size + ((size - ema_size) >> 4)
    s.ema_abs_r = ema_abs_r if ema_abs_r > 0 else 1
    s.ema_size = ema_size if ema_size > 0 else 1
    s.last_tick = tick
    s.last_r = r
    s.streak = streak
    s.last_block = block
    s.last_liq = liq
    return x


def vote(s: State, raw: int) -> int:
    if raw == s.regime:
        s.votes = 0
        return s.regime
    if raw == s.pending:
        s.votes += 1
    else:
        s.pending = raw
        s.votes = 1
    need = 3 if raw == 0 else 2
    if s.votes >= need:
        s.regime = raw
        s.votes = 0
    return s.regime


def unpack(params: list[int]):
    assert len(params) == N_PARAMS
    i = 0
    W1 = [params[i + r * IN : i + (r + 1) * IN] for r in range(HID)]
    i += HID * IN
    b1 = params[i : i + HID]
    i += HID
    W2 = [params[i + k * HID : i + (k + 1) * HID] for k in range(OUT)]
    i += OUT * HID
    b2 = params[i : i + OUT]
    return W1, b1, W2, b2


def classify(params: list[int], x: list[int]):
    W1, b1, W2, b2 = unpack(params)
    h = []
    for i in range(HID):
        acc = sum(W1[i][j] * x[j] for j in range(IN))
        v = (acc >> 12) + b1[i]
        h.append(v if v > 0 else 0)
    logits = []
    for k in range(OUT):
        acc = sum(W2[k][i] * h[i] for i in range(HID))
        logits.append((acc >> 12) + b2[k])
    cls = 0
    if logits[1] > logits[0]:
        cls = 1
    if logits[2] > logits[cls]:
        cls = 2
    return cls, logits
