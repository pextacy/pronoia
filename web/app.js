// Pronoia dashboard. Static, no build step, reads on-chain state and events only.
// Serve from the repo root (python3 -m http.server) and open /web/.
import {
  createPublicClient,
  http,
  parseAbi,
  formatUnits,
  formatEther,
  hexToString,
  decodeAbiParameters,
  encodeAbiParameters,
  keccak256,
} from "https://esm.sh/viem@2";

// ---------------------------------------------------------------- config

const LASNA = 5318007;
const DESTS = [1301, 84532];

const params = new URLSearchParams(location.search);
const LOOKBACK_HOURS = Number(params.get("hours")) > 0 ? Number(params.get("hours")) : 72;
const N_ROWS = Number(params.get("n")) > 0 ? Math.min(Number(params.get("n")), 500) : 40;
const SPARK_N = 60;
const POLL_MS = 20_000;
const MAX_MARKETS = 8; // markets(i) / nous(i) reads per sync

// RPCs ordered by getLogs range tolerance (measured: lasna-rpc 30k blocks, publicnode >= 50k,
// sepolia.unichain.org 1k, sepolia.base.org 200). Chunks halve automatically on range errors.
const CHAINS = {
  [LASNA]: {
    name: "Reactive Lasna",
    short: "Lasna",
    rpcs: ["https://lasna-rpc.rnk.dev/"],
    explorer: "https://lasna.reactscan.net",
    native: "lREACT",
    blockTimeMs: 1000,
    chunk: 30_000n,
    chunk0: 30_000n,
  },
  1301: {
    name: "Unichain Sepolia",
    short: "Unichain",
    rpcs: ["https://unichain-sepolia-rpc.publicnode.com", "https://sepolia.unichain.org"],
    explorer: "https://sepolia.uniscan.xyz",
    native: "ETH",
    blockTimeMs: 1000,
    chunk: 50_000n,
    chunk0: 50_000n,
  },
  84532: {
    name: "Base Sepolia",
    short: "Base",
    rpcs: ["https://base-sepolia-rpc.publicnode.com", "https://sepolia.base.org"],
    explorer: "https://sepolia.basescan.org",
    native: "ETH",
    blockTimeMs: 2000,
    chunk: 50_000n,
    chunk0: 50_000n,
  },
};
const MIN_CHUNK = 100n;

// Event ABIs, copied verbatim from the Solidity sources:
//   src/core/Events.sol (INousEvents, IPoolEvents, IReflexEvents, IReflexOptionEvents,
//     IVaultHubEvents, IVaultHubOrderEvents)
//   src/core/PronoiaReactive.sol, src/reflex/ReflexReactive.sol, src/orders/OrdersReactive.sol
//   src/reflex/ReflexExecutor.sol, src/reflex/LatencyLedger.sol, src/reflex/MockLender.sol
//   src/sentinel/SentinelEvents.sol, src/alerts/AlertEvents.sol
const EV_RC = parseAbi([
  // INousEvents (ReflexReactive)
  "event RegimeClassified(uint256 indexed chainId, address indexed pool, uint8 raw, uint8 regime, int256 logitCalm, int256 logitVolatile, int256 logitToxic)",
  // PronoiaReactive (both RCs)
  "event Subscribed(uint256 indexed chainId, address indexed target, uint256 topic0)",
  "event Paused()",
  "event Resumed()",
  "event CallbackRequested(uint256 indexed chainId, address indexed recipient, uint64 gasLimit, bytes4 selector)",
  "event FundingLow(uint256 balance, uint256 floor)",
  // ReflexReactive
  "event MarketAdded(uint256 indexed market, uint256 indexed chainId, address pool, address executor)",
  "event TriggerMirrored(uint256 indexed key, uint8 kind, int24 level, int24 soft, uint256 watchMarket)",
  "event OracleSet(uint256 indexed market, address oracle)",
  "event RegimePushed(uint256 indexed market, bytes32 indexed poolId, uint8 regime, uint8 prevRegime, uint64 seq)",
  "event MarginSet(int256 minToxicMargin)",
  "event TriggerRejected(uint256 indexed key, string why)",
  "event Proposed(uint256 indexed key, uint256 indexed chainId, uint8 regime, int24 tick, int24 effLevel, bool toxicCaused)",
  "event Deferred(uint256 indexed market, uint256 armed)",
  "event Rearmed(uint256 indexed key, uint8 reason)",
  "event CallbackDropped(uint256 indexed chainId, address indexed recipient, bytes4 selector, uint256 used)",
  // OrdersReactive
  "event HubAdded(uint256 indexed chainId, address hub, address stable)",
  "event CronSet(uint256 topic)",
  "event OrderMirrored(bytes32 indexed key, uint8 kind)",
  "event ActionProposed(bytes32 indexed key, uint256 indexed chainId, address vault, uint8 action, uint256 amount)",
  "event DcaDeferred(bytes32 indexed key, uint256 regime)",
  "event RebalanceWatchStarted(uint256 indexed chainId, address indexed pool)",
  "event RebalanceProposed(bytes32 indexed key, uint256 priceX18, uint256 shareBps)",
  "event OrderRejected(bytes32 indexed key, string why)",
  "event LinkMirrored(bytes32 indexed linkKey, uint256 indexed srcChainId, address indexed srcVault)",
  "event LinkRejected(bytes32 indexed linkKey, string why)",
  "event LinkedSuccessionProposed(bytes32 indexed srcKey, bytes32 indexed linkKey, uint256 indexed chainId)",
]);
const EV_DEST = parseAbi([
  // IPoolEvents (PronoiaPool)
  "event Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)",
  // IReflexEvents (ReflexExecutor)
  "event TriggerSet(uint256 indexed id, address indexed owner, uint8 kind, int24 level, int24 soft, uint24 trailDist, uint8 toxicTighten, int24 tickAtSet)",
  "event TriggerCancelled(uint256 indexed id)",
  "event Fired(uint256 indexed id, uint8 regime, int24 tickNow, int24 effLevel, uint256 amountOut, bool toxicCaused)",
  "event Skipped(uint256 indexed id, uint8 reason)",
  // IReflexOptionEvents (ReflexExecutor)
  "event TriggerOptions(uint256 indexed id, uint8 confirm, uint32 watchChainId, uint64 validUntil, uint32 maxAge)",
  "event TriggerAmended(uint256 indexed id, int24 level, int24 soft, uint24 trailDist, uint8 toxicTighten, uint16 slippageBps)",
  "event TriggerExpired(uint256 indexed id)",
  "event BracketLinked(uint256 indexed stopId, uint256 indexed takeId, address indexed owner, uint128 amount)",
  "event BracketResolved(uint256 indexed firedId, uint256 indexed cancelledId)",
  "event LadderOpened(uint256 indexed firstId, uint256 count, address indexed owner, uint128 totalAmount)",
  "event CrossExecuted(uint256 indexed id, uint256 indexed originChainId, uint256 originBlock, uint256 seenTs, uint256 ageSec)",
  "event OpenPaused(bool paused, address indexed by)",
  // ReflexExecutor (contract-level events)
  "event TriggerTransferred(uint256 indexed id, address indexed from, address indexed to)",
  "event TriggerLabeled(uint256 indexed id, bytes32 label)",
  "event TwapGuardSet(uint256 indexed id, uint24 maxDeviationTicks)",
  // RegimeOracle
  "event RegimeUpdated(bytes32 indexed poolId, uint256 indexed originChainId, address indexed pool, uint8 regime, uint8 prevRegime, int256 logitCalm, int256 logitVolatile, int256 logitToxic, uint64 seq, uint256 originBlock)",
  // LatencyLedger
  "event Measured(uint256 indexed triggerId, uint256 indexed originBlock, bytes32 originTx, uint256 originTs, uint256 cbTs, uint256 latencySec)",
  // MockLender
  "event LoanOpened(uint256 indexed loanId, address indexed owner, uint256 collateral, uint256 debt)",
  "event GuardianSet(uint256 indexed loanId, address guardian)",
  "event Deleveraged(uint256 indexed loanId, uint256 collSold, uint256 repaid, uint256 healthBpsAfter)",
  "event Repaid(uint256 indexed loanId, uint256 amount)",
  "event CollateralWithdrawn(uint256 indexed loanId, uint256 amount)",
  // IVaultHubEvents (VaultHub)
  "event VaultCreated(address indexed vault, address indexed owner)",
  "event OrderSet(address indexed vault, uint256 indexed orderId, uint8 kind, bytes params)",
  "event OrderCancelled(address indexed vault, uint256 indexed orderId)",
  "event Ping(address indexed vault, uint256 ts)",
  "event Outflow(address indexed vault, address indexed token, uint256 amount, uint256 ts)",
  "event OrderExecuted(address indexed vault, uint256 indexed orderId, uint8 action, uint256 ts)",
  "event OrderSkipped(address indexed vault, uint256 indexed orderId, uint8 action, bytes reason)",
  // IVaultHubOrderEvents (VaultHub)
  "event Inflow(address indexed vault, address indexed token, address from, uint256 amount, uint256 ts)",
  "event OrderCompleted(address indexed vault, uint256 indexed orderId, uint32 runs, uint256 ts)",
  "event OrderPaused(address indexed vault, uint256 indexed orderId, bool paused)",
  "event OrderAmended(address indexed vault, uint256 indexed orderId, bytes params)",
  "event OwnerRecovered(address indexed vault, address indexed previous, address indexed next)",
]);
const REFLEX_RC_ABI = parseAbi([
  "function regimeOfChain(uint256 chainId) view returns (uint256)",
  "function weightsHash() pure returns (bytes32)",
  "function paused() view returns (bool)",
  "function subscriptionCount() view returns (uint256)",
  "function marketCount() view returns (uint256)",
  "function activeCount(uint256 market) view returns (uint256)",
  "function markets(uint256) view returns (uint256 chainId, address pool, address executor, address oracle, uint32 blockTimeMs, int24 lastTick, uint64 swaps, uint64 pushSeq)",
  "function nous(uint256) view returns (int32 lastTick, int32 lastR, int8 streak, bool init, uint8 regime, uint8 pending, uint8 votes, uint64 lastBlock, uint64 emaAbsR, uint128 emaSize, uint128 lastLiq)",
]);
const ORDERS_RC_ABI = parseAbi([
  "function paused() view returns (bool)",
  "function subscriptionCount() view returns (uint256)",
  "function hubCount() view returns (uint256)",
  "function timedCount() view returns (uint256)",
  "function ticks() view returns (uint256)",
  "function cronTopic() view returns (uint256)",
  "function regimeSource() view returns (address)",
]);
// Sentinel (src/sentinel/SentinelEvents.sol) and Alerts (src/alerts/AlertEvents.sol) logs.
const EV_X = parseAbi([
  // IThreatFeedEvents
  "event SpenderFlagged(address indexed spender, uint8 severity, bytes32 reason, address indexed curator)",
  "event SpenderCleared(address indexed spender, address indexed by)",
  "event CuratorSet(address indexed curator, bool enabled)",
  // IGuardedAllowanceEvents
  "event AllowanceGranted(address indexed owner, address indexed token, address indexed spender, uint128 capPerPeriod, uint32 period, uint64 validUntil)",
  "event AllowanceRevoked(address indexed owner, address indexed token, address indexed spender)",
  "event AllowanceSpent(address indexed owner, address indexed token, address indexed spender, address to, uint256 amount, uint256 remaining)",
  "event SpenderBlocked(address indexed spender, uint256 indexed flagChainId, uint8 severity)",
  "event SpenderUnblocked(address indexed spender, address indexed by)",
  // ISentinelEvents (SentinelReactive)
  "event FeedAdded(uint256 indexed chainId, address indexed feed)",
  "event GuardAdded(uint256 indexed chainId, address indexed guard)",
  "event MinSeveritySet(uint8 minSeverity)",
  "event SpenderBroadcast(address indexed spender, bool indexed blocked, uint256 indexed originChainId, uint8 severity, uint256 guards)",
  "event SignalIgnored(address indexed spender, uint256 indexed originChainId, uint8 severity, uint8 reason)",
  // IAlertBookEvents
  "event AlertCreated(uint256 indexed id, address indexed owner, uint8 kind, int24 level, int24 anchorTick, bool repeat, uint32 cooldown, uint64 validUntil, address hook, bytes32 label)",
  "event AlertAmended(uint256 indexed id, int24 level, uint32 cooldown)",
  "event AlertCancelled(uint256 indexed id)",
  "event AlertExpired(uint256 indexed id)",
  "event AlertTriggered(uint256 indexed id, address indexed owner, uint8 kind, int24 tick, uint8 regime, uint256 originBlock)",
  "event AlertSkipped(uint256 indexed id, uint8 reason)",
  "event AlertHookFailed(uint256 indexed id, address indexed hook)",
  // IAlertsReactiveEvents
  "event AlertBookAdded(uint256 indexed index, uint256 indexed chainId, address book, address pool, address oracle)",
  "event AlertMirrored(uint256 indexed key, uint8 kind, int24 level)",
  "event AlertRejected(uint256 indexed key, string why)",
  "event AlertProposed(uint256 indexed key, uint256 indexed chainId, int24 tick, uint8 regime)",
  "event AlertRearmed(uint256 indexed key, uint8 reason)",
  "event AlertRetired(uint256 indexed key)",
  "event AlertsDeferred(uint256 indexed book, uint256 waiting)",
]);
// Cheap view calls for the Contracts panel. Struct returns are written as tuples.
const VIEW_ABI = parseAbi([
  // PronoiaReactive (every RC)
  "function status() view returns ((address owner, bool paused, bool fundingLow, uint256 balance, uint256 debt, uint256 fundingFloor, uint256 subscriptions, uint64 reacts, uint64 callbacks, uint64 lastReactAt, uint32 maxCallbacksPerWindow, uint32 callbackWindow, uint32 callbacksInWindow))",
  // ReflexExecutor
  "function stats() view returns (uint64 opened, uint64 fired, uint64 cancelled, uint64 skipped, uint128 volumeIn)",
  "function triggerCount() view returns (uint256)",
  "function openPaused() view returns (bool)",
  "function twapWindow() view returns (uint32)",
  // LatencyLedger
  "function summary() view returns ((uint256 count, uint256 minSec, uint256 maxSec, uint256 meanMilli, uint256 p50Sec, uint256 p95Sec))",
  "function histogram() view returns (uint256[13])",
  // PronoiaPool
  "function tick() view returns (int24)",
  "function priceX18() view returns (uint256)",
  "function currentFee() view returns (uint24)",
  "function twapTick(uint32 window) view returns (int24 twap, uint32 covered)",
  "function twapDeviation(uint32 window) view returns (uint24)",
  // VaultHub, RegimeOracle, MockLender, NousFeePolicy
  "function vaultCount() view returns (uint256)",
  "function listenerCount() view returns (uint256)",
  "function loanCount() view returns (uint256)",
  "function schedule() view returns (uint24 calm, uint24 vol, uint24 toxic, uint24 stale, uint32 maxStale_)",
  // PronoiaRegistry
  "function entryCount() view returns (uint256)",
  "function list(uint256 offset, uint256 limit, bool liveOnly) view returns ((bytes32 name, address addr, uint8 module, uint16 version, bool deprecated, uint64 registeredAt, uint64 deployBlock, uint32 pairedChainId, address paired, string note)[])",
  // ModelCard
  "function verify() view returns (bool)",
  "function weightsHash() view returns (bytes32)",
  "function metrics() view returns ((uint32 samples, uint16 testAccuracyBps, uint16 balancedAccuracyBps, uint16 macroF1Bps, uint16 majorityBaselineBps, uint16 intFloatAgreementBps, uint32[9] confusion))",
  // Sentinel and Alerts
  "function flaggedCount() view returns (uint256)",
  "function blockedCount() view returns (uint256)",
  "function broadcastCount() view returns (uint256)",
  "function feedCount() view returns (uint256)",
  "function guardCount() view returns (uint256)",
  "function alertCount() view returns (uint256)",
  "function bookCount() view returns (uint256)",
  "function getAlert(uint256 id) view returns ((address owner, uint8 kind, uint8 status, bool repeat, int24 level, int24 anchor, uint32 cooldown, uint32 fireCount, uint64 validUntil, uint64 lastFireAt, address hook, bytes32 label))",
]);

// Optional deployment files next to <chainId>.json, written by DeploySentinel, DeployAlerts
// and DeployPlatform.
const EXTRA_FILES = ["sentinel", "alerts", "platform"];
// Deployment JSON key -> [contract name, module]. Module names follow PronoiaRegistry.
const MODULES = ["CORE", "REFLEX", "NOUS", "ORDERS", "SENTINEL", "ALERTS", "MOCK"];
const CONTRACT_NAMES = {
  reflex: ["ReflexReactive", "REFLEX"],
  orders: ["OrdersReactive", "ORDERS"],
  executor: ["ReflexExecutor", "REFLEX"],
  ledger: ["LatencyLedger", "REFLEX"],
  hub: ["VaultHub", "ORDERS"],
  oracle: ["RegimeOracle", "NOUS"],
  feePolicy: ["NousFeePolicy", "NOUS"],
  modelCard: ["ModelCard", "NOUS"],
  lender: ["MockLender", "MOCK"],
  pool: ["PronoiaPool", "MOCK"],
  mETH: ["MockETH", "MOCK"],
  mUSD: ["MockUSD", "MOCK"],
  registry: ["PronoiaRegistry", "CORE"],
  lens: ["PronoiaLens", "CORE"],
  proxy: ["CallbackProxy", "CORE"],
  deployer: ["Deployer (EOA)", "CORE"],
  sentinel: ["SentinelReactive", "SENTINEL"],
  threatFeed: ["ThreatFeed", "SENTINEL"],
  guard: ["GuardedAllowance", "SENTINEL"],
  guardedAllowance: ["GuardedAllowance", "SENTINEL"],
  alerts: ["AlertsReactive", "ALERTS"],
  book: ["AlertBook", "ALERTS"],
};
const CONTRACTS_EVERY = 3; // read contract views on every 3rd sync
const ALERT_KIND = ["PRICE_ABOVE", "PRICE_BELOW", "REGIME_IS", "MOVE_BPS"];
const ALERT_STATUS = { 1: "active", 2: "fired", 3: "cancelled", 4: "expired" };
const ALERT_SKIP = { 1: "INACTIVE", 2: "EXPIRED", 3: "COOLDOWN", 4: "NOT_MET", 255: "TIMEOUT" };
const SENTINEL_IGNORED = { 1: "severity below minimum", 2: "already blocked", 3: "not tracked", 4: "still flagged on another feed" };

const REGIME = ["CALM", "VOLATILE", "TOXIC"];
const TRIGGER_KIND = ["STOP", "TAKE", "TRAIL", "HF_GUARD", "BUY_DIP", "RANGE"];
const SKIP_REASON = {
  1: "INACTIVE",
  2: "ALREADY_FIRED",
  3: "NOT_CROSSED",
  4: "SLIPPAGE",
  5: "STALE",
  6: "TOO_OLD",
  7: "TOXIC_WAIT",
  8: "EXPIRED",
  9: "TWAP",
  255: "TIMEOUT", // re-arm only: no answer to the proposal within PROPOSAL_TIMEOUT
};
// ReflexReactive re-arms after these; every other skip reason is final.
// TWAP (9): spot too far from the pool TWAP, the manipulation guard.
const TRANSIENT_SKIP = new Set([3, 4, 6, 7, 9]);
const ORDER_KIND = ["DCA", "SPLIT", "DEADMAN", "BREAKER", "RECURRING", "REBALANCE", "DCA_CAPPED", "DEADMAN_LINK", "PRICE_EXIT", "ALLOWANCE"];
const ORDER_ACTION = ["DCA", "SPLIT", "ARMED", "SUCCESSION", "FROZEN", "UNFROZEN", "PAY", "REBALANCE", "LINKED_SUCCESSION", "PRICE_EXIT", "PULL"];
// Features.vote: 2 consecutive votes to change regime, 3 to return to CALM.
const VOTES_NEEDED = (pending) => (pending === 0 ? 3 : 2);

// ---------------------------------------------------------------- state

