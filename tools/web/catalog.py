"""Builds web/catalog.json: every contract, library and interface under src/ with its functions,
events, errors, constants and NatSpec, read from the forge build output and the sources.

    forge build && python3 tools/web/catalog.py

The dashboard's Contracts, Events and Config pages render this file, so the page always shows
what the code actually contains.
"""
import json, os, re, glob

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
OUT = os.path.join(ROOT, "out")
SRC = os.path.join(ROOT, "src")

MODULE = {"core": "Core", "reflex": "Reflex", "nous": "Nous", "orders": "Orders", "sentinel": "Sentinel",
          "alerts": "Alerts", "registry": "Core", "mocks": "Mocks"}
# where each deployable contract runs
CHAIN = {
    "ReflexReactive": "Lasna", "OrdersReactive": "Lasna", "SentinelReactive": "Lasna", "AlertsReactive": "Lasna",
    "ReflexExecutor": "destination", "LatencyLedger": "destination", "MockLender": "destination",
    "VaultHub": "destination", "PronoiaVault": "destination (clone per user)", "RegimeOracle": "destination",
    "NousFeePolicy": "destination", "ThreatFeed": "destination", "GuardedAllowance": "destination",
    "AlertBook": "destination", "PronoiaPool": "destination", "MockToken": "destination",
    "PronoiaRegistry": "every chain", "PronoiaLens": "every chain", "ModelCard": "every chain",
}


def sig(item):
    return f"{item['name']}({','.join(canon(i) for i in item['inputs'])})"


def canon(p):
    t = p["type"]
    if t.startswith("tuple"):
        return "(" + ",".join(canon(c) for c in p["components"]) + ")" + t[5:]
    return t


def pretty(params):
    out = []
    for p in params:
        t = p.get("internalType", p["type"]).replace("contract ", "").replace("struct ", "").replace("enum ", "")
        out.append(f"{t} {p['name']}".strip())
    return out


def keccak(s):
    return _keccak256(s.encode())


