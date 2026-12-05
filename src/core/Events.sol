// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Pronoia event surface
/// @notice Every log the reactive contracts subscribe to is declared here once, so the emitters
///         (destination contracts) and the readers (reactive contracts) share one definition and
///         topic0 values come from `Event.selector` instead of hand-written hashes.

/// @notice Uniswap v4 PoolManager `Swap` shape. Pronoia's pool emits exactly this layout.
interface IPoolEvents {
    event Swap(
        bytes32 indexed id,
        address indexed sender,
        int128 amount0,
        int128 amount1,
        uint160 sqrtPriceX96,
        uint128 liquidity,
        int24 tick,
        uint24 fee
    );
}

interface IReflexEvents {
    /// @param kind see `ReflexCodes` (STOP, TAKE, TRAIL, HF_GUARD, BUY_DIP, RANGE)
    /// @param level tick level (STOP/TAKE), trail anchor (TRAIL) or hard-HF tick (HF_GUARD)
    /// @param soft soft-HF tick used in TOXIC regime (HF_GUARD) or upper bound (RANGE)
    event TriggerSet(
        uint256 indexed id,
        address indexed owner,
        uint8 kind,
        int24 level,
        int24 soft,
        uint24 trailDist,
        uint8 toxicTighten,
        int24 tickAtSet
    );
    event TriggerCancelled(uint256 indexed id);
    event Fired(uint256 indexed id, uint8 regime, int24 tickNow, int24 effLevel, uint256 amountOut, bool toxicCaused);
    /// @param reason see `ReflexCodes.R_*`
    event Skipped(uint256 indexed id, uint8 reason);
}

interface IVaultHubEvents {
    event VaultCreated(address indexed vault, address indexed owner);
    /// @param kind see `OrderCodes` (DCA ... ALLOWANCE)
    event OrderSet(address indexed vault, uint256 indexed orderId, uint8 kind, bytes params);
    event OrderCancelled(address indexed vault, uint256 indexed orderId);
    event Ping(address indexed vault, uint256 ts);
    event Outflow(address indexed vault, address indexed token, uint256 amount, uint256 ts);
    /// @param action see `OrderCodes.A_*`
    event OrderExecuted(address indexed vault, uint256 indexed orderId, uint8 action, uint256 ts);
    event OrderSkipped(address indexed vault, uint256 indexed orderId, uint8 action, bytes reason);
}

interface IERC20Events {
    event Transfer(address indexed from, address indexed to, uint256 value);
}

/// @notice Reactive-side events, emitted on Reactive Network.
interface INousEvents {
    /// @param raw the MLP's argmax for this swap; regime is the post-hysteresis state.
    event RegimeClassified(
        uint256 indexed chainId,
        address indexed pool,
        uint8 raw,
        uint8 regime,
        int256 logitCalm,
        int256 logitVolatile,
        int256 logitToxic
    );
}

library Regime {
    uint8 internal constant CALM = 0;
    uint8 internal constant VOLATILE = 1;
    uint8 internal constant TOXIC = 2;
}