const S = {
  dep: {}, // chainId -> deployments json | null
  status: {}, // chainId -> { state, head, from, rpc, err }
  scanned: {}, // chainId -> last scanned block (bigint)
  seen: new Set(), // chainId:txHash:logIndex
  cls: [], // RegimeClassified rows
  regimeNow: {}, // dest chainId -> number (regimeOfChain)
  weights: { onchain: null, local: null },
  rc: { reflex: {}, orders: {} }, // view reads + event-derived counters per RC
  markets: [], // markets(i) + nous(i) + activeCount(i)
  rcFeed: [], // notable reactive-side events
  oracle: {}, // chainId -> RegimeUpdated rows (destination copy of the Nous regime)
  proposals: [], // Reflex Proposed
  actions: [], // Orders ActionProposed
  outcomes: new Map(), // `${cid}:${triggerId}` -> [{type, block, tx, ...}]
  orderOutcomes: new Map(), // order key (bytes32) -> [{type, action, block, tx, ...}]
  lastSwap: {}, // dest chainId -> { tick, block, count }
  trig: new Map(),
  meas: [],
  measByTx: new Map(),
  loans: new Map(),
  orders: new Map(),
  orderFeed: [],
  vaults: {},
  balances: {}, // address(lower) -> bigint
  ts: new Map(), // `${cid}:${block}` -> unix seconds
  files: {}, // chainId -> { core, sentinel, alerts, platform } deployment JSONs (null if absent)
  scannedX: {}, // chainId -> last block scanned for Sentinel and Alerts logs
  xstatus: {}, // chainId -> { err } of the Sentinel/Alerts scan
  registry: {}, // chainId -> PronoiaRegistry entries
  cinfo: {}, // `${cid}:${addr}` -> { balance, code, details }
  ledgerView: {}, // chainId -> { sum, hist } from LatencyLedger.summary()/histogram()
  execView: {}, // chainId -> { stats, count, openPaused, twapWindow }
  spenders: new Map(), // spender(lower) -> Sentinel state
  sentFeed: [],
  allowances: {}, // chainId -> { granted, revoked, spent }
  alerts: new Map(), // `${cid}:${id}` -> alert
  alertBooks: {}, // AlertsReactive book index -> { chainId, book }
  alertFeed: [],
  alertRc: { mirrored: 0, proposed: 0, retired: 0 },
  syncN: 0,
  busy: false,
  lastSync: null,
};

// ---------------------------------------------------------------- rpc

const clients = new Map();
function client(cid) {
  const c = CHAINS[cid];
  c.rpcIdx ??= 0;
  const url = c.rpcs[c.rpcIdx % c.rpcs.length];
  if (!clients.has(url)) {
    clients.set(url, createPublicClient({ transport: http(url, { retryCount: 1, timeout: 20_000 }) }));
  }
  return clients.get(url);
}
const rpcUrl = (cid) => CHAINS[cid].rpcs[(CHAINS[cid].rpcIdx ?? 0) % CHAINS[cid].rpcs.length];

function rotate(cid) {
  const c = CHAINS[cid];
  c.rpcIdx = ((c.rpcIdx ?? 0) + 1) % c.rpcs.length;
}

/** getLogs over [from, to] in chunks, halving the chunk on errors and rotating RPCs at the floor. */
async function getLogsChunked(cid, address, events, from, to) {
  const c = CHAINS[cid];
  const out = [];
  let start = from;
  let fails = 0;
  while (start <= to) {
    const end = start + c.chunk - 1n < to ? start + c.chunk - 1n : to;
    try {
      const logs = await client(cid).getLogs({ address, events, fromBlock: start, toBlock: end, strict: false });
      out.push(...logs);
      start = end + 1n;
      fails = 0;
    } catch (e) {
      fails++;
      if (c.chunk > MIN_CHUNK) {
        c.chunk = c.chunk / 2n;
      } else {
        rotate(cid);
        c.chunk = c.chunk0;
      }
      if (fails > 12) throw e;
    }
  }
  return out;
}

async function scanRange(cid, scanned = S.scanned, sb = S.dep[cid]?.startBlock) {
  const head = await client(cid).getBlockNumber();
  let from;
  if (scanned[cid] != null) {
    from = scanned[cid] + 1n;
  } else {
    const back = BigInt(Math.ceil((LOOKBACK_HOURS * 3_600_000) / CHAINS[cid].blockTimeMs));
    from = head > back ? head - back : 0n;
    if (sb != null && BigInt(sb) > from) from = BigInt(sb);
  }
  return { head, from };
}

function fresh(cid, logs) {
  const out = [];
  for (const l of logs) {
    const k = `${cid}:${l.transactionHash}:${l.logIndex}`;
    if (S.seen.has(k) || !l.eventName) continue;
    S.seen.add(k);
    out.push(l);
  }
  out.sort((a, b) => (a.blockNumber === b.blockNumber ? a.logIndex - b.logIndex : a.blockNumber < b.blockNumber ? -1 : 1));
  return out;
}

async function blockTs(cid, bn) {
  const k = `${cid}:${bn}`;
  if (S.ts.has(k)) return S.ts.get(k);
  const b = await client(cid).getBlock({ blockNumber: BigInt(bn) });
  const t = Number(b.timestamp);
  S.ts.set(k, t);
  return t;
}

async function balances(cid, addrs) {
  const c = client(cid);
  const rs = await Promise.allSettled(addrs.map((a) => c.getBalance({ address: a })));
  addrs.forEach((a, i) => {
    if (rs[i].status === "fulfilled") S.balances[a.toLowerCase()] = rs[i].value;
  });
}

// ---------------------------------------------------------------- deployments

async function loadDeployments() {
  const ids = [LASNA, ...DESTS];
  await Promise.all(
    ids.map(async (cid) => {
      try {
        const r = await fetch(`../config/deployments/${cid}.json`, { cache: "no-store" });
        S.dep[cid] = r.ok ? await r.json() : null;
      } catch {
        S.dep[cid] = null;
      }
      S.status[cid] = { state: S.dep[cid] ? "pending" : "missing" };
      S.files[cid] = { core: S.dep[cid] };
      await Promise.all(
        EXTRA_FILES.map(async (f) => {
          try {
            const r = await fetch(`../config/deployments/${f}-${cid}.json`, { cache: "no-store" });
            S.files[cid][f] = r.ok ? await r.json() : null;
          } catch {
            S.files[cid][f] = null;
          }
        })
      );
    })
  );
  try {
    const r = await fetch("../ml/WEIGHTS_HASH", { cache: "no-store" });
    if (r.ok) S.weights.local = (await r.text()).trim().toLowerCase();
  } catch {
    /* optional */
  }
}

// ---------------------------------------------------------------- keys

const orderKey = (cid, vault, orderId) =>
  keccak256(
    encodeAbiParameters([{ type: "uint256" }, { type: "address" }, { type: "uint256" }], [BigInt(cid), vault, BigInt(orderId)])
  ).toLowerCase();
const MASK128 = (1n << 128n) - 1n;
const splitKey = (key) => ({ market: Number(key >> 128n), id: key & MASK128 });

function push(map, k, v) {
  if (!map.has(k)) map.set(k, []);
  map.get(k).push(v);
}

// ---------------------------------------------------------------- sync: Lasna

function rcCounters(which) {
  const r = S.rc[which];
  r.cb ??= {}; // dest chainId -> { n, gas }
  r.subs ??= 0;
  return r;
}

function applyLasna(l) {
  const a = l.args;
  const d = S.dep[LASNA];
  const addr = l.address.toLowerCase();
  const which = d.reflex && d.reflex.toLowerCase() === addr ? "reflex" : d.orders && d.orders.toLowerCase() === addr ? "orders" : null;
  if (!which) return;
  const block = Number(l.blockNumber);
  const base = { cid: LASNA, block, tx: l.transactionHash, rc: which };
  const r = rcCounters(which);

  switch (l.eventName) {
    case "RegimeClassified":
      if (which !== "reflex") return;
      S.cls.push({
        cid: Number(a.chainId),
        pool: a.pool.toLowerCase(),
        raw: Number(a.raw),
        regime: Number(a.regime),
        logits: [a.logitCalm, a.logitVolatile, a.logitToxic].map((v) => Number(v) / 4096),
        block,
        tx: l.transactionHash,
      });
      return;
    case "Subscribed":
      r.subs++;
      return;
    case "Paused":
    case "Resumed":
      S.rcFeed.push({ ...base, type: l.eventName });
      return;
    case "CallbackRequested": {
      const k = Number(a.chainId);
      const c = (r.cb[k] ??= { n: 0, gas: 0n });
      c.n++;
      c.gas += BigInt(a.gasLimit);
      return;
    }
    case "MarketAdded":
      S.rcFeed.push({ ...base, type: "MarketAdded", market: Number(a.market), chainId: Number(a.chainId), pool: a.pool, executor: a.executor });
      return;
    case "TriggerMirrored": {
      r.mirrored = (r.mirrored ?? 0) + 1;
      return;
    }
    case "TriggerRejected": {
      const { market, id } = splitKey(a.key);
      S.rcFeed.push({ ...base, type: "TriggerRejected", market, id, why: a.why });
      return;
    }
    case "Proposed": {
      const { market, id } = splitKey(a.key);
      S.proposals.push({
        ...base,
        market,
        id,
        chainId: Number(a.chainId),
        regime: Number(a.regime),
        tick: Number(a.tick),
        eff: Number(a.effLevel),
        toxicCaused: a.toxicCaused,
      });
      return;
    }
    case "Deferred":
      S.rcFeed.push({ ...base, type: "Deferred", market: Number(a.market), armed: Number(a.armed) });
      return;
    case "Rearmed": {
      const { market, id } = splitKey(a.key);
      S.rcFeed.push({ ...base, type: "Rearmed", market, id, reason: Number(a.reason) });
      return;
    }
    case "HubAdded":
      S.rcFeed.push({ ...base, type: "HubAdded", chainId: Number(a.chainId), hub: a.hub, stable: a.stable });
      return;
    case "CronSet":
      S.rcFeed.push({ ...base, type: "CronSet", topic: a.topic });
      return;
    case "OrderMirrored":
      r.mirrored = (r.mirrored ?? 0) + 1;
      return;
    case "ActionProposed":
      S.actions.push({
        ...base,
        key: a.key.toLowerCase(),
        chainId: Number(a.chainId),
        vault: a.vault,
        action: Number(a.action),
        amount: a.amount,
      });
      return;
    case "DcaDeferred":
      S.rcFeed.push({ ...base, type: "DcaDeferred", key: a.key, regime: Number(a.regime) });
      return;
    case "FundingLow":
      S.rcFeed.push({ ...base, type: "FundingLow", balance: a.balance, floor: a.floor });
      return;
    case "CallbackDropped":
      S.rcFeed.push({ ...base, type: "CallbackDropped", dst: Number(a.chainId), used: Number(a.used) });
      return;
    case "RegimePushed":
      S.rcFeed.push({ ...base, type: "RegimePushed", market: Number(a.market), regime: Number(a.regime), prev: Number(a.prevRegime), seq: Number(a.seq) });
      return;
    case "RebalanceProposed":
      S.rcFeed.push({ ...base, type: "RebalanceProposed", key: a.key, share: Number(a.shareBps) });
      return;
    case "LinkedSuccessionProposed":
      S.rcFeed.push({ ...base, type: "LinkedSuccession", key: a.linkKey, chainId: Number(a.chainId) });
      return;
    case "OrderRejected":
    case "LinkRejected":
      S.rcFeed.push({ ...base, type: "OrderRejected", key: a.key ?? a.linkKey, why: a.why });
      return;
  }
}

async function syncLasna() {
  const cid = LASNA;
  const d = S.dep[cid];
  const rcs = [d?.reflex, d?.orders].filter(Boolean);
  if (!rcs.length) {
    if (d) S.status[cid] = { state: "missing" };
    return;
  }
  const st = S.status[cid];
  try {
    const { head, from } = await scanRange(cid);
    const logs = fresh(cid, await getLogsChunked(cid, rcs, EV_RC, from, head));
    for (const l of logs) applyLasna(l);
    S.scanned[cid] = head;
    await Promise.allSettled([readReflex(), readOrdersRc(), balances(cid, rcs)]);
    Object.assign(st, { state: "ok", head: Number(head), from: st.from ?? Number(from), rpc: rpcUrl(cid), err: null });
  } catch (e) {
    Object.assign(st, { state: "error", err: shortErr(e), rpc: rpcUrl(cid) });
  }
}

async function readReflex() {
  const rc = S.dep[LASNA]?.reflex;
  if (!rc) return;
  const c = client(LASNA);
  const call = (functionName, args) => c.readContract({ address: rc, abi: REFLEX_RC_ABI, functionName, args });
  const [regimes, wh, pz, subs, mc] = await Promise.all([
    Promise.allSettled(DESTS.map((d) => call("regimeOfChain", [BigInt(d)]))),
    call("weightsHash").catch(() => null),
    call("paused").catch(() => null),
    call("subscriptionCount").catch(() => null),
    call("marketCount").catch(() => null),
  ]);
  DESTS.forEach((d, i) => {
    if (regimes[i].status === "fulfilled") S.regimeNow[d] = Number(regimes[i].value);
  });
  if (wh) S.weights.onchain = wh.toLowerCase();
  const r = S.rc.reflex;
  if (pz != null) r.paused = pz;
  if (subs != null) r.subCount = Number(subs);
  if (mc == null) return;
  r.marketCount = Number(mc);
  const n = Math.min(Number(mc), MAX_MARKETS);
  const rows = await Promise.all(
    Array.from({ length: n }, async (_, i) => {
      const [m, s, act] = await Promise.all([
        call("markets", [BigInt(i)]),
        call("nous", [BigInt(i)]),
        call("activeCount", [BigInt(i)]),
      ]);
      return {
        index: i,
        chainId: Number(m[0]),
        pool: m[1].toLowerCase(),
        executor: m[2],
        oracle: m[3],
        blockTimeMs: Number(m[4]),
        lastTick: Number(m[5]),
        swaps: Number(m[6]),
        pushes: Number(m[7]),
        nous: {
          lastTick: Number(s[0]),
          lastR: Number(s[1]),
          streak: Number(s[2]),
          init: s[3],
          regime: Number(s[4]),
          pending: Number(s[5]),
          votes: Number(s[6]),
          lastBlock: Number(s[7]),
          emaAbsR: Number(s[8]) / 4096,
          emaSize: s[9],
          lastLiq: s[10],
        },
        armed: Number(act),
      };
    })
  );
  S.markets = rows;
}

async function readOrdersRc() {
  const rc = S.dep[LASNA]?.orders;
  if (!rc) return;
  const c = client(LASNA);
  const call = (functionName) => c.readContract({ address: rc, abi: ORDERS_RC_ABI, functionName }).catch(() => null);
  const [pz, subs, hubs, timed, ticks, cron, src] = await Promise.all(
    ["paused", "subscriptionCount", "hubCount", "timedCount", "ticks", "cronTopic", "regimeSource"].map(call)
  );
  Object.assign(S.rc.orders, {
    paused: pz,
    subCount: subs == null ? null : Number(subs),
    hubCount: hubs == null ? null : Number(hubs),
    timedCount: timed == null ? null : Number(timed),
    ticks: ticks == null ? null : Number(ticks),
    cronTopic: cron,
    regimeSource: src,
  });
}

// ---------------------------------------------------------------- sync: destinations

async function syncDest(cid) {
  const d = S.dep[cid];
  if (!d) return;
  const st = S.status[cid];
  const addrs = [d.executor, d.ledger, d.hub, d.pool, d.lender, d.oracle].filter(Boolean);
  if (!addrs.length) {
    Object.assign(st, { state: "missing" });
    return;
  }
  try {
    const { head, from } = await scanRange(cid);
    const logs = fresh(cid, await getLogsChunked(cid, addrs, EV_DEST, from, head));
    for (const l of logs) applyDest(cid, l);
    S.scanned[cid] = head;
    await balances(cid, [d.executor, d.hub].filter(Boolean));
    Object.assign(st, { state: "ok", head: Number(head), from: st.from ?? Number(from), rpc: rpcUrl(cid), err: null });
  } catch (e) {
    Object.assign(st, { state: "error", err: shortErr(e), rpc: rpcUrl(cid) });
  }
}

function trigger(cid, id) {
  const k = `${cid}:${id}`;
  if (!S.trig.has(k)) {
    S.trig.set(k, { cid, id: BigInt(id), kind: null, status: "armed", fires: 0, skips: 0, last: null, block: 0 });
  }
  return S.trig.get(k);
}

function order(cid, vault, id) {
  const k = `${cid}:${vault.toLowerCase()}:${id}`;
  if (!S.orders.has(k)) {
    S.orders.set(k, { cid, vault, id: BigInt(id), kind: null, params: "0x", status: "active", execs: 0, skips: 0, last: null, block: 0 });
  }
  return S.orders.get(k);
}

function loan(cid, id) {
  const k = `${cid}:${id}`;
  if (!S.loans.has(k)) {
    S.loans.set(k, { cid, id: BigInt(id), owner: null, coll: null, debt: null, guardian: null, delevs: 0, health: null, block: 0 });
  }
  return S.loans.get(k);
}