def _keccak256(data):
    """Keccak-256 (Ethereum's, not NIST SHA3) in plain Python, so the script needs no package."""
    RC = [0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000, 0x000000000000808B,
          0x0000000080000001, 0x8000000080008081, 0x8000000000008009, 0x000000000000008A, 0x0000000000000088,
          0x0000000080008009, 0x000000008000000A, 0x000000008000808B, 0x800000000000008B, 0x8000000000008089,
          0x8000000000008003, 0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
          0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008]
    ROT = [[0, 36, 3, 41, 18], [1, 44, 10, 45, 2], [62, 6, 43, 15, 61], [28, 55, 25, 21, 56], [27, 20, 39, 8, 14]]
    M = (1 << 64) - 1
    rate = 136
    msg = bytearray(data) + b"\x01"
    while len(msg) % rate:
        msg += b"\x00"
    msg[-1] |= 0x80
    st = [[0] * 5 for _ in range(5)]
    for off in range(0, len(msg), rate):
        blk = msg[off:off + rate]
        for i in range(rate // 8):
            st[i % 5][i // 5] ^= int.from_bytes(blk[8 * i:8 * i + 8], "little")
        for rnd in range(24):
            C = [st[x][0] ^ st[x][1] ^ st[x][2] ^ st[x][3] ^ st[x][4] for x in range(5)]
            D = [C[(x - 1) % 5] ^ (((C[(x + 1) % 5] << 1) | (C[(x + 1) % 5] >> 63)) & M) for x in range(5)]
            st = [[st[x][y] ^ D[x] for y in range(5)] for x in range(5)]
            B = [[0] * 5 for _ in range(5)]
            for x in range(5):
                for y in range(5):
                    r = ROT[x][y]
                    B[y][(2 * x + 3 * y) % 5] = ((st[x][y] << r) | (st[x][y] >> (64 - r))) & M if r else st[x][y]
            st = [[B[x][y] ^ ((~B[(x + 1) % 5][y]) & B[(x + 2) % 5][y]) for y in range(5)] for x in range(5)]
            st[0][0] ^= RC[rnd]
    out = b"".join(st[i % 5][i // 5].to_bytes(8, "little") for i in range(4))
    return "0x" + out.hex()


def source_info(path, name):
    """Kind, parents, header NatSpec and constants of contract `name` in `path`."""
    text = open(path).read()
    m = re.search(r"((?:[ \t]*///[^\n]*\n)*)[ \t]*(abstract\s+contract|contract|library|interface)\s+" + re.escape(name)
                  + r"\b([^{]*)\{", text)
    if not m:
        return None
    doc_lines = [l.strip()[3:].strip() for l in m.group(1).splitlines()]
    title, notice, dev, cur = "", [], [], None
    for l in doc_lines:
        if l.startswith("@title"):
            title, cur = l[6:].strip(), None
        elif l.startswith("@notice"):
            cur = notice
            notice.append(l[7:].strip())
        elif l.startswith("@dev"):
            cur = dev
            dev.append(l[4:].strip())
        elif cur is not None:
            cur.append(l)
    kind = m.group(2).replace("  ", " ")
    parents = []
    rest = m.group(3).strip()
    if rest.startswith("is "):
        parents = [p.strip().split("(")[0] for p in rest[3:].split(",") if p.strip()]
    # body: from the opening brace to its matching close
    i = m.end()
    depth = 1
    while depth and i < len(text):
        depth += text[i] == "{"
        depth -= text[i] == "}"
        i += 1
    body = text[m.end():i]
    consts = []
    for cm in re.finditer(r"\n\s*([\w\[\]]+)\s+(public|internal|private)?\s*constant\s+(\w+)\s*=\s*([^;]+);([^\n]*)", body):
        val = " ".join(cm.group(4).split())
        if len(val) > 120:
            val = val[:117] + "..."
        comment = cm.group(5).strip().lstrip("/").strip()
        consts.append({"type": cm.group(1), "name": cm.group(3), "value": val,
                       "visibility": cm.group(2) or "internal", "comment": comment})
    for im in re.finditer(r"\n\s*([\w\[\]]+)\s+public\s+immutable\s+(\w+)", body):
        consts.append({"type": im.group(1), "name": im.group(2), "value": "set at deploy", "visibility": "immutable",
                       "comment": ""})
    return {"kind": kind, "parents": parents, "title": title, "notice": " ".join(notice).strip(),
            "dev": " ".join(dev).strip(), "constants": consts, "lines": text[:m.start()].count("\n") + 1}


def main():
    items = []
    for path in sorted(glob.glob(os.path.join(SRC, "**", "*.sol"), recursive=True)):
        rel = os.path.relpath(path, ROOT)
        folder = rel.split(os.sep)[1]
        names = re.findall(r"^\s*(?:abstract\s+contract|contract|library|interface)\s+(\w+)", open(path).read(), re.M)
        for name in names:
            art = os.path.join(OUT, os.path.basename(path), name + ".json")
            if not os.path.exists(art):
                continue
            a = json.load(open(art))
            info = source_info(path, name)
            if info is None:
                continue
            meta = a.get("metadata") or {}
            udoc = meta.get("output", {}).get("userdoc", {})
            ddoc = meta.get("output", {}).get("devdoc", {})
            fns, evs, errs = [], [], []
            for it in a["abi"]:
                if it["type"] == "function":
                    s = sig(it)
                    fns.append({
                        "name": it["name"], "sig": s, "selector": "0x" + a["methodIdentifiers"].get(s, "")[:8],
                        "mutability": it["stateMutability"], "inputs": pretty(it["inputs"]),
                        "outputs": pretty(it["outputs"]),
                        # the page calls argument-free views live, so only those keep their ABI
                        "abi": it if not it["inputs"] and it["stateMutability"] in ("view", "pure") else None,
                        "notice": udoc.get("methods", {}).get(s, {}).get("notice", ""),
                        "params": ddoc.get("methods", {}).get(s, {}).get("params", {}),
                        "returns": ddoc.get("methods", {}).get(s, {}).get("returns", {}),
                    })
                elif it["type"] == "event":
                    s = sig(it)
                    evs.append({
                        "name": it["name"], "sig": s, "topic0": keccak(s),
                        "inputs": [("indexed " if i["indexed"] else "") + p for i, p in zip(it["inputs"], pretty(it["inputs"]))],
                        "notice": udoc.get("events", {}).get(s, {}).get("notice", ""),
                        "params": ddoc.get("events", {}).get(s, {}).get("params", {}),
                    })
                elif it["type"] == "error":
                    s = sig(it)
                    errs.append({"name": it["name"], "sig": s, "selector": keccak(s)[:10], "inputs": pretty(it["inputs"]),
                                 "notice": udoc.get("errors", {}).get(s, [{}])[0].get("notice", "")})
            code = a.get("deployedBytecode", {}).get("object", "0x")
            items.append({
                "name": name, "file": rel, "line": info["lines"], "module": MODULE.get(folder, folder),
                "kind": info["kind"], "parents": info["parents"], "title": info["title"], "notice": info["notice"],
                "dev": info["dev"], "runsOn": CHAIN.get(name, ""), "size": max(0, (len(code) - 2) // 2),
                "functions": sorted(fns, key=lambda f: (f["mutability"] in ("view", "pure"), f["name"])),
                "events": evs, "errors": errs, "constants": info["constants"],
            })
    # which contracts emit each event (by topic0)
    emitters = {}
    for c in items:
        for e in c["events"]:
            emitters.setdefault(e["topic0"], set()).add(c["name"])
    out = {"contracts": items, "emitters": {k: sorted(v) for k, v in emitters.items()}}
    dst = os.path.join(ROOT, "web", "catalog.json")
    json.dump(out, open(dst, "w"), indent=1)
    deploy = [c for c in items if c["kind"] in ("contract",) and c["size"] > 0]
    print(f"wrote {os.path.relpath(dst, ROOT)}: {len(items)} items ({len(deploy)} deployable), "
          f"{sum(len(c['functions']) for c in items)} functions, {len(emitters)} distinct events, "
          f"{sum(len(c['errors']) for c in items)} errors")


if __name__ == "__main__":
    main()