/// @notice Trigger options and executor administration, emitted by ReflexExecutor. ReflexReactive subscribes to every executor
///         log (topic0 = REACTIVE_IGNORE), so these need no extra subscription.
interface IReflexOptionEvents {
    /// @notice Non-default options of trigger `id`, emitted in the same tx as its `TriggerSet`.
    ///         The reactive side accepts the two logs in either order.
    /// @param confirm consecutive crossing swaps required before firing (anti-wick, 1 = none)
    /// @param watchChainId chain whose pool is watched; 0 = this chain's pool
    /// @param validUntil unix time after which the trigger can no longer fire (0 = never)
    /// @param maxAge cross-chain only: max seconds between the reactive observation and execution
    event TriggerOptions(uint256 indexed id, uint8 confirm, uint32 watchChainId, uint64 validUntil, uint32 maxAge);
    event TriggerAmended(
        uint256 indexed id, int24 level, int24 soft, uint24 trailDist, uint8 toxicTighten, uint16 slippageBps
    );
    /// @notice Followed by `TriggerCancelled(id)`, which is what retires the reactive mirror.
    event TriggerExpired(uint256 indexed id);
    /// @notice Two OCO legs sharing one escrow of `amount` mETH.
    event BracketLinked(uint256 indexed stopId, uint256 indexed takeId, address indexed owner, uint128 amount);
    /// @notice One leg fired; the other was closed (it also gets `TriggerCancelled`).
    event BracketResolved(uint256 indexed firedId, uint256 indexed cancelledId);
    /// @notice `count` TAKE legs with consecutive ids starting at `firstId`.
    event LadderOpened(uint256 indexed firstId, uint256 count, address indexed owner, uint128 totalAmount);
    /// @notice A cross-chain trigger executed. LatencyLedger cannot read a foreign chain's block
    ///         times, so the measured age is execution time minus the reactive observation time.
    event CrossExecuted(
        uint256 indexed id, uint256 indexed originChainId, uint256 originBlock, uint256 seenTs, uint256 ageSec
    );
    /// @notice Opening new triggers paused/unpaused. Cancel, expire and execution are never paused.
    event OpenPaused(bool paused, address indexed by);
    event GuardianChanged(address indexed previous, address indexed next);
    event OwnerLimitSet(uint16 maxActivePerOwner);
    event FeeSet(uint16 feeBps, address indexed recipient);
    event FeesWithdrawn(address indexed token, address indexed to, uint256 amount);
    /// @notice Tokens sent to the executor by mistake returned; escrow and fees are untouchable.
    event Rescued(address indexed token, address indexed to, uint256 amount);
    /// @notice Per-fire charge in native gas token, prepaid by trigger owners (0 = off).
    event GasFeeSet(uint256 weiPerFire);
    event GasCredit(address indexed owner, int256 delta, uint256 balance);
}

/// @notice RegimeOracle (callback contract, one per destination chain).
interface IRegimeOracleEvents {
    event RegimeUpdated(
        bytes32 indexed poolId,
        uint256 indexed originChainId,
        address indexed pool,
        uint8 regime,
        uint8 prevRegime,
        int256 logitCalm,
        int256 logitVolatile,
        int256 logitToxic,
        uint64 seq,
        uint256 originBlock
    );
    /// @notice Out-of-order or replayed push (seq not newer than the stored one); state unchanged.
    event RegimeUpdateIgnored(bytes32 indexed poolId, uint64 seq, uint64 lastSeq);
}

/// @notice ReflexReactive (Reactive Network side) Nous push bookkeeping.
interface INousPushEvents {
    event OracleSet(uint256 indexed market, address oracle);
    event RegimePushed(uint256 indexed market, bytes32 indexed poolId, uint8 regime, uint8 prevRegime, uint64 seq);
}

/// @notice NousFeePolicy (v4 dynamic-fee-hook style policy read by PronoiaPool).
interface IFeePolicyEvents {
    /// @param staleFee fee used when the oracle has no entry, or a VOLATILE/TOXIC entry is older
    ///        than maxStale
    event FeeScheduleSet(uint24 calmFee, uint24 volatileFee, uint24 toxicFee, uint24 staleFee, uint32 maxStale);
    event PolicyOracleSet(address indexed oracle);
}

/// @notice PronoiaPool optional dynamic fee.
interface IPoolFeeEvents {
    /// @param policy address(0) restores the static constructor fee
    event FeePolicySet(address indexed policy);
}

/// @notice Vault balances, allowlist, order lifecycle and recovery, relayed by VaultHub.
interface IVaultHubOrderEvents {
    /// @notice Deposit through `PronoiaVault.deposit`.
    event Inflow(address indexed vault, address indexed token, address from, uint256 amount, uint256 ts);
    /// @notice Balance snapshot the RC mirrors for REBALANCE orders (emitted after every
    ///         deposit, withdraw and order run, and on `poke()`).
    event Holdings(address indexed vault, uint256 bal0, uint256 bal1, uint256 ts);
    /// @param effectiveAt the change applies from this timestamp (delayed by the breaker window
    ///        while a breaker is active and the change loosens the allowlist)
    event AllowlistUpdated(address indexed vault, address indexed to, bool allowed, uint256 effectiveAt);
    event AllowlistModeSet(address indexed vault, bool enabled, uint256 effectiveAt);
    /// @notice A RECURRING order reached maxRuns and deactivated itself.
    event OrderCompleted(address indexed vault, uint256 indexed orderId, uint32 runs, uint256 ts);
    /// @notice Owner paused or resumed an order without cancelling it.
    event OrderPaused(address indexed vault, uint256 indexed orderId, bool paused);
    /// @notice New parameters for an existing order (same kind; runs and schedule kept).
    event OrderAmended(address indexed vault, uint256 indexed orderId, bytes params);
    event RecoverySet(address indexed vault, address recovery, uint32 delay);
    /// @notice The recovery address took over after the owner was silent for the delay.
    event OwnerRecovered(address indexed vault, address indexed previous, address indexed next);
}

