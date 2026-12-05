# Pronoia

Stop-losses, standing orders, approval guards and alerts that run without keeper bots. A small neural network evaluated inside a Reactive Network contract decides how they behave.

Built for the Reactive Network Omni Buildathon. One repo, three tracks:

| Track | Module | In one line |
|---|---|---|
| Every Second Counts | **Reflex** | Stops and loan protection fire on the swap that crosses the level; each fill records its own loop latency on-chain. |
| Set It and Forget It | **Standing Orders**, **Sentinel**, **Alerts** | A personal vault with DCA, paycheck splits, recurring payments, a dead-man switch and a spending breaker; approvals that one flag blocks on every chain; on-chain alerts. |
| Reactive Meets AI | **Nous** | An 8→12→3 integer MLP runs inside `react()` on every swap and labels it CALM, VOLATILE or TOXIC. The label changes what Reflex and Standing Orders do in the same transaction. |

Everything runs on testnets: Reactive Lasna (5318007), Unichain Sepolia (1301) and Base Sepolia (84532). Pools and tokens are ours; prices are driven by scripts that replay recorded mainnet flow.

## How it works

```
origin log (swap, vault setting, threat flag, cron tick)
   │  Unichain Sepolia / Base Sepolia / Lasna
   ▼
react() on Lasna ── mirror of user settings, Nous MLP, decides what is due ── cannot move funds
   │  callback through the chain's callback proxy
   ▼
destination contract ── re-checks with its own time, price and balances ── fills, or logs Skipped(reason)
```

The reactive side proposes and the destination disposes. Users configure everything with ordinary transactions on the destination chain; those logs are the only input the reactive contracts have, so the reactive owner key cannot touch user funds.

## Deployed addresses

<!-- filled from config/deployments/*.json after deployment -->
_Being deployed. Addresses and explorer links are added here and in `config/deployments/`._

## Evidence: origin → reactive → callback

<!-- one trio per module, from tools/evidence/collect.ts -->
_Added after the demo run._

## Full-loop latency (Reflex)

Latency is the callback block's timestamp minus the origin swap block's timestamp, both on the destination chain, recorded by `LatencyLedger` (timestamps only, as the Base Sepolia rule requires). `LatencyLedger.summary()` returns count, min, max, mean, p50 and p95 on-chain.

<!-- from tools/latency/report.ts -->
_Added after the demo run._

## Nous: the model

- **Inputs** (Q12 fixed point, from the swap log): return, shock (|r| over its EMA), size over its EMA, time since last swap, direction streak, acceleration, liquidity change, volatility level.
- **Network:** 8 → 12 ReLU → 3, int16 weights, evaluated in assembly, about 33k gas per swap.
- **Regime:** argmax with hysteresis (2 votes to leave CALM, 3 to return). Regime changes are pushed to a `RegimeOracle` on each destination chain.
- **Training data:** 96,071 swaps of the Uniswap v3 USDC/WETH 0.05% pool on Ethereum mainnet. Labels look ahead at the following swaps; the model sees only the past.
- **Weights hash:** `0xa7c474f0a390bd24d889e3d637ba977d7bddca2633722041a998ff376709a67d`, pinned in `ml/WEIGHTS_HASH`, `Weights.HASH` and `ModelCard.verify()`, and checked by the tests.

Test split, integer model (`ml/metrics.json`):

| | predicted CALM | predicted VOLATILE | predicted TOXIC | recall |
|---|---:|---:|---:|---:|
| CALM | 1,124 | 1,890 | 256 | 34.4% |
| VOLATILE | 638 | 9,956 | 182 | 92.4% |
| TOXIC | 59 | 271 | 32 | 8.8% |

Accuracy 77.1% (always-VOLATILE baseline 74.8%), macro F1 46.3%, integer/float agreement 100%. TOXIC recall is weak; we report it as measured. In TOXIC the trailing stop tightens, loan protection fires at a softer health line, DCA waits and the pool fee rises to 1%.

## Modules

**Reflex.** STOP, TAKE, TRAIL, RANGE, BUY_DIP and HF_GUARD triggers, with brackets, take-profit ladders, K-swap confirmation, expiry, cross-chain watching, a TWAP guard against one-block spikes, and operators. Up to 32 armed triggers per market, at most 4 callbacks per `react()`.

**Standing Orders.** `VaultHub` deploys a `PronoiaVault` clone per user. Orders: DCA, price-capped DCA, SPLIT, RECURRING, REBALANCE, PRICE_EXIT, ALLOWANCE, DEADMAN, DEADMAN_LINK and BREAKER. A withdrawal allowlist, a recovery address and a delay on loosening settings while a breaker is active protect against a stolen key.

**Sentinel.** `GuardedAllowance` gives each spender a cap per period and an expiry. A curator flag on any `ThreatFeed` makes `SentinelReactive` block that spender in every guard on every chain in one reactive transaction.

**Alerts.** PRICE_ABOVE, PRICE_BELOW, REGIME_IS and MOVE_BPS alerts in an `AlertBook`, one-shot or repeating, with an optional hook contract.

**Platform.** `PronoiaRegistry` (address book with versions), `PronoiaLens` (batch reads), TWAP observations in `PronoiaPool`, and `ModelCard` (metrics and an on-chain `classify` view).

## Run it

Requirements: Foundry, Python 3 with numpy (only to retrain), Node 20 (only for the latency and evidence tools).

```bash
git clone --recursive https://github.com/pextacy/pronoia && cd pronoia
forge build
forge test                          # 186 tests
python3 tools/features/check.py     # 140 features, each backed by a named passing test
```

Deploy with a Foundry keystore (no .env files):

```bash
cast wallet import pronoia --interactive
script/deploy.sh all        # reactive contracts on Lasna, callback contracts on 1301 and 84532, wiring
script/deploy.sh extras     # Sentinel and Alerts
script/deploy.sh platform   # registry, lens, model card
script/demo.sh reflex-batch unichain 5
```

Dashboard: `python3 -m http.server` in the repo root, then open `http://localhost:8000/web/`. It reads public RPCs directly and has pages for each module, every contract's functions and events, the config and the test results.

Retrain the model: `cd ml && python3 fetch_swaps.py && python3 train.py && python3 quantize.py && python3 export_weights.py` (the weights hash changes, and the tests check it).

## Repo

```
src/       core, reflex, orders, nous, sentinel, alerts, registry, mocks
script/    deploy.sh, demo.sh, Deploy*.s.sol, Wire, Fund, Replay
test/      forge tests (12 suites)
ml/        data fetch, training, quantization, integer reference model
tools/     latency report, evidence collector, feature check, dashboard catalog
web/       dashboard
config/    chains, proxies, cron topics, replay segment, deployments
docs/      PRD, PLAN, DOCS, PHASES
```

## License

MIT