function applyDest(cid, l) {
  const a = l.args;
  const addr = l.address.toLowerCase();
  const d = S.dep[cid];
  const is = (k) => d[k] && d[k].toLowerCase() === addr;
  const block = Number(l.blockNumber);
  const base = { cid, block, tx: l.transactionHash };

  switch (l.eventName) {
    case "Swap": {
      if (!is("pool")) return;
      const p = (S.lastSwap[cid] ??= { count: 0 });
      Object.assign(p, { tick: Number(a.tick), block, count: p.count + 1 });
      return;
    }
    case "TriggerSet": {
      if (!is("executor")) return;
      const t = trigger(cid, a.id);
      Object.assign(t, {
        owner: a.owner,
        kind: Number(a.kind),
        level: Number(a.level),
        soft: Number(a.soft),
        trailDist: Number(a.trailDist),
        toxicTighten: Number(a.toxicTighten),
        tickAtSet: Number(a.tickAtSet),
        setTx: l.transactionHash,
        setBlock: block,
        status: "armed",
        block,
      });
      return;
    }
    case "TriggerCancelled": {
      if (!is("executor")) return;
      const t = trigger(cid, a.id);
      // expire() emits TriggerExpired and then TriggerCancelled in the same tx: keep "expired".
      Object.assign(t, { status: t.status === "expired" ? "expired" : "cancelled", block, last: { ...base, type: "cancel" } });
      return;
    }
    case "Fired": {
      if (!is("executor")) return;
      const t = trigger(cid, a.id);
      t.fires++;
      const ev = {
        ...base,
        type: "fired",
        regime: Number(a.regime),
        tickNow: Number(a.tickNow),
        effLevel: Number(a.effLevel),
        amountOut: a.amountOut,
        toxicCaused: a.toxicCaused,
      };
      Object.assign(t, { status: "fired", block, last: ev });
      push(S.outcomes, `${cid}:${a.id}`, ev);
      return;
    }
    case "Skipped": {
      if (!is("executor")) return;
      const t = trigger(cid, a.id);
      const reason = Number(a.reason);
      t.skips++;
      if (t.status === "armed" && !TRANSIENT_SKIP.has(reason)) t.status = "skipped";
      const ev = { ...base, type: "skip", reason };
      Object.assign(t, { block, last: ev });
      push(S.outcomes, `${cid}:${a.id}`, ev);
      return;
    }
    case "TriggerOptions": {
      if (!is("executor")) return;
      Object.assign(trigger(cid, a.id), {
        confirm: Number(a.confirm),
        watchChainId: Number(a.watchChainId),
        validUntil: Number(a.validUntil),
      });
      return;
    }
    case "TriggerAmended": {
      if (!is("executor")) return;
      Object.assign(trigger(cid, a.id), { level: Number(a.level), soft: Number(a.soft), trailDist: Number(a.trailDist), block });
      return;
    }
    case "TriggerExpired": {
      if (!is("executor")) return;
      Object.assign(trigger(cid, a.id), { status: "expired", block });
      return;
    }
    case "BracketLinked": {
      if (!is("executor")) return;
      trigger(cid, a.stopId).link = Number(a.takeId);
      trigger(cid, a.takeId).link = Number(a.stopId);
      return;
    }
    case "TriggerLabeled": {
      if (!is("executor")) return;
      trigger(cid, a.id).label = b32text(a.label);
      return;
    }
    case "TwapGuardSet": {
      if (!is("executor")) return;
      trigger(cid, a.id).twapGuard = Number(a.maxDeviationTicks);
      return;
    }
    case "TriggerTransferred": {
      if (!is("executor")) return;
      Object.assign(trigger(cid, a.id), { owner: a.to, prevOwner: a.from });
      return;
    }
    case "CrossExecuted": {
      if (!is("executor")) return;
      Object.assign(trigger(cid, a.id), { crossAge: Number(a.ageSec), originChain: Number(a.originChainId) });
      return;
    }
    case "RegimeUpdated": {
      if (!is("oracle")) return;
      (S.oracle[cid] ??= []).push({ ...base, regime: Number(a.regime), prev: Number(a.prevRegime), seq: Number(a.seq) });
      return;
    }
    case "Measured": {
      if (!is("ledger")) return;
      const m = {
        ...base,
        triggerId: a.triggerId,
        originBlock: Number(a.originBlock),
        originTx: a.originTx,
        originTs: Number(a.originTs),
        cbTs: Number(a.cbTs),
        latency: Number(a.latencySec),
      };
      S.meas.push(m);
      S.measByTx.set(`${cid}:${l.transactionHash}`, m);
      S.ts.set(`${cid}:${block}`, m.cbTs);
      return;
    }
    case "LoanOpened": {
      if (!is("lender")) return;
      Object.assign(loan(cid, a.loanId), { owner: a.owner, coll: a.collateral, debt: a.debt, block, openTx: l.transactionHash });
      return;
    }
    case "GuardianSet": {
      if (!is("lender")) return;
      Object.assign(loan(cid, a.loanId), { guardian: a.guardian, block });
      return;
    }
    case "Deleveraged": {
      if (!is("lender")) return;
      const ln = loan(cid, a.loanId);
      ln.delevs++;
      Object.assign(ln, {
        block,
        health: Number(a.healthBpsAfter),
        last: { ...base, collSold: a.collSold, repaid: a.repaid },
      });
      if (ln.coll != null) ln.coll -= a.collSold;
      if (ln.debt != null) ln.debt = ln.debt > a.repaid ? ln.debt - a.repaid : 0n;
      return;
    }
    case "Repaid": {
      if (!is("lender")) return;
      const ln = loan(cid, a.loanId);
      if (ln.debt != null) ln.debt = ln.debt > a.amount ? ln.debt - a.amount : 0n;
      ln.block = block;
      return;
    }
    case "CollateralWithdrawn": {
      if (!is("lender")) return;
      const ln = loan(cid, a.loanId);
      if (ln.coll != null) ln.coll = ln.coll > a.amount ? ln.coll - a.amount : 0n;
      ln.block = block;
      return;
    }
    case "VaultCreated": {
      if (!is("hub")) return;
      S.vaults[cid] = (S.vaults[cid] ?? 0) + 1;
      S.orderFeed.push({ ...base, type: "vault", vault: a.vault, owner: a.owner });
      return;
    }
    case "OrderSet": {
      if (!is("hub")) return;
      Object.assign(order(cid, a.vault, a.orderId), {
        kind: Number(a.kind),
        params: a.params,
        status: "active",
        block,
        setTx: l.transactionHash,
      });
      return;
    }
    case "OrderCancelled": {
      if (!is("hub")) return;
      Object.assign(order(cid, a.vault, a.orderId), { status: "cancelled", block });
      S.orderFeed.push({ ...base, type: "cancel", vault: a.vault, orderId: a.orderId });
      return;
    }
    case "Ping": {
      if (!is("hub")) return;
      S.orderFeed.push({ ...base, type: "ping", vault: a.vault, ts: Number(a.ts) });
      return;
    }
    case "Inflow": {
      if (!is("hub")) return;
      S.orderFeed.push({ ...base, type: "inflow", vault: a.vault, token: a.token, amount: a.amount, ts: Number(a.ts) });
      return;
    }
    case "OrderCompleted": {
      if (!is("hub")) return;
      Object.assign(order(cid, a.vault, a.orderId), { status: "completed", block });
      S.orderFeed.push({ ...base, type: "completed", vault: a.vault, orderId: a.orderId, runs: Number(a.runs) });
      return;
    }
    case "OrderPaused": {
      if (!is("hub")) return;
      Object.assign(order(cid, a.vault, a.orderId), { status: a.paused ? "paused" : "active", block });
      return;
    }
    case "OrderAmended": {
      if (!is("hub")) return;
      Object.assign(order(cid, a.vault, a.orderId), { params: a.params, block });
      S.orderFeed.push({ ...base, type: "amended", vault: a.vault, orderId: a.orderId });
      return;
    }
    case "OwnerRecovered": {
      if (!is("hub")) return;
      S.orderFeed.push({ ...base, type: "recovered", vault: a.vault, next: a.next });
      return;
    }
    case "Outflow": {
      if (!is("hub")) return;
      S.orderFeed.push({ ...base, type: "outflow", vault: a.vault, token: a.token, amount: a.amount, ts: Number(a.ts) });
      return;
    }
    case "OrderExecuted": {
      if (!is("hub")) return;
      const o = order(cid, a.vault, a.orderId);
      o.execs++;
      const action = Number(a.action);
      Object.assign(o, { block, last: { type: "exec", action, ts: Number(a.ts) } });
      const name = ORDER_ACTION[action];
      if (name === "SUCCESSION" || name === "LINKED_SUCCESSION") o.status = "succeeded";
      else if (name === "PRICE_EXIT") o.status = "completed";
      else if (name === "FROZEN") o.status = "frozen";
      else if (name === "UNFROZEN") o.status = "active";
      else if (name === "ARMED") o.status = "armed";
      const ev = { ...base, type: "exec", vault: a.vault, orderId: a.orderId, action, ts: Number(a.ts) };
      S.ts.set(`${cid}:${block}`, ev.ts);
      S.orderFeed.push(ev);
      push(S.orderOutcomes, orderKey(cid, a.vault, a.orderId), ev);
      return;
    }
    case "OrderSkipped": {
      if (!is("hub")) return;
      const o = order(cid, a.vault, a.orderId);
      o.skips++;
      const why = decodeReason(a.reason);
      Object.assign(o, { block, last: { type: "skip", action: Number(a.action), why } });
      const ev = { ...base, type: "skip", vault: a.vault, orderId: a.orderId, action: Number(a.action), why };
      S.orderFeed.push(ev);
      push(S.orderOutcomes, orderKey(cid, a.vault, a.orderId), ev);
      return;
    }
  }
}

// ---------------------------------------------------------------- sync: Sentinel and Alerts

const isAddr = (v) => typeof v === "string" && /^0x[0-9a-fA-F]{40}$/.test(v);
const sameAddr = (a, b) => isAddr(a) && isAddr(b) && a.toLowerCase() === b.toLowerCase();
const guardAddr = (sen) => (isAddr(sen?.guard) ? sen.guard : isAddr(sen?.guardedAllowance) ? sen.guardedAllowance : null);
const hasSentinel = () => [LASNA, ...DESTS].some((c) => S.files[c]?.sentinel);
const hasAlerts = () => [LASNA, ...DESTS].some((c) => S.files[c]?.alerts);

/** Addresses scanned for Sentinel and Alerts logs on `cid`, by role. */
function extraAddrs(cid) {
  const sen = S.files[cid]?.sentinel;
  const alr = S.files[cid]?.alerts;
  const roles = cid === LASNA ? { sentinel: sen?.sentinel, alerts: alr?.alerts } : { threatFeed: sen?.threatFeed, guard: guardAddr(sen), book: alr?.book };
  return Object.fromEntries(Object.entries(roles).filter(([, v]) => isAddr(v)));
}

function spender(addr) {
  const k = addr.toLowerCase();
  if (!S.spenders.has(k)) S.spenders.set(k, { spender: addr, flags: {}, blocked: {}, broadcasts: 0, block: 0, cid: null });
  return S.spenders.get(k);
}

function alertOf(cid, id) {
  const k = `${cid}:${id}`;
  if (!S.alerts.has(k)) S.alerts.set(k, { cid, id: BigInt(id), kind: null, status: "active", fires: 0, skips: 0, last: null, block: 0 });
  return S.alerts.get(k);
}

function applyExtra(cid, l, roles) {
  const a = l.args;
  const addr = l.address.toLowerCase();
  const role = Object.keys(roles).find((r) => roles[r].toLowerCase() === addr);
  if (!role) return;
  const block = Number(l.blockNumber);
  const base = { cid, block, tx: l.transactionHash, type: l.eventName };
  const touch = (sp) => Object.assign(sp, { block, cid });

  switch (l.eventName) {
    // ThreatFeed
    case "SpenderFlagged": {
      if (role !== "threatFeed") return;
      const sp = touch(spender(a.spender));
      sp.flags[cid] = { severity: Number(a.severity), reason: b32text(a.reason), curator: a.curator, block };
      S.sentFeed.push({ ...base, spender: a.spender, severity: Number(a.severity), reason: b32text(a.reason) });
      return;
    }
    case "SpenderCleared": {
      if (role !== "threatFeed") return;
      delete touch(spender(a.spender)).flags[cid];
      S.sentFeed.push({ ...base, spender: a.spender, by: a.by });
      return;
    }
    case "CuratorSet":
      if (role !== "threatFeed") return;
      S.sentFeed.push({ ...base, curator: a.curator, enabled: a.enabled });
      return;
    // GuardedAllowance
    case "SpenderBlocked": {
      if (role !== "guard") return;
      touch(spender(a.spender)).blocked[cid] = { flagChainId: Number(a.flagChainId), severity: Number(a.severity), block };
      S.sentFeed.push({ ...base, spender: a.spender, flagChainId: Number(a.flagChainId), severity: Number(a.severity) });
      return;
    }
    case "SpenderUnblocked": {
      if (role !== "guard") return;
      delete touch(spender(a.spender)).blocked[cid];
      S.sentFeed.push({ ...base, spender: a.spender, by: a.by });
      return;
    }
    case "AllowanceGranted":
    case "AllowanceRevoked":
    case "AllowanceSpent": {
      if (role !== "guard") return;
      const c = (S.allowances[cid] ??= { granted: 0, revoked: 0, spent: 0 });
      c[l.eventName === "AllowanceGranted" ? "granted" : l.eventName === "AllowanceRevoked" ? "revoked" : "spent"]++;
      return;
    }
    // SentinelReactive
    case "SpenderBroadcast": {
      if (role !== "sentinel") return;
      touch(spender(a.spender)).broadcasts++;
      S.sentFeed.push({ ...base, spender: a.spender, blocked: a.blocked, originChainId: Number(a.originChainId), severity: Number(a.severity), guards: Number(a.guards) });
      return;
    }
    case "SignalIgnored":
      if (role !== "sentinel") return;
      S.sentFeed.push({ ...base, spender: a.spender, originChainId: Number(a.originChainId), severity: Number(a.severity), reason: Number(a.reason) });
      return;
    case "FeedAdded":
    case "GuardAdded":
      if (role !== "sentinel") return;
      S.sentFeed.push({ ...base, chainId: Number(a.chainId), target: a.feed ?? a.guard });
      return;
    case "MinSeveritySet":
      if (role !== "sentinel") return;
      S.sentFeed.push({ ...base, severity: Number(a.minSeverity) });
      return;
    // AlertBook
    case "AlertCreated": {
      if (role !== "book") return;
      Object.assign(alertOf(cid, a.id), {
        owner: a.owner,
        kind: Number(a.kind),
        level: Number(a.level),
        anchor: Number(a.anchorTick),
        repeat: a.repeat,
        cooldown: Number(a.cooldown),
        validUntil: Number(a.validUntil),
        hook: a.hook,
        label: b32text(a.label),
        setTx: l.transactionHash,
        status: "active",
        block,
      });
      return;
    }
    case "AlertAmended": {
      if (role !== "book") return;
      Object.assign(alertOf(cid, a.id), { level: Number(a.level), cooldown: Number(a.cooldown), block });
      return;
    }
    case "AlertCancelled":
    case "AlertExpired": {
      if (role !== "book") return;
      Object.assign(alertOf(cid, a.id), { status: l.eventName === "AlertCancelled" ? "cancelled" : "expired", block });
      return;
    }
    case "AlertTriggered": {
      if (role !== "book") return;
      const al = alertOf(cid, a.id);
      al.fires++;
      Object.assign(al, { owner: a.owner, kind: Number(a.kind), block, last: { ...base, tick: Number(a.tick), regime: Number(a.regime) } });
      if (al.repeat === false) al.status = "fired";
      return;
    }
    case "AlertSkipped": {
      if (role !== "book") return;
      const al = alertOf(cid, a.id);
      const reason = Number(a.reason);
      al.skips++;
      if (reason === 2) al.status = "expired";
      Object.assign(al, { block, last: { ...base, reason } });
      return;
    }
    case "AlertHookFailed": {
      if (role !== "book") return;
      alertOf(cid, a.id).hookFails = (alertOf(cid, a.id).hookFails ?? 0) + 1;
      S.alertFeed.push({ ...base, id: a.id, hook: a.hook });
      return;
    }
    // AlertsReactive
    case "AlertBookAdded":
      if (role !== "alerts") return;
      S.alertBooks[Number(a.index)] = { chainId: Number(a.chainId), book: a.book };
      S.alertFeed.push({ ...base, index: Number(a.index), chainId: Number(a.chainId), book: a.book });
      return;
    case "AlertMirrored":
      if (role === "alerts") S.alertRc.mirrored++;
      return;
    case "AlertRetired":
      if (role === "alerts") S.alertRc.retired++;
      return;
    case "AlertProposed": {
      if (role !== "alerts") return;
      S.alertRc.proposed++;
      const { market, id } = splitKey(a.key);
      S.alertFeed.push({ ...base, book: market, id, chainId: Number(a.chainId), tick: Number(a.tick), regime: Number(a.regime) });
      return;
    }
    case "AlertRejected":
    case "AlertRearmed": {
      if (role !== "alerts") return;
      const { market, id } = splitKey(a.key);
      S.alertFeed.push({ ...base, book: market, id, why: a.why, reason: a.reason == null ? null : Number(a.reason) });
      return;
    }
    case "AlertsDeferred":
      if (role !== "alerts") return;
      S.alertFeed.push({ ...base, book: Number(a.book), waiting: Number(a.waiting) });
      return;
  }
}

async function syncExtras(cid) {
  const roles = extraAddrs(cid);
  const addrs = Object.values(roles);
  if (!addrs.length) return;
  const starts = [S.files[cid]?.sentinel?.startBlock, S.files[cid]?.alerts?.startBlock].filter((x) => x != null).map(Number);
  try {
    const { head, from } = await scanRange(cid, S.scannedX, starts.length ? Math.min(...starts) : null);
    const logs = fresh(cid, await getLogsChunked(cid, addrs, EV_X, from, head));
    for (const l of logs) applyExtra(cid, l, roles);
    S.scannedX[cid] = head;
    if (roles.book) await readAlerts(cid, roles.book);
    S.xstatus[cid] = { err: null };
  } catch (e) {
    S.xstatus[cid] = { err: shortErr(e) };
  }
}

/** Authoritative status and fire count of the newest alerts, from AlertBook.getAlert. */
async function readAlerts(cid, book) {
  const rows = [...S.alerts.values()].filter((x) => x.cid === cid).sort((x, y) => y.block - x.block).slice(0, N_ROWS);
  const c = client(cid);
  await Promise.allSettled(
    rows.map(async (al) => {
      const g = await c.readContract({ address: book, abi: VIEW_ABI, functionName: "getAlert", args: [al.id] });
      Object.assign(al, {
        owner: g.owner,
        kind: Number(g.kind),
        level: Number(g.level),
        anchor: Number(g.anchor),
        repeat: g.repeat,
        cooldown: Number(g.cooldown),
        validUntil: Number(g.validUntil),
        hook: g.hook,
        label: b32text(g.label),
        status: ALERT_STATUS[Number(g.status)] ?? al.status,
        fireCount: Number(g.fireCount),
        lastFireAt: Number(g.lastFireAt),
      });
    })
  );
}

// ---------------------------------------------------------------- contracts

/** Every deployed address on every chain: deployment JSONs merged with PronoiaRegistry entries. */
function deployedContracts() {
  const rows = new Map();
  for (const cid of [LASNA, ...DESTS]) {
    for (const [file, json] of Object.entries(S.files[cid] ?? {})) {
      if (!json) continue;
      const fname = file === "core" ? `${cid}.json` : `${file}-${cid}.json`;
      for (const [key, val] of Object.entries(json)) {
        if (!isAddr(val)) continue;
        const k = `${cid}:${val.toLowerCase()}`;
        if (rows.has(k)) {
          rows.get(k).sources.push(`${fname} ${key}`);
          continue;
        }
        const [name, module] = CONTRACT_NAMES[key] ?? [key, "?"];
        rows.set(k, { cid, addr: val, key, name, module, sources: [`${fname} ${key}`], reg: null });
      }
    }
    for (const e of S.registry[cid] ?? []) {
      const k = `${cid}:${e.addr.toLowerCase()}`;
      const row = rows.get(k) ?? { cid, addr: e.addr, key: e.note, name: e.name, module: "?", sources: [] };
      // The registry is authoritative for name, module, version and deprecation.
      Object.assign(row, { name: e.name || row.name, module: MODULES[e.module] ?? row.module, reg: e });
      rows.set(k, row);
    }
  }
  const order = (m) => (MODULES.indexOf(m) < 0 ? 99 : MODULES.indexOf(m));
  const chainOrder = [LASNA, ...DESTS];
  return [...rows.values()].sort(
    (a, b) => chainOrder.indexOf(a.cid) - chainOrder.indexOf(b.cid) || order(a.module) - order(b.module) || a.name.localeCompare(b.name)
  );
}

async function readRegistry(cid) {
  const reg = S.files[cid]?.platform?.registry;
  if (!isAddr(reg)) return;
  const c = client(cid);
  const n = Number(await c.readContract({ address: reg, abi: VIEW_ABI, functionName: "entryCount" }));
  const list = await c.readContract({ address: reg, abi: VIEW_ABI, functionName: "list", args: [0n, BigInt(Math.min(n, 200)), false] });
  S.registry[cid] = list.map((e) => ({
    name: b32text(e.name),
    addr: e.addr,
    module: Number(e.module),
    version: Number(e.version),
    deprecated: e.deprecated,
    registeredAt: Number(e.registeredAt),
    deployBlock: Number(e.deployBlock),
    pairedChainId: Number(e.pairedChainId),
    paired: e.paired,
    note: e.note,
  }));
}

async function readContracts() {
  await Promise.allSettled([LASNA, ...DESTS].map(readRegistry));
  const rows = deployedContracts();
  // Executors first: the pool row uses the executor's TWAP window.
  rows.sort((a, b) => (b.name === "ReflexExecutor") - (a.name === "ReflexExecutor"));
  for (let i = 0; i < rows.length; i += 4) await Promise.allSettled(rows.slice(i, i + 4).map(readOne));
}

async function readOne(row) {
  const k = `${row.cid}:${row.addr.toLowerCase()}`;
  const info = (S.cinfo[k] ??= {});
  const c = client(row.cid);
  const [bal, code] = await Promise.all([
    c.getBalance({ address: row.addr }).catch(() => undefined),
    info.code > 0 ? info.code : c.getCode({ address: row.addr }).then((h) => (h ? (h.length - 2) / 2 : 0)).catch(() => undefined),
  ]);
  Object.assign(info, { balance: bal, code });
  if (code === 0) {
    info.details = [];
    return;
  }
  try {
    info.details = await readDetails(row);
  } catch {
    info.details = [["views", NA]];
  }
}