/// @notice OrdersReactive (Reactive Network side) price watch and linked-succession bookkeeping.
interface IOrdersReactiveEvents {
    /// @notice The RC started watching a hub's pool swaps (for REBALANCE and PRICE_EXIT orders).
    event RebalanceWatchStarted(uint256 indexed chainId, address indexed pool);
    event RebalanceProposed(bytes32 indexed key, uint256 priceX18, uint256 shareBps);
    /// @notice An order the RC mirrors but cannot serve (e.g. the per-hub price watch list is full).
    event OrderRejected(bytes32 indexed key, string why);
    event LinkMirrored(bytes32 indexed linkKey, uint256 indexed srcChainId, address indexed srcVault);
    event LinkRejected(bytes32 indexed linkKey, string why);
    event LinkedSuccessionProposed(bytes32 indexed srcKey, bytes32 indexed linkKey, uint256 indexed chainId);
}

/// @notice Callback ABI shared by ReflexReactive (encoder) and RegimeOracle (implementer).
///         The first argument is the RVM-id placeholder the network
///         overwrites with the reactive contract's address; encode it as address(0).
interface IRegimeSink {
    function update(
        address rc,
        bytes32 poolId,
        address pool,
        uint256 originChainId,
        uint256 originBlock,
        uint64 seq,
        uint8 regime,
        uint8 prevRegime,
        int256 logitCalm,
        int256 logitVolatile,
        int256 logitToxic
    ) external;
}

/// @notice Numeric codes shared by contracts, scripts, the dashboard and the evidence tool.
library ReflexCodes {
    uint8 internal constant STOP = 0;
    uint8 internal constant TAKE = 1;
    uint8 internal constant TRAIL = 2;
    uint8 internal constant HF_GUARD = 3;
    uint8 internal constant BUY_DIP = 4; // escrow mUSD, buy mETH at/below level
    uint8 internal constant RANGE = 5; // sell mETH when the tick leaves [level, soft]

    uint8 internal constant R_INACTIVE = 1;
    uint8 internal constant R_ALREADY_FIRED = 2;
    uint8 internal constant R_NOT_CROSSED = 3; // transient: RC re-arms
    uint8 internal constant R_SLIPPAGE = 4; // transient: RC re-arms
    uint8 internal constant R_STALE = 5; // wrong origin chain: final
    uint8 internal constant R_TOO_OLD = 6; // cross-chain observation older than maxAge: transient
    uint8 internal constant R_TOXIC_WAIT = 7; // BUY_DIP waits while TOXIC: transient
    uint8 internal constant R_EXPIRED = 8; // past validUntil: closed and refunded, final
    uint8 internal constant R_TWAP = 9; // spot too far from the pool TWAP (manipulation guard): transient
}

library OrderCodes {
    uint8 internal constant DCA = 0;
    uint8 internal constant SPLIT = 1;
    uint8 internal constant DEADMAN = 2;
    uint8 internal constant BREAKER = 3;
    uint8 internal constant RECURRING = 4;
    uint8 internal constant REBALANCE = 5;
    uint8 internal constant DCA_CAPPED = 6;
    uint8 internal constant DEADMAN_LINK = 7;
    uint8 internal constant PRICE_EXIT = 8;
    uint8 internal constant ALLOWANCE = 9;

    uint8 internal constant A_DCA = 0; // also runs DCA_CAPPED
    uint8 internal constant A_SPLIT = 1;
    uint8 internal constant A_ARM = 2;
    uint8 internal constant A_SUCCESSION = 3;
    uint8 internal constant A_FREEZE = 4;
    uint8 internal constant A_UNFREEZE = 5;
    uint8 internal constant A_PAY = 6;
    uint8 internal constant A_REBALANCE = 7;
    uint8 internal constant A_LINKED_SUCCESSION = 8;
    uint8 internal constant A_PRICE_EXIT = 9;
    uint8 internal constant A_PULL = 10; // ALLOWANCE pulled by its spender (not a callback)
}
