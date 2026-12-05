// Pronoia evidence collector: origin tx -> Lasna reactive tx -> destination callback tx, with explorer
// links, for Reflex `Fired` and Orders `OrderExecuted`, plus Lasna-side counts (RegimeClassified by
// regime, Proposed, ActionProposed, CallbackRequested). Writes config/evidence.json, markdown to stdout.
//
//   npx tsx tools/evidence/collect.ts [--chains 1301,84532] [--deployments config/deployments]
//        [--from-block N] [--lasna-from-block N] [--lookback N] [--chunk N] [--rpc id=url,...]
//        [--out config/evidence.json] [--no-reactive] [--no-lasna] [--max-reactive N]
//
// Read-only. Deps resolve from tools/latency/node_modules via ../latency/lib.ts.

import {
  LASNA_ID,
  LasnaLookup,
  Rpc,
  addrLink,
  applyRpcOverrides,
  argStr,
  decodeLog,
  deploymentsDir,
  discoverDestChains,
  executorAbi,
  hubAbi,
  lasnaRpc,
  ledgerAbi,
  loadChains,
  loadDeployment,
  matchExecute,
  matchRun,
  mdLink,
  mdTable,
  parseArgs,
  reactiveAbi,
  repoPath,
  resolveFromBlock,
  short,
  topic0,
  txLink,
  writeJson,
  type Args,
  type ChainCfg,
  type Hex,
} from "../latency/lib.ts";

const REGIMES = ["CALM", "VOLATILE", "TOXIC"];
const ORDER_ACTIONS = ["DCA", "SPLIT", "ARMED", "SUCCESSION", "FROZEN", "UNFROZEN", "PAY", "REBALANCE", "LINKED_SUCCESSION", "PRICE_EXIT", "PULL"];
/** What the reactive contract reacted to for each action (index = OrderCodes.A_*). UNFROZEN and
 *  PULL are plain user transactions (guardian / spender), so there is no reactive tx to find. */
const ORDER_ORIGIN = [
  "Lasna cron tick",
  "incoming Transfer",
  "Lasna cron tick",
  "Lasna cron tick",
  "vault Outflow (or guardian tx)",
  "guardian tx",
  "Lasna cron tick",
  "pool Swap",
  "Lasna cron tick",
  "pool Swap",
  "spender tx",
];
const DIRECT_ACTIONS = new Set([5, 10]);

interface Row {
  kind: "Fired" | "OrderExecuted";
  chainId: number;
  detail: string;
  originTx: Hex | null;
  originTxUrl: string | null;
  originNote?: string;
  reactiveTx: Hex | null;
  reactiveTxUrl: string | null;
  lasnaBlock: number | null;
  callbackTx: Hex;
  callbackTxUrl: string | null;
  callbackBlock: number;
  callbackTs: number | null;
  latencySec: number | null;
}

async function lasnaCounts(chains: Map<number, ChainCfg>, args: Args, lasnaDep: Record<string, string>) {
  const cfg = chains.get(LASNA_ID)!;
  const rpc = new Rpc(cfg.rpc, "lasna");
  const latest = await rpc.blockNumber();
  const chunk = BigInt(argStr(args, "chunk") ?? "10000");
  const a2: Args = { ...args };
  if (argStr(args, "lasna-from-block")) a2["from-block"] = argStr(args, "lasna-from-block")!;
  else delete a2["from-block"];

  const out: Record<string, unknown> = { explorer: cfg.explorer, toBlock: Number(latest) };
  const t = {
    regime: topic0(reactiveAbi, "RegimeClassified"),
    proposed: topic0(reactiveAbi, "Proposed"),
    action: topic0(reactiveAbi, "ActionProposed"),
    cb: topic0(reactiveAbi, "CallbackRequested"),
  };
  for (const name of ["reflex", "orders"] as const) {
    const addr = lasnaDep[name] as Hex | undefined;
    if (!addr) continue;
    const from = await resolveFromBlock(rpc, a2, lasnaDep, addr, latest);
    console.error(`[lasna] ${name} ${addr} logs ${from}..${latest}`);
    const logs = await rpc.getLogs({ address: addr, topics: [[t.regime, t.proposed, t.action, t.cb]] }, from, latest, chunk);
    const c = { RegimeClassified: 0, byRegime: { CALM: 0, VOLATILE: 0, TOXIC: 0 } as Record<string, number>, Proposed: 0, ActionProposed: 0, CallbackRequested: 0 };
    let lastRegime: { tx: Hex; regime: string; url: string | null } | null = null;
    for (const l of logs) {
      const k = l.topics[0];
      if (k === t.regime) {
        c.RegimeClassified++;
        const { args: a } = decodeLog<{ regime: number }>(reactiveAbi, l);
        const r = REGIMES[Number(a.regime)] ?? String(a.regime);
        c.byRegime[r] = (c.byRegime[r] ?? 0) + 1;
        lastRegime = { tx: l.transactionHash, regime: r, url: txLink(cfg.explorer, l.transactionHash) };
      } else if (k === t.proposed) c.Proposed++;
      else if (k === t.action) c.ActionProposed++;
      else if (k === t.cb) c.CallbackRequested++;
    }
    out[name] = { address: addr, url: addrLink(cfg.explorer, addr), fromBlock: Number(from), ...c, lastRegime };
  }
  return out;
}

