"""Replay a scripted demo sequence on a simulated Pronoia pool through the integer Nous model,
to see (before spending testnet gas) which regime each phase produces. Not used on-chain."""
import json
import math
import os
import random
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import nous_int as ni  # noqa: E402

def run(seq, params, r0=1000e18, r1=3_000_000e18, bt=1000, verbose=True):
    st = ni.State(); blk = 1000; out = []
    for i, (move_pct, dblk) in enumerate(seq):
        p = r1 / r0; target = p * (1 + move_pct / 100); k = r0 * r1
        n0 = math.sqrt(k / target); size = abs(n0 - r0)
        r0, r1 = n0, k / n0
        tick = math.floor(math.log(r1 / r0) / math.log(1.0001)); blk += dblk
        x = ni.step(st, tick, int(size), int(math.sqrt(r0 * r1)), blk, bt)
        if x is None: continue
        cls, lg = ni.classify(params, x); reg = ni.vote(st, cls)
        out.append((cls, reg))
        if verbose: print(f"{i:3d} move {move_pct:+6.2f}% tick {tick:7d} raw {cls} regime {reg} x={x} logits={lg}")
    return out

if __name__ == "__main__":
    params = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "params_q12.json")))
    rnd = random.Random(1)
    calm = [(rnd.choice([-1, 1]) * rnd.uniform(0.02, 0.08), rnd.randint(4, 8)) for _ in range(25)]
    burst = [(-float(sys.argv[1]) if len(sys.argv) > 1 else -1.5, 2) for _ in range(8)]
    cool = [(rnd.choice([-1, 1]) * rnd.uniform(0.02, 0.08), rnd.randint(4, 8)) for _ in range(25)]
    run(calm + burst + cool, params)
