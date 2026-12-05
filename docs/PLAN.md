# PLAN: Pronoia architecture

## 1. Big picture

```
            ORIGIN CHAINS (events)                     REACTIVE NETWORK (Lasna 5318007)                 DESTINATION CHAINS (callbacks)
 ┌──────────────────────────────────────┐        ┌────────────────────────────────────────┐        ┌──────────────────────────────────────┐
 │ Unichain Sepolia (1301)               │  logs  │ ReflexReactive  (RVM state)             │  cb    │ Unichain Sepolia                      │
 │  PoolManager.Swap(poolId=P_U)        ├───────►│  • decode tick/sqrtP/amounts            ├───────►│  ReflexExecutor   (positions, swaps)  │
 │  ReflexExecutor.TriggerSet/Cancelled │        │  • Features → Nous MLP → regime         │        │  LatencyLedger                         │
 │  VaultHub.OrderSet/Ping/Outflow      │        │  • match armed triggers (≤ 32/market)  │        │  VaultHub / PronoiaVault               │
 │  MockUSD.Transfer                    │        │  • emit callbacks (≤ 4 per react)       │        └──────────────────────────────────────┘
 ├──────────────────────────────────────┤        ├────────────────────────────────────────┤        ┌──────────────────────────────────────┐
 │ Base Sepolia (84532)                  │        │ OrdersReactive  (RVM state)             │        │ Base Sepolia                          │
 │  PoolManager.Swap(poolId=P_B)        ├───────►│  • event-sourced order book per vault   ├───────►│  ReflexExecutor / LatencyLedger        │
 │  ReflexExecutor / VaultHub events    │        │  • cron cursor → due orders             │        │  VaultHub / PronoiaVault               │
 ├──────────────────────────────────────┤        │  • reads regime from Nous (same RC)     │        └──────────────────────────────────────┘
 │ Reactive system (Cron10 / Cron100)   ├───────►│                                         │
 └──────────────────────────────────────┘        └────────────────────────────────────────┘
```

Principle: **"RVM proposes, destination disposes."** The reactive side holds a mirror of state and decides when to call. Each destination contract checks every precondition again with its own `block.timestamp` and balances before it moves funds. If a callback is stale, duplicated or replayed, it is a no-op that emits `Skipped(reason)`.

## 2. Contracts

### 2.1 Shared core (`src/core`)
- `PronoiaReactive` (abstract, extends reactive-lib-omni `AbstractReactive`). One state copy: there is no separate ReactVM, so `react()` can subscribe at runtime and call views on other contracts.
  - Keeps its own subscription registry so `pause()` unsubscribes everything and `resume()` settles debt and resubscribes (I6).
  - `_callback(chainId, recipient, gasLimit, payload)` wraps `requestCallbackV_1_0` and raises any limit below 100k to 100k.
  - `coverDebt()` (public wrapper), `withdraw(amount)`, `setFundingFloor(floor)`: below the floor `react()` emits `FundingLow` once per dip.
- `Events.sol`: every event both sides share, plus `ReflexCodes` and `OrderCodes` (kinds, actions, skip reasons). `EventConfig.sol`: `topic0` constants as `keccak256` of the signature; a test checks each equals `Event.selector` and that all 50 are distinct.
- `TickLib`: tick ↔ price ↔ sqrtPriceX96 (log2 in Q64, exponentiation by squaring).
- `PronoiaPool` (mock): Uniswap v3 single-range math with owner-set virtual liquidity, emits the v4 `Swap` layout. Same L and trade sizes reproduce a real pool's tick path, which is how the demo replays mainnet flow. Optional `feePolicy` (dynamic fee); without one it charges its static 0.30%.

