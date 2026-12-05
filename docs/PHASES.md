# PHASES: Pronoia build plan

Today: 2026-11-22 · Deadline: **2026-12-05 23:00 UTC+3** · Buffer day: Dec 5.
Rules: no git commit or push without the owner's approval in chat · no `.env` · tests only in Phase 7 · testnet only.

---

## Status (Dec 5, evening)

- Built and tested locally: `forge test` 186 tests in 12 suites, all passing; `python3 tools/features/check.py` ties 140 features to a passing test each (75 original, 50 added on Dec 5, 15 from the security review); `ml/test_nous.py` 5/5.
- Added on Dec 5: Sentinel and Alerts modules, PronoiaRegistry, PronoiaLens, ModelCard, pool TWAP, and extensions to every core contract (PLAN §2.7-2.10). Deploy with `script/deploy.sh all`, then `extras`, then `platform`.
- Not done yet: testnet deployment with the `pronoia` keystore (the owner creates and funds it), on-chain evidence, latency table, README, video, BUIDL.

## Phase 0: Verify & set up (Nov 22–23)
- Check every **verify** item in DOCS.md against the Reactive docs, the Uniswap v4 deployments page and the testnet explorers, and update DOCS.md.
- Re-ask the multi-track question in the DoraHacks Q&A / Reactive Discord, then pick Plan A or Plan B (deadline Dec 1).
- Install Foundry, `reactive-lib`, Uniswap v4 core/periphery, Python numpy, and Node with viem. Add Reactive MCP.
- Keystore: `cast wallet import pronoia --interactive`. Get Sepolia ETH, then lREACT through the faucet (≤ 5 ETH per tx).
- Write `config/*.json`.
- **Exit:** `forge build` succeeds on an empty skeleton, the wallet holds lREACT plus Unichain/Base Sepolia ETH, and DOCS.md has no blocking **verify** items left.

## Phase 1: Core + hello loop (Nov 23–24)
- `PronoiaReactive`, `Codec`, `EventConfig`.
- A minimal end-to-end check: a `Ping` event on Unichain Sepolia → RC → callback `pong()` on Unichain Sepolia.
- Deploy in this order: RC → callback contract (proxy, RC address) → fund both sides.
- **Exit:** one origin → reactive → callback tx trio on the explorers, traced with Reactive MCP `trace_origin_event`.

## Phase 2: Pools + Reflex (Nov 24–27)
- Mock tokens plus v4 pools on 1301 and 84532 (or `MockAMM` as the fallback). A `PricePush` script makes scripted swaps.
- `ReflexExecutor`, `MockLender`, `LatencyLedger`, and `ReflexReactive` with a bounded scan (`MAX_ACTIVE`) and `MAX_FIRES` (leftovers stay armed; no queue).
- STOP, TAKE and TRAIL first, then HF_GUARD.
- `tools/latency/report.ts`, which outputs a p50/p95/max table per chain.
- **Exit:** ≥ 20 measured fires per chain, a latency table generated, and `react()` worst-case gas logged under 900k.

## Phase 3: Nous (Nov 26–29, overlaps with Phase 2)
- `ml/train.py` on the owner-supplied swap CSV, then `quantize.py` (integer sim, ≥ 98% agreement with the float model), then `export_weights.py` writes `Weights.sol`, `golden.json` and `WEIGHTS_HASH`.
- `Nous.sol` and `Features.sol` wired into `ReflexReactive`, with the `RegimeClassified` event, the hysteresis rule, and the TOXIC coupling (tighten trail, soft HF).
- Scripted "toxic burst" to demo the regime flip changing a Reflex outcome.
- **Exit:** classification events on ≥ 200 swaps, one recorded case where a TOXIC regime changed a fire decision, and Nous step gas ≤ 120k.

## Phase 4: Standing Orders (Nov 28–Dec 1)
- `VaultHub`, `PronoiaVault` (clones), and `OrdersReactive` with the cron cursor.
- DCA (skipped in TOXIC), SPLIT, DEADMAN (short silence/grace for the demo), and BREAKER with guardian unfreeze.
- **Exit:** each order kind has an on-chain trio of hashes, and a cron switch from Cron10 to Cron100 has been demonstrated.

## Phase 5: Hardening (Dec 1–2)
- Re-measure every callback's gas and set the limits to measured + 30% in DOCS §5.
- Test `pause`/`resume`, `coverDebt()`, the stale/duplicate callback → `Skipped` paths, and the scan cap.
- Run `get_rc_health` / `estimate_cost` on every RC. Top up funds.
- Plan B, if chosen: separate deployments and entrypoints per track.

## Phase 6: Dashboard (optional, Dec 2)
- Static pages, one per module (Overview, Nous, Reflex, Standing orders, Sentinel, Alerts, Network) with the live state read from events and views, plus Contracts (every contract's functions, events, errors, constants and NatSpec, with live views), Events (every topic0), Config and Tests (feature → test results).

## Phase 7: Tests (Dec 3), final build phase
- Forge unit tests:
  - EventConfig topics equal `Event.selector`
  - Trigger matching and `MAX_FIRES` deferral
  - Hysteresis
  - Vault permission rules (I2)
  - Fire-once (I1)
  - Stale/duplicate → `Skipped`
  - Breaker window math
  - Deadman timing with `vm.warp`
- **Nous parity test:** for every vector in `ml/golden.json`, the Solidity logits equal the Python integer sim exactly (I5).
- Gas snapshot: `react()` worst case is below 900k (I4).
- Python: the `quantize.py` agreement test.
- **Exit:** everything passes. Show the results to the owner.

## Phase 8: Ship (Dec 4), with the owner's approval in chat at each step
- Ask the owner before any commit or push, then make the repo public.
- The README (only with the owner's approval) contains:
  - the per-track sections
  - every address and each tx-hash trio
  - the latency table
  - Nous's confusion matrix, label definitions and `WEIGHTS_HASH`
  - how to run it
- Record the demo video, < 3 min.
- Submit the DoraHacks BUIDL, with the owner's approval.

### Demo script (≤ 2:55)
1. 0:00–0:15 The problem: keeper bots fail when they're needed most. Pronoia has no bots.
2. 0:15–1:05 **Reflex**: set a trailing stop on Unichain Sepolia → push the price → the callback fires. Show the explorer trio and then the latency table for both chains.
3. 1:05–1:50 **Nous**: run a toxic burst → `RegimeClassified` flips to TOXIC → the same trailing stop tightens and fires earlier. Show `WEIGHTS_HASH` and the confusion matrix.
4. 1:50–2:40 **Standing Orders**: a DCA tick, a paycheck split on transfer, the dead-man switch firing to heirs, and the breaker freezing withdrawals.
5. 2:40–2:55 Architecture in one slide ("RVM proposes, destination disposes"), plus the repo link.

### Submission checklist
- [ ] Public repo, open source license
- [ ] Deployed addresses (Lasna RCs, 1301/84532 callbacks)
- [ ] At least one origin → reactive → callback hash trio per module
- [ ] Latency numbers for Unichain Sepolia and Base Sepolia (timestamps)
- [ ] Nous runs inside `react()` on Lasna, with evidence
- [ ] Video < 3 min
- [ ] Tracks selected per Plan A/B
- [ ] RCs funded through judging (no debt)
