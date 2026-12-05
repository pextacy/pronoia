"""Fetch historical Uniswap v3 swaps from Ethereum mainnet into ml/data/swaps.csv.

Source pool: Uniswap v3 USDC/WETH 0.05% (0x88e6...5640). Only public JSON-RPC
(eth_getLogs) is used, no API keys. The pool's token0 is USDC and token1 is WETH,
so we flip the tick sign (tick' = -tick) to get "price of the volatile asset in
the stable asset", which is the orientation of Pronoia's own pools, and we take
the WETH leg (amount1) as the trade size.

Columns: block, log_index, tick, size_wei, liquidity, fee (the pool fee in pips, always 500).

Usage: python ml/fetch_swaps.py [--blocks 120000] [--rpc URL]
"""
import argparse
import csv
import json
import os
import sys
import time
import urllib.request

POOL = "0x88e6A0c2dDD26FEEb64F039a2c41296FcB3f5640"
SWAP_V3 = "0xc42079f94a6350d7e6235f29174924f928cc2ac818eb64fed8004e115fbcca67"
FEE = 500


def rpc(url, method, params, tries=6):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    for i in range(tries):
        try:
            req = urllib.request.Request(url, body, {"content-type": "application/json", "user-agent": "pronoia-ml"})
            with urllib.request.urlopen(req, timeout=60) as r:
                out = json.loads(r.read())
            if "error" in out:
                raise RuntimeError(out["error"])
            return out["result"]
        except Exception as e:  # noqa: BLE001 - retry any transport/RPC error
            if i == tries - 1:
                raise
            time.sleep(1.5 * (i + 1))
            print(f"retry {method}: {e}", file=sys.stderr)


def s256(word):
    v = int(word, 16)
    return v - (1 << 256) if v >= 1 << 255 else v


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--rpc", default="https://ethereum-rpc.publicnode.com")
    ap.add_argument("--blocks", type=int, default=120_000)
    ap.add_argument("--chunk", type=int, default=2_000)
    ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "data", "swaps.csv"))
    a = ap.parse_args()

    head = int(rpc(a.rpc, "eth_blockNumber", []), 16)
    start = head - a.blocks
    os.makedirs(os.path.dirname(a.out), exist_ok=True)
    rows = []
    b = start
    chunk = a.chunk
    while b <= head:
        e = min(b + chunk - 1, head)
        try:
            logs = rpc(a.rpc, "eth_getLogs", [{"address": POOL, "topics": [SWAP_V3], "fromBlock": hex(b), "toBlock": hex(e)}], tries=2)
        except Exception as ex:  # noqa: BLE001 - shrink range on "too many results"
            if chunk > 100:
                chunk //= 2
                print(f"shrink chunk -> {chunk} ({ex})", file=sys.stderr)
                continue
            raise
        for lg in logs:
            d = lg["data"][2:]
            words = [d[i : i + 64] for i in range(0, len(d), 64)]
            amount1 = s256(words[1])
            liquidity = int(words[3], 16)
            tick = s256(words[4])
            rows.append((int(lg["blockNumber"], 16), int(lg["logIndex"], 16), -tick, abs(amount1), liquidity))
        print(f"{b}-{e}: {len(logs)} swaps (total {len(rows)})", file=sys.stderr)
        b = e + 1
        if chunk < a.chunk:
            chunk = min(a.chunk, chunk * 2)

    rows.sort()
    with open(a.out, "w", newline="") as f:
        w = csv.writer(f)
        w.writerow(["block", "log_index", "tick", "size_wei", "liquidity", "fee"])
        for r in rows:
            w.writerow([*r, FEE])
    print(f"wrote {len(rows)} swaps to {a.out}")


if __name__ == "__main__":
    main()
