// Pronoia latency report: reads LatencyLedger `Measured` logs on each destination chain and prints
// n / p50 / p95 / max / mean of the full-loop latency (origin swap -> Lasna reactive tx -> callback).
//
//   npx tsx tools/latency/report.ts [--chains 1301,84532] [--deployments config/deployments]
//        [--from-block N] [--lookback N] [--chunk N] [--rpc 1301=https://...,31337=http://127.0.0.1:8545]
//        [--out-dir config] [--no-reactive] [--max-reactive N]
//
// Read-only: eth_* reads on destinations, rnk_getCallBackLogs on Lasna for the reactive-tx lookup.

import type { Hex } from "viem";
import { resolve } from "node:path";
import {
  LASNA_ID,
  LasnaLookup,
  Rpc,
  applyRpcOverrides,
  argStr,
  decodeLog,
  deploymentsDir,
  discoverDestChains,
  fmt,
  lasnaRpc,
  ledgerAbi,
  loadChains,
  loadDeployment,
  matchExecute,
  mdLink,
  mdTable,
  parseArgs,
  repoPath,
  resolveFromBlock,
  short,
  stats,
  textTable,
  topic0,
  txLink,
  writeJson,
  type Stats,
} from "./lib.ts";

interface Measurement {
  triggerId: string;
  originBlock: number;
  cbBlock: number;
  blockDelta: number;
  originTs: number;
  cbTs: number;
  latencySec: number;
  valid: boolean; // originTs known (ledger stores latency 0 when the pool has no swapTs for the block)
  originTx: Hex;
  callbackTx: Hex;
  originTxUrl: string | null;
  callbackTxUrl: string | null;
  reactiveTx: Hex | null;
  reactiveTxUrl: string | null;
  lasnaBlock: number | null;
}

interface ChainReport {
  chainId: number;
  chain: string;
  ledger: string;
  executor: string | null;
  fromBlock: number;
  toBlock: number;
  generatedAt: string;
  stats: Stats;
  blockDeltaStats: Stats;
  invalid: number;
  reactiveLookup: { attempted: number; found: number };
  measurements: Measurement[];
}

async function reportChain(chainId: number, args: ReturnType<typeof parseArgs>, lasna: LasnaLookup | null) {
  const chains = loadChains();
  applyRpcOverrides(chains, args);
  const cfg = chains.get(chainId);
  if (!cfg) throw new Error(`chain ${chainId} not in config/chains.json (use --rpc ${chainId}=<url>)`);
  const dep = loadDeployment(deploymentsDir(args), chainId);
  if (!dep?.ledger) throw new Error(`no ledger in ${deploymentsDir(args)}/${chainId}.json`);

  const rpc = new Rpc(cfg.rpc, cfg.key);
  const latest = await rpc.blockNumber();
  const from = await resolveFromBlock(rpc, args, dep, dep.ledger as Hex, latest);
  const chunk = BigInt(argStr(args, "chunk") ?? "10000");
  console.error(`[${cfg.key}] Measured logs from ${dep.ledger} blocks ${from}..${latest}`);

  const raw = await rpc.getLogs({ address: dep.ledger as Hex, topics: [topic0(ledgerAbi, "Measured")] }, from, latest, chunk);
  const maxReactive = Number(argStr(args, "max-reactive") ?? "50");
  let attempted = 0;
  let found = 0;
  const ms: Measurement[] = [];
  for (const l of raw) {
    const { args: a } = decodeLog<{
      triggerId: bigint;
      originBlock: bigint;
      originTx: Hex;
      originTs: bigint;
      cbTs: bigint;
      latencySec: bigint;
    }>(ledgerAbi, l);
    const cbBlock = Number(BigInt(l.blockNumber));
    const m: Measurement = {
      triggerId: a.triggerId.toString(),
      originBlock: Number(a.originBlock),
      cbBlock,
      blockDelta: cbBlock - Number(a.originBlock),
      originTs: Number(a.originTs),
      cbTs: Number(a.cbTs),
      latencySec: Number(a.latencySec),
      valid: a.originTs > 0n && a.cbTs >= a.originTs,
      originTx: a.originTx,
      callbackTx: l.transactionHash,
      originTxUrl: txLink(cfg.explorer, a.originTx),
      callbackTxUrl: txLink(cfg.explorer, l.transactionHash),
      reactiveTx: null,
      reactiveTxUrl: null,
      lasnaBlock: null,
    };
    if (lasna && !lasna.disabled && dep.executor && attempted < maxReactive && m.valid) {
      attempted++;
      const hit = await lasna.find(
        chainId,
        dep.executor,
        a.originTs - 14n, // allow for clock skew between chains
        a.cbTs + 7n,
        matchExecute(a.triggerId, a.originTx),
      );
      if (hit) {
        found++;
        m.reactiveTx = hit.reactiveTx;
        m.lasnaBlock = hit.lasnaBlock;
        m.reactiveTxUrl = txLink(loadChains().get(LASNA_ID)?.explorer, hit.reactiveTx);
      }
    }
    ms.push(m);
  }

  const valid = ms.filter((m) => m.valid);
  const report: ChainReport = {
    chainId,
    chain: cfg.name,
    ledger: dep.ledger,
    executor: dep.executor ?? null,
    fromBlock: Number(from),
    toBlock: Number(latest),
    generatedAt: new Date().toISOString(),
    stats: stats(valid.map((m) => m.latencySec)),
    blockDeltaStats: stats(valid.map((m) => m.blockDelta)),
    invalid: ms.length - valid.length,
    reactiveLookup: { attempted, found },
    measurements: ms,
  };
  return { report, explorer: cfg.explorer };
}

