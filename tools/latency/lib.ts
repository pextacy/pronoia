// Shared, read-only RPC helpers for the Pronoia latency report and evidence collector.
// Nothing here signs or sends transactions: only eth_* reads and rnk_* queries.

import { readFileSync, existsSync, mkdirSync, writeFileSync, readdirSync } from "node:fs";
import { dirname, resolve, isAbsolute } from "node:path";
import { fileURLToPath } from "node:url";
import {
  decodeAbiParameters,
  decodeEventLog,
  decodeFunctionData,
  encodeEventTopics,
  parseAbi,
  type Abi,
  type Hex,
} from "viem";

export const REPO_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), "..", "..");
export const LASNA_ID = 5318007;

// ------------------------------------------------------------------ args

export type Args = Record<string, string | boolean>;

export function parseArgs(argv = process.argv.slice(2)): Args {
  const out: Args = {};
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (!a.startsWith("--")) continue;
    const eq = a.indexOf("=");
    if (eq > 0) {
      out[a.slice(2, eq)] = a.slice(eq + 1);
    } else if (i + 1 < argv.length && !argv[i + 1].startsWith("--")) {
      out[a.slice(2)] = argv[++i];
    } else {
      out[a.slice(2)] = true;
    }
  }
  return out;
}

export function argStr(args: Args, key: string): string | undefined {
  const v = args[key];
  return typeof v === "string" ? v : undefined;
}

export function repoPath(p: string): string {
  return isAbsolute(p) ? p : resolve(REPO_ROOT, p);
}

// ------------------------------------------------------------------ config

export interface ChainCfg {
  key: string;
  id: number;
  name: string;
  rpc: string[];
  explorer?: string;
  blockTimeMs?: number;
}

export function loadChains(): Map<number, ChainCfg> {
  const raw = JSON.parse(readFileSync(resolve(REPO_ROOT, "config/chains.json"), "utf8")) as Record<
    string,
    Omit<ChainCfg, "key">
  >;
  const m = new Map<number, ChainCfg>();
  for (const [key, c] of Object.entries(raw)) m.set(Number(c.id), { key, ...c, rpc: [...(c.rpc ?? [])] });
  return m;
}

/** `--rpc 31337=http://127.0.0.1:8545,1301=https://...` overrides/extends chains.json (local anvil runs). */
export function applyRpcOverrides(chains: Map<number, ChainCfg>, args: Args): void {
  const spec = argStr(args, "rpc");
  if (!spec) return;
  for (const part of spec.split(",")) {
    const [id, ...urlParts] = part.split("=");
    const url = urlParts.join("=");
    const cid = Number(id);
    if (!cid || !url) throw new Error(`bad --rpc entry: ${part}`);
    const c = chains.get(cid);
    if (c) c.rpc = [url, ...c.rpc.filter((u) => u !== url)];
    else chains.set(cid, { key: `chain_${cid}`, id: cid, name: `Chain ${cid}`, rpc: [url] });
  }
}

export function deploymentsDir(args: Args): string {
  return repoPath(argStr(args, "deployments") ?? "config/deployments");
}

export function loadDeployment(dir: string, chainId: number): Record<string, string> | undefined {
  const f = resolve(dir, `${chainId}.json`);
  if (!existsSync(f)) return undefined;
  return JSON.parse(readFileSync(f, "utf8"));
}

/** Destination chain ids = every deployments/<id>.json except Lasna. */
export function discoverDestChains(dir: string): number[] {
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .map((f) => /^(\d+)\.json$/.exec(f)?.[1])
    .filter((x): x is string => !!x)
    .map(Number)
    .filter((id) => id !== LASNA_ID)
    .sort((a, b) => a - b);
}

export function writeJson(path: string, data: unknown): void {
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, JSON.stringify(data, (_k, v) => (typeof v === "bigint" ? v.toString() : v), 2) + "\n");
}

// ------------------------------------------------------------------ RPC with retry + fallback

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export class RpcError extends Error {
  constructor(
    msg: string,
    public code?: number,
  ) {
    super(msg);
  }
}

