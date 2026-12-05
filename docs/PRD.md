# PRD: Pronoia

## 0. Header

| Field | Value |
|---|---|
| Hackathon | Reactive Omni Buildathon (DoraHacks) |
| Link | https://dorahacks.io/hackathon/reactive-omni-buildathon/detail |
| Build page | https://dorahacks.io/hackathon/reactive-omni-buildathon/build |
| Deadline | 2026-12-05 23:00 (UTC+3) |
| Prize pool | $5,500 total, paid in REACT |
| Tracks | Every Second Counts ($2,000 + $250) · Set It and Forget It ($2,000 + $250) · Reactive Meets AI ($1,000) |
| Judging | Execution · Integration · Usefulness · Craft, each 1–5, equal weight, by the Reactive team. **No on-chain reactive tx + callbacks → not scored.** |
| Submission | Public repo, deployed contract addresses, tx hashes from origin event → reactive tx → callback, demo video < 3 min |
| Entry plan | Plan A: one BUIDL tagged with all three tracks. Plan B: three BUIDLs sharing `src/core` (see §1) |
| Name | **Pronoia** (πρόνοια), ancient Greek "foresight, providence": the system acts before the loss arrives. |

## 1. Multi-track strategy

The rules do not say whether one BUIDL can win in several tracks. Three participants asked this in the DoraHacks Q&A (Nov 7, 11, 15) and none got an answer.

- **Plan A (default):** one repo and one BUIDL listing all three tracks. The README has one section per track, with that track's own addresses, tx hashes and a timestamp in the video.
- **Plan B (if organizers say one track per BUIDL, or one prize per team):** three BUIDLs (Pronoia Reflex, Pronoia Orders, Pronoia Nous). Each has its own deployment, its own sub-folder entrypoint and its own < 3-min video, and they share `src/core`. Each one must stand alone, so for example Nous is demoed with its own small consumer and does not rely on Reflex.
- Action: in Phase 0, post the question again in the DoraHacks Q&A / Reactive Discord. Decide by Dec 1. Plan B only adds deploy and video work, not new contracts.

## 2. Problem

1. **Protection is keeper-dependent and late.** Stop-losses, liquidation protection and rebalancing in DeFi depend on off-chain bots. Those bots are centralized, go down during volatility (exactly when they're needed), are front-run, and cost each protocol money to run. With 1-second blocks on Unichain and 200 ms Flashblocks on Base, a bot's poll loop is now the slowest part of the system.
2. **Personal finance automation on-chain is DIY.** Recurring buys, paycheck splitting, inheritance ("what happens to my wallet if I die?") and spend limits today need a centralized service, a cron server or a custodian. Billions sit in wallets whose owners have no succession plan.
3. **"AI agents" in crypto are mostly off-chain LLMs holding keys.** That is an unauditable trust surface. Users can't verify what model decided, on what inputs, or whether it was tampered with.

## 3. Solution

Pronoia is a set of reactive contracts on Reactive Network (Lasna) plus callback contracts on Unichain Sepolia and Base Sepolia. Each module answers one problem from §2; how each one works is in PLAN.md §2.

- **Reflex (Every Second Counts).** Stop-loss, take-profit, trailing, range, buy-the-dip and loan-health protection that fires on the pool swap that crosses the level, with no keeper. Every fill records its own loop latency on-chain, so "fast" is a number anyone can check.
- **Standing Orders (Set It and Forget It).** A personal vault that runs DCA, paycheck splits, recurring payments, rebalancing, allowances, a dead-man switch to heirs and a spending breaker. Settings are ordinary transactions, so the owner never hands a key or a server anything.
- **Nous (Reactive Meets AI).** A small neural network evaluated inside `react()` labels each swap CALM, VOLATILE or TOXIC. The label changes what Reflex and Standing Orders do in the same reactive transaction and sets the pool fee. Weights are trained offline on real Uniswap swaps and hash-pinned; there is no off-chain oracle.
- **Sentinel.** Token approvals are the usual way wallets get drained. Approvals go through a guard with a cap per period and an expiry, and one flag on a threat feed blocks the spender on every chain without the user doing anything.
- **Alerts.** Price, move and regime alerts that end as an on-chain event and, if wanted, a call to the user's own contract, with no notification server.
- **Platform.** An on-chain registry of every deployed contract, a batch-read lens, pool TWAP observations and an on-chain model card, so a judge can check the deployment without trusting our docs.

## 4. Users

- **DeFi users** with a spot or leveraged position who want a stop that fires within one or two blocks without trusting a bot.
- **Long-term holders** who want "set and forget": DCA, salary routing and a succession plan.
- **Protocols** (secondary): Reflex's executor pattern is a drop-in keeperless liquidation guard.

## 5. Goals / non-goals

**Goals**
- G1. Full on-chain loop for each module, with tx hashes from origin event → reactive tx → callback.
- G2. Reflex latency measured and reported for Unichain Sepolia and Base Sepolia. Target p50 ≤ 3 s end to end (origin block timestamp → callback block timestamp); the actual numbers are reported whatever they turn out to be.
- G3. The MLP runs in every relevant `react()` in < 250k gas, and its decision visibly changes an outcome in the demo.
- G4. A user can create, modify and cancel standing orders only through vault events. No admin key on the reactive side affects user funds.
- G5. Craft: clean modules, NatSpec, deploy scripts, a latency report tool, tests in the final phase.

**Non-goals:** a production lending protocol (we use a minimal mock), mainnet funds, LLMs, a UI-heavy front end, cross-chain bridging of assets.

## 6. Judging alignment

| Criterion | How Pronoia scores |
|---|---|
| Execution | Every feature is demonstrated with real Lasna reactive txs and destination callbacks, and the README lists hashes for each. |
| Integration | The reactive contract does real work: price decoding, EMA/vol state, trigger matching, MLP inference, cron scheduling and event-sourced config. It is not a relay. |
| Usefulness | Keeperless stop-loss, liquidation protection and wallet succession address real, current losses. |
| Craft | Shared core, generated weights with a hash pin, a latency tool, a tidy repo and a 3-minute scripted demo. |

## 7. Success metrics (for the demo)

- At least 20 Reflex triggers measured per destination chain, with a latency table.
- Nous classification on at least 200 swaps, including a scripted "toxic" burst that flips the regime and changes a Reflex decision.
- Standing Orders: one full DCA cycle, a split of an incoming transfer, a dead-man switch firing after its grace period (short T for the demo), and a breaker trip.

## 8. Honesty / constraints

- Testnet only. Pools and tokens are ours, so prices are scripted, not market prices. The demo says so on screen.
- The MLP is small on purpose so it fits the gas budget. It is a regime classifier, not a price predictor. We report its offline accuracy and confusion matrix as they are.
- Latency depends on Reactive Network and destination inclusion. We report measured values and don't claim more.
- ReactVM restrictions (no external calls from `react()`, a separate state copy) shape the design. See PLAN §3.