const NA = '<span class="dim">n/a</span>';
const show = (x, f = (v) => esc(String(v))) => (x === undefined ? NA : f(x));
const num = (x) => show(x, (v) => Number(v).toLocaleString("en-US"));
const bps = (v) => `${(Number(v) / 100).toFixed(2)}%`;
const pips = (v) => `${(Number(v) / 10_000).toFixed(2)}%`;

/** Per-type live views. Each entry is [label, html or () => html]; a failed call shows n/a. */
async function readDetails(row) {
  const c = client(row.cid);
  const v = (functionName, args) => c.readContract({ address: row.addr, abi: VIEW_ABI, functionName, args }).catch(() => undefined);
  const all = (...calls) => Promise.all(calls);
  const out = [];
  const name = row.name;

  if (/Reactive$/.test(name)) {
    const s = await v("status");
    if (s === undefined) out.push(["status()", NA]);
    else {
      const last = Number(s.lastReactAt);
      out.push(
        ["state", s.paused ? '<span class="neg">paused</span>' : '<span class="pos">running</span>'],
        ["funding", s.fundingLow ? '<span class="neg">low</span>' : "ok"],
        ["debt", `${fmtNative(s.debt)}`],
        ["floor", fmtNative(s.fundingFloor)],
        ["subscriptions", num(s.subscriptions)],
        ["reacts", num(s.reacts)],
        ["callbacks", num(s.callbacks)],
        ["last react", last ? () => ago(last) : "never"],
        ["rate limit", `${s.callbacksInWindow}/${s.maxCallbacksPerWindow} per ${dur(Number(s.callbackWindow))}`]
      );
    }
    if (name === "SentinelReactive") {
      const [f, g, b, n] = await all(v("feedCount"), v("guardCount"), v("blockedCount"), v("broadcastCount"));
      out.push(["feeds", num(f)], ["guards", num(g)], ["blocked", num(b)], ["broadcasts", num(n)]);
    }
    if (name === "AlertsReactive") out.push(["books", num(await v("bookCount"))]);
    return out;
  }
  switch (name) {
    case "ReflexExecutor": {
      const [st, tc, op, tw] = await all(v("stats"), v("triggerCount"), v("openPaused"), v("twapWindow"));
      S.execView[row.cid] = { stats: st, count: tc, openPaused: op, twapWindow: tw };
      out.push(
        ["triggers", num(tc)],
        ["opened/fired/cancelled/skipped", show(st, (x) => `${x[0]}/${x[1]}/${x[2]}/${x[3]}`)],
        ["volume in", show(st, (x) => fmtAmt(x[4]))],
        ["opening", show(op, (x) => (x ? '<span class="neg">paused</span>' : "open"))],
        ["TWAP window", show(tw, (x) => dur(Number(x)))]
      );
      break;
    }
    case "LatencyLedger": {
      const [sum, hist] = await all(v("summary"), v("histogram"));
      S.ledgerView[row.cid] = { sum, hist };
      out.push(
        ["count", show(sum, (x) => Number(x.count).toLocaleString("en-US"))],
        ["p50", show(sum, (x) => `${x.p50Sec}s`)],
        ["p95", show(sum, (x) => `${x.p95Sec}s`)],
        ["min/max", show(sum, (x) => `${x.minSec}s / ${x.maxSec}s`)],
        ["mean", show(sum, (x) => `${(Number(x.meanMilli) / 1000).toFixed(1)}s`)]
      );
      break;
    }
    case "PronoiaPool": {
      const win = Number(S.execView[row.cid]?.twapWindow ?? 60);
      const [t, p, f, tw, dev] = await all(v("tick"), v("priceX18"), v("currentFee"), v("twapTick", [win]), v("twapDeviation", [win]));
      out.push(
        ["tick", show(t)],
        ["mUSD/mETH", show(p, (x) => fmtPrice(Number(formatUnits(x, 18))))],
        ["fee", show(f, pips)],
        [`TWAP ${dur(win)}`, show(tw, (x) => `tick ${x[0]} over ${dur(Number(x[1]))}`)],
        ["spot vs TWAP", show(dev, (x) => `${x} ticks`)]
      );
      break;
    }
    case "VaultHub":
      out.push(["vaults", num(await v("vaultCount"))]);
      break;
    case "RegimeOracle":
      out.push(["listeners", num(await v("listenerCount"))]);
      break;
    case "MockLender":
      out.push(["loans", num(await v("loanCount"))]);
      break;
    case "NousFeePolicy": {
      const s = await v("schedule");
      out.push(["fee calm/volatile/toxic/stale", show(s, (x) => `${pips(x[0])} / ${pips(x[1])} / ${pips(x[2])} / ${pips(x[3])}`)], ["max stale", show(s, (x) => dur(Number(x[4])))]);
      break;
    }
    case "PronoiaRegistry":
      out.push(["entries", num(await v("entryCount"))]);
      break;
    case "ModelCard": {
      const [ok, wh, m] = await all(v("verify"), v("weightsHash"), v("metrics"));
      const local = S.weights.local;
      out.push(
        ["verify()", show(ok, (x) => (x ? '<span class="pos">true</span>' : '<span class="neg">false</span>'))],
        [
          "weightsHash",
          show(wh, (x) => `<span title="${esc(x)}">${short(x)}</span>${local ? (x.toLowerCase() === local ? ' <span class="pos">= ml/WEIGHTS_HASH</span>' : ' <span class="neg">differs from ml/WEIGHTS_HASH</span>') : ""}`),
        ],
        ["samples", show(m, (x) => Number(x.samples).toLocaleString("en-US"))],
        ["test accuracy", show(m, (x) => bps(x.testAccuracyBps))],
        ["balanced accuracy", show(m, (x) => bps(x.balancedAccuracyBps))],
        ["macro F1", show(m, (x) => bps(x.macroF1Bps))],
        ["majority baseline", show(m, (x) => bps(x.majorityBaselineBps))],
        ["int vs float", show(m, (x) => bps(x.intFloatAgreementBps))]
      );
      break;
    }
    case "ThreatFeed":
      out.push(["flagged", num(await v("flaggedCount"))]);
      break;
    case "GuardedAllowance":
      out.push(["blocked", num(await v("blockedCount"))]);
      break;
    case "AlertBook":
      out.push(["alerts", num(await v("alertCount"))]);
      break;
  }
  return out;
}

// ---------------------------------------------------------------- pipeline join

/**
 * Pairs each reactive-side proposal with the destination callback it produced. A callback
 * always emits exactly one Fired/Skipped (Reflex) or OrderExecuted/OrderSkipped (Orders), so
 * per subject we walk proposals and outcomes in time order and take the first unused outcome
 * at or after the proposal (2 s slack for cross-chain clock skew). Unmatched = no outcome yet
 * in the scanned window; it is not reported as a failure.
 */
function pipeline() {
  const rows = [];
  const used = new Set();
  const pick = (cands, pTs, filter) => {
    if (!cands || pTs == null) return null;
    for (const o of cands) {
      const k = `${o.cid}:${o.tx}:${o.type}`;
      if (used.has(k) || (filter && !filter(o))) continue;
      const oTs = tsOf(o.cid, o.block);
      if (oTs == null || oTs + 2 < pTs) continue;
      used.add(k);
      return { ...o, ts: oTs };
    }
    return null;
  };
  const sorted = (arr) => arr.slice().sort((a, b) => a.block - b.block);
  for (const p of sorted(S.proposals)) {
    const pTs = tsOf(LASNA, p.block);
    const cands = S.outcomes.get(`${p.chainId}:${p.id}`);
    const out = pick(cands && sorted(cands), pTs);
    const meas = out?.type === "fired" ? S.measByTx.get(`${out.cid}:${out.tx}`) : null;
    rows.push({ app: "reflex", p, pTs, out, meas });
  }
  for (const p of sorted(S.actions)) {
    const pTs = tsOf(LASNA, p.block);
    const cands = S.orderOutcomes.get(p.key);
    const out = pick(cands && sorted(cands), pTs, (o) => o.action === p.action);
    rows.push({ app: "orders", p, pTs, out });
  }
  for (const r of rows) {
    r.leg = r.out && r.pTs != null ? r.out.ts - r.pTs : null;
    if (r.meas && r.meas.latency > 0 && r.pTs != null) r.leg1 = r.pTs - r.meas.originTs;
  }
  return rows.sort((a, b) => (b.pTs ?? 0) - (a.pTs ?? 0) || b.p.block - a.p.block);
}

async function fillTimestamps() {
  const want = new Set();
  for (const c of S.cls.slice(-N_ROWS)) want.add(`${LASNA}:${c.block}`);
  for (const t of [...S.trig.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS)) want.add(`${t.cid}:${t.block}`);
  for (const o of [...S.orders.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS)) want.add(`${o.cid}:${o.block}`);
  for (const f of S.orderFeed.slice(-N_ROWS)) if (!f.ts) want.add(`${f.cid}:${f.block}`);
  for (const f of S.rcFeed.slice(-N_ROWS)) want.add(`${LASNA}:${f.block}`);
  for (const l of [...S.loans.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS)) want.add(`${l.cid}:${l.block}`);
  // pipeline: the newest proposals and every outcome of their subjects
  for (const p of S.proposals.slice(-N_ROWS)) {
    want.add(`${LASNA}:${p.block}`);
    for (const o of S.outcomes.get(`${p.chainId}:${p.id}`) ?? []) want.add(`${o.cid}:${o.block}`);
  }
  for (const p of S.actions.slice(-N_ROWS)) {
    want.add(`${LASNA}:${p.block}`);
    for (const o of S.orderOutcomes.get(p.key) ?? []) want.add(`${o.cid}:${o.block}`);
  }
  for (const f of S.sentFeed.slice(-N_ROWS)) want.add(`${f.cid}:${f.block}`);
  for (const sp of [...S.spenders.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS)) if (sp.cid != null) want.add(`${sp.cid}:${sp.block}`);
  for (const f of S.alertFeed.slice(-N_ROWS)) want.add(`${f.cid}:${f.block}`);
  for (const al of [...S.alerts.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS)) want.add(`${al.cid}:${al.block}`);
  const todo = [...want].filter((k) => !S.ts.has(k) && !k.endsWith(":0"));
  for (let i = 0; i < todo.length; i += 8) {
    await Promise.allSettled(
      todo.slice(i, i + 8).map((k) => {
        const [cid, bn] = k.split(":");
        return blockTs(Number(cid), bn);
      })
    );
  }
}

async function sync() {
  if (S.busy) return;
  S.busy = true;
  const btn = document.getElementById("refresh");
  btn.disabled = true;
  try {
    await Promise.allSettled([syncLasna(), ...DESTS.map(syncDest), ...[LASNA, ...DESTS].map(syncExtras)]);
    renderAll();
    if (S.syncN++ % CONTRACTS_EVERY === 0) {
      await readContracts().catch((e) => console.warn("contract reads failed", e));
      renderAll();
    }
    await fillTimestamps();
    S.lastSync = new Date();
    renderAll();
  } catch (e) {
    console.warn("sync failed", e);
  } finally {
    S.busy = false;
    btn.disabled = false;
  }
}

// ---------------------------------------------------------------- helpers

function esc(s) {
  return String(s).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);
}
/** bytes32 label or reason as text when printable, else a short hex. Empty for zero. */
function b32text(h) {
  if (!h || /^0x0*$/.test(h)) return "";
  try {
    const t = hexToString(h).replace(/\0+$/, "");
    if (/^[\x20-\x7e]+$/.test(t)) return t;
  } catch {
    /* fallthrough */
  }
  return short(h);
}
function shortErr(e) {
  const m = e?.shortMessage || e?.message || String(e);
  return m.split("\n")[0].slice(0, 140);
}
const short = (a) => (!a ? "" : a.length <= 14 ? a : `${a.slice(0, 6)}…${a.slice(-4)}`);
/** Explorer link. Lasna tx pages are not linked: reactscan's tx URL scheme is not documented. */
function link(cid, kind, v, label) {
  if (!v) return "";
  const ex = CHAINS[cid]?.explorer;
  const text = esc(label ?? short(v));
  if (!ex || (cid === LASNA && kind === "tx")) return `<span title="${esc(v)}">${text}</span>`;
  return `<a href="${ex}/${kind}/${esc(v)}" target="_blank" rel="noopener" title="${esc(v)}">${text}</a>`;
}
function agoText(sec) {
  const d = Math.max(0, Math.floor(Date.now() / 1000 - sec));
  return d < 60 ? `${d}s` : d < 3600 ? `${Math.floor(d / 60)}m` : d < 86400 ? `${Math.floor(d / 3600)}h` : `${Math.floor(d / 86400)}d`;
}
function ago(sec) {
  if (!sec) return '<span class="dim">…</span>';
  return `<span title="${esc(new Date(sec * 1000).toISOString())}">${agoText(sec)} ago</span>`;
}
function dur(sec) {
  if (sec == null) return "–";
  if (sec < 120) return `${sec}s`;
  if (sec < 7200) return `${Math.round(sec / 60)}m`;
  if (sec < 172800) return `${Math.round(sec / 3600)}h`;
  return `${Math.round(sec / 86400)}d`;
}
const tsOf = (cid, block) => S.ts.get(`${cid}:${block}`);
const regimeTag = (r, ghost) =>
  r == null || REGIME[r] == null
    ? '<span class="dim">–</span>'
    : `<span class="tag-r r-${r}${ghost ? " ghost" : ""}">${REGIME[r]}</span>`;
const fmtLogit = (v) => `<span class="${v < 0 ? "neg" : "pos"}">${v >= 0 ? "+" : ""}${v.toFixed(3)}</span>`;
const priceAt = (tick) => Math.pow(1.0001, tick);
const fmtPrice = (p) => p.toLocaleString("en-US", { maximumFractionDigits: p < 10 ? 4 : 2 });
function fmtAmt(v) {
  const n = Number(formatUnits(v, 18));
  return n.toLocaleString("en-US", { maximumFractionDigits: n < 1 ? 6 : 2 });
}
function fmtNative(v) {
  if (v == null) return "–";
  const n = Number(formatEther(v));
  return n.toLocaleString("en-US", { maximumFractionDigits: n < 1 ? 5 : 3 });
}
function tokenSym(cid, addr) {
  const d = S.dep[cid] ?? {};
  const a = addr?.toLowerCase();
  if (d.mETH && d.mETH.toLowerCase() === a) return "mETH";
  if (d.mUSD && d.mUSD.toLowerCase() === a) return "mUSD";
  return short(addr);
}
function decodeReason(hex) {
  if (!hex || hex === "0x") return "(empty revert)";
  if (hex.startsWith("0x08c379a0")) {
    try {
      return decodeAbiParameters([{ type: "string" }], `0x${hex.slice(10)}`)[0];
    } catch {
      /* fallthrough */
    }
  }
  if (hex.startsWith("0x4e487b71") && hex.length >= 74) return `panic 0x${BigInt(`0x${hex.slice(10, 74)}`).toString(16)}`;
  const named = VAULT_ERRORS[hex.slice(0, 10).toLowerCase()];
  if (named) return named(hex);
  try {
    const s = hexToString(hex);
    if (/^[\x20-\x7e]+$/.test(s)) return s;
  } catch {
    /* fallthrough */
  }
  return `custom error ${hex.slice(0, 10)}`;
}
// PronoiaVault custom errors, selectors computed at load (see initErrors).
const VAULT_ERRORS = {};
function initErrors() {
  const sel = (sig) => keccak256(new TextEncoder().encode(sig)).slice(0, 10).toLowerCase();
  const two = (name, fmt) => (hex) => {
    try {
      const [x, y] = decodeAbiParameters([{ type: "uint256" }, { type: "uint256" }], `0x${hex.slice(10)}`);
      return fmt(x, y);
    } catch {
      return name;
    }
  };
  const amounts = (name) => two(name, (x, y) => `${name}(${fmtAmt(x)}, ${fmtAmt(y)})`);
  VAULT_ERRORS[sel("NotDue(uint256,uint256)")] = two("NotDue", (x, y) => `NotDue: due in ${dur(Number(y - x))}`);
  VAULT_ERRORS[sel("OwnerActive(uint256,uint256)")] = two("OwnerActive", (x) => `OwnerActive: last seen ${agoText(Number(x))} ago`);
  VAULT_ERRORS[sel("InBand(uint256,uint256)")] = two("InBand", (x, y) => `InBand: share ${Number(x) / 100}% within ±${Number(y) / 100}%`);
  for (const e of ["UnderLimit", "PriceAboveCap", "PriceBelowFloor", "OverAllowance"]) VAULT_ERRORS[sel(`${e}(uint256,uint256)`)] = amounts(e);
  VAULT_ERRORS[sel("NotAllowed(address)")] = (hex) => `NotAllowed: 0x${hex.slice(-40)}`;
  for (const e of ["Frozen", "Duplicate", "BadOrder", "NotHub", "NotOwner", "NotGuardian", "BreakerActive", "OrderIsPaused", "NotSpender", "PoolToken"])
    VAULT_ERRORS[sel(`${e}()`)] = () => e;
}