export class Rpc {
  private idx = 0;
  private nextId = 1;
  constructor(
    public readonly urls: string[],
    public readonly label = "",
    private readonly retries = 3,
    private readonly timeoutMs = 20_000,
  ) {
    if (!urls.length) throw new Error(`no RPC url for ${label}`);
  }

  /** Tries every URL (starting with the last one that worked), `retries` rounds with backoff. */
  async call<T = any>(method: string, params: unknown[] = []): Promise<T> {
    let lastErr: unknown;
    for (let round = 0; round < this.retries; round++) {
      for (let k = 0; k < this.urls.length; k++) {
        const i = (this.idx + k) % this.urls.length;
        try {
          const res = await this.post(this.urls[i], method, params);
          this.idx = i;
          return res as T;
        } catch (e) {
          lastErr = e;
          // A JSON-RPC error that is a request problem (range too large, method missing) will not be
          // fixed by another URL of the same kind on retry; surface it so callers can adapt.
          if (e instanceof RpcError && e.code !== undefined && isRequestError(e)) throw e;
        }
      }
      await sleep(400 * 2 ** round);
    }
    throw lastErr instanceof Error ? lastErr : new Error(String(lastErr));
  }

  private async post(url: string, method: string, params: unknown[]): Promise<unknown> {
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), this.timeoutMs);
    try {
      const r = await fetch(url, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ jsonrpc: "2.0", id: this.nextId++, method, params }),
        signal: ctrl.signal,
      });
      if (!r.ok) throw new Error(`${url} HTTP ${r.status}`);
      const j = (await r.json()) as { result?: unknown; error?: { code: number; message: string } };
      if (j.error) throw new RpcError(`${method}: ${j.error.message}`, j.error.code);
      return j.result;
    } finally {
      clearTimeout(t);
    }
  }

  async blockNumber(): Promise<bigint> {
    return BigInt(await this.call<string>("eth_blockNumber"));
  }

  async block(n: bigint | "latest"): Promise<{ number: bigint; timestamp: bigint; hash: Hex }> {
    const b = await this.call<any>("eth_getBlockByNumber", [n === "latest" ? n : toHex(n), false]);
    if (!b) throw new Error(`${this.label}: block ${n} not found`);
    return { number: BigInt(b.number), timestamp: BigInt(b.timestamp), hash: b.hash };
  }

  /**
   * eth_getLogs over [from, to] in chunks. The chunk halves on "range too large"-style errors and
   * grows back slowly after successes.
   */
  async getLogs(
    filter: { address?: Hex | Hex[]; topics?: (Hex | Hex[] | null)[] },
    from: bigint,
    to: bigint,
    chunk = 10_000n,
  ): Promise<RawLog[]> {
    const out: RawLog[] = [];
    let start = from;
    let size = chunk;
    while (start <= to) {
      const end = start + size - 1n > to ? to : start + size - 1n;
      try {
        const logs = await this.call<RawLog[]>("eth_getLogs", [
          { ...filter, fromBlock: toHex(start), toBlock: toHex(end) },
        ]);
        out.push(...logs);
        start = end + 1n;
        if (size < chunk) size = size * 2n > chunk ? chunk : size * 2n;
      } catch (e) {
        if (size <= 1n) throw e;
        size = size / 2n;
      }
    }
    return out;
  }
}

function isRequestError(e: RpcError): boolean {
  const m = e.message.toLowerCase();
  return (
    e.code === -32601 || // method not found
    m.includes("range") ||
    m.includes("too many") ||
    m.includes("limit") ||
    m.includes("exceed") ||
    m.includes("10000")
  );
}

export interface RawLog {
  address: Hex;
  topics: Hex[];
  data: Hex;
  blockNumber: Hex;
  transactionHash: Hex;
  logIndex: Hex;
  blockTimestamp?: Hex;
}

export const toHex = (n: bigint | number) => `0x${BigInt(n).toString(16)}` as Hex;