### 2.2 Nous (`src/nous`), on-chain MLP
- **Inputs** (Q12 = ×4096), computed in `Features.step` from the pool `Swap` log. Ticks are log-prices, so tick deltas are scaled log-returns:
  1. `r/100` with `r = tick − lastTick`
  2. shock `|r| / emaAbsR`, clamped 16
  3. size `|amount0| / emaSize`, clamped 16
  4. `dt/60` from the origin block delta × the chain's block time
  5. signed same-direction streak / 4
  6. acceleration `(r − lastR)/100`
  7. relative liquidity change, clamped ±1
  8. volatility level `emaAbsR/10`, clamped 16 (replaced the fee feature, which carried no signal)
  EMAs use α = 1/16 via `>> 4`.
- **Network:** `8 → 12 (ReLU) → 3`, int16 Q12 weights packed big-endian in the generated `Weights.sol` (W1, b1, W2, b2), evaluated in assembly. `>>` floors, matching the Python integer sim. Hidden unit 3 is dead: it never activates on the data and its weights are ~0, so the shipped model effectively uses 11 hidden units. Measured cause: retraining with the same seed reproduces the shipped weights exactly with `l2=1e-4`, and with `l2=0` no unit dies. Retraining would change the pinned hash, so the model is kept as trained.
- **Output:** argmax → `CALM | VOLATILE | TOXIC`. Hysteresis: 2 votes to leave CALM, 3 to return. Optional `minToxicMargin`: a raw TOXIC vote needs logitToxic ahead of the next logit by that margin.
- **Measured gas:** one Nous step is ~33k gas warm.
- **On the destination:** `ReflexReactive` pushes every regime *change* to a `RegimeOracle` on that chain (callback, 600k limit). The oracle stores the regime, a sequence number (older pushes are ignored), the logits, a 32-entry change history and time spent per regime. Up to 3 listener contracts are called on each change with 60k gas each; a failing listener cannot block the update. `NousFeePolicy` reads the oracle and returns a swap fee per regime (default 0.05% / 0.30% / 1.00%; 0.30% when unknown or older than `maxStale`). The pool uses it once `setFeePolicy` is called.
- **Offline (`ml/`):** `fetch_swaps.py` pulls 96,071 real swaps of the Uniswap v3 USDC/WETH 0.05% pool; `train.py` (numpy, class-weighted, macro-F1 selection); `quantize.py` (integer sim, agreement gate 0.98); `export_weights.py` writes `Weights.sol`, `golden.json` and `WEIGHTS_HASH`. `test/NousParity.t.sol` checks the Solidity logits equal the integer sim on every golden vector (I5).

### 2.3 Reflex (`src/reflex`), Every Second Counts
- `ReflexReactive` (Lasna). `addMarket(chainId, pool, executor, blockTimeMs)` subscribes to the pool's `Swap` and to every log of the executor (event-sourced trigger config).
  - Mirror per trigger in one slot: kind, state, level, soft, TRAIL peak, distance, toxicTighten, confirm count, streak, executor market, watched market.
  - On each swap: Nous step, then scan the armed triggers that watch this market (at most `MAX_ACTIVE = 32` per market), propose at most `MAX_FIRES = 4` callbacks; the rest stay armed and are re-checked on the next swap (no overflow queue). Measured worst case (32 armed + MLP + 4 callbacks): ~104k gas.
  - A trigger may watch one chain's pool and execute on another chain's executor (cross-chain protection).
  - `Skipped` with a transient reason (NOT_CROSSED, SLIPPAGE, TOO_OLD, TOXIC_WAIT) re-arms the mirror; any other reason, `Fired` or `TriggerCancelled` retires it.
