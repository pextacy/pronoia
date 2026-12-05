<p><img src="web/logo.svg" alt="Pronoia" width="360" /></p>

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

Deployer `0x7891b4c56b827968f985D142e4FD3eCc8DEEcE0b`. Raw files: `config/deployments/`.

| chain | contract | address |
|---|---|---|
| Reactive Lasna | orders | [0x094623a0752F5C8D68aB105dFCb9eEd63fE0729c](https://lasna.reactscan.net/address/0x094623a0752F5C8D68aB105dFCb9eEd63fE0729c) |
| Reactive Lasna | reflex | [0xA0930418C342AC8c96AAA433CbD39b878F7c1f25](https://lasna.reactscan.net/address/0xA0930418C342AC8c96AAA433CbD39b878F7c1f25) |
| Reactive Lasna | sentinel | [0x7546EA23deDd534194Ef1f17f8492402AB87Fc2b](https://lasna.reactscan.net/address/0x7546EA23deDd534194Ef1f17f8492402AB87Fc2b) |
| Reactive Lasna | alerts | [0x11aBD565A6542Bb123733b4292109b07cB7A97D7](https://lasna.reactscan.net/address/0x11aBD565A6542Bb123733b4292109b07cB7A97D7) |
| Reactive Lasna | lens | [0x46d05d2667f789c51F444DF60c99379617B6E6d4](https://lasna.reactscan.net/address/0x46d05d2667f789c51F444DF60c99379617B6E6d4) |
| Reactive Lasna | modelCard | [0xC60cB40ceb1049E20aC793045bEdDb98279Cfa75](https://lasna.reactscan.net/address/0xC60cB40ceb1049E20aC793045bEdDb98279Cfa75) |
| Reactive Lasna | registry | [0x7eD5C7a0D65094d8ddB712298d551142c029EEc4](https://lasna.reactscan.net/address/0x7eD5C7a0D65094d8ddB712298d551142c029EEc4) |
| Unichain Sepolia | executor | [0x1a71f9B34c5790955623031E6639E1D61F255178](https://sepolia.uniscan.xyz/address/0x1a71f9B34c5790955623031E6639E1D61F255178) |
| Unichain Sepolia | feePolicy | [0xFFD71091e1D2531F02eAbfA2E3F1daEED622784D](https://sepolia.uniscan.xyz/address/0xFFD71091e1D2531F02eAbfA2E3F1daEED622784D) |
| Unichain Sepolia | hub | [0x99AfD4696dEfE19F57038Bb9D136Af8Cd45f73D6](https://sepolia.uniscan.xyz/address/0x99AfD4696dEfE19F57038Bb9D136Af8Cd45f73D6) |
| Unichain Sepolia | ledger | [0x93808fB2d304c74Fd8c9EB9fC6A64423Fc4D7eca](https://sepolia.uniscan.xyz/address/0x93808fB2d304c74Fd8c9EB9fC6A64423Fc4D7eca) |
| Unichain Sepolia | lender | [0xA221312Be72f93E69Bb1379895859197fC37ABD6](https://sepolia.uniscan.xyz/address/0xA221312Be72f93E69Bb1379895859197fC37ABD6) |
| Unichain Sepolia | mETH | [0xF6995351c0170135d39c4BDA79fA54DC1d49FA9a](https://sepolia.uniscan.xyz/address/0xF6995351c0170135d39c4BDA79fA54DC1d49FA9a) |
| Unichain Sepolia | mUSD | [0x7eD5C7a0D65094d8ddB712298d551142c029EEc4](https://sepolia.uniscan.xyz/address/0x7eD5C7a0D65094d8ddB712298d551142c029EEc4) |
| Unichain Sepolia | oracle | [0x7635D63024aAF7e4216133a19b4d256c9d72DA88](https://sepolia.uniscan.xyz/address/0x7635D63024aAF7e4216133a19b4d256c9d72DA88) |
| Unichain Sepolia | pool | [0x46d05d2667f789c51F444DF60c99379617B6E6d4](https://sepolia.uniscan.xyz/address/0x46d05d2667f789c51F444DF60c99379617B6E6d4) |
| Unichain Sepolia | guardedAllowance | [0x4be881d61af322a9c6f5ACd0967EA46e4Cf0A392](https://sepolia.uniscan.xyz/address/0x4be881d61af322a9c6f5ACd0967EA46e4Cf0A392) |
| Unichain Sepolia | threatFeed | [0x535322dC80b8E7eAa18dF2E19f4e6f4f70122b1C](https://sepolia.uniscan.xyz/address/0x535322dC80b8E7eAa18dF2E19f4e6f4f70122b1C) |
| Unichain Sepolia | book | [0x7546EA23deDd534194Ef1f17f8492402AB87Fc2b](https://sepolia.uniscan.xyz/address/0x7546EA23deDd534194Ef1f17f8492402AB87Fc2b) |
| Unichain Sepolia | lens | [0x9E6Aad5FC282B0Afcf002133f630E08F0E9f7132](https://sepolia.uniscan.xyz/address/0x9E6Aad5FC282B0Afcf002133f630E08F0E9f7132) |
| Unichain Sepolia | modelCard | [0x63B100A1e0492BcB6F3Dc780b66157EBa76c35E4](https://sepolia.uniscan.xyz/address/0x63B100A1e0492BcB6F3Dc780b66157EBa76c35E4) |
| Unichain Sepolia | registry | [0xBA25556ECc1D35F92181D06f0aBd0501e9612E59](https://sepolia.uniscan.xyz/address/0xBA25556ECc1D35F92181D06f0aBd0501e9612E59) |
| Base Sepolia | executor | [0xC60cB40ceb1049E20aC793045bEdDb98279Cfa75](https://sepolia.basescan.org/address/0xC60cB40ceb1049E20aC793045bEdDb98279Cfa75) |
| Base Sepolia | feePolicy | [0x90F814586Cd866129D94d7236eF1d8Ad45BC884C](https://sepolia.basescan.org/address/0x90F814586Cd866129D94d7236eF1d8Ad45BC884C) |
| Base Sepolia | hub | [0x46E7caaBB61f6Bb27f78973c6666e21CEE8B1d00](https://sepolia.basescan.org/address/0x46E7caaBB61f6Bb27f78973c6666e21CEE8B1d00) |
| Base Sepolia | ledger | [0x7eD5C7a0D65094d8ddB712298d551142c029EEc4](https://sepolia.basescan.org/address/0x7eD5C7a0D65094d8ddB712298d551142c029EEc4) |
| Base Sepolia | lender | [0x46d05d2667f789c51F444DF60c99379617B6E6d4](https://sepolia.basescan.org/address/0x46d05d2667f789c51F444DF60c99379617B6E6d4) |
| Base Sepolia | mETH | [0x0b9E1A37353E481fEFA64723836E361Ff5667599](https://sepolia.basescan.org/address/0x0b9E1A37353E481fEFA64723836E361Ff5667599) |
| Base Sepolia | mUSD | [0x832321180A8E1DE37bC0e2D93E3034487CD424e9](https://sepolia.basescan.org/address/0x832321180A8E1DE37bC0e2D93E3034487CD424e9) |
| Base Sepolia | oracle | [0xfCacf15f6FD9e3D98876fa42791B00Be765D2D5e](https://sepolia.basescan.org/address/0xfCacf15f6FD9e3D98876fa42791B00Be765D2D5e) |
| Base Sepolia | pool | [0x69639adf79b25002714D41f8555423149A4041f3](https://sepolia.basescan.org/address/0x69639adf79b25002714D41f8555423149A4041f3) |
| Base Sepolia | guardedAllowance | [0xa2c1f5d455A5b8C3FdbD1E7dD56433BAe3eAB17d](https://sepolia.basescan.org/address/0xa2c1f5d455A5b8C3FdbD1E7dD56433BAe3eAB17d) |
| Base Sepolia | threatFeed | [0x56E4670cA55AAe03a8601270fD4866886c8070e8](https://sepolia.basescan.org/address/0x56E4670cA55AAe03a8601270fD4866886c8070e8) |
| Base Sepolia | book | [0x93808fB2d304c74Fd8c9EB9fC6A64423Fc4D7eca](https://sepolia.basescan.org/address/0x93808fB2d304c74Fd8c9EB9fC6A64423Fc4D7eca) |
| Base Sepolia | lens | [0x1a71f9B34c5790955623031E6639E1D61F255178](https://sepolia.basescan.org/address/0x1a71f9B34c5790955623031E6639E1D61F255178) |
| Base Sepolia | modelCard | [0xe4050772Ba331DFD62F79CFD6D9635f6884e87Ae](https://sepolia.basescan.org/address/0xe4050772Ba331DFD62F79CFD6D9635f6884e87Ae) |
| Base Sepolia | registry | [0xA221312Be72f93E69Bb1379895859197fC37ABD6](https://sepolia.basescan.org/address/0xA221312Be72f93E69Bb1379895859197fC37ABD6) |

## Evidence: origin → reactive → callback

From `tools/evidence/collect.ts` (also `config/evidence.json`). The Lasna reactive transactions are on the reactive contracts' pages linked above.

#### Reactive Network (Lasna)

| contract | RegimeClassified | CALM / VOLATILE / TOXIC | Proposed | ActionProposed | CallbackRequested |
| --- | --- | --- | --- | --- | --- |
| [reflex 0xA0930418…1f25](https://lasna.reactscan.net/address/0xA0930418C342AC8c96AAA433CbD39b878F7c1f25) | 65 | 28 / 31 / 6 | 8 | 0 | 13 |
| [orders 0x094623a0…729c](https://lasna.reactscan.net/address/0x094623a0752F5C8D68aB105dFCb9eEd63fE0729c) | 0 | 0 / 0 / 0 | 0 | 3 | 3 |

#### Destination chains

| chain | Fired | Skipped | Measured | OrderExecuted | OrderSkipped |
| --- | --- | --- | --- | --- | --- |
| Unichain Sepolia (1301) | 5 | 0 | 5 | 2 | 1 |
| Base Sepolia (84532) | 3 | 0 | 3 | 0 | 0 |

#### Origin -> reactive -> callback

| event | chain | detail | origin tx | reactive tx (Lasna) | callback tx | latency (s) |
| --- | --- | --- | --- | --- | --- | --- |
| Fired | 1301 | trigger 1 regime CALM tick 80055 eff 80062 | [0x8ceda1fe…299c](https://sepolia.uniscan.xyz/tx/0x8ceda1fe8bbe08c1d6fdff071405fc95fe6e06540a5906c3ce996a406a12299c) | - | [0x5fa42063…9a47](https://sepolia.uniscan.xyz/tx/0x5fa4206309025653e43c2d69ba805687b720e8ba89df975e2414969410569a47) | 3 |
| Fired | 1301 | trigger 2 regime VOLATILE tick 80043 eff 80050 | [0xa37251f7…c9c6](https://sepolia.uniscan.xyz/tx/0xa37251f775394b21ebd5bd40843c3fbfb6c4f35e5fff55908a720271f056c9c6) | - | [0xfd159b98…8aec](https://sepolia.uniscan.xyz/tx/0xfd159b98a65f58ec9635a1ae05b6eedc9caacb9ca6324bbb0f89b8e1962f8aec) | 2 |
| Fired | 1301 | trigger 3 regime VOLATILE tick 80030 eff 80037 | [0x4d4bb341…8004](https://sepolia.uniscan.xyz/tx/0x4d4bb3410d51dee823cfc0d50d78130681dca1fc39b2dcdbcb84ff9047e18004) | - | [0xcd5eba79…fd68](https://sepolia.uniscan.xyz/tx/0xcd5eba7977ee33f473ddaa2ebe86c299269f2ab30f05100094e8892b0457fd68) | 2 |
| Fired | 1301 | trigger 4 regime VOLATILE tick 80018 eff 80025 | [0x65bf5b65…7738](https://sepolia.uniscan.xyz/tx/0x65bf5b653861cb316977d2c276eab795cd6e2ba04819c31a3f1b5cc3ea397738) | - | [0x73af63e4…2498](https://sepolia.uniscan.xyz/tx/0x73af63e42c6d053d0d1d3f050bdf3330f58b7933264d3d6ea1bafaacede02498) | 2 |
| Fired | 1301 | trigger 5 regime TOXIC tick 80015 eff 80016 | [0x8bd2085f…6cca](https://sepolia.uniscan.xyz/tx/0x8bd2085f405d4f1f512cbdbe2c3c3bcd80239e60fffebaf8393659cb86246cca) | - | [0xb46cd0af…714f](https://sepolia.uniscan.xyz/tx/0xb46cd0af4f0e988e0e3c831dadac36148908a6923b875eefe035d39f1858714f) | 3 |
| OrderExecuted | 1301 | vault 0x18979272…e6eb order 2 SPLIT | incoming Transfer | - | [0xda857c35…1887](https://sepolia.uniscan.xyz/tx/0xda857c35d4f67d3fe7b0b8a59ed8a646eae34a9299a442dadbdd5e6b563f1887) | - |
| OrderExecuted | 1301 | vault 0x199f2275…85AE order 1 ARMED | Lasna cron tick | - | [0x498a4299…b1d5](https://sepolia.uniscan.xyz/tx/0x498a42991e1faf5d2d456f0043f48517425041956b6f92b5cd352c9a23d5b1d5) | - |
| Fired | 84532 | trigger 1 regime CALM tick 80055 eff 80062 | [0x7af3a8e1…410f](https://sepolia.basescan.org/tx/0x7af3a8e13efe5ba143f5133882fc786935fc11f555a90667a40f6089d22b410f) | - | [0x3b99e848…92db](https://sepolia.basescan.org/tx/0x3b99e848ab02b7386e07feb9041c5b168f09348819d86480a473e6ff1b5692db) | 1 |
| Fired | 84532 | trigger 2 regime VOLATILE tick 80031 eff 80050 | [0x7d1756a2…07b9](https://sepolia.basescan.org/tx/0x7d1756a21b42a431e9da235e7cb14d276dadf4fab8bcc902deab2032807507b9) | - | [0xd1f18ebc…74aa](https://sepolia.basescan.org/tx/0xd1f18ebc35aa4fb39c0790d3cb4b79998bd7a34de01d8c56b08ae79a20a474aa) | 1 |
| Fired | 84532 | trigger 3 regime VOLATILE tick 80030 eff 80038 | [0x5b5419ad…e9da](https://sepolia.basescan.org/tx/0x5b5419ad5559e95273c2f0aad7f9612f1ea3ae7e53f1320e38f70831f1b1e9da) | - | [0x657f3b11…ffb4](https://sepolia.basescan.org/tx/0x657f3b11c4e3bffe369d6c8df1164db29133cfcd46d6b27632ff5dca6806ffb4) | 1 |

#### Sentinel

One flag on Unichain Sepolia ([0xe197d77d…a9a2](https://sepolia.uniscan.xyz/tx/0xe197d77d607ae54b582a82a3d767aae17826ec5ad3d8bfdb8b1b115b1131a9a2)) blocked spender `0x…dEaD` in the GuardedAllowance on Unichain Sepolia and on Base Sepolia (`isBlocked` returns true on both).

#### Known issue in the live run

One cron DCA tick was skipped (`OrderSkipped`, empty reason), most likely the same cold-storage gas shortfall we fixed for Reflex and Sentinel. The paycheck SPLIT executed and the dead-man switch armed.

## Full-loop latency (Reflex)

Latency is the callback block's timestamp minus the origin swap block's timestamp, both on the destination chain, recorded by `LatencyLedger` (timestamps only, as the Base Sepolia rule requires). `LatencyLedger.summary()` returns count, min, max, mean, p50 and p95 on-chain.

| chain | measurements | mean | max |
|---|---:|---:|---:|
| Unichain Sepolia | 5 | 2.4 s | 3 s |
| Base Sepolia | 3 | 1.0 s | 1 s |

Read live with `script/demo.sh latency` or `LatencyLedger.summary()`.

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

## Demo video

_Link added on the DoraHacks page._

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