/** Human summary of a VaultHub OrderSet `params` blob (layouts from PronoiaVault._validate). */
function describeParams(cid, kind, hex) {
  if (!hex || hex === "0x") return "";
  try {
    if (kind === 0) {
      const [z, amount, every, slip] = decodeAbiParameters(
        [{ type: "bool" }, { type: "uint256" }, { type: "uint32" }, { type: "uint16" }],
        hex
      );
      return `${z ? "sell" : "buy with"} ${fmtAmt(amount)} ${z ? "mETH" : "mUSD"} every ${dur(Number(every))} · slip ${Number(slip) / 100}%`;
    }
    if (kind === 1) {
      const [token, to, bps] = decodeAbiParameters([{ type: "address" }, { type: "address[]" }, { type: "uint16[]" }], hex);
      return `${tokenSym(cid, token)} inflow → ${to.length} payee${to.length > 1 ? "s" : ""} ${bps.map((b) => `${Number(b) / 100}%`).join("/")}`;
    }
    if (kind === 2) {
      const [heirs, bps, silence, grace] = decodeAbiParameters(
        [{ type: "address[]" }, { type: "uint16[]" }, { type: "uint32" }, { type: "uint32" }],
        hex
      );
      return `${heirs.length} heir${heirs.length > 1 ? "s" : ""} ${bps.map((b) => `${Number(b) / 100}%`).join("/")} · silence ${dur(Number(silence))} · grace ${dur(Number(grace))}`;
    }
    if (kind === 3) {
      const [token, window, limit, guardian] = decodeAbiParameters(
        [{ type: "address" }, { type: "uint32" }, { type: "uint256" }, { type: "address" }],
        hex
      );
      const sym = token === "0x0000000000000000000000000000000000000000" ? "ETH" : tokenSym(cid, token);
      return `freeze if ${sym} out > ${fmtAmt(limit)} / ${dur(Number(window))} · guardian ${short(guardian)}`;
    }
    if (kind === 4) {
      const [token, to, amount, every, maxRuns] = decodeAbiParameters(
        [{ type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint32" }, { type: "uint32" }],
        hex
      );
      return `pay ${fmtAmt(amount)} ${tokenSym(cid, token)} to ${short(to)} every ${dur(Number(every))}${Number(maxRuns) ? ` · ${maxRuns} times` : ""}`;
    }
    if (kind === 5) {
      const [target, band, slip, minInterval] = decodeAbiParameters(
        [{ type: "uint16" }, { type: "uint16" }, { type: "uint16" }, { type: "uint32" }],
        hex
      );
      return `keep mETH at ${Number(target) / 100}% ±${Number(band) / 100}% · slip ${Number(slip) / 100}% · min ${dur(Number(minInterval))}`;
    }
    if (kind === 6) {
      const [z, amount, every, slip, limit] = decodeAbiParameters(
        [{ type: "bool" }, { type: "uint256" }, { type: "uint32" }, { type: "uint16" }, { type: "uint256" }],
        hex
      );
      return `${z ? "sell" : "buy with"} ${fmtAmt(amount)} ${z ? "mETH" : "mUSD"} every ${dur(Number(every))} · only ${z ? "above" : "below"} ${fmtAmt(limit)} · slip ${Number(slip) / 100}%`;
    }
    if (kind === 7) {
      const [heirs, , srcChain, srcVault, srcOrder, minSilence] = decodeAbiParameters(
        [{ type: "address[]" }, { type: "uint16[]" }, { type: "uint256" }, { type: "address" }, { type: "uint256" }, { type: "uint32" }],
        hex
      );
      return `${heirs.length} heir${heirs.length > 1 ? "s" : ""} · follows ${short(srcVault)}#${srcOrder} on ${CHAINS[Number(srcChain)]?.short ?? srcChain} · min silence ${dur(Number(minSilence))}`;
    }
    if (kind === 8) {
      const [floor, sellBps, slip] = decodeAbiParameters([{ type: "uint256" }, { type: "uint16" }, { type: "uint16" }], hex);
      return `sell ${Number(sellBps) / 100}% of mETH once price ≤ ${fmtAmt(floor)} · slip ${Number(slip) / 100}%`;
    }
    if (kind === 9) {
      const [token, spender, limit, period] = decodeAbiParameters(
        [{ type: "address" }, { type: "address" }, { type: "uint256" }, { type: "uint32" }],
        hex
      );
      return `${short(spender)} may pull ${fmtAmt(limit)} ${tokenSym(cid, token)} per ${dur(Number(period))}`;
    }
  } catch {
    return '<span class="dim">undecodable params</span>';
  }
  return "";
}

function pct(sorted, p) {
  if (!sorted.length) return null;
  return sorted[Math.max(0, Math.ceil((p / 100) * sorted.length) - 1)];
}
function emptyBox(html) {
  return `<div class="empty">${html}</div>`;
}
// The banner under the chain status says which deployment files are missing; panels only
// need a short placeholder.
function notDeployed() {
  return '<div class="empty">Not deployed yet.</div>';
}
function stats(values) {
  const v = values.filter((x) => x != null && x >= 0).sort((a, b) => a - b);
  return { n: v.length, p50: pct(v, 50), p95: pct(v, 95), max: v.length ? v[v.length - 1] : null };
}
const statCell = (x) => (x == null ? "–" : `${x}<small>s</small>`);

// ---------------------------------------------------------------- render

function renderAll() {
  const pipe = pipeline();
  renderStatus();
  renderBanner();
  renderOverview();
  renderRegimes();
  renderCls();
  renderTriggers();
  renderLoans();
  renderLatency(pipe);
  renderReactive();
  renderPipeline(pipe);
  renderOrders();
  renderContracts();
  renderSentinel();
  renderAlerts();
  document.getElementById("sync").textContent = S.lastSync
    ? `synced ${S.lastSync.toLocaleTimeString()} · lookback ${LOOKBACK_HOURS}h`
    : "syncing…";
}

function renderStatus() {
  const el = document.getElementById("status");
  const cells = [LASNA, ...DESTS].map((cid) => {
    const c = CHAINS[cid];
    const st = S.status[cid] ?? {};
    let pill = '<span class="pill">syncing</span>';
    if (st.state === "missing") pill = '<span class="pill warn">not deployed yet</span>';
    else if (st.state === "ok") pill = '<span class="pill ok">live</span>';
    else if (st.state === "error") pill = '<span class="pill bad">rpc error</span>';
    let meta = "";
    if (st.state === "missing") {
      meta = `no <b>config/deployments/${cid}.json</b>`;
    } else {
      meta = `chain <b>${cid}</b>`;
      if (st.head) meta += ` · head <b>${st.head.toLocaleString()}</b> · from <b>${(st.from ?? 0).toLocaleString()}</b>`;
      if (st.rpc) meta += `<br>${esc(new URL(st.rpc).host)}`;
      if (st.err) meta += `<br><span class="neg">${esc(st.err)}</span>`;
    }
    if (cid === LASNA && S.dep[cid]) {
      const w = S.weights;
      if (w.onchain) {
        const match = w.local ? w.onchain === w.local : null;
        meta += `<br>weightsHash <b title="${esc(w.onchain)}">${short(w.onchain)}</b> ${
          match == null ? "" : match ? '<span class="pos">= ml/WEIGHTS_HASH</span>' : '<span class="neg">≠ ml/WEIGHTS_HASH</span>'
        }`;
      }
    }
    return `<div class="chain-status"><div class="row"><span class="name">${esc(c.name)}</span>${pill}</div><div class="meta">${meta}</div></div>`;
  });
  el.innerHTML = cells.join("");
}

function sparkline(rows) {
  const W = 600;
  const H = 120;
  const PAD = 6;
  const STRIP = 8;
  if (!rows.length) return "";
  const all = rows.flatMap((r) => r.logits);
  const lo = Math.min(...all, 0);
  let hi = Math.max(...all, 0);
  if (hi - lo < 1e-9) hi = lo + 1;
  const plotH = H - STRIP - PAD * 2 - 4;
  const n = rows.length;
  const x = (i) => (n === 1 ? W / 2 : PAD + (i * (W - PAD * 2)) / (n - 1));
  const y = (v) => PAD + ((hi - v) / (hi - lo)) * plotH;
  const colors = ["var(--calm)", "var(--volatile)", "var(--toxic)"];
  const lines = [0, 1, 2]
    .map((k) => {
      const pts = rows.map((r, i) => `${x(i).toFixed(1)},${y(r.logits[k]).toFixed(1)}`).join(" ");
      return `<polyline fill="none" stroke="${colors[k]}" stroke-width="1.6" stroke-linejoin="round" vector-effect="non-scaling-stroke" points="${pts}" />`;
    })
    .join("");
  const zero = `<line x1="${PAD}" x2="${W - PAD}" y1="${y(0).toFixed(1)}" y2="${y(0).toFixed(1)}" stroke="var(--rule)" stroke-dasharray="3 4" vector-effect="non-scaling-stroke" />`;
  const bw = (W - PAD * 2) / n;
  const strip = rows
    .map(
      (r, i) =>
        `<rect x="${(PAD + i * bw).toFixed(1)}" y="${H - STRIP}" width="${Math.max(1, bw - 1).toFixed(1)}" height="${STRIP}" fill="${colors[r.regime] ?? "#444"}" opacity="0.85"><title>${REGIME[r.regime]} (raw ${REGIME[r.raw]}) · block ${r.block}</title></rect>`
    )
    .join("");
  return `<svg class="spark" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none" role="img" aria-label="logits over last ${n} classifications">${zero}${lines}${strip}</svg>`;
}

function renderRegimes() {
  const el = document.getElementById("regimes");
  if (!S.dep[LASNA]?.reflex) {
    el.innerHTML = notDeployed();
    return;
  }
  // One card per known destination pool, plus any pool seen in events / markets but not in deployments.
  const pools = new Map();
  for (const cid of DESTS) {
    const p = S.dep[cid]?.pool;
    if (p) pools.set(`${cid}:${p.toLowerCase()}`, { cid, pool: p.toLowerCase(), listed: true });
    else pools.set(`${cid}:-`, { cid, pool: null, listed: false, missing: true });
  }
  for (const m of S.markets) {
    const k = `${m.chainId}:${m.pool}`;
    if (!pools.has(k)) pools.set(k, { cid: m.chainId, pool: m.pool, listed: false });
  }
  for (const c of S.cls) {
    const k = `${c.cid}:${c.pool}`;
    if (!pools.has(k)) pools.set(k, { cid: c.cid, pool: c.pool, listed: false });
  }
  el.innerHTML = [...pools.values()]
    .map((p) => {
      const chain = CHAINS[p.cid];
      const chainName = chain ? chain.name : `chain ${p.cid}`;
      if (p.missing) {
        return `<div class="rcard"><div class="row"><span class="chain">${esc(chainName)}</span></div>${notDeployed()}</div>`;
      }
      const all = S.cls.filter((c) => c.cid === p.cid && c.pool === p.pool);
      const rows = all.slice(-SPARK_N);
      const last = rows[rows.length - 1];
      const mk = S.markets.find((m) => m.chainId === p.cid && m.pool === p.pool);
      // Per-pool truth is nous(market).regime; regimeOfChain is the chain-level mirror.
      const now = mk?.nous.init ? mk.nous.regime : p.listed && S.regimeNow[p.cid] != null ? S.regimeNow[p.cid] : last?.regime;
      const sw = p.listed ? S.lastSwap[p.cid] : null;
      const word = now == null ? "no swaps yet" : REGIME[now] ?? `#${now}`;
      const facts = [];
      if (mk) {
        const n = mk.nous;
        facts.push(`<span><span class="k">market</span> #${mk.index}</span>`);
        if (n.votes > 0 && n.pending !== n.regime)
          facts.push(`<span><span class="k">hysteresis</span> ${REGIME[n.pending] ?? n.pending} ${n.votes}/${VOTES_NEEDED(n.pending)}</span>`);
        else facts.push(`<span><span class="k">hysteresis</span> settled</span>`);
        facts.push(`<span><span class="k">ema |Δtick|</span> ${n.emaAbsR.toFixed(2)}</span>`);
        facts.push(`<span><span class="k">streak</span> ${n.streak}</span>`);
        facts.push(`<span><span class="k">swaps (RC)</span> ${mk.swaps.toLocaleString()}</span>`);
        facts.push(`<span><span class="k">armed triggers</span> ${mk.armed}</span>`);
        const ups = S.oracle[mk.chainId] ?? [];
        const lastUp = ups[ups.length - 1];
        if (lastUp)
          facts.push(`<span><span class="k">on-chain oracle</span> ${REGIME[lastUp.regime]} (seq ${lastUp.seq}, ${ups.length} changes)</span>`);
        else if (mk.pushes > 0) facts.push(`<span><span class="k">oracle pushes</span> ${mk.pushes}</span>`);
      }
      if (p.listed && S.regimeNow[p.cid] != null)
        facts.push(`<span><span class="k">regimeOfChain</span> ${REGIME[S.regimeNow[p.cid]] ?? S.regimeNow[p.cid]}</span>`);
      if (last) {
        facts.push(`<span><span class="k">last raw</span> ${REGIME[last.raw]}</span>`);
        facts.push(`<span><span class="k">logits</span> ${last.logits.map(fmtLogit).join(" ")}</span>`);
        facts.push(`<span><span class="k">at</span> ${ago(tsOf(LASNA, last.block))}</span>`);
      }
      const tick = sw?.tick ?? mk?.lastTick;
      if (tick != null) {
        facts.push(`<span><span class="k">pool tick</span> ${tick}</span>`);
        facts.push(`<span><span class="k">mUSD/mETH</span> ${fmtPrice(priceAt(tick))}</span>`);
      }
      if (sw) facts.push(`<span><span class="k">swaps in window</span> ${sw.count}</span>`);
      const mix = [0, 1, 2].map((r) => all.filter((c) => c.regime === r).length);
      facts.push(`<span><span class="k">classified</span> ${all.length}${all.length ? ` (${mix.join("/")} c/v/t)` : ""}</span>`);
      return `<div class="rcard ${now != null ? `r-${now}` : ""}">
        <div class="row"><span class="chain">${esc(chainName)}${p.listed ? "" : ' <span class="pill">unlisted pool</span>'}</span>
          <span class="addr">pool ${link(p.cid, "address", p.pool)}</span></div>
        <div class="regime-word">${esc(word)}</div>
        <div class="facts">${facts.join("")}</div>
        ${
          rows.length
            ? `${sparkline(rows)}<div class="legend"><span><i style="background:var(--calm)"></i>calm</span><span><i style="background:var(--volatile)"></i>volatile</span><span><i style="background:var(--toxic)"></i>toxic</span><span>logits, last ${rows.length} · strip = regime</span></div>`
            : emptyBox("No <code>RegimeClassified</code> events for this pool in the lookback window.")
        }
      </div>`;
    })
    .join("");
}

function renderCls() {
  const el = document.getElementById("cls-table");
  if (!S.dep[LASNA]?.reflex) {
    el.innerHTML = emptyBox("<b>Not deployed yet.</b>");
    return;
  }
  const rows = S.cls.slice(-N_ROWS).reverse();
  if (!rows.length) {
    el.innerHTML = emptyBox(`No classifications in the last ${LOOKBACK_HOURS}h. Every swap on a registered pool after the first produces one.`);
    return;
  }
  el.innerHTML = `<table><thead><tr>
      <th>when</th><th>Lasna block</th><th>chain</th><th>pool</th><th>raw</th><th>regime</th>
      <th class="num">calm</th><th class="num">volatile</th><th class="num">toxic</th><th>tx</th>
    </tr></thead><tbody>${rows
      .map(
        (r) => `<tr>
      <td>${ago(tsOf(LASNA, r.block))}</td>
      <td>${r.block.toLocaleString()}</td>
      <td>${esc(CHAINS[r.cid]?.short ?? r.cid)}</td>
      <td>${link(r.cid, "address", r.pool)}</td>
      <td>${regimeTag(r.raw, true)}</td>
      <td>${regimeTag(r.regime)}${r.raw !== r.regime ? ' <span class="dim" title="hysteresis held the previous regime">held</span>' : ""}</td>
      <td class="num">${fmtLogit(r.logits[0])}</td>
      <td class="num">${fmtLogit(r.logits[1])}</td>
      <td class="num">${fmtLogit(r.logits[2])}</td>
      <td class="dim">${link(LASNA, "tx", r.tx)}</td>
    </tr>`
      )
      .join("")}</tbody></table>`;
}

function renderTriggers() {
  const el = document.getElementById("trigger-table");
  if (!DESTS.some((c) => S.dep[c]?.executor)) {
    el.innerHTML = notDeployed();
    return;
  }
  const rows = [...S.trig.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS);
  // Lifetime counters from ReflexExecutor views (Contracts panel reads them).
  const execNote = DESTS.filter((c) => S.execView[c])
    .map((c) => {
      const x = S.execView[c];
      const st = x.stats ? `${x.stats[0]} opened, ${x.stats[1]} fired, ${x.stats[2]} cancelled, ${x.stats[3]} skipped` : "stats n/a";
      const tw = x.twapWindow == null ? "" : ` · TWAP window ${dur(Number(x.twapWindow))}`;
      const op = x.openPaused ? " · opening paused" : "";
      return `${CHAINS[c].short} lifetime: ${st}${tw}${op}`;
    })
    .join(" · ");
  const note = execNote ? `<p class="note">${esc(execNote)}</p>` : "";
  if (!rows.length) {
    el.innerHTML = emptyBox(`No Reflex triggers in the last ${LOOKBACK_HOURS}h.`) + note;
    return;
  }
  const levelCell = (t) => {
    if (t.kind == null) return '<span class="dim">set before window</span>';
    if (t.kind === 2) return `anchor ${t.level} · dist ${t.trailDist}`;
    if (t.kind === 3) return `hard ${t.level} · soft ${t.soft}`;
    if (t.kind === 5) return `exit outside ${t.level}…${t.soft} <span class="dim">(${fmtPrice(priceAt(t.level))}–${fmtPrice(priceAt(t.soft))})</span>`;
    return `${t.level} <span class="dim">(${fmtPrice(priceAt(t.level))})</span>`;
  };
  // toxicTighten: TRAIL keeps this % of trailDist in TOXIC; BUY_DIP uses 1 as "wait while TOXIC".
  const toxicCell = (t) => {
    if (t.kind == null || !t.toxicTighten) return '<span class="dim">–</span>';
    if (t.kind === 2) return `trail ${t.toxicTighten}%`;
    if (t.kind === 4) return "waits";
    return '<span class="dim">–</span>'; // other kinds ignore toxicTighten
  };
  const lastCell = (t) => {
    const l = t.last;
    if (!l) return '<span class="dim">–</span>';
    if (l.type === "fired")
      return `${regimeTag(l.regime, true)} tick ${l.tickNow} vs eff ${l.effLevel} · out ${fmtAmt(l.amountOut)}${
        l.toxicCaused ? ' · <span class="neg">toxic-tightened</span>' : ""
      } · ${link(t.cid, "tx", l.tx, "tx")}`;
    if (l.type === "skip")
      return `skip <span class="${TRANSIENT_SKIP.has(l.reason) ? "warn-t" : "neg"}" title="${TRANSIENT_SKIP.has(l.reason) ? "transient: the reactive contract re-arms the trigger" : "final"}">${SKIP_REASON[l.reason] ?? l.reason}</span> · ${link(t.cid, "tx", l.tx, "tx")}`;
    return `cancelled · ${link(t.cid, "tx", l.tx, "tx")}`;
  };
  el.innerHTML = `<table><thead><tr>
      <th>when</th><th>chain</th><th class="num">id</th><th>kind</th><th>label</th><th>owner</th><th>level (tick)</th>
      <th class="num">tick at set</th><th class="num">in TOXIC</th><th class="num">TWAP guard</th><th>status</th><th class="num">fires/skips</th><th>last callback</th>
    </tr></thead><tbody>${rows
      .map(
        (t) => `<tr>
      <td>${ago(tsOf(t.cid, t.block))}</td>
      <td>${esc(CHAINS[t.cid].short)}</td>
      <td class="num">${t.setTx ? link(t.cid, "tx", t.setTx, String(t.id)) : esc(String(t.id))}</td>
      <td>${t.kind == null ? '<span class="dim">?</span>' : TRIGGER_KIND[t.kind] ?? t.kind}</td>
      <td>${t.label ? esc(t.label) : '<span class="dim">–</span>'}</td>
      <td>${t.owner ? link(t.cid, "address", t.owner) : '<span class="dim">–</span>'}${t.prevOwner ? ` <span class="dim" title="transferred from ${esc(t.prevOwner)}">transferred</span>` : ""}</td>
      <td>${levelCell(t)}</td>
      <td class="num">${t.tickAtSet ?? '<span class="dim">–</span>'}</td>
      <td class="num">${toxicCell(t)}</td>
      <td class="num">${t.twapGuard ? `±${t.twapGuard} ticks` : '<span class="dim">–</span>'}</td>
      <td><span class="st st-${t.status}">${t.status}</span></td>
      <td class="num">${t.fires}/${t.skips}</td>
      <td>${lastCell(t)}</td>
    </tr>`
      )
      .join("")}</tbody></table>${note}`;
}

function renderLoans() {
  const el = document.getElementById("loans-table");
  if (!DESTS.some((c) => S.dep[c]?.lender)) {
    el.innerHTML = notDeployed();
    return;
  }
  const rows = [...S.loans.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS);
  if (!rows.length) {
    el.innerHTML = emptyBox(`No <code>MockLender</code> loans in the last ${LOOKBACK_HOURS}h. HF_GUARD protects these.`);
    return;
  }
  el.innerHTML = `<table><thead><tr>
      <th>when</th><th>chain</th><th class="num">loan</th><th>owner</th><th class="num">coll mETH</th><th class="num">debt mUSD</th>
      <th>guardian</th><th class="num">deleverages</th><th class="num">health after</th><th>last deleverage</th>
    </tr></thead><tbody>${rows
      .map((l) => {
        const d = S.dep[l.cid] ?? {};
        const isExec = l.guardian && d.executor && l.guardian.toLowerCase() === d.executor.toLowerCase();
        const h = l.health;
        return `<tr>
        <td>${ago(tsOf(l.cid, l.block))}</td>
        <td>${esc(CHAINS[l.cid].short)}</td>
        <td class="num">${l.openTx ? link(l.cid, "tx", l.openTx, String(l.id)) : esc(String(l.id))}</td>
        <td>${l.owner ? link(l.cid, "address", l.owner) : '<span class="dim">opened before window</span>'}</td>
        <td class="num">${l.coll == null ? "–" : fmtAmt(l.coll)}</td>
        <td class="num">${l.debt == null ? "–" : fmtAmt(l.debt)}</td>
        <td>${l.guardian ? (isExec ? '<span class="pos">ReflexExecutor</span>' : link(l.cid, "address", l.guardian)) : '<span class="dim">none</span>'}</td>
        <td class="num">${l.delevs}</td>
        <td class="num">${h == null ? "–" : h > 1e12 ? '<span class="pos">no debt</span>' : `<span class="${h < 10_000 ? "neg" : h < 12_000 ? "warn-t" : "pos"}">${(h / 100).toFixed(1)}%</span>`}</td>
        <td>${l.last ? `sold ${fmtAmt(l.last.collSold)} · repaid ${fmtAmt(l.last.repaid)} · ${link(l.cid, "tx", l.last.tx, "tx")}` : '<span class="dim">–</span>'}</td>
      </tr>`;
      })
      .join("")}</tbody></table>`;
}

function renderLatency(pipe) {
  const sum = document.getElementById("latency-summary");
  const tab = document.getElementById("latency-table");
  if (!DESTS.some((c) => S.dep[c]?.ledger)) {
    sum.innerHTML = notDeployed();
    tab.innerHTML = "";
    return;
  }
  sum.innerHTML = `<div class="lat-grid">${DESTS.filter((c) => S.dep[c]?.ledger)
    .map((cid) => {
      // latencySec = 0 means the ledger could not find the origin timestamp; exclude from stats.
      const all = S.meas.filter((m) => m.cid === cid);
      const s = stats(all.filter((m) => m.latency > 0).map((m) => m.latency));
      const legs = pipe.filter((r) => r.app === "reflex" && r.p.chainId === cid && r.leg1 != null);
      const l1 = stats(legs.map((r) => r.leg1));
      const l2 = stats(legs.map((r) => r.leg));
      return `<div class="lat-chain"><div class="cn">${esc(CHAINS[cid].name)} <small>n = ${s.n}${
        all.length !== s.n ? ` (+${all.length - s.n} unmatched)` : ""
      }</small></div>
        <div class="lat-stats"><div>p50<b>${statCell(s.p50)}</b></div><div>p95<b>${statCell(s.p95)}</b></div><div>max<b>${statCell(s.max)}</b></div></div>
        ${
          legs.length
            ? `<div class="legs" title="Split at the Lasna block timestamp of the Proposed event. Cross-chain clocks can skew by a second or two."><span>origin → Lasna p50 <b>${dur(l1.p50)}</b></span><span>Lasna → callback p50 <b>${dur(l2.p50)}</b></span><span class="dim">n = ${legs.length}</span></div>`
            : ""
        }${ledgerBlock(cid)}</div>`;
    })
    .join("")}</div>`;
  const rows = S.meas.slice().sort((a, b) => b.cbTs - a.cbTs).slice(0, N_ROWS);
  tab.innerHTML = rows.length
    ? `<table><thead><tr><th>chain</th><th class="num">trigger</th><th>origin</th><th>callback</th><th class="num">latency</th></tr></thead><tbody>${rows
        .map(
          (m) => `<tr>
        <td>${esc(CHAINS[m.cid].short)}</td>
        <td class="num">${esc(String(m.triggerId))}</td>
        <td>${link(m.cid, "tx", m.originTx, `#${m.originBlock}`)}</td>
        <td>${link(m.cid, "tx", m.tx, `${agoText(m.cbTs)} ago`)}</td>
        <td class="num">${m.latency > 0 ? `${m.latency}s` : '<span class="dim" title="origin timestamp not found">n/a</span>'}</td>
      </tr>`
        )
        .join("")}</tbody></table>`
    : emptyBox(`No <code>Measured</code> events in the last ${LOOKBACK_HOURS}h.`);
}

const HIST_LABELS = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10+", "30+", "60+"];
const HIST_RANGES = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "10-29", "30-59", "60 or more"];

/** On-chain LatencyLedger.summary() and histogram() for one chain (all measurements, not only the window). */
function ledgerBlock(cid) {
  const lv = S.ledgerView[cid];
  if (!lv) return `<div class="onchain"><div class="oc-head">on-chain ledger</div><span class="dim">not read yet</span></div>`;
  const s = lv.sum;
  const head = s
    ? `<div class="lat-stats small"><div>count<b>${Number(s.count).toLocaleString("en-US")}</b></div><div>p50<b>${s.p50Sec}<small>s</small></b></div><div>p95<b>${s.p95Sec}<small>s</small></b></div><div>min<b>${s.minSec}<small>s</small></b></div><div>max<b>${s.maxSec}<small>s</small></b></div><div>mean<b>${(Number(s.meanMilli) / 1000).toFixed(1)}<small>s</small></b></div></div>`
    : `<div class="dim">summary() n/a</div>`;
  let hist = `<div class="dim">histogram() n/a</div>`;
  if (lv.hist) {
    const h = lv.hist.map(Number);
    const max = Math.max(1, ...h);
    hist = `<div class="hist">${h
      .map(
        (n, i) =>
          `<div class="hb" title="${HIST_RANGES[i]} s: ${n}"><div class="bar"><i style="height:${((n / max) * 100).toFixed(1)}%"></i></div><span>${HIST_LABELS[i]}</span></div>`
      )
      .join("")}</div>`;
  }
  return `<div class="onchain"><div class="oc-head">on-chain ledger, all time <span class="dim">(percentiles are bucket upper bounds)</span></div>${head}${hist}</div>`;
}

function rcCard(which, title, addr, lines) {
  const r = S.rc[which];
  const bal = S.balances[addr.toLowerCase()];
  const cb = Object.entries(r.cb ?? {})
    .map(([cid, c]) => `<span><span class="k">callbacks → ${esc(CHAINS[cid]?.short ?? cid)}</span> ${c.n} <span class="dim">(${Number(c.gas).toLocaleString()} gas req.)</span></span>`)
    .join("");
  const paused = r.paused == null ? "" : r.paused ? '<span class="pill bad">paused</span>' : '<span class="pill ok">running</span>';
  return `<div class="rc-card">
    <div class="row"><span class="chain">${esc(title)}</span>${paused}</div>
    <div class="addr">${link(LASNA, "address", addr, addr)}</div>
    <div class="facts">
      <span><span class="k">balance</span> ${fmtNative(bal)} lREACT</span>
      <span><span class="k">subscriptions</span> ${r.subCount ?? "–"}</span>
      ${lines.join("")}
      ${cb || '<span><span class="k">callbacks</span> 0 in window</span>'}
    </div>
  </div>`;
}

function renderReactive() {
  const el = document.getElementById("rc-cards");
  const feed = document.getElementById("rc-feed");
  const d = S.dep[LASNA];
  if (!d?.reflex && !d?.orders) {
    el.innerHTML = notDeployed();
    feed.innerHTML = "";
    return;
  }
  const cards = [];
  if (d.reflex) {
    const r = S.rc.reflex;
    const lines = [
      `<span><span class="k">markets</span> ${r.marketCount ?? "–"}</span>`,
      `<span><span class="k">triggers mirrored</span> ${r.mirrored ?? 0}</span>`,
      `<span><span class="k">proposals</span> ${S.proposals.length}</span>`,
      `<span><span class="k">classifications</span> ${S.cls.length}</span>`,
    ];
    cards.push(rcCard("reflex", "ReflexReactive · Nous", d.reflex, lines));
  }
  if (d.orders) {
    const o = S.rc.orders;
    const cron = o.cronTopic == null ? "–" : o.cronTopic === 0n ? '<span class="neg">off</span>' : `<span title="${esc(`0x${o.cronTopic.toString(16)}`)}">on</span>`;
    const lines = [
      `<span><span class="k">hubs</span> ${o.hubCount ?? "–"}</span>`,
      `<span><span class="k">orders mirrored</span> ${o.mirrored ?? 0}</span>`,
      `<span><span class="k">timed orders</span> ${o.timedCount ?? "–"}</span>`,
      `<span><span class="k">cron</span> ${cron} · ${o.ticks ?? "–"} ticks</span>`,
      `<span><span class="k">actions proposed</span> ${S.actions.length}</span>`,
    ];
    if (o.regimeSource && d.reflex)
      lines.push(
        `<span><span class="k">regime source</span> ${
          o.regimeSource.toLowerCase() === d.reflex.toLowerCase() ? '<span class="pos">ReflexReactive</span>' : `<span class="neg">${short(o.regimeSource)}</span>`
        }</span>`
      );
    cards.push(rcCard("orders", "OrdersReactive", d.orders, lines));
  }
  el.innerHTML = cards.join("");

  const evs = S.rcFeed.slice(-N_ROWS).reverse();
  const mkName = (m) => {
    const mk = S.markets.find((x) => x.index === m);
    return mk ? `${CHAINS[mk.chainId]?.short ?? mk.chainId} market #${m}` : `market #${m}`;
  };
  feed.innerHTML = `<h3>reactive-side events</h3>${
    evs.length
      ? evs
          .map((f) => {
            let what = "";
            switch (f.type) {
              case "Deferred":
                what = `<span class="warn-t">MAX_FIRES hit</span> · ${esc(mkName(f.market))} · ${f.armed} still armed, retried next swap`;
                break;
              case "Rearmed":
                what = `<span class="pos">re-armed</span> trigger #${f.id} · ${esc(mkName(f.market))} after ${SKIP_REASON[f.reason] ?? f.reason}`;
                break;
              case "TriggerRejected":
                what = `<span class="neg">rejected</span> trigger #${f.id} · ${esc(mkName(f.market))} · ${esc(f.why)}`;
                break;
              case "DcaDeferred":
                what = `<span class="warn-t">DCA deferred</span> · regime ${REGIME[f.regime] ?? f.regime} · order ${short(f.key)}`;
                break;
              case "MarketAdded":
                what = `market #${f.market} added · ${esc(CHAINS[f.chainId]?.short ?? f.chainId)} pool ${short(f.pool)}`;
                break;
              case "HubAdded":
                what = `hub added · ${esc(CHAINS[f.chainId]?.short ?? f.chainId)} ${short(f.hub)}`;
                break;
              case "CronSet":
                what = f.topic === 0n ? "cron stopped" : `cron set ${short(`0x${f.topic.toString(16)}`)}`;
                break;
              case "CallbackDropped":
                what = `<span class="neg">callback dropped</span> · budget used (${f.used} in window) · to chain ${f.dst}; the proposal times out and retries`;
                break;
              case "FundingLow":
                what = `<span class="neg">${f.rc} balance low</span> · ${fmtAmt(f.balance)} lREACT < floor ${fmtAmt(f.floor)}, top up`;
                break;
              case "RegimePushed":
                what = `regime ${REGIME[f.prev]} → <b>${REGIME[f.regime]}</b> pushed to oracle · ${esc(mkName(f.market))} · seq ${f.seq}`;
                break;
              case "RebalanceProposed":
                what = `<span class="warn-t">rebalance</span> · order ${short(f.key)} at ${(f.share / 100).toFixed(1)}% token0`;
                break;
              case "LinkedSuccession":
                what = `<span class="warn-t">linked succession</span> → ${esc(CHAINS[f.chainId]?.short ?? f.chainId)} · order ${short(f.key)}`;
                break;
              case "OrderRejected":
                what = `<span class="neg">order rejected</span> ${short(f.key)} · ${esc(f.why)}`;
                break;
              case "Paused":
                what = `<span class="neg">${f.rc} paused</span> (all subscriptions dropped)`;
                break;
              case "Resumed":
                what = `<span class="pos">${f.rc} resumed</span>`;
                break;
              default:
                what = esc(f.type);
            }
            return `<div class="ev"><span class="t">${ago(tsOf(LASNA, f.block))}</span><span class="what">${what}</span></div>`;
          })
          .join("")
      : '<div class="dim">No deferrals, re-arms, rejections or admin events in the window.</div>'
  }`;
}

function renderPipeline(pipe) {
  const sum = document.getElementById("pipe-summary");
  const tab = document.getElementById("pipe-table");
  if (!S.dep[LASNA]?.reflex && !S.dep[LASNA]?.orders) {
    sum.innerHTML = "";
    tab.innerHTML = notDeployed();
    return;
  }
  const groups = [];
  for (const app of ["reflex", "orders"]) {
    for (const cid of DESTS) {
      const rs = pipe.filter((r) => r.app === app && r.p.chainId === cid);
      if (!rs.length) continue;
      const s = stats(rs.map((r) => r.leg));
      const open = rs.filter((r) => !r.out).length;
      groups.push(`<div class="lat-chain"><div class="cn">${app === "reflex" ? "Reflex" : "Orders"} → ${esc(CHAINS[cid].short)} <small>${rs.length} proposed · ${rs.length - open} landed${
        open ? ` · ${open} no outcome yet` : ""
      }</small></div><div class="lat-stats"><div>p50<b>${statCell(s.p50)}</b></div><div>p95<b>${statCell(s.p95)}</b></div><div>max<b>${statCell(s.max)}</b></div></div></div>`);
    }
  }
  sum.innerHTML = groups.length ? `<div class="lat-grid cols">${groups.join("")}</div>` : "";
  const rows = pipe.slice(0, N_ROWS);
  if (!rows.length) {
    tab.innerHTML = emptyBox(`No callbacks requested in the last ${LOOKBACK_HOURS}h.`);
    return;
  }
  tab.innerHTML = `<table><thead><tr>
      <th>Lasna time</th><th>app</th><th>chain</th><th>subject</th><th>proposal</th><th>Lasna tx</th>
      <th>callback outcome</th><th class="num">Lasna → dest</th><th class="num">full loop</th>
    </tr></thead><tbody>${rows
      .map((r) => {
        const p = r.p;
        let subject;
        let proposal;
        if (r.app === "reflex") {
          const t = S.trig.get(`${p.chainId}:${p.id}`);
          subject = `trigger #${p.id}${t?.kind != null ? ` ${TRIGGER_KIND[t.kind]}` : ""}`;
          proposal = `${regimeTag(p.regime, true)} tick ${p.tick} vs ${p.eff}${p.toxicCaused ? ' <span class="neg">toxic</span>' : ""}`;
        } else {
          subject = `vault ${link(p.chainId, "address", p.vault)} ${ORDER_ACTION[p.action] ?? p.action}`;
          proposal = p.amount > 0n ? `amount ${fmtAmt(p.amount)}` : '<span class="dim">–</span>';
        }
        let outcome = '<span class="dim">no outcome seen yet</span>';
        const o = r.out;
        if (o) {
          if (o.type === "fired") outcome = `<span class="pos">Fired</span> · out ${fmtAmt(o.amountOut)}`;
          else if (o.type === "exec") outcome = `<span class="pos">${ORDER_ACTION[o.action] ?? o.action} executed</span>`;
          else if (o.type === "skip" && r.app === "reflex") outcome = `<span class="neg">Skipped ${SKIP_REASON[o.reason] ?? o.reason}</span>`;
          else outcome = `<span class="neg">Skipped</span> <span class="dim">${esc((o.why ?? "").slice(0, 36))}</span>`;
          outcome += ` · ${link(o.cid, "tx", o.tx, "tx")}`;
        }
        const full = r.meas && r.meas.latency > 0 ? `${r.meas.latency}s` : '<span class="dim">–</span>';
        return `<tr>
          <td>${ago(r.pTs)}</td>
          <td>${r.app === "reflex" ? "Reflex" : "Orders"}</td>
          <td>${esc(CHAINS[p.chainId]?.short ?? p.chainId)}</td>
          <td>${subject}</td>
          <td>${proposal}</td>
          <td class="dim">${link(LASNA, "tx", p.tx)}</td>
          <td>${outcome}</td>
          <td class="num">${r.leg == null ? '<span class="dim">–</span>' : `${r.leg}s`}</td>
          <td class="num">${full}</td>
        </tr>`;
      })
      .join("")}</tbody></table>`;
}

function renderOrders() {
  const tab = document.getElementById("orders-table");
  const feed = document.getElementById("orders-feed");
  if (!DESTS.some((c) => S.dep[c]?.hub)) {
    tab.innerHTML = notDeployed();
    feed.innerHTML = "";
    return;
  }
  const rows = [...S.orders.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS);
  const vaultNote = DESTS.filter((c) => S.vaults[c])
    .map((c) => `${CHAINS[c].short}: ${S.vaults[c]} vault${S.vaults[c] > 1 ? "s" : ""} created in window`)
    .join(" · ");
  const fund = DESTS.filter((c) => S.dep[c]?.hub && S.balances[S.dep[c].hub.toLowerCase()] != null)
    .map((c) => `${CHAINS[c].short} hub ${fmtNative(S.balances[S.dep[c].hub.toLowerCase()])} ETH`)
    .join(" · ");
  const notes = [vaultNote, fund && `callback funds: ${fund}`].filter(Boolean).join(" · ");
  tab.innerHTML = rows.length
    ? `<table><thead><tr><th>when</th><th>chain</th><th>vault</th><th class="num">order</th><th>kind</th><th>params</th><th>status</th><th class="num">exec/skip</th><th>last</th></tr></thead><tbody>${rows
        .map((o) => {
          const l = o.last;
          const last = !l
            ? '<span class="dim">–</span>'
            : l.type === "exec"
              ? `<span class="pos">${ORDER_ACTION[l.action] ?? l.action}</span>`
              : `<span class="neg">skip ${ORDER_ACTION[l.action] ?? l.action}</span> <span class="dim">${esc(l.why.slice(0, 40))}</span>`;
          return `<tr>
          <td>${ago(tsOf(o.cid, o.block))}</td>
          <td>${esc(CHAINS[o.cid].short)}</td>
          <td>${link(o.cid, "address", o.vault)}</td>
          <td class="num">${o.setTx ? link(o.cid, "tx", o.setTx, String(o.id)) : esc(String(o.id))}</td>
          <td>${o.kind == null ? '<span class="dim">set before window</span>' : ORDER_KIND[o.kind] ?? o.kind}</td>
          <td class="wrap">${o.kind == null ? "" : describeParams(o.cid, o.kind, o.params)}</td>
          <td><span class="st st-${esc(o.status)}">${esc(o.status)}</span></td>
          <td class="num">${o.execs}/${o.skips}</td>
          <td>${last}</td>
        </tr>`;
        })
        .join("")}</tbody></table>${notes ? `<p class="note">${esc(notes)}</p>` : ""}`
    : emptyBox(`No standing orders in the last ${LOOKBACK_HOURS}h.${notes ? ` (${esc(notes)})` : ""}`);

  const evs = S.orderFeed.slice(-N_ROWS).reverse();
  feed.innerHTML = `<h3>hub event feed</h3>${
    evs.length
      ? evs
          .map((f) => {
            const t = f.ts || tsOf(f.cid, f.block);
            let what;
            if (f.type === "exec") what = `<span class="pos">${ORDER_ACTION[f.action] ?? f.action}</span>`;
            else if (f.type === "skip") what = `<span class="neg">skipped ${ORDER_ACTION[f.action] ?? f.action}</span>`;
            else if (f.type === "ping") what = '<span class="dim">ping (owner alive)</span>';
            else if (f.type === "outflow")
              what = `<span class="warn-t">outflow ${fmtAmt(f.amount)} ${f.token === "0x0000000000000000000000000000000000000000" ? "ETH" : esc(tokenSym(f.cid, f.token))}</span>`;
            else if (f.type === "vault") what = `<span class="pos">vault created</span>`;
            else if (f.type === "inflow") what = `<span class="pos">deposit ${fmtAmt(f.amount)} ${esc(tokenSym(f.cid, f.token))}</span>`;
            else if (f.type === "completed") what = `<span class="pos">completed after ${f.runs} runs</span>`;
            else if (f.type === "amended") what = '<span class="dim">order amended</span>';
            else if (f.type === "recovered") what = `<span class="warn-t">owner recovered → ${short(f.next)}</span>`;
            else what = '<span class="dim">cancelled</span>';
            const id = f.orderId != null ? ` #${esc(String(f.orderId))}` : "";
            return `<div class="ev"><span class="t">${ago(t)}</span><span class="what">${what}</span> · ${esc(CHAINS[f.cid].short)} vault ${link(
              f.cid,
              "address",
              f.vault
            )}${id} · ${link(f.cid, "tx", f.tx, "tx")}${f.why ? `<span class="why">${esc(f.why)}</span>` : ""}</div>`;
          })
          .join("")
      : '<div class="dim">No hub events yet.</div>'
  }`;
}

function renderContracts() {
  const el = document.getElementById("contracts-table");
  const rows = deployedContracts();
  const missing = [LASNA, ...DESTS].filter((c) => !Object.values(S.files[c] ?? {}).some(Boolean));
  if (!rows.length) {
    el.innerHTML = notDeployed();
    return;
  }
  const body = rows
    .map((r) => {
      const info = S.cinfo[`${r.cid}:${r.addr.toLowerCase()}`];
      const e = r.reg;
      const name = `${esc(r.name)}${e ? ` <span class="dim">v${e.version}</span>` : ""}${e?.deprecated ? ' <span class="pill bad">deprecated</span>' : ""}`;
      const code = !info || info.code === undefined ? (info ? NA : '<span class="dim">…</span>') : info.code === 0 ? '<span class="dim">no code</span>' : `${(info.code / 1024).toFixed(1)} KB`;
      const bal = !info ? '<span class="dim">…</span>' : info.balance === undefined ? NA : `${fmtNative(info.balance)} ${CHAINS[r.cid].native}`;
      const details = (info?.details ?? []).map(([k, v]) => `<span><span class="k">${esc(k)}</span> ${typeof v === "function" ? v() : v}</span>`).join("");
      const src = [...r.sources];
      if (e) {
        src.push(`registry${e.note ? `: ${e.note}` : ""}`);
        if (e.pairedChainId) src.push(`pairs with ${CHAINS[e.pairedChainId]?.short ?? e.pairedChainId}${isAddr(e.paired) && !/^0x0{40}$/.test(e.paired) ? ` ${short(e.paired)}` : ""}`);
      }
      return `<tr>
        <td>${esc(CHAINS[r.cid].short)}</td>
        <td>${name}</td>
        <td class="dim">${esc(r.module)}</td>
        <td>${link(r.cid, "address", r.addr)}</td>
        <td class="num">${bal}</td>
        <td class="num">${code}</td>
        <td class="wrap details">${details || (info ? '<span class="dim">–</span>' : '<span class="dim">…</span>')}</td>
        <td class="wrap dim">${esc(src.join(" · "))}</td>
      </tr>`;
    })
    .join("");
  const regNote = [LASNA, ...DESTS]
    .filter((c) => S.files[c]?.platform?.registry)
    .map((c) => `${CHAINS[c].short}: ${S.registry[c] ? `${S.registry[c].length} registry entries` : "registry not read yet"}`)
    .join(" · ");
  const missNote = missing.length
    ? `No deployment files yet for ${missing.map((c) => `${CHAINS[c].name} (config/deployments/${c}.json)`).join(", ")}.`
    : "";
  const notes = [regNote, missNote].filter(Boolean).join(" ");
  el.innerHTML = `<table><thead><tr>
      <th>chain</th><th>contract</th><th>module</th><th>address</th><th class="num">balance</th><th class="num">code</th><th>live state</th><th>source</th>
    </tr></thead><tbody>${body}</tbody></table>${notes ? `<p class="note">${esc(notes)}</p>` : ""}`;
}

const sevText = (s) => `sev ${s}/3`;
const chainShort = (cid) => esc(CHAINS[cid]?.short ?? cid);

function renderSentinel() {
  const tab = document.getElementById("sentinel-table");
  const feed = document.getElementById("sentinel-feed");
  if (!hasSentinel()) {
    tab.innerHTML = notDeployed();
    feed.innerHTML = "";
    return;
  }
  const errs = [LASNA, ...DESTS].filter((c) => S.xstatus[c]?.err).map((c) => `${CHAINS[c].short}: ${S.xstatus[c].err}`);
  const allow = DESTS.filter((c) => S.allowances[c])
    .map((c) => `${CHAINS[c].short} allowances: ${S.allowances[c].granted} granted, ${S.allowances[c].revoked} revoked, ${S.allowances[c].spent} spends`)
    .join(" · ");
  const notes = [allow, ...errs].filter(Boolean);
  const noteHtml = notes.length ? `<p class="note">${esc(notes.join(" · "))}</p>` : "";
  const rows = [...S.spenders.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS);
  tab.innerHTML = rows.length
    ? `<table><thead><tr><th>last seen</th><th>spender</th><th>flagged on</th><th>reason</th><th>curator</th><th>blocked on</th><th class="num">broadcasts</th></tr></thead><tbody>${rows
        .map((sp) => {
          const flags = Object.entries(sp.flags);
          const blocks = Object.entries(sp.blocked);
          const lastFlag = flags[flags.length - 1]?.[1];
          return `<tr>
          <td>${sp.cid == null ? "" : ago(tsOf(sp.cid, sp.block))}</td>
          <td>${link(sp.cid ?? DESTS[0], "address", sp.spender)}</td>
          <td>${flags.length ? flags.map(([c, f]) => `${chainShort(c)} <span class="neg">${sevText(f.severity)}</span>`).join(", ") : '<span class="dim">none</span>'}</td>
          <td>${lastFlag?.reason ? esc(lastFlag.reason) : '<span class="dim">–</span>'}</td>
          <td>${lastFlag ? link(Number(flags[flags.length - 1][0]), "address", lastFlag.curator) : '<span class="dim">–</span>'}</td>
          <td>${blocks.length ? blocks.map(([c, b]) => `<span class="neg">${chainShort(c)}</span> <span class="dim">(flag on ${chainShort(b.flagChainId)})</span>`).join(", ") : '<span class="pos">none</span>'}</td>
          <td class="num">${sp.broadcasts}</td>
        </tr>`;
        })
        .join("")}</tbody></table>${noteHtml}`
    : emptyBox(`No flags, blocks or broadcasts in the last ${LOOKBACK_HOURS}h.`) + noteHtml;

  const evs = S.sentFeed.slice(-N_ROWS).reverse();
  feed.innerHTML = `<h3>sentinel events</h3>${
    evs.length
      ? evs
          .map((f) => {
            let what;
            switch (f.type) {
              case "SpenderFlagged":
                what = `<span class="neg">flagged</span> ${short(f.spender)} on ${chainShort(f.cid)} · ${sevText(f.severity)}${f.reason ? ` · ${esc(f.reason)}` : ""}`;
                break;
              case "SpenderCleared":
                what = `<span class="pos">flag cleared</span> ${short(f.spender)} on ${chainShort(f.cid)}`;
                break;
              case "SpenderBlocked":
                what = `<span class="neg">blocked</span> ${short(f.spender)} on ${chainShort(f.cid)} · flag from ${chainShort(f.flagChainId)}`;
                break;
              case "SpenderUnblocked":
                what = `<span class="pos">unblocked</span> ${short(f.spender)} on ${chainShort(f.cid)}`;
                break;
              case "SpenderBroadcast":
                what = `${f.blocked ? '<span class="warn-t">block sent</span>' : '<span class="pos">unblock sent</span>'} for ${short(f.spender)} to ${f.guards} guard${f.guards === 1 ? "" : "s"}${f.originChainId ? ` · from ${chainShort(f.originChainId)}` : " · owner resend"}`;
                break;
              case "SignalIgnored":
                what = `<span class="dim">ignored</span> ${short(f.spender)} from ${chainShort(f.originChainId)} · ${esc(SENTINEL_IGNORED[f.reason] ?? `reason ${f.reason}`)}`;
                break;
              case "FeedAdded":
                what = `feed added · ${chainShort(f.chainId)} ${short(f.target)}`;
                break;
              case "GuardAdded":
                what = `guard added · ${chainShort(f.chainId)} ${short(f.target)}`;
                break;
              case "MinSeveritySet":
                what = `minimum severity set to ${f.severity}`;
                break;
              case "CuratorSet":
                what = `curator ${short(f.curator)} ${f.enabled ? "added" : "removed"} on ${chainShort(f.cid)}`;
                break;
              default:
                what = esc(f.type);
            }
            return `<div class="ev"><span class="t">${ago(tsOf(f.cid, f.block))}</span><span class="what">${what}</span> · ${link(f.cid, "tx", f.tx, "tx")}</div>`;
          })
          .join("")
      : '<div class="dim">No Sentinel events in the window.</div>'
  }`;
}

function alertLevel(al) {
  if (al.kind == null || al.level == null) return '<span class="dim">created before window</span>';
  if (al.kind === 0) return `tick ≥ ${al.level} <span class="dim">(${fmtPrice(priceAt(al.level))})</span>`;
  if (al.kind === 1) return `tick ≤ ${al.level} <span class="dim">(${fmtPrice(priceAt(al.level))})</span>`;
  if (al.kind === 2) return `regime ${REGIME[al.level] ?? al.level}`;
  if (al.kind === 3) return `move ${al.level} bps${al.anchor != null ? ` <span class="dim">from tick ${al.anchor}</span>` : ""}`;
  return String(al.level);
}

function renderAlerts() {
  const tab = document.getElementById("alerts-table");
  const feed = document.getElementById("alerts-feed");
  if (!hasAlerts()) {
    tab.innerHTML = notDeployed();
    feed.innerHTML = "";
    return;
  }
  const rc = S.alertRc;
  const note = `AlertsReactive in window: ${rc.mirrored} mirrored, ${rc.proposed} proposed, ${rc.retired} retired.`;
  const rows = [...S.alerts.values()].sort((a, b) => b.block - a.block).slice(0, N_ROWS);
  tab.innerHTML = rows.length
    ? `<table><thead><tr><th>when</th><th>chain</th><th class="num">id</th><th>kind</th><th>level</th><th>owner</th><th>label</th><th>repeat</th><th>status</th><th class="num">fires</th><th>last</th></tr></thead><tbody>${rows
        .map((al) => {
          const l = al.last;
          let last = '<span class="dim">–</span>';
          if (l?.type === "AlertTriggered") last = `<span class="pos">fired</span> at tick ${l.tick} · ${regimeTag(l.regime, true)} · ${link(al.cid, "tx", l.tx, "tx")}`;
          else if (l?.type === "AlertSkipped")
            last = `<span class="${l.reason === 3 || l.reason === 4 ? "warn-t" : "neg"}">skip ${ALERT_SKIP[l.reason] ?? l.reason}</span> · ${link(al.cid, "tx", l.tx, "tx")}`;
          if (al.hookFails) last += ` · <span class="neg">hook failed ${al.hookFails}x</span>`;
          const fires = al.fireCount ?? al.fires;
          return `<tr>
          <td>${ago(tsOf(al.cid, al.block))}</td>
          <td>${chainShort(al.cid)}</td>
          <td class="num">${al.setTx ? link(al.cid, "tx", al.setTx, String(al.id)) : esc(String(al.id))}</td>
          <td>${al.kind == null ? '<span class="dim">?</span>' : ALERT_KIND[al.kind] ?? al.kind}</td>
          <td>${alertLevel(al)}</td>
          <td>${al.owner ? link(al.cid, "address", al.owner) : '<span class="dim">–</span>'}</td>
          <td>${al.label ? esc(al.label) : '<span class="dim">–</span>'}</td>
          <td>${al.repeat == null ? '<span class="dim">?</span>' : al.repeat ? `repeats${al.cooldown ? `, cooldown ${dur(al.cooldown)}` : ""}` : "once"}</td>
          <td><span class="st st-${esc(al.status)}">${esc(al.status)}</span></td>
          <td class="num" title="${al.fireCount != null ? "fireCount from getAlert()" : "Triggered events in window"}">${fires}${al.skips ? ` <span class="dim">/ ${al.skips} skips</span>` : ""}</td>
          <td>${last}</td>
        </tr>`;
        })
        .join("")}</tbody></table><p class="note">${esc(note)}</p>`
    : emptyBox(`No alerts in the last ${LOOKBACK_HOURS}h. ${esc(note)}`);

  const evs = S.alertFeed.slice(-N_ROWS).reverse();
  const bookName = (i) => {
    const b = S.alertBooks[i];
    return b ? `${CHAINS[b.chainId]?.short ?? b.chainId} book` : `book #${i}`;
  };
  feed.innerHTML = `<h3>alert events</h3>${
    evs.length
      ? evs
          .map((f) => {
            let what;
            switch (f.type) {
              case "AlertProposed":
                what = `<span class="warn-t">proposed</span> alert #${f.id} on ${chainShort(f.chainId)} · tick ${f.tick} · ${regimeTag(f.regime, true)}`;
                break;
              case "AlertRejected":
                what = `<span class="neg">rejected</span> alert #${f.id} · ${esc(bookName(f.book))} · ${esc(f.why ?? "")}`;
                break;
              case "AlertRearmed":
                what = `<span class="pos">re-armed</span> alert #${f.id} · ${esc(bookName(f.book))} after ${ALERT_SKIP[f.reason] ?? f.reason}`;
                break;
              case "AlertsDeferred":
                what = `<span class="warn-t">MAX_FIRES hit</span> · ${esc(bookName(f.book))} · ${f.waiting} waiting for the next log`;
                break;
              case "AlertBookAdded":
                what = `book #${f.index} added · ${chainShort(f.chainId)} ${short(f.book)}`;
                break;
              case "AlertHookFailed":
                what = `<span class="neg">hook failed</span> alert #${f.id} on ${chainShort(f.cid)} · ${short(f.hook)} (the alert still fired)`;
                break;
              default:
                what = esc(f.type);
            }
            return `<div class="ev"><span class="t">${ago(tsOf(f.cid, f.block))}</span><span class="what">${what}</span> · ${link(f.cid, "tx", f.tx, "tx")}</div>`;
          })
          .join("")
      : '<div class="dim">No proposals, rejections, re-arms or hook failures in the window.</div>'
  }`;
}

// ---------------------------------------------------------------- pages

const PAGES = ["overview", "nous", "reflex", "orders", "sentinel", "alerts", "network", "contracts", "events", "config", "tests"];
function route() {
  const name = location.hash.replace(/^#\/?/, "") || "overview";
  const page = PAGES.includes(name) ? name : "overview";
  document.querySelectorAll("main[data-page]").forEach((m) => (m.hidden = m.dataset.page !== page));
  document.querySelectorAll("#nav a").forEach((a) => a.classList.toggle("on", a.dataset.page === page));
  window.scrollTo(0, 0);
  if (["contracts", "events"].includes(page)) loadCatalog();
  if (page === "config") renderConfig();
  if (page === "tests") renderTests();
}

// ---------------------------------------------------------------- source catalog

const CAT = { data: null, loading: null, sel: null, live: new Map() };
async function loadCatalog() {
  if (!CAT.loading) {
    CAT.loading = fetch("catalog.json", { cache: "no-store" })
      .then((r) => (r.ok ? r.json() : null))
      .catch(() => null)
      .then((d) => {
        CAT.data = d;
        const first = d?.contracts.find((c) => c.kind === "contract");
        CAT.sel = decodeURIComponent(location.search.match(/[?&]c=([^&]+)/)?.[1] ?? "") || first?.name;
        renderCatalog();
        renderEventIndex();
        renderErrorIndex();
      });
  }
  return CAT.loading;
}

const KIND_ORDER = { contract: 0, "abstract contract": 1, library: 2, interface: 3 };
function renderCatalog() {
  const list = document.getElementById("cat-list");
  const det = document.getElementById("cat-detail");
  if (!CAT.data) {
    list.innerHTML = "";
    det.innerHTML = emptyBox("<code>web/catalog.json</code> not found. Run <code>forge build && python3 tools/web/catalog.py</code>.");
    return;
  }
  const q = (document.getElementById("cat-search").value || "").toLowerCase();
  const match = (c) =>
    !q || c.name.toLowerCase().includes(q) || c.functions.some((f) => f.name.toLowerCase().includes(q)) || c.events.some((e) => e.name.toLowerCase().includes(q));
  const groups = {};
  for (const c of CAT.data.contracts.filter(match)) (groups[c.module] ??= []).push(c);
  list.innerHTML = Object.entries(groups)
    .map(
      ([m, cs]) =>
        `<div class="cat-group"><h4>${esc(m)}</h4>${cs
          .sort((a, b) => KIND_ORDER[a.kind] - KIND_ORDER[b.kind] || a.name.localeCompare(b.name))
          .map(
            (c) =>
              `<button type="button" data-c="${esc(c.name)}" class="${c.name === CAT.sel ? "on" : ""}"><span>${esc(c.name)}</span><small>${esc(
                c.kind.replace("abstract contract", "abstract")
              )}</small></button>`
          )
          .join("")}</div>`
    )
    .join("");
  const c = CAT.data.contracts.find((x) => x.name === CAT.sel);
  det.innerHTML = c ? contractDetail(c) : emptyBox("Pick a contract.");
  if (c) readLive(c);
}

function deployedOf(name) {
  return deployedContracts().filter((r) => r.name === name || (name === "MockToken" && /^Mock(ETH|USD)$/.test(r.name)));
}

function natspec(fn) {
  const p = Object.entries(fn.params ?? {}).map(([k, v]) => `<li><code>${esc(k)}</code> ${esc(v)}</li>`);
  const r = Object.entries(fn.returns ?? {}).map(([k, v]) => `<li>returns <code>${esc(k)}</code> ${esc(v)}</li>`);
  return p.length || r.length ? `<ul class="params">${p.join("")}${r.join("")}</ul>` : "";
}

function contractDetail(c) {
  const writes = c.functions.filter((f) => !["view", "pure"].includes(f.mutability));
  const reads = c.functions.filter((f) => ["view", "pure"].includes(f.mutability));
  const dep = deployedOf(c.name);
  const fnRow = (f) => `<tr id="fn-${esc(c.name)}-${esc(f.name)}">
      <td><code>${esc(f.name)}</code>${f.mutability === "payable" ? ' <span class="warn-t">payable</span>' : ""}</td>
      <td class="sig">(${f.inputs.map(esc).join(", ")})${f.outputs.length ? ` → (${f.outputs.map(esc).join(", ")})` : ""}${
        f.notice ? `<div class="doc">${esc(f.notice)}</div>` : ""
      }${natspec(f)}</td>
      <td class="dim">${f.selector}</td>
      ${f.abi ? `<td class="live" data-fn="${esc(f.name)}">${dep.length ? "…" : ""}</td>` : "<td></td>"}
    </tr>`;
  const fnTable = (fs) =>
    fs.length
      ? `<div class="table-wrap"><table class="ref fns"><thead><tr><th>name</th><th>signature and NatSpec</th><th>selector</th><th>live value</th></tr></thead><tbody>${fs
          .map(fnRow)
          .join("")}</tbody></table></div>`
      : '<p class="dim">none</p>';
  return `<div class="cat-head">
      <h3>${esc(c.name)} <small>${esc(c.kind)}</small></h3>
      <div class="dim"><code>${esc(c.file)}:${c.line}</code>${c.parents.length ? ` · is ${c.parents.map((p) => `<a href="#" data-c="${esc(p)}">${esc(p)}</a>`).join(", ")}` : ""}${
        c.runsOn ? ` · runs on ${esc(c.runsOn)}` : ""
      }${c.size ? ` · ${c.size.toLocaleString()} bytes of runtime code (limit 24,576)` : ""}</div>
      ${c.title && c.title !== c.name ? `<p><b>${esc(c.title)}</b></p>` : ""}${c.notice ? `<p>${esc(c.notice)}</p>` : ""}${c.dev ? `<p class="dim">${esc(c.dev)}</p>` : ""}
      ${
        dep.length
          ? `<p>Deployed: ${dep.map((r) => `${chainShort(r.cid)} ${link(r.cid, "address", r.addr, short(r.addr))}`).join(" · ")}</p>`
          : c.kind === "contract" && c.size
          ? '<p class="dim">Not deployed in <code>config/deployments/</code>.</p>'
          : ""
      }
    </div>
    <div class="counts">${writes.length} write functions · ${reads.length} views · ${c.events.length} events · ${c.errors.length} errors · ${c.constants.length} constants</div>
    ${c.constants.length ? `<h3 class="subhead">Constants and immutables</h3><div class="table-wrap"><table class="ref"><tbody>${c.constants
      .map((k) => `<tr><td><code>${esc(k.name)}</code></td><td class="dim">${esc(k.type)}</td><td><code>${esc(k.value)}</code></td><td class="dim">${esc(k.comment)}</td></tr>`)
      .join("")}</tbody></table></div>` : ""}
    ${writes.length ? `<h3 class="subhead">Write functions</h3>${fnTable(writes)}` : ""}
    ${reads.length ? `<h3 class="subhead">Views</h3>${fnTable(reads)}` : ""}
    ${c.events.length ? `<h3 class="subhead">Events</h3><div class="table-wrap"><table class="ref"><tbody>${c.events
      .map((e) => `<tr><td><code>${esc(e.name)}</code></td><td class="sig">(${e.inputs.map(esc).join(", ")})${e.notice ? `<div class="doc">${esc(e.notice)}</div>` : ""}${natspec(e)}</td><td class="dim">${e.topic0.slice(0, 10)}…</td></tr>`)
      .join("")}</tbody></table></div>` : ""}
    ${c.errors.length ? `<h3 class="subhead">Errors</h3><div class="table-wrap"><table class="ref"><tbody>${c.errors
      .map((e) => `<tr><td><code>${esc(e.name)}</code></td><td class="sig">(${e.inputs.map(esc).join(", ")})${e.notice ? `<div class="doc">${esc(e.notice)}</div>` : ""}</td><td class="dim">${e.selector}</td></tr>`)
      .join("")}</tbody></table></div>` : ""}`;
}

function fmtLive(v) {
  if (typeof v === "bigint") return v.toLocaleString();
  if (typeof v === "string") return v.length > 42 ? `${v.slice(0, 18)}…` : v;
  if (Array.isArray(v)) return `[${v.map(fmtLive).join(", ")}]`;
  if (v && typeof v === "object") return Object.entries(v).map(([k, x]) => `${k}: ${fmtLive(x)}`).join(", ");
  return String(v);
}

async function readLive(c) {
  const dep = deployedOf(c.name)[0];
  if (!dep) return;
  const views = c.functions.filter((f) => f.abi);
  await Promise.all(
    views.map(async (f) => {
      const key = `${dep.cid}:${dep.addr}:${f.name}`;
      if (!CAT.live.has(key)) {
        CAT.live.set(
          key,
          client(dep.cid)
            .readContract({ address: dep.addr, abi: [f.abi], functionName: f.name })
            .then((v) => esc(fmtLive(v)))
            .catch(() => '<span class="dim">n/a</span>')
        );
      }
      const html = await CAT.live.get(key);
      const cell = document.querySelector(`#cat-detail td.live[data-fn="${CSS.escape(f.name)}"]`);
      if (cell && CAT.sel === c.name) cell.innerHTML = `${html} <small class="dim">${chainShort(dep.cid)}</small>`;
    })
  );
}