- `ReflexExecutor` (1301 and 84532). Users escrow and arm; the executor's logs are the only configuration the RC sees.
  - Kinds: `STOP`, `TAKE`, `TRAIL`, `RANGE` (sell when the tick leaves [low, high]) sell escrowed mETH; `BUY_DIP` spends escrowed mUSD; `HF_GUARD` deleverages a `MockLender` loan.
  - Options (`openTriggerEx`): K-swap confirmation against wicks, expiry (`validUntil`, anyone may `expire()` and the owner is refunded), watching another chain (`watchChainId`, `maxAge` freshness bound).
  - `openBracket`: OCO stop + take on one escrow; the first to fire closes the other. `openLadder`: up to 8 TAKE legs splitting one amount.
  - `amend`, `cancel`, `cancelAll`, `triggersOf` / `activeCountOf`, per-owner cap (`maxActivePerOwner`, default 16).
  - Admin: guardian/admin may pause *opening* (cancel, expire and execution never pause); fee on proceeds capped at 1%; `rescue` returns stray tokens but can never touch escrow or accrued fees.
  - Self-funding: with `gasFeeWei > 0` owners prepay native gas (`depositGas`); each fire takes the fee from that credit and the executor's balance pays the callback proxy. Missing credit never blocks a fire; it blocks opening new triggers.
  - `execute(rc, id, originChainId, originBlock, originTx, regime, tickSeen, effLevel, toxicCaused, seenTs)`: proxy + RC checks, then active, not expired, right origin chain, fresh enough (cross-chain), not TOXIC for a cautious BUY_DIP, still crossed at the live tick, slippage bound. Fails → `Skipped(reason)`, nothing moves. Success → swap, pay the owner, `LatencyLedger.record` (same chain) or `CrossExecuted` with the observation age.
- **Nous coupling:** TOXIC tightens TRAIL to `trailDist · toxicTighten / 100`, moves HF_GUARD to its softer health line, and can hold a BUY_DIP. `toxicCaused` in `Fired` says whether only the TOXIC regime made it fire.
- `LatencyLedger`: `latency = callback block.timestamp − pool.swapTs(originBlock)`, timestamps only (Base Sepolia rule). `tools/latency/report.ts` prints p50/p95/max per chain.

### 2.4 Standing Orders (`src/orders`), Set It and Forget It
- `VaultHub` (one per destination chain) clones `PronoiaVault` and relays every vault event, so the RC needs one subscription per hub. It is the single funded callback recipient: `run(rc, vault, orderId, action, amount, ref)` calls the vault in try/catch and turns a revert into `OrderSkipped(reason)`.
- `OrdersReactive` (Lasna):
  - subscribes to each hub, at runtime to stablecoin `Transfer`s into each new vault, to the hub's pool `Swap` once a REBALANCE order exists, and to Cron10/100/1000 (switchable, `setCron(0)` stops billing);
  - mirrors orders from `OrderSet`/`OrderCancelled`/`OrderPaused`/`OrderCompleted`, owner pings, outflows, balance snapshots (`Holdings`);
  - cron: round-robin cursor, at most `K = 4` proposals per tick out of `SCAN = 16` entries;
  - a proposal with no answer is retried after `PENDING_TIMEOUT = 600 s`; a skipped timed order backs off 600 s and then retries (it does not wait a full period).
- **Order kinds** (vault re-checks everything with its own time and balances):
  - `DCA` and `DCA_CAPPED` (only buys at/below a cap, sells at/above a floor). Deferred while Nous says TOXIC (read from `ReflexReactive.regimeOfChain`).
  - `SPLIT`: a paycheck `Transfer` into the vault is split among ≤ 4 recipients; deduped per transfer; the owner's own top-ups and pool proceeds are not paychecks.
  - `RECURRING`: pay a fixed amount to one address every period, optional `maxRuns`; payments count towards the breaker.
  - `REBALANCE`: keep the token0 value share within `target ± band`; the RC prices the mirrored holdings on every pool swap; `minInterval` between runs.
  - `DEADMAN`: silence → arm → grace → heirs; any owner action cancels.
  - `DEADMAN_LINK`: when a DEADMAN on another vault/chain executes its succession, this vault distributes too, but only if its own owner has also been silent for `minSilence`.
  - `PRICE_EXIT`: one-shot sale of a share of token0 once the pool price is at or below a floor (watched on pool swaps).
  - `ALLOWANCE`: a named spender may `pull` up to a limit per period itself (no callback); pulls count towards the breaker.
  - `BREAKER`: rolling outflow sum over a window; over the limit → freeze; only the guardian can unfreeze or cancel it. While it is active, new orders and allowlist loosening wait one window, so a stolen owner key cannot route around it.
