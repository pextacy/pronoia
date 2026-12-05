# DOCS: verified facts, links and constants

Facts below were checked against the library source, on-chain reads or our own tests. Fix this file whenever something turns out different.

## 1. Hackathon

| Item | Value |
|---|---|
| Page | https://dorahacks.io/hackathon/reactive-omni-buildathon/detail |
| Build/submit | https://dorahacks.io/hackathon/reactive-omni-buildathon/build |
| Deadline | 2026-12-05 23:00 UTC+3 |
| Prize | $5,500 in REACT. ESC $2,000 + $250 · SIFI $2,000 + $250 · AI $1,000 |
| ESC network | Reactive mainnet/Lasna with **Unichain Sepolia** (1 s blocks) and/or **Base Sepolia** (200 ms Flashblocks). **Must report full-loop latency numbers.** |
| SIFI network | Any supported chain. "A tool you'd keep running." |
| AI network | Reactive mainnet/Lasna. A neural network in the running loop (not only used to write code). |
| Judging | Execution, Integration, Usefulness, Craft. 1–5 each, equal weight. No on-chain reactive tx/callbacks means not scored. |
| Submission | Public repo · deployed addresses · tx hashes origin → reactive → callback · video < 3 min |
| Rules | Open source, built during the event (prior work only as dependency), Base Sepolia: use timestamps not block counts |
| Multi-track | **Unanswered** in Q&A (asked Nov 7 / 11 / 15). See PRD §1 |

## 2. Networks

| Network | Chain ID | RPC | Explorer | Gas token |
|---|---|---|---|---|
| Reactive Mainnet | 1597 | https://mainnet-rpc.rnk.dev/ | https://reactscan.net/ | REACT |
| Lasna Testnet | 5318007 | https://lasna-rpc.rnk.dev/ | https://lasna.reactscan.net/ | lREACT |
| Unichain Sepolia | 1301 | https://sepolia.unichain.org, https://unichain-sepolia-rpc.publicnode.com | https://sepolia.uniscan.xyz | ETH |
| Base Sepolia | 84532 | https://sepolia.base.org, https://base-sepolia-rpc.publicnode.com | https://sepolia.basescan.org | ETH |
| Ethereum Sepolia | 11155111 | https://ethereum-sepolia-rpc.publicnode.com | https://sepolia.etherscan.io | ETH |

The system contract on both Reactive networks is `0x8888888888888888888888888888888888888888`.

**Lasna faucet:** send Sepolia ETH to the faucet contract, at a rate of 1 ETH = 100 lREACT. Send at most **5 ETH per tx**; anything above that is lost. You can receive at most 500 lREACT. You can also call `request(address)`.
- Ethereum Sepolia faucet: `0x9b9BB25f1A81078C544C829c5EB7822d747Cf434`
- Base Sepolia faucet: `0x2afaFD298b23b62760711756088F75B7409f5967`

## 3. Reactive contracts: API facts (reactive-lib-omni, checked against the source in `lib/reactive-lib`)

- Install: `lib/reactive-lib` is the **reactive-lib-omni** repo; remapping `@reactive/=lib/reactive-lib/`. The older reactive-lib API (`vmOnly`, `AbstractPausableReactive`, two state copies) does not apply.
- One state copy: there is no ReactVM split. `react()` may subscribe and unsubscribe at runtime and may call views on other contracts.
- `react(LogRecord calldata log)` guarded by `onlySystem` (caller = system contract `0x8888…8888`).
- `LogRecord` fields: `chainId, contractAddress, topic0..topic3, data, blockNumber, opCode, blockHash, txHash, logIndex` (`opCode` = topic count; hashes are `uint256`). No origin timestamp.
- Subscribe: `SYSTEM.subscribe(chainId, contract, topic0, topic1, topic2, topic3)`; wildcard topic `REACTIVE_IGNORE`. Filters are equality only. Cron: subscribe with `block.chainid` to `0x…fffFfF` and the cron topic.
- Callbacks: `SYSTEM.requestCallbackV_1_0(CallbackConfiguration_V_1_0{chainId, recipient, gasLimit, payload})`. The first address argument in the payload is replaced with the reactive contract's address; encode `address(0)`.
- Destination: `AbstractCallback(IPayable callbackProxy, address callbackSender)` with modifiers `onlyServiceProvider` (caller = proxy) and `onlyCallbackSender(rc)` (injected address = our RC). `_coverDebt()` is internal; every Pronoia callback contract exposes `coverDebt()`.

## 4. Callback proxies

| Chain | Callback proxy |
|---|---|
| Unichain Sepolia (1301) | `0x775c9B990ADe401060B78D0e98684eEf8d2466C1` |
| Base Sepolia (84532) | `0x476F44b11F5C942c58f4c8E3d0300E5710743585` |
| Ethereum Sepolia | `0xAa14d9Cd0f788Ca23d11805986C1d8bd035D23b4` |
| Base mainnet | `0xCc780DdE33f56f55dE778D42c930959374a4a068` |
| Ethereum mainnet | `0xFCE1F192F489c988392aBC16E91e359d540d94Fe` |
| Arbitrum One | `0xaee8d2deBaB5bE353bfec167C58a549923892e11` |
| Unichain mainnet | `0x754120EC7a6eF81E4c5c835AA603C63Da64693E6` |