function renderEventIndex() {
  const el = document.getElementById("ev-table");
  if (!CAT.data) {
    el.innerHTML = emptyBox("<code>web/catalog.json</code> not found.");
    return;
  }
  const q = (document.getElementById("ev-search").value || "").toLowerCase();
  const seen = new Map();
  for (const c of CAT.data.contracts) for (const e of c.events) if (!seen.has(e.topic0)) seen.set(e.topic0, e);
  const rows = [...seen.values()]
    .map((e) => ({ ...e, by: CAT.data.emitters[e.topic0] ?? [] }))
    .filter((e) => !q || e.name.toLowerCase().includes(q) || e.topic0.includes(q) || e.by.some((b) => b.toLowerCase().includes(q)))
    .sort((a, b) => a.name.localeCompare(b.name));
  el.innerHTML = `<p class="dim">${rows.length} of ${seen.size} distinct events</p><table class="ref"><thead><tr><th>event</th><th>fields</th><th>declared in</th><th>topic0</th></tr></thead><tbody>${rows
    .map(
      (e) =>
        `<tr><td><code>${esc(e.name)}</code></td><td class="sig">${e.inputs.map(esc).join(", ")}${e.notice ? `<div class="doc">${esc(e.notice)}</div>` : ""}</td><td>${e.by
          .map((b) => `<a href="#/contracts" data-c="${esc(b)}">${esc(b)}</a>`)
          .join(", ")}</td><td class="dim mono-s">${e.topic0}</td></tr>`
    )
    .join("")}</tbody></table>`;
}