- Vault extras: `deposit` (Inflow); native ETH (`receive`, `withdrawETH`, ETH breaker, ETH to heirs); `sweep` of non-pool tokens to the owner; withdrawal allowlist (adding/turning off is delayed by the breaker window, removing is immediate); `amendOrder` (same kind, schedule kept; not the breaker or a linked succession); `pauseOrder`; per-order run counter; `poke()` to re-emit holdings; a recovery address that may take ownership after `recoveryDelay` (≥ 1 day) of owner silence, never while frozen.

### 2.5 Funding and economics
- RCs hold lREACT (Lasna fee ≈ 0.045 lREACT per react at ~112 gwei). Destination callback contracts (executor, hub, oracle) are funded through the callback proxy's `depositTo`; constructors accept an initial balance.
- `Fund.s.sol` tops up both sides; `coverDebt()` restarts a contract in debt. `FundingLow` warns before that happens.
- Callback limits (the proxy withholds 80k + 50k from each): execute 450k, HF 600k, oracle 600k, DCA 400k, SPLIT 450k, ARM/FREEZE 300k, SUCCESSION 700k, PAY 350k, REBALANCE 450k, PRICE_EXIT 400k. Tests assert every measured callback fits its limit minus 130k.

### 2.6 Time on the reactive side
`LogRecord` carries the origin block number, not its timestamp. Nous `dt` uses block delta × the chain's block time (1 s Unichain, 2 s Base). Every time-sensitive decision is re-checked on the destination with `block.timestamp`; the RC's own `block.timestamp` (Lasna) is used for cron scheduling and for `seenTs` in cross-chain triggers.

### 2.7 Additions to the core modules (Dec 5)
- `PronoiaReactive`: two-step ownership (`transferOwnership` + `acceptOwnership`); optional callback budget (`setCallbackBudget(max, window)`): over budget the callback is dropped with `CallbackDropped` and the mirror retries after its proposal timeout, so a bug or a flood of logs cannot drain the RC; counters (`reactCount`, `callbackCount`, `callbacksToChain`) and a one-call `status()`.
- `PronoiaPool`: a 64-slot ring of tick observations (one per block with a swap) and `twapTick(window)` / `twapDeviation(window)`, Uniswap v3 oracle style.
- `ReflexExecutor`: per-trigger TWAP guard (`setTwapGuard`; a fill is refused with the transient reason `R_TWAP = 9` while spot is more than N ticks from the TWAP, so a one-block price spike cannot trigger a stop); operators (`setOperator`) that can cancel, amend, label and guard but never receive funds; `transferTrigger` (a bracket moves as a pair); labels; `getTriggers(ids)`; lifetime `stats()` and `skipsByReason`; two-step admin.
- `LatencyLedger`: min/max/mean, a 13-bucket histogram, `percentile(p)`, `summary()`, `measurementOf(triggerId)`, `recent(n)`. p50/p95 can be read on-chain.
- `RegimeOracle`: `regimeAt(poolId, ts)` from the change history, `confidenceOf` (logit lead of the pushed regime), `safeRegimeOf(poolId, maxAge)` returning UNKNOWN when stale. `NousFeePolicy`: per-pool fee overrides. `MockLender`: `addCollateral`, `borrowMore`.
- `PronoiaVault`: `pauseAll` (panic pause, breaker excluded), `withdrawMany`, `activeOrders()`, `successionStatus()` (when the dead-man switch arms and pays), order labels. `VaultHub`: `vaultsOf(owner)`, `vaultsPage`.

- Hardening after the Dec 5 review: a Reflex trigger or alert whose proposal gets no answer within `PROPOSAL_TIMEOUT` is re-armed (`Rearmed` reason 255), so a lost callback cannot freeze a stop-loss; HF_GUARD recomputes its ticks from the live loan (`refreshGuard`, `onLoanChanged`) and closes when the loan is repaid or moved; per-owner caps on shared lists (Reflex market, alert book, vault price watch); the breaker sums outflows in time buckets so dust withdrawals cannot flush it. Open point: per-owner caps do not stop many addresses; `gasFeeWei` is the cost lever.