The origin and destination must both be testnets or both be mainnets.

## 5. Economics and gas

| Item | Value |
|---|---|
| Reactive tx gas cap | 900,000 |
| Callback min gas limit | 100,000 (below this, the callback is ignored) |
| Callback billing | In the destination chain's native token, through the proxy. Fund with `proxy.depositTo(address)` or a payable constructor |
| RC billing | REACT/lREACT. Debt stops execution, failed executions are still charged |
| Debt | `_coverDebt()` is internal, so we expose `coverDebt()` |
| Fee parameters (read on-chain) | Lasna: coefficient 1000, extraGas 100,000, maxChargeGas 50,000, gas price ≈ 112 gwei → ≈ 0.045 lREACT per react. Proxies on 1301/84532: coefficient 1100, extraGas 80,000, maxChargeGas 50,000 |
| Proxy withholding | The proxy keeps 80k + 50k of each callback's gas limit, so the recipient gets `gasLimit − 130k` |

Pronoia callback gas limits (tests assert every measured callback fits `limit − 130k`):

| Callback | gasLimit |
|---|---|
| `ReflexExecutor.execute` (swap + ledger) | 450,000 |
| `HF_GUARD` deleverage | 600,000 |
| `RegimeOracle.update` (+ ≤ 3 listeners × 60k) | 600,000 |
| `VaultHub.run` DCA / DCA_CAPPED | 400,000 |
| SPLIT (≤ 4 transfers) | 450,000 |
| ARM / FREEZE | 300,000 |
| SUCCESSION / LINKED_SUCCESSION (≤ 4 heirs × 2 tokens + ETH) | 700,000 |
| RECURRING pay | 350,000 |
| REBALANCE swap | 450,000 |
| PRICE_EXIT swap | 400,000 |
| `GuardedAllowance.blockSpender` / `unblockSpender` | 200,000 (measured ~50k / ~15k) |
| `AlertBook.fire` (with a 60k hook) | 250,000 (measured ~53k, ~113k with hook) |

Measured `react()` gas: Nous step ≈ 33k; Reflex worst case (32 armed triggers + MLP + 4 callbacks) ≈ 104k; Sentinel flag to 8 guards ≈ 122k; Alerts worst case (32 armed, 4 fire) ≈ 237k.

## 6. Cron (legacy system contract `0x0000000000000000000000000000000000fffFfF`)

| Topic | topic0 |
|---|---|
| Cron1 | `0xf02d6ea5c22a71cffe930a4523fcb4f129be6c804db50e4202fb4e0b07ccb514` |
| Cron10 | `0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687` |
| Cron100 | `0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70` |
| Cron1000 | `0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4` |
| Cron10000 | `0xd214e1d84db704ed42d37f538ea9bf71e44ba28bc1cc088b2f5deca654677a56` |

Every tick is billed. Subscribe with the Reactive chain's own id (`block.chainid`); the interval counts Reactive blocks (Lasna ≈ 1 s per block, measured over 2,000 blocks: Cron10 ≈ 10 s, Cron100 ≈ 100 s, Cron1000 ≈ 17 min).

## 7. Uniswap v4 event shape

- Pronoia's own `PronoiaPool` (Uniswap v3 single-range math) emits the v4 `PoolManager` layout `Swap(bytes32 indexed id, address indexed sender, int128 amount0, int128 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick, uint24 fee)`. Testnet v4 liquidity is not dependable, so the demo does not route through the real PoolManager; prices on testnet are scripted.

## 8. Tooling

- Reactive docs: https://dev.reactive.network/ (pages: /reactive-contracts, /callback-contracts, /economy, /reactive-mainnet, /rnk-rpc-methods, /debugging, /reactive-mcp, /legacy, /origins-and-destinations)
- **Reactive MCP:** `claude mcp add --transport http reactive-mcp https://mcp.rnk.dev/mcp` (public, no auth, default network `lasna`).
  - Diagnose: `get_network_info, list_subscriptions, validate_subscription, get_rc_health, trace_origin_event, trace_reactive_tx, decode_callback, estimate_cost, explain_error`.
  - Write: `plan_rc, get_rc_template, check_rc_source, search_docs, get_doc`.
  - It never deploys or asks for keys.
- Foundry keystore: `cast wallet import pronoia --interactive`, then `--account pronoia`.
- Latency is computed from timestamps only: `LatencyLedger` stores the callback time minus `PronoiaPool.swapTs(originBlock)`; `tools/latency/report.ts` reads those events.

## 9. Config files (non-secret, committed)

- `config/chains.json`: id, name, rpc[], explorer, blockTimeMs
- `config/proxies.json`: the table in §4
- `config/cron.json`: the table in §6
- `config/deployments/<chainId>.json`: filled by the deploy scripts (reactive contracts on 5318007; tokens, pool, executor, ledger, lender, hub, oracle, feePolicy per destination)
- `config/deployments/sentinel-<chainId>.json`, `alerts-<chainId>.json`, `platform-<chainId>.json`: written by `DeploySentinel`, `DeployAlerts`, `DeployPlatform` (`script/deploy.sh extras`, `script/deploy.sh platform`)
- `config/replay.json`: the real-flow segment the demo replays and the regimes the integer sim expects