function renderErrorIndex() {
  const el = document.getElementById("err-table");
  if (!CAT.data) return;
  const seen = new Map();
  for (const c of CAT.data.contracts)
    for (const e of c.errors) {
      const k = e.selector;
      if (!seen.has(k)) seen.set(k, { ...e, by: [] });
      seen.get(k).by.push(c.name);
    }
  const rows = [...seen.values()].sort((a, b) => a.name.localeCompare(b.name));
  el.innerHTML = `<table class="ref"><thead><tr><th>error</th><th>arguments</th><th>declared in</th><th>selector</th></tr></thead><tbody>${rows
    .map(
      (e) =>
        `<tr><td><code>${esc(e.name)}</code></td><td class="sig">${e.inputs.map(esc).join(", ")}${e.notice ? `<div class="doc">${esc(e.notice)}</div>` : ""}</td><td>${e.by
          .map((b) => `<a href="#/contracts" data-c="${esc(b)}">${esc(b)}</a>`)
          .join(", ")}</td><td class="dim">${e.selector}</td></tr>`
    )
    .join("")}</tbody></table>`;
}

// ---------------------------------------------------------------- config page

let configDone = false;
async function renderConfig() {
  if (configDone || !S.loaded) return;
  configDone = true;
  const get = (f) =>
    fetch(`../config/${f}`, { cache: "no-store" })
      .then((r) => (r.ok ? r.json() : null))
      .catch(() => null);
  const [chains, proxies, cron, replay] = await Promise.all(["chains.json", "proxies.json", "cron.json", "replay.json"].map(get));
  const missing = (f) => emptyBox(`<code>config/${f}</code> not reachable. Serve the page from the repo root.`);
  document.getElementById("cfg-chains").innerHTML = chains
    ? `<table class="ref"><thead><tr><th>key</th><th>chain id</th><th>name</th><th>RPCs</th><th>explorer</th><th class="num">block time</th></tr></thead><tbody>${Object.entries(chains)
        .map(
          ([k, c]) =>
            `<tr><td><code>${esc(k)}</code></td><td>${c.id}</td><td>${esc(c.name)}</td><td>${(c.rpc ?? []).map((u) => `<div>${esc(u)}</div>`).join("")}</td><td>${
              c.explorer ? `<a href="${esc(c.explorer)}" target="_blank" rel="noopener">${esc(c.explorer.replace(/^https:\/\//, ""))}</a>` : ""
            }</td><td class="num">${c.blockTimeMs ?? ""} ms</td></tr>`
        )
        .join("")}</tbody></table>`
    : missing("chains.json");
  document.getElementById("cfg-proxies").innerHTML = proxies
    ? `<table class="ref"><tbody>${Object.entries(proxies)
        .map(([cid, a]) => `<tr><td>${esc(CHAINS[cid]?.name ?? (cid === "11155111" ? "Ethereum Sepolia" : cid))}</td><td class="mono-s">${esc(a)}</td></tr>`)
        .join("")}</tbody></table><p class="note">Lasna's entry is the system contract that also receives payments for reactive transactions.</p>`
    : missing("proxies.json");
  document.getElementById("cfg-cron").innerHTML = cron
    ? `<table class="ref"><thead><tr><th>topic</th><th>fires every</th><th>topic0</th></tr></thead><tbody>${Object.entries(cron)
        .map(([k, v]) => {
          const n = k.match(/^Cron(\d+)$/)?.[1];
          return `<tr><td><code>${esc(k)}</code></td><td>${n ? `${Number(n).toLocaleString()} Lasna blocks (~${Number(n).toLocaleString()} s)` : "emitter address"}</td><td class="dim mono-s">${esc(v)}</td></tr>`;
        })
        .join("")}</tbody></table>`
    : missing("cron.json");
  const dep = [];
  for (const cid of [LASNA, ...DESTS])
    for (const [f, j] of Object.entries(S.files[cid] ?? {}))
      if (j) dep.push(`<details><summary><code>${f === "core" ? cid : `${f}-${cid}`}.json</code> · ${esc(CHAINS[cid]?.name ?? cid)}</summary><pre>${esc(JSON.stringify(j, null, 2))}</pre></details>`);
  document.getElementById("cfg-deploy").innerHTML = dep.length ? dep.join("") : emptyBox("No deployment files yet.");
  if (!replay) {
    document.getElementById("cfg-replay").innerHTML = missing("replay.json");
    return;
  }
  const exp = replay.expected ?? "";
  const counts = [0, 1, 2].map((r) => [...exp].filter((ch) => ch === String(r)).length);
  document.getElementById("cfg-replay").innerHTML = `<p>${esc(replay.source?.pool ?? "")}, rows ${esc((replay.source?.rows ?? []).join("–"))}, mainnet blocks ${
    replay.source?.first_block
  }–${replay.source?.last_block}. ${replay.steps?.length ?? 0} swaps.</p>
    <div class="strip">${[...exp]
      .map((ch, i) => `<i class="${ch === "-" ? "" : `r-${ch}`}" title="step ${i}: ${ch === "-" ? "warm-up" : REGIME[Number(ch)]}"></i>`)
      .join("")}</div>
    <p class="note">Expected regime after each replayed swap (${counts.map((n, i) => `${REGIME[i]} ${n}`).join(", ")}; <code>-</code> is warm-up). The replay script checks the on-chain result against this string.</p>`;
}