/** First block at which `address` has code (binary search over eth_getCode). Null if unsupported. */
export async function deployBlock(rpc: Rpc, address: Hex, latest: bigint): Promise<bigint | null> {
  try {
    const codeAt = async (n: bigint) => {
      const c = await rpc.call<string>("eth_getCode", [address, toHex(n)]);
      return !!c && c !== "0x";
    };
    if (!(await codeAt(latest))) return null;
    let lo = 0n;
    let hi = latest;
    while (lo < hi) {
      const mid = (lo + hi) / 2n;
      if (await codeAt(mid)) hi = mid;
      else lo = mid + 1n;
    }
    return lo;
  } catch {
    return null; // non-archive node: caller falls back to a lookback window
  }
}

/** Start block: --from-block, deployments startBlock/deployBlock, contract creation, or a lookback. */
export async function resolveFromBlock(
  rpc: Rpc,
  args: Args,
  dep: Record<string, string>,
  address: Hex,
  latest: bigint,
): Promise<bigint> {
  const fb = argStr(args, "from-block");
  if (fb) return BigInt(fb);
  for (const k of ["startBlock", "deployBlock", "fromBlock"]) if (dep[k]) return BigInt(dep[k]);
  const d = await deployBlock(rpc, address, latest);
  if (d !== null) return d;
  const lookback = BigInt(argStr(args, "lookback") ?? "500000");
  return latest > lookback ? latest - lookback : 0n;
}

// ------------------------------------------------------------------ ABIs

export const ledgerAbi = parseAbi([
  "event Measured(uint256 indexed triggerId, uint256 indexed originBlock, bytes32 originTx, uint256 originTs, uint256 cbTs, uint256 latencySec)",
]);
export const executorAbi = parseAbi([
  "event Fired(uint256 indexed id, uint8 regime, int24 tickNow, int24 effLevel, uint256 amountOut, bool toxicCaused)",
  "event Skipped(uint256 indexed id, uint8 reason)",
  "function execute(address rc, uint256 id, uint256 originChainId, uint256 originBlock, uint256 originTx, uint8 regime, int24 tickSeen, int24 effLevel, bool toxicCaused, uint256 seenTs)",
]);
export const hubAbi = parseAbi([
  "event OrderExecuted(address indexed vault, uint256 indexed orderId, uint8 action, uint256 ts)",
  "event OrderSkipped(address indexed vault, uint256 indexed orderId, uint8 action, bytes reason)",
  "function run(address rc, address vault, uint256 orderId, uint8 action, uint256 amount, bytes32 ref)",
]);
export const reactiveAbi = parseAbi([
  "event RegimeClassified(uint256 indexed chainId, address indexed pool, uint8 raw, uint8 regime, int256 logitCalm, int256 logitVolatile, int256 logitToxic)",
  "event Proposed(uint256 indexed key, uint256 indexed chainId, uint8 regime, int24 tick, int24 eff, bool toxicCaused)",
  "event ActionProposed(bytes32 indexed key, uint256 indexed chainId, address vault, uint8 action, uint256 amount)",
  "event CallbackRequested(uint256 indexed chainId, address indexed recipient, uint64 gasLimit, bytes4 selector)",
]);

export function topic0(abi: Abi, eventName: string): Hex {
  return encodeEventTopics({ abi, eventName } as any)[0] as Hex;
}

export function decodeLog<T = any>(abi: Abi, log: RawLog): { eventName: string; args: T } {
  return decodeEventLog({ abi, data: log.data, topics: log.topics as [Hex, ...Hex[]] }) as any;
}

// ------------------------------------------------------------------ stats + formatting

export interface Stats {
  n: number;
  p50: number | null;
  p95: number | null;
  max: number | null;
  mean: number | null;
  min: number | null;
}

/** Nearest-rank percentile on the sorted sample. */
export function stats(xs: number[]): Stats {
  if (!xs.length) return { n: 0, p50: null, p95: null, max: null, mean: null, min: null };
  const s = [...xs].sort((a, b) => a - b);
  const pct = (p: number) => s[Math.min(s.length - 1, Math.max(0, Math.ceil((p / 100) * s.length) - 1))];
  const mean = s.reduce((a, b) => a + b, 0) / s.length;
  return { n: s.length, p50: pct(50), p95: pct(95), max: s[s.length - 1], min: s[0], mean: Math.round(mean * 100) / 100 };
}