### 2.8 Sentinel (`src/sentinel`): approval kill-switch
- `ThreatFeed` (each destination chain): curators flag a spender with a severity 1-3 and a reason code; the admin or the flagging curator clears it.
- `GuardedAllowance` (callback contract): users approve it once per token and grant spenders a cap per period with an expiry; spenders pull through `spend`. `blockSpender` / `unblockSpender` callbacks stop a flagged spender on this chain.
- `SentinelReactive` (Lasna): watches every feed; a flag at or above `minSeverity` (default 2) seen on one chain is broadcast to every guard on every chain (≤ 8). The spender is unblocked only after every feed that flagged it has cleared it.

### 2.9 Alerts (`src/alerts`)
- `AlertBook` (callback contract): `PRICE_ABOVE`, `PRICE_BELOW`, `REGIME_IS`, `MOVE_BPS` alerts with repeat + cooldown, expiry, label and an optional hook called with 60k gas (a failing hook emits `AlertHookFailed` and changes nothing else). Price alerts are re-checked against the live tick.
- `AlertsReactive` (Lasna): mirrors alerts from the book's logs, matches them on pool swaps and on `RegimeUpdated` from the oracle, ≤ 32 armed per book, ≤ 4 fires per react. Measured worst case ~237k gas.

### 2.10 Platform
- `PronoiaRegistry` (each chain): name → address with versions, deprecation, module codes, deploy block and paired chain/contract; written by `script/DeployPlatform.s.sol` from the deployment JSONs.
- `PronoiaLens`: stateless batch reads (pool, executor, triggers of an owner, latency summary, oracle entries, RC status).
- `ModelCard`: the pinned weights hash (`verify()` re-hashes the compiled weights), architecture, label rules, test metrics and confusion matrix as measured, and `classify` / `classifyBatch` / `margin` running the same integer network as a view on any chain.

## 3. Reactive Network constraints (designed around)
- Equality-only filters: we filter by contract address (and `to` for Transfers). Price levels and ranges live in our code.
- Callbacks below 100k gas are ignored; each callback has an explicit, measured limit.
- One reactive tx is capped at 900k gas; every loop in `react()` is bounded (`MAX_ACTIVE`, `MAX_FIRES`, `K`, `SCAN`, `MAX_WATCHED = 8`, `MAX_LINKS = 4`).

## 4. Invariants
- I1. A trigger leaves ACTIVE exactly once (destination status, mirrored by the RC).
- I2. Funds only move to the trigger owner (minus a fee ≤ 1%), an order's listed recipients/heirs, an allowed withdrawal address, or the vault itself.
- I3. No callback without a matching origin event or cron tick. Reflex callbacks carry `originChainId / originBlock / originTx`.
- I4. `react()` gas stays below 900k in the worst case (measured ~104k for Reflex with 32 armed triggers).
- I5. Nous Solidity output equals the Python integer sim on every golden vector.
- I6. A paused RC emits no callbacks, and `resume()` restores them.

## 5. Risks & mitigations
| Risk | Mitigation |
|---|---|
| Testnet v4 liquidity unreliable | Own `PronoiaPool` with the v4 `Swap` layout; prices on testnet are scripted, said openly. |
| RC goes into debt mid-demo | `Fund.s.sol` before recording, `FundingLow` event, `coverDebt()`. |
| Callback reverts (slippage, stale, expired) | Re-validation turns it into `Skipped` / `OrderSkipped`; transient reasons re-arm. |
| Out-of-order regime pushes | Sequence numbers in `RegimeOracle`. |
| Toy-model critique | Confusion matrix and label definitions published; Nous is a regime gate, not a price predictor. |
| Testnet RPC flakiness | Several RPCs per chain in `config/chains.json`; the dashboard and report tool retry and rotate. |