async function main() {
  const args = parseArgs();
  const dir = deploymentsDir(args);
  const chainArg = argStr(args, "chains");
  const ids = chainArg ? chainArg.split(",").map((s) => Number(s.trim())).filter(Boolean) : discoverDestChains(dir);
  if (!ids.length) {
    console.error(`no destination chains: pass --chains or add ${dir}/<chainId>.json`);
    process.exit(1);
  }
  const outDir = repoPath(argStr(args, "out-dir") ?? "config");

  const chains = loadChains();
  applyRpcOverrides(chains, args);
  const lrpc = args["no-reactive"] ? null : lasnaRpc(chains);
  const lasna = lrpc ? new LasnaLookup(lrpc, chains.get(LASNA_ID)?.blockTimeMs ?? 1000) : null;

  const reports: ChainReport[] = [];
  let failed = 0;
  for (const id of ids) {
    try {
      const { report } = await reportChain(id, args, lasna);
      const out = resolve(outDir, `latency.${id}.json`);
      writeJson(out, report);
      console.error(`[${id}] ${report.measurements.length} measurements -> ${out}`);
      reports.push(report);
    } catch (e) {
      failed++;
      console.error(`[${id}] FAILED: ${(e as Error).message}`);
    }
  }

  const headers = ["chain", "id", "n", "p50 (s)", "p95 (s)", "max (s)", "mean (s)", "p50 blocks", "invalid", "reactive tx found"];
  const rows = reports.map((r) => [
    r.chain,
    r.chainId,
    r.stats.n,
    fmt(r.stats.p50),
    fmt(r.stats.p95),
    fmt(r.stats.max),
    fmt(r.stats.mean),
    fmt(r.blockDeltaStats.p50),
    r.invalid,
    `${r.reactiveLookup.found}/${r.reactiveLookup.attempted}`,
  ]);
  console.log("\nPronoia Reflex latency (origin swap -> callback), seconds\n");
  console.log(textTable(headers, rows));
  console.log("\n" + mdTable(headers, rows));

  for (const r of reports) {
    if (!r.measurements.length) continue;
    console.log(`\n#### ${r.chain} (${r.chainId}) measurements\n`);
    console.log(
      mdTable(
        ["trigger", "latency (s)", "blocks", "origin tx", "reactive tx (Lasna)", "callback tx"],
        r.measurements.map((m) => [
          m.triggerId,
          m.valid ? m.latencySec : "n/a",
          m.blockDelta,
          mdLink(short(m.originTx), m.originTxUrl),
          m.reactiveTx ? mdLink(short(m.reactiveTx), m.reactiveTxUrl) : "-",
          mdLink(short(m.callbackTx), m.callbackTxUrl),
        ]),
      ),
    );
  }
  if (failed && !reports.length) process.exit(1);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