export const fmt = (x: number | null | undefined) => (x === null || x === undefined ? "-" : String(x));

export function mdTable(headers: string[], rows: (string | number)[][]): string {
  const line = (cells: (string | number)[]) => `| ${cells.map(String).join(" | ")} |`;
  return [line(headers), line(headers.map(() => "---")), ...rows.map(line)].join("\n");
}

export function textTable(headers: string[], rows: (string | number)[][]): string {
  const all = [headers, ...rows.map((r) => r.map(String))];
  const w = headers.map((_, i) => Math.max(...all.map((r) => String(r[i]).length)));
  const line = (r: (string | number)[]) => r.map((c, i) => String(c).padEnd(w[i])).join("  ");
  return [line(headers), w.map((n) => "-".repeat(n)).join("  "), ...rows.map(line)].join("\n");
}

export const txLink = (explorer: string | undefined, hash: string | null | undefined) =>
  explorer && hash ? `${explorer.replace(/\/$/, "")}/tx/${hash}` : null;
export const addrLink = (explorer: string | undefined, a: string | null | undefined) =>
  explorer && a ? `${explorer.replace(/\/$/, "")}/address/${a}` : null;

export const short = (h: string | null | undefined) => (h ? `${h.slice(0, 10)}…${h.slice(-4)}` : "-");
export const mdLink = (text: string, url: string | null) => (url ? `[${text}](${url})` : text);

// ------------------------------------------------------------------ Lasna reactive-tx lookup

export interface ReactiveMatch {
  reactiveTx: Hex;
  lasnaBlock: number;
  rc: Hex | null;
}

/**
 * Best-effort mapping callback -> reactive tx on Lasna via `rnk_getCallBackLogs(blockNumber)`.
 * Each entry pairs a reactive tx with the callback logs it emitted (topic1 = dest chain id,
 * topic2 = destination contract, data = abi-encoded payload). We scan the Lasna blocks whose
 * timestamps fall in [tsFrom, tsTo] and return the first entry whose payload satisfies `match`.
 */
export class LasnaLookup {
  private cache = new Map<number, any[]>();
  private latest?: { number: bigint; timestamp: bigint };
  public disabled = false;
  public callsMade = 0;

  constructor(
    public readonly rpc: Rpc,
    private readonly blockTimeMs = 1000,
    private readonly maxBlocksPerQuery = 90,
    private readonly maxCalls = 2000,
    private readonly concurrency = 16,
  ) {}

  private blockCache = new Map<bigint, bigint>(); // number -> timestamp
  private secPerBlock?: number;

  private async ts(n: bigint): Promise<bigint> {
    const hit = this.blockCache.get(n);
    if (hit !== undefined) return hit;
    const b = await this.rpc.block(n);
    this.blockCache.set(n, b.timestamp);
    return b.timestamp;
  }

  /**
   * Lasna block whose timestamp is the last one <= ts. Interpolates with the block rate measured
   * over the last 2000 blocks (chains.json blockTimeMs is only the starting guess),
   * then walks the last few blocks.
   */
  async blockAtOrBefore(ts: bigint): Promise<bigint> {
    this.latest ??= await this.rpc.block("latest");
    const L = this.latest;
    if (ts >= L.timestamp) return L.number;
    if (this.secPerBlock === undefined) {
      this.secPerBlock = this.blockTimeMs / 1000;
      if (L.number > 2000n) {
        const t0 = await this.ts(L.number - 2000n);
        const r = Number(L.timestamp - t0) / 2000;
        if (r > 0) this.secPerBlock = r;
      }
    }
    const rate = this.secPerBlock;
    const clamp = (x: bigint) => (x < 0n ? 0n : x > L.number ? L.number : x);
    let n = clamp(L.number - BigInt(Math.floor(Number(L.timestamp - ts) / rate)));
    for (let i = 0; i < 8; i++) {
      const diff = Number((await this.ts(n)) - ts);
      if (diff === 0) return n;
      let step = Math.round(diff / rate);
      if (step === 0) break;
      const next = clamp(n - BigInt(step));
      if (next === n) break;
      n = next;
    }
    while (n > 0n && (await this.ts(n)) > ts) n--;
    while (n < L.number && (await this.ts(n + 1n)) <= ts) n++;
    return n;
  }