// ---------------------------------------------------------------- tests page

let testsDone = false;
async function renderTests() {
  const el = document.getElementById("feat-table");
  if (!testsDone) {
    testsDone = true;
    const d = await fetch("features.json", { cache: "no-store" })
      .then((r) => (r.ok ? r.json() : null))
      .catch(() => null);
    S.features = d;
  }
  const d = S.features;
  if (!d) {
    el.innerHTML = emptyBox("<code>web/features.json</code> not found. Run <code>python3 tools/features/check.py</code>.");
    return;
  }
  const q = (document.getElementById("feat-search").value || "").toLowerCase();
  const pass = d.features.filter((f) => f.pass).length;
  const suites = Object.entries(d.suites);
  const tests = suites.reduce((a, [, s]) => a + s.tests, 0);
  const passed = suites.reduce((a, [, s]) => a + s.passed, 0);
  const areas = [...new Set(d.features.map((f) => f.area))];
  document.getElementById("tests-kpis").innerHTML = [
    kpi("Features backed", `${pass}/${d.features.length}`, "by a passing test", "#/tests"),
    kpi("Tests passing", `${passed}/${tests}`, `${suites.length} suites`, "#/tests"),
    kpi("Areas", `${areas.length}`, areas.join(" · "), "#/tests"),
  ].join("");
  const rows = d.features.filter((f) => !q || `${f.area} ${f.feature} ${f.test}`.toLowerCase().includes(q));
  el.innerHTML = `<table class="ref"><thead><tr><th>area</th><th>feature</th><th>test</th><th></th></tr></thead><tbody>${rows
    .map(
      (f) =>
        `<tr><td>${esc(f.area)}</td><td>${esc(f.feature)}</td><td class="dim mono-s">${esc(f.test)}</td><td>${f.pass ? '<span class="pos">pass</span>' : '<span class="neg">missing</span>'}</td></tr>`
    )
    .join("")}</tbody></table>`;
  document.getElementById("suite-table").innerHTML = `<table class="ref"><thead><tr><th>suite</th><th>file</th><th class="num">passed</th></tr></thead><tbody>${suites
    .map(([n, s]) => `<tr><td>${esc(n)}</td><td class="dim">${esc(s.file)}</td><td class="num">${s.passed}/${s.tests}</td></tr>`)
    .join("")}</tbody></table>`;
}

function renderBanner() {
  const el = document.getElementById("deploy-banner");
  const files = [];
  for (const cid of [LASNA, ...DESTS]) {
    const f = S.files[cid] ?? {};
    if (!f.core) files.push(`${cid}.json`);
    for (const x of EXTRA_FILES) if (!f[x]) files.push(`${x}-${cid}.json`);
  }
  if (!files.length) {
    el.hidden = true;
    return;
  }
  const core = [LASNA, ...DESTS].filter((cid) => !S.files[cid]?.core);
  el.hidden = false;
  el.innerHTML = core.length
    ? `<b>Live tables are empty until the contracts are deployed</b> (<code>script/deploy.sh all</code>, then <code>extras</code> and <code>platform</code>). Explanations, model metrics, the source catalog, config and test results below are read from the repo and work now.`
    : `Optional modules not deployed yet: ${files.map((f) => `<code>${f}</code>`).join(" ")}.`;
}

function kpi(label, value, sub, href) {
  return `<a class="kpi" href="${href}"><span class="k">${label}</span><span class="v">${value}</span><span class="s">${sub ?? ""}</span></a>`;
}

function renderTape() {
  const el = document.getElementById("tape");
  if (!el) return;
  const last = S.cls.slice(-96);
  if (!last.length) {
    el.innerHTML = '<span class="tape-k">Regime tape</span><span class="tape-empty">no swaps yet</span>';
    return;
  }
  const n = [0, 0, 0];
  for (const c of last) n[c.regime] = (n[c.regime] ?? 0) + 1;
  el.innerHTML = `<span class="tape-k">Regime tape · last ${last.length} swaps</span><div class="tape-row">${last
    .map((c) => `<i class="r-${c.regime}"></i>`)
    .join("")}</div><span class="tape-legend">${REGIME.map((r, i) => `<b class="r-${i}">${r.toLowerCase()} ${n[i]}</b>`).join("")}</span>`;
}

function renderOverview() {
  renderTape();
  const el = document.getElementById("ov-kpis");
  if (!el) return;
  const live = (cid) => S.status[cid]?.state === "ok";
  const regimes = DESTS.map((cid) => {
    const r = S.regimeNow[cid];
    return r == null ? "–" : `<span class="tag-r r-${r}">${REGIME[r]}</span>`;
  }).join(" ");
  const trig = [...S.trig.values()];
  const armed = trig.filter((t) => t.status === "armed").length;
  const fired = trig.filter((t) => t.status === "fired").length;
  const lat = stats(S.meas.map((m) => m.latency));
  const orders = [...S.orders.values()];
  const activeOrders = orders.filter((o) => ["active", "armed", "frozen"].includes(o.status)).length;
  const blocked = [...S.spenders.values()].filter((x) => Object.keys(x.blocked).length).length;
  const alerts = [...S.alerts.values()];
  const firedAlerts = alerts.reduce((a, x) => a + (x.fires ?? 0), 0);
  const deployed = [LASNA, ...DESTS].filter((c) => S.dep[c]).length;
  el.innerHTML = [
    kpi("Chains live", `${[LASNA, ...DESTS].filter(live).length}/3`, `${deployed}/3 deployed`, "#/network"),
    kpi("Regime", regimes, "Unichain · Base", "#/nous"),
    kpi("Classified swaps", S.cls.length.toLocaleString(), `last ${LOOKBACK_HOURS}h`, "#/nous"),
    kpi("Triggers", `${armed} armed`, `${fired} fired`, "#/reflex"),
    kpi("Latency p50", lat.p50 == null ? "–" : `${lat.p50} s`, lat.p95 == null ? "" : `p95 ${lat.p95} s · n ${lat.n}`, "#/reflex"),
    kpi("Standing orders", `${activeOrders}`, `${Object.keys(S.vaults).length} vaults`, "#/orders"),
    kpi("Blocked spenders", `${blocked}`, `${S.spenders.size} seen`, "#/sentinel"),
    kpi("Alerts", `${alerts.length}`, `${firedAlerts} fires`, "#/alerts"),
  ].join("");
}

function renderSkipLegend() {
  const el = document.getElementById("skip-legend");
  if (!el) return;
  el.innerHTML = `<tbody>${Object.entries(SKIP_REASON)
    .map(([k, v]) => {
      const n = Number(k);
      const kind = n === 255 ? "re-arm only" : TRANSIENT_SKIP.has(n) ? '<span class="warn-t">transient</span>' : "final";
      return `<tr><td class="num">${k}</td><td>${v}</td><td>${kind}</td></tr>`;
    })
    .join("")}</tbody>`;
}

const bp = (x) => `${(x * 100).toFixed(1)}%`;
async function renderModel() {
  const el = document.getElementById("model-metrics");
  if (!el) return;
  let m;
  try {
    const r = await fetch("../ml/metrics.json", { cache: "no-store" });
    m = r.ok ? await r.json() : null;
  } catch {
    m = null;
  }
  if (!m) {
    el.innerHTML = emptyBox("<code>ml/metrics.json</code> not found. Serve the page from the repo root.");
    return;
  }
  const cm = m.confusion_test_int ?? m.confusion_test;
  const rowSum = cm.map((r) => r.reduce((a, b) => a + b, 0));
  const colSum = [0, 1, 2].map((j) => cm.reduce((a, r) => a + r[j], 0));
  const cells = cm
    .map(
      (r, i) =>
        `<tr><th>${REGIME[i]}</th>${r
          .map((v, j) => `<td class="num${i === j ? " diag" : ""}">${v.toLocaleString()}</td>`)
          .join("")}<td class="num">${bp(r[i] / rowSum[i])}</td></tr>`
    )
    .join("");
  const prec = [0, 1, 2].map((j) => `<td class="num">${bp(cm[j][j] / colSum[j])}</td>`).join("");
  const counts = m.class_counts.map((c, i) => `${REGIME[i]} ${c.toLocaleString()}`).join(" · ");
  el.innerHTML = `<div class="model">
    <div class="kpis small">
      ${kpi("Accuracy", bp(m.int_test_accuracy ?? m.test_accuracy), `always-VOLATILE baseline ${bp(m.majority_class_baseline)}`, "#/nous")}
      ${kpi("Macro F1", bp(m.int_test_macro_f1 ?? m.test_macro_f1), "mean over the 3 classes", "#/nous")}
      ${kpi("Balanced accuracy", bp(m.int_test_balanced_accuracy ?? m.test_balanced_accuracy), "mean recall", "#/nous")}
      ${kpi("Integer = float", bp(m.int_vs_float_agreement), `gate ${bp(m.gate)}`, "#/nous")}
    </div>
    <div class="split">
      <div class="table-wrap"><table class="ref cm">
        <thead><tr><th>true \ predicted</th>${REGIME.map((r) => `<th class="num">${r}</th>`).join("")}<th class="num">recall</th></tr></thead>
        <tbody>${cells}<tr><th>precision</th>${prec}<td></td></tr></tbody>
      </table></div>
      <div>
        <p class="note"><b>Data.</b> ${m.samples.toLocaleString()} labelled swaps of the Uniswap v3 USDC/WETH 0.05% pool (${counts}). Labels look ahead at the following swaps; the model only sees the past.</p>
        <p class="note"><b>TOXIC</b>: ${esc(m.label_rules?.TOXIC ?? "")}</p>
        <p class="note"><b>VOLATILE</b>: ${esc(m.label_rules?.VOLATILE ?? "")}</p>
        <p class="note">Weights hash <code>${esc(S.weights.local ?? "?")}</code>, pinned in <code>ml/WEIGHTS_HASH</code> and checked by the tests and by <code>ModelCard.verify()</code>.</p>
      </div>
    </div>
  </div>`;
}

// ---------------------------------------------------------------- boot

async function boot() {
  initErrors();
  window.addEventListener("hashchange", route);
  document.addEventListener("click", (e) => {
    const b = e.target.closest("[data-c]");
    if (!b) return;
    e.preventDefault();
    CAT.sel = b.dataset.c;
    if (location.hash !== "#/contracts") location.hash = "#/contracts";
    loadCatalog().then(() => {
      renderCatalog();
      document.getElementById("cat-detail")?.scrollIntoView({ block: "start" });
    });
  });
  document.getElementById("cat-search").addEventListener("input", () => CAT.data && renderCatalog());
  document.getElementById("ev-search").addEventListener("input", () => CAT.data && renderEventIndex());
  document.getElementById("feat-search").addEventListener("input", () => renderTests());
  route();
  renderSkipLegend();
  document.getElementById("refresh").addEventListener("click", () => sync());
  await loadDeployments();
  S.loaded = true;
  route();
  renderModel();
  renderAll();
  await sync();
  setInterval(sync, POLL_MS);
  // keep "x ago" labels fresh between syncs
  setInterval(() => {
    if (!S.busy) renderAll();
  }, 5_000);
}

boot().catch((e) => {
  console.error(e);
  document.getElementById("status").innerHTML = `<div class="loading neg">Dashboard failed to start: ${esc(shortErr(e))}</div>`;
});