async function chainRows(
  chainId: number,
  chains: Map<number, ChainCfg>,
  args: Args,
  lasna: LasnaLookup | null,
  budget: { left: number },
): Promise<{ rows: Row[]; summary: Record<string, unknown> }> {
  const cfg = chains.get(chainId);
  if (!cfg) throw new Error(`chain ${chainId} not in config/chains.json (use --rpc ${chainId}=<url>)`);
  const dep = loadDeployment(deploymentsDir(args), chainId);
  if (!dep) throw new Error(`no ${deploymentsDir(args)}/${chainId}.json`);
  const lasnaExplorer = chains.get(LASNA_ID)?.explorer;
  const rpc = new Rpc(cfg.rpc, cfg.key);
  const latest = await rpc.blockNumber();
  const chunk = BigInt(argStr(args, "chunk") ?? "10000");
  const rows: Row[] = [];
  const summary: Record<string, unknown> = { chain: cfg.name, toBlock: Number(latest) };
  const tsCache = new Map<number, number>();
  const tsOf = async (b: number) => {
    if (!tsCache.has(b)) tsCache.set(b, Number((await rpc.block(BigInt(b))).timestamp));
    return tsCache.get(b)!;
  };

  // ---------------- Reflex: Fired (+ Measured in the same tx gives the origin swap tx)
  if (dep.executor) {
    const from = await resolveFromBlock(rpc, args, dep, dep.executor as Hex, latest);
    console.error(`[${cfg.key}] Fired/Skipped from ${dep.executor} ${from}..${latest}`);
    const fired = await rpc.getLogs(
      { address: dep.executor as Hex, topics: [[topic0(executorAbi, "Fired"), topic0(executorAbi, "Skipped")]] },
      from,
      latest,
      chunk,
    );
    const measured = new Map<string, { originTx: Hex; originBlock: bigint; originTs: bigint; cbTs: bigint; latencySec: bigint }>();
    if (dep.ledger) {
      const ml = await rpc.getLogs({ address: dep.ledger as Hex, topics: [topic0(ledgerAbi, "Measured")] }, from, latest, chunk);
      for (const l of ml) {
        const { args: a } = decodeLog<any>(ledgerAbi, l);
        measured.set(`${l.transactionHash}:${a.triggerId}`, a);
      }
    }
    let nFired = 0;
    let nSkipped = 0;
    for (const l of fired) {
      const ev = decodeLog<any>(executorAbi, l);
      if (ev.eventName === "Skipped") {
        nSkipped++;
        continue;
      }
      nFired++;
      const a = ev.args as { id: bigint; regime: number; tickNow: number; effLevel: number; amountOut: bigint };
      const m = measured.get(`${l.transactionHash}:${a.id}`);
      const cbBlock = Number(BigInt(l.blockNumber));
      const row: Row = {
        kind: "Fired",
        chainId,
        detail: `trigger ${a.id} regime ${REGIMES[a.regime] ?? a.regime} tick ${a.tickNow} eff ${a.effLevel}`,
        originTx: m?.originTx ?? null,
        originTxUrl: txLink(cfg.explorer, m?.originTx),
        reactiveTx: null,
        reactiveTxUrl: null,
        lasnaBlock: null,
        callbackTx: l.transactionHash,
        callbackTxUrl: txLink(cfg.explorer, l.transactionHash),
        callbackBlock: cbBlock,
        callbackTs: m ? Number(m.cbTs) : null,
        latencySec: m && m.originTs > 0n ? Number(m.latencySec) : null,
      };
      if (lasna && !lasna.disabled && budget.left > 0) {
        budget.left--;
        const cbTs = m ? m.cbTs : BigInt(await tsOf(cbBlock));
        const fromTs = m && m.originTs > 0n ? m.originTs - 14n : cbTs - 120n;
        const hit = await lasna.find(chainId, dep.executor, fromTs, cbTs + 7n, m ? matchExecute(a.id, m.originTx) : matchExecute(a.id));
        if (hit) {
          row.reactiveTx = hit.reactiveTx;
          row.reactiveTxUrl = txLink(lasnaExplorer, hit.reactiveTx);
          row.lasnaBlock = hit.lasnaBlock;
        }
      }
      rows.push(row);
    }
    summary.executor = { address: dep.executor, url: addrLink(cfg.explorer, dep.executor), Fired: nFired, Skipped: nSkipped, Measured: measured.size };
  }

  // ---------------- Orders: OrderExecuted (origin per action: cron tick, Transfer, Outflow or Swap)
  if (dep.hub) {
    const from = await resolveFromBlock(rpc, args, dep, dep.hub as Hex, latest);
    console.error(`[${cfg.key}] OrderExecuted/OrderSkipped from ${dep.hub} ${from}..${latest}`);
    const logs = await rpc.getLogs(
      { address: dep.hub as Hex, topics: [[topic0(hubAbi, "OrderExecuted"), topic0(hubAbi, "OrderSkipped")]] },
      from,
      latest,
      chunk,
    );
    let nExec = 0;
    let nSkip = 0;
    const byAction: Record<string, number> = {};
    for (const l of logs) {
      const ev = decodeLog<any>(hubAbi, l);
      if (ev.eventName === "OrderSkipped") {
        nSkip++;
        continue;
      }
      nExec++;
      const a = ev.args as { vault: Hex; orderId: bigint; action: number; ts: bigint };
      const act = ORDER_ACTIONS[a.action] ?? String(a.action);
      byAction[act] = (byAction[act] ?? 0) + 1;
      const row: Row = {
        kind: "OrderExecuted",
        chainId,
        detail: `vault ${short(a.vault)} order ${a.orderId} ${act}`,
        originTx: null,
        originTxUrl: null,
        originNote: ORDER_ORIGIN[Number(a.action)] ?? "-",
        reactiveTx: null,
        reactiveTxUrl: null,
        lasnaBlock: null,
        callbackTx: l.transactionHash,
        callbackTxUrl: txLink(cfg.explorer, l.transactionHash),
        callbackBlock: Number(BigInt(l.blockNumber)),
        callbackTs: Number(a.ts),
        latencySec: null,
      };
      if (lasna && !lasna.disabled && budget.left > 0 && !DIRECT_ACTIONS.has(Number(a.action))) {
        budget.left--;
        const hit = await lasna.find(chainId, dep.hub, a.ts - 60n, a.ts + 7n, matchRun(a.vault, a.orderId, Number(a.action)));
        if (hit) {
          row.reactiveTx = hit.reactiveTx;
          row.reactiveTxUrl = txLink(lasnaExplorer, hit.reactiveTx);
          row.lasnaBlock = hit.lasnaBlock;
        }
      }
      rows.push(row);
    }
    summary.hub = { address: dep.hub, url: addrLink(cfg.explorer, dep.hub), OrderExecuted: nExec, OrderSkipped: nSkip, byAction };
  }
  return { rows, summary };
}