  async callbackLogs(block: number): Promise<any[]> {
    const hit = this.cache.get(block);
    if (hit) return hit;
    if (this.callsMade >= this.maxCalls) throw new Error("rnk lookup budget exhausted");
    this.callsMade++;
    const res = (await this.rpc.call<any[] | null>("rnk_getCallBackLogs", [block])) ?? [];
    this.cache.set(block, res);
    return res;
  }

  async find(
    destChainId: number,
    destContract: string,
    tsFrom: bigint,
    tsTo: bigint,
    match: (payload: Hex) => boolean,
  ): Promise<ReactiveMatch | null> {
    if (this.disabled) return null;
    try {
      const b0 = await this.blockAtOrBefore(tsFrom);
      let b1 = await this.blockAtOrBefore(tsTo);
      if (b1 - b0 > BigInt(this.maxBlocksPerQuery)) b1 = b0 + BigInt(this.maxBlocksPerQuery);
      const dest = destContract.toLowerCase();
      const blocks: number[] = [];
      for (let b = Number(b0); b <= Number(b1); b++) blocks.push(b);
      // rnk_getCallBackLogs takes ~4s per call on Lasna: fetch in parallel batches, scan in order,
      // stop at the first batch that contains a match.
      for (let i = 0; i < blocks.length; i += this.concurrency) {
        const batch = blocks.slice(i, i + this.concurrency);
        await Promise.all(batch.map((b) => this.callbackLogs(b)));
        for (const b of batch) {
          for (const entry of await this.callbackLogs(b)) {
            for (const lg of entry.logs ?? []) {
              const t = (lg.topics ?? []) as Hex[];
              if (t.length < 3) continue;
              if (BigInt(t[1]) !== BigInt(destChainId)) continue;
              if (`0x${t[2].slice(26)}`.toLowerCase() !== dest) continue;
              let payload: Hex;
              try {
                [payload] = decodeAbiParameters([{ type: "bytes" }], lg.data) as [Hex];
              } catch {
                continue;
              }
              if (match(payload)) {
                return {
                  reactiveTx: (entry.trx?.hash ?? lg.transactionHash) as Hex,
                  lasnaBlock: b,
                  rc: (entry.migrationProxy?.RnkContract ?? lg.address ?? null) as Hex | null,
                };
              }
            }
          }
        }
      }
    } catch (e) {
      const msg = (e as Error).message;
      if (/method.*not.*(found|exist|available)|budget/i.test(msg)) this.disabled = true;
      console.error(`  [lasna] reactive-tx lookup failed: ${msg}`);
    }
    return null;
  }
}

/** Payload matcher for `execute`; with `originTx` omitted it matches on the trigger id only. */
export function matchExecute(triggerId: bigint, originTx?: Hex) {
  return (payload: Hex) => {
    try {
      const d = decodeFunctionData({ abi: executorAbi, data: payload });
      if (d.functionName !== "execute") return false;
      const a = d.args as readonly unknown[];
      return (a[1] as bigint) === triggerId && (originTx === undefined || BigInt(a[4] as bigint) === BigInt(originTx));
    } catch {
      return false;
    }
  };
}

/** Payload matcher for `VaultHub.run`. */
export function matchRun(vault: Hex, orderId: bigint, action: number) {
  return (payload: Hex) => {
    try {
      const d = decodeFunctionData({ abi: hubAbi, data: payload });
      if (d.functionName !== "run") return false;
      const a = d.args as readonly unknown[];
      return (
        (a[1] as string).toLowerCase() === vault.toLowerCase() && (a[2] as bigint) === orderId && Number(a[3]) === action
      );
    } catch {
      return false;
    }
  };
}

export function lasnaRpc(chains: Map<number, ChainCfg>): Rpc | null {
  const c = chains.get(LASNA_ID);
  return c?.rpc.length ? new Rpc(c.rpc, "lasna") : null;
}
export type { Hex };
