// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title EventConfig
/// @notice topic0 of every log Pronoia's reactive contracts subscribe to, as compile-time
///         constants. Each one must equal the matching `Event.selector` in `Events.sol`
///         (checked by the test suite), so the two can never drift silently.
library EventConfig {
    // Uniswap v4-shaped pool
    uint256 internal constant SWAP =
        uint256(keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)"));
    // ReflexExecutor
    uint256 internal constant TRIGGER_SET =
        uint256(keccak256("TriggerSet(uint256,address,uint8,int24,int24,uint24,uint8,int24)"));
    uint256 internal constant TRIGGER_CANCELLED = uint256(keccak256("TriggerCancelled(uint256)"));
    uint256 internal constant FIRED = uint256(keccak256("Fired(uint256,uint8,int24,int24,uint256,bool)"));
    uint256 internal constant SKIPPED = uint256(keccak256("Skipped(uint256,uint8)"));
    // VaultHub
    uint256 internal constant VAULT_CREATED = uint256(keccak256("VaultCreated(address,address)"));
    uint256 internal constant ORDER_SET = uint256(keccak256("OrderSet(address,uint256,uint8,bytes)"));
    uint256 internal constant ORDER_CANCELLED = uint256(keccak256("OrderCancelled(address,uint256)"));
    uint256 internal constant PING = uint256(keccak256("Ping(address,uint256)"));
    uint256 internal constant OUTFLOW = uint256(keccak256("Outflow(address,address,uint256,uint256)"));
    uint256 internal constant ORDER_EXECUTED = uint256(keccak256("OrderExecuted(address,uint256,uint8,uint256)"));
    uint256 internal constant ORDER_SKIPPED = uint256(keccak256("OrderSkipped(address,uint256,uint8,bytes)"));
    // ERC-20
    uint256 internal constant TRANSFER = uint256(keccak256("Transfer(address,address,uint256)"));
    // Reactive Network cron (legacy system contract)
    address internal constant CRON_SOURCE = 0x0000000000000000000000000000000000fffFfF;
    uint256 internal constant CRON10 = 0x04463f7c1651e6b9774d7f85c85bb94654e3c46ca79b0c16fb16d4183307b687;
    uint256 internal constant CRON100 = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    uint256 internal constant CRON1000 = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;

    // ReflexExecutor: options and administration
    uint256 internal constant TRIGGER_OPTIONS =
        uint256(keccak256("TriggerOptions(uint256,uint8,uint32,uint64,uint32)"));
    uint256 internal constant TRIGGER_AMENDED =
        uint256(keccak256("TriggerAmended(uint256,int24,int24,uint24,uint8,uint16)"));
    uint256 internal constant TRIGGER_EXPIRED = uint256(keccak256("TriggerExpired(uint256)"));
    uint256 internal constant BRACKET_LINKED =
        uint256(keccak256("BracketLinked(uint256,uint256,address,uint128)"));
    uint256 internal constant BRACKET_RESOLVED = uint256(keccak256("BracketResolved(uint256,uint256)"));
    uint256 internal constant LADDER_OPENED = uint256(keccak256("LadderOpened(uint256,uint256,address,uint128)"));
    uint256 internal constant CROSS_EXECUTED =
        uint256(keccak256("CrossExecuted(uint256,uint256,uint256,uint256,uint256)"));
    uint256 internal constant OPEN_PAUSED = uint256(keccak256("OpenPaused(bool,address)"));
    uint256 internal constant GUARDIAN_CHANGED = uint256(keccak256("GuardianChanged(address,address)"));
    uint256 internal constant OWNER_LIMIT_SET = uint256(keccak256("OwnerLimitSet(uint16)"));
    uint256 internal constant FEE_SET = uint256(keccak256("FeeSet(uint16,address)"));
    uint256 internal constant FEES_WITHDRAWN = uint256(keccak256("FeesWithdrawn(address,address,uint256)"));
    uint256 internal constant RESCUED = uint256(keccak256("Rescued(address,address,uint256)"));
    uint256 internal constant GAS_FEE_SET = uint256(keccak256("GasFeeSet(uint256)"));
    uint256 internal constant GAS_CREDIT = uint256(keccak256("GasCredit(address,int256,uint256)"));
    // RegimeOracle
    uint256 internal constant REGIME_UPDATED = uint256(
        keccak256("RegimeUpdated(bytes32,uint256,address,uint8,uint8,int256,int256,int256,uint64,uint256)")
    );
    uint256 internal constant REGIME_UPDATE_IGNORED = uint256(keccak256("RegimeUpdateIgnored(bytes32,uint64,uint64)"));
    // ReflexReactive (Reactive Network side)
    uint256 internal constant ORACLE_SET = uint256(keccak256("OracleSet(uint256,address)"));
    uint256 internal constant REGIME_PUSHED = uint256(keccak256("RegimePushed(uint256,bytes32,uint8,uint8,uint64)"));
    // NousFeePolicy / PronoiaPool
    uint256 internal constant FEE_SCHEDULE_SET =
        uint256(keccak256("FeeScheduleSet(uint24,uint24,uint24,uint24,uint32)"));
    uint256 internal constant POLICY_ORACLE_SET = uint256(keccak256("PolicyOracleSet(address)"));
    uint256 internal constant FEE_POLICY_SET = uint256(keccak256("FeePolicySet(address)"));
    // VaultHub: balances, allowlist, order lifecycle, recovery
    uint256 internal constant INFLOW = uint256(keccak256("Inflow(address,address,address,uint256,uint256)"));
    uint256 internal constant HOLDINGS = uint256(keccak256("Holdings(address,uint256,uint256,uint256)"));
    uint256 internal constant ALLOWLIST_UPDATED = uint256(keccak256("AllowlistUpdated(address,address,bool,uint256)"));
    uint256 internal constant ALLOWLIST_MODE_SET = uint256(keccak256("AllowlistModeSet(address,bool,uint256)"));
    uint256 internal constant ORDER_COMPLETED = uint256(keccak256("OrderCompleted(address,uint256,uint32,uint256)"));
    uint256 internal constant ORDER_PAUSED = uint256(keccak256("OrderPaused(address,uint256,bool)"));
    uint256 internal constant ORDER_AMENDED = uint256(keccak256("OrderAmended(address,uint256,bytes)"));
    uint256 internal constant RECOVERY_SET = uint256(keccak256("RecoverySet(address,address,uint32)"));
    uint256 internal constant OWNER_RECOVERED = uint256(keccak256("OwnerRecovered(address,address,address)"));
    // OrdersReactive (Reactive Network side)
    uint256 internal constant REBALANCE_WATCH_STARTED = uint256(keccak256("RebalanceWatchStarted(uint256,address)"));
    uint256 internal constant REBALANCE_PROPOSED = uint256(keccak256("RebalanceProposed(bytes32,uint256,uint256)"));
    uint256 internal constant ORDER_REJECTED = uint256(keccak256("OrderRejected(bytes32,string)"));
    uint256 internal constant LINK_MIRRORED = uint256(keccak256("LinkMirrored(bytes32,uint256,address)"));
    uint256 internal constant LINK_REJECTED = uint256(keccak256("LinkRejected(bytes32,string)"));
    uint256 internal constant LINKED_SUCCESSION_PROPOSED =
        uint256(keccak256("LinkedSuccessionProposed(bytes32,bytes32,uint256)"));
    // Callback selector shared by ReflexReactive (encoder) and RegimeOracle (implementer)
    bytes4 internal constant REGIME_SINK_UPDATE =
        bytes4(keccak256("update(address,bytes32,address,uint256,uint256,uint64,uint8,uint8,int256,int256,int256)"));
}
