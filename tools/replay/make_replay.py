"""Turn a window of real Uniswap v3 swaps (ml/data/swaps.csv) into swap steps for PronoiaPool.

Our pool uses the same single-range math as the real pool, so if we give it the real pool's
active liquidity (converted to our units) and the real trade sizes, it walks the same tick path.
Each step is {"L": uint128 or 0 (unchanged), "zeroForOne": bool, "amountIn": uint}. The script
also simulates the pool with the exact integer math of PronoiaPool._step and runs the integer
Nous model over the simulated Swap events, printing the regime the reactive contract should see.

Usage: python tools/replay/make_replay.py --start 18926 --count 52 --price 3000 --out config/replay.json
"""
import argparse
import csv
import json
import math
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(ROOT, "ml"))
import nous_int as ni  # noqa: E402

Q96 = 1 << 96
FEE = 3000


def sqrt_from_price(p18):
    return math.isqrt((p18 << 96) // 10**18) << 48


def step(sp, L, zero_for_one, amount_in):
    a = amount_in * (10**6 - FEE) // 10**6
    if zero_for_one:
        n = L * sp // (L + a * sp // Q96)
        out = L * (sp - n) // Q96
    else:
        n = sp + a * Q96 // L
        out = (L * (n - sp) // n) * Q96 // sp
    return out, n


def tick_at(sp):
    return math.floor(2 * math.log2(sp / Q96) / math.log2(1.0001))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--start", type=int, default=18926)
    ap.add_argument("--count", type=int, default=52)
    ap.add_argument("--price", type=float, default=3000.0, help="pool price at replay start (mUSD per mETH)")
    ap.add_argument("--block-time-ms", type=int, default=1000)
    ap.add_argument("--blocks-per-swap", type=int, default=2)
    ap.add_argument("--out", default=os.path.join(ROOT, "config", "replay.json"))
    a = ap.parse_args()

    params = json.load(open(os.path.join(ROOT, "ml", "params_q12.json")))
    rows = list(csv.DictReader(open(os.path.join(ROOT, "ml", "data", "swaps.csv"))))[a.start : a.start + a.count]
    sp = sqrt_from_price(int(a.price * 10**18))
    L = None
    steps = []
    st = ni.State()
    blk = 1
    regimes = []
    prev_tick = int(rows[0]["tick"])
    flip = False
    for i, r in enumerate(rows):
        t_real = -int(r["tick"])  # csv holds the flipped tick; the real pool's tick is the negation
        weth_virtual = int(r["liquidity"]) * 1.0001 ** (t_real / 2)  # y = L * sqrtP (WETH is token1 there)
        L_new = int(weth_virtual * (sp / Q96))  # our token0 virtual reserve = L / sqrtP  ->  L = x * sqrtP
        set_L = L_new if (L is None or abs(L_new - L) * 1000 > L) else 0
        if set_L:
            L = L_new
        size = int(r["size_wei"])
        dtick = int(r["tick"]) - prev_tick if i else 0
        prev_tick = int(r["tick"])
        if dtick < 0:
            zfo = True
        elif dtick > 0:
            zfo = False
        else:
            zfo = flip
            flip = not flip
        if zfo:
            amount_in = size
        else:
            # buy ~size mETH: mUSD in = size * price * (1 + fee), approximately
            p = (sp / Q96) ** 2
            amount_in = int(size * p * 1.004)
        out, sp = step(sp, L, zfo, amount_in)
        steps.append({"L": str(set_L), "zeroForOne": zfo, "amountIn": str(amount_in)})
        meth = amount_in if zfo else out
        blk += a.blocks_per_swap
        x = ni.step(st, tick_at(sp), meth, L, blk, a.block_time_ms)
        if x is None:
            regimes.append("-")
            continue
        c, _ = ni.classify(params, x)
        regimes.append(str(ni.vote(st, c)))
    print("expected regime path:", "".join(regimes))
    json.dump({"source": {"pool": "Uniswap v3 USDC/WETH 0.05% (Ethereum mainnet)", "rows": [a.start, a.start + a.count],
                          "first_block": int(rows[0]["block"]), "last_block": int(rows[-1]["block"])},
               "expected": "".join(regimes), "steps": steps}, open(a.out, "w"), indent=1)
    print("wrote", a.out, len(steps), "steps")


if __name__ == "__main__":
    main()