async function main() {
  const args = parseArgs();
  const chains = loadChains();
  applyRpcOverrides(chains, args);
  const dir = deploymentsDir(args);
  const chainArg = argStr(args, "chains");
  const ids = chainArg ? chainArg.split(",").map((s) => Number(s.trim())).filter(Boolean) : discoverDestChains(dir);

  const lrpc = args["no-reactive"] ? null : lasnaRpc(chains);
  const lasna = lrpc ? new LasnaLookup(lrpc, chains.get(LASNA_ID)?.blockTimeMs ?? 1000) : null;
  const budget = { left: Number(argStr(args, "max-reactive") ?? "60") };

  const evidence: Record<string, unknown> = { generatedAt: new Date().toISOString(), lasna: null, chains: {}, rows: [] };
  const lasnaDep = loadDeployment(dir, LASNA_ID);
  if (lasnaDep && !args["no-lasna"]) {
    try {
      evidence.lasna = await lasnaCounts(chains, args, lasnaDep);
    } catch (e) {
      console.error(`[lasna] counts FAILED: ${(e as Error).message}`);
    }
  } else if (!lasnaDep) console.error(`[lasna] no ${dir}/${LASNA_ID}.json, skipping Lasna counts`);

  const rows: Row[] = [];
  for (const id of ids) {
    try {
      const r = await chainRows(id, chains, args, lasna, budget);
      (evidence.chains as Record<string, unknown>)[id] = r.summary;
      rows.push(...r.rows);
    } catch (e) {
      console.error(`[${id}] FAILED: ${(e as Error).message}`);
      (evidence.chains as Record<string, unknown>)[id] = { error: (e as Error).message };
    }
  }
  evidence.rows = rows;
  evidence.reactiveLookup = lasna ? { rnkCalls: lasna.callsMade, disabled: lasna.disabled } : null;
  const out = repoPath(argStr(args, "out") ?? "config/evidence.json");
  writeJson(out, evidence);
  console.error(`wrote ${out}`);

  // ---------------- markdown
  console.log("## Pronoia on-chain evidence\n");
  const L = evidence.lasna as any;
  if (L) {
    console.log("### Reactive Network (Lasna)\n");
    console.log(
      mdTable(
        ["contract", "RegimeClassified", "CALM / VOLATILE / TOXIC", "Proposed", "ActionProposed", "CallbackRequested"],
        (["reflex", "orders"] as const)
          .filter((k) => L[k])
          .map((k) => [
            mdLink(`${k} ${short(L[k].address)}`, L[k].url),
            L[k].RegimeClassified,
            `${L[k].byRegime.CALM} / ${L[k].byRegime.VOLATILE} / ${L[k].byRegime.TOXIC}`,
            L[k].Proposed,
            L[k].ActionProposed,
            L[k].CallbackRequested,
          ]),
      ),
    );
    console.log();
  }
  console.log("### Destination chains\n");
  console.log(
    mdTable(
      ["chain", "Fired", "Skipped", "Measured", "OrderExecuted", "OrderSkipped"],
      Object.entries(evidence.chains as Record<string, any>).map(([id, s]) => [
        `${s.chain ?? id} (${id})`,
        s.executor?.Fired ?? "-",
        s.executor?.Skipped ?? "-",
        s.executor?.Measured ?? "-",
        s.hub?.OrderExecuted ?? "-",
        s.hub?.OrderSkipped ?? "-",
      ]),
    ),
  );
  console.log("\n### Origin -> reactive -> callback\n");
  if (!rows.length) console.log("_no callbacks found_");
  else
    console.log(
      mdTable(
        ["event", "chain", "detail", "origin tx", "reactive tx (Lasna)", "callback tx", "latency (s)"],
        rows.map((r) => [
          r.kind,
          r.chainId,
          r.detail,
          r.originTx ? mdLink(short(r.originTx), r.originTxUrl) : (r.originNote ?? "-"),
          r.reactiveTx ? mdLink(short(r.reactiveTx), r.reactiveTxUrl) : "-",
          mdLink(short(r.callbackTx), r.callbackTxUrl),
          r.latencySec ?? "-",
        ]),
      ),
    );
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});

