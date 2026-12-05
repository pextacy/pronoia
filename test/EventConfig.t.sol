// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { EventConfig } from "../src/core/EventConfig.sol";
import {
    IPoolEvents,
    IReflexEvents,
    IVaultHubEvents,
    IERC20Events,
    INousEvents,
    IReflexOptionEvents,
    IRegimeOracleEvents,
    INousPushEvents,
    IFeePolicyEvents,
    IPoolFeeEvents,
    IVaultHubOrderEvents,
    IOrdersReactiveEvents,
    IRegimeSink,
    ReflexCodes,
    OrderCodes
} from "../src/core/Events.sol";

/// @notice Every EventConfig topic0 equals the compiler's `Event.selector`, so the hand-written
///         signature strings can never drift from the declarations in Events.sol.
contract EventConfigTest is Test {
    function test_existingTopicsUnchanged() public pure {
        assertEq(EventConfig.SWAP, uint256(IPoolEvents.Swap.selector));
        assertEq(EventConfig.TRIGGER_SET, uint256(IReflexEvents.TriggerSet.selector));
        assertEq(EventConfig.TRIGGER_CANCELLED, uint256(IReflexEvents.TriggerCancelled.selector));
        assertEq(EventConfig.FIRED, uint256(IReflexEvents.Fired.selector));
        assertEq(EventConfig.SKIPPED, uint256(IReflexEvents.Skipped.selector));
        assertEq(EventConfig.VAULT_CREATED, uint256(IVaultHubEvents.VaultCreated.selector));
        assertEq(EventConfig.ORDER_SET, uint256(IVaultHubEvents.OrderSet.selector));
        assertEq(EventConfig.ORDER_CANCELLED, uint256(IVaultHubEvents.OrderCancelled.selector));
        assertEq(EventConfig.PING, uint256(IVaultHubEvents.Ping.selector));
        assertEq(EventConfig.OUTFLOW, uint256(IVaultHubEvents.Outflow.selector));
        assertEq(EventConfig.ORDER_EXECUTED, uint256(IVaultHubEvents.OrderExecuted.selector));
        assertEq(EventConfig.ORDER_SKIPPED, uint256(IVaultHubEvents.OrderSkipped.selector));
        assertEq(EventConfig.TRANSFER, uint256(IERC20Events.Transfer.selector));
        // pinned literal values: subscriptions and off-chain readers filter on these
        assertEq(EventConfig.SWAP, uint256(keccak256("Swap(bytes32,address,int128,int128,uint160,uint128,int24,uint24)")));
        assertEq(
            uint256(INousEvents.RegimeClassified.selector),
            uint256(keccak256("RegimeClassified(uint256,address,uint8,uint8,int256,int256,int256)"))
        );
    }

    function test_reflexOptionTopics() public pure {
        assertEq(EventConfig.BRACKET_LINKED, uint256(IReflexOptionEvents.BracketLinked.selector));
        assertEq(EventConfig.BRACKET_RESOLVED, uint256(IReflexOptionEvents.BracketResolved.selector));
        assertEq(EventConfig.TRIGGER_OPTIONS, uint256(IReflexOptionEvents.TriggerOptions.selector));
        assertEq(EventConfig.TRIGGER_AMENDED, uint256(IReflexOptionEvents.TriggerAmended.selector));
        assertEq(EventConfig.TRIGGER_EXPIRED, uint256(IReflexOptionEvents.TriggerExpired.selector));
        assertEq(EventConfig.LADDER_OPENED, uint256(IReflexOptionEvents.LadderOpened.selector));
        assertEq(EventConfig.FEE_SET, uint256(IReflexOptionEvents.FeeSet.selector));
        assertEq(EventConfig.FEES_WITHDRAWN, uint256(IReflexOptionEvents.FeesWithdrawn.selector));
        assertEq(EventConfig.RESCUED, uint256(IReflexOptionEvents.Rescued.selector));
        assertEq(EventConfig.CROSS_EXECUTED, uint256(IReflexOptionEvents.CrossExecuted.selector));
        assertEq(EventConfig.OPEN_PAUSED, uint256(IReflexOptionEvents.OpenPaused.selector));
        assertEq(EventConfig.GUARDIAN_CHANGED, uint256(IReflexOptionEvents.GuardianChanged.selector));
        assertEq(EventConfig.OWNER_LIMIT_SET, uint256(IReflexOptionEvents.OwnerLimitSet.selector));
    }

    function test_nousTopics() public pure {
        assertEq(EventConfig.REGIME_UPDATED, uint256(IRegimeOracleEvents.RegimeUpdated.selector));
        assertEq(EventConfig.REGIME_UPDATE_IGNORED, uint256(IRegimeOracleEvents.RegimeUpdateIgnored.selector));
        assertEq(EventConfig.ORACLE_SET, uint256(INousPushEvents.OracleSet.selector));
        assertEq(EventConfig.REGIME_PUSHED, uint256(INousPushEvents.RegimePushed.selector));
        assertEq(EventConfig.FEE_SCHEDULE_SET, uint256(IFeePolicyEvents.FeeScheduleSet.selector));
        assertEq(EventConfig.POLICY_ORACLE_SET, uint256(IFeePolicyEvents.PolicyOracleSet.selector));
        assertEq(EventConfig.FEE_POLICY_SET, uint256(IPoolFeeEvents.FeePolicySet.selector));
        assertEq(EventConfig.REGIME_SINK_UPDATE, IRegimeSink.update.selector);
    }

    function test_orderKindTopics() public pure {
        assertEq(EventConfig.INFLOW, uint256(IVaultHubOrderEvents.Inflow.selector));
        assertEq(EventConfig.HOLDINGS, uint256(IVaultHubOrderEvents.Holdings.selector));
        assertEq(EventConfig.ALLOWLIST_UPDATED, uint256(IVaultHubOrderEvents.AllowlistUpdated.selector));
        assertEq(EventConfig.ALLOWLIST_MODE_SET, uint256(IVaultHubOrderEvents.AllowlistModeSet.selector));
        assertEq(EventConfig.ORDER_COMPLETED, uint256(IVaultHubOrderEvents.OrderCompleted.selector));
        assertEq(EventConfig.ORDER_PAUSED, uint256(IVaultHubOrderEvents.OrderPaused.selector));
        assertEq(EventConfig.ORDER_AMENDED, uint256(IVaultHubOrderEvents.OrderAmended.selector));
        assertEq(EventConfig.RECOVERY_SET, uint256(IVaultHubOrderEvents.RecoverySet.selector));
        assertEq(EventConfig.OWNER_RECOVERED, uint256(IVaultHubOrderEvents.OwnerRecovered.selector));
        assertEq(EventConfig.GAS_FEE_SET, uint256(IReflexOptionEvents.GasFeeSet.selector));
        assertEq(EventConfig.GAS_CREDIT, uint256(IReflexOptionEvents.GasCredit.selector));
        assertEq(EventConfig.REBALANCE_WATCH_STARTED, uint256(IOrdersReactiveEvents.RebalanceWatchStarted.selector));
        assertEq(EventConfig.REBALANCE_PROPOSED, uint256(IOrdersReactiveEvents.RebalanceProposed.selector));
        assertEq(EventConfig.ORDER_REJECTED, uint256(IOrdersReactiveEvents.OrderRejected.selector));
        assertEq(EventConfig.LINK_MIRRORED, uint256(IOrdersReactiveEvents.LinkMirrored.selector));
        assertEq(EventConfig.LINK_REJECTED, uint256(IOrdersReactiveEvents.LinkRejected.selector));
        assertEq(EventConfig.LINKED_SUCCESSION_PROPOSED, uint256(IOrdersReactiveEvents.LinkedSuccessionProposed.selector));
    }

    /// @notice No two subscribed topics collide.
    function test_allTopicsDistinct() public pure {
        uint256[50] memory t = [
            EventConfig.SWAP,
            EventConfig.TRIGGER_SET,
            EventConfig.TRIGGER_CANCELLED,
            EventConfig.FIRED,
            EventConfig.SKIPPED,
            EventConfig.VAULT_CREATED,
            EventConfig.ORDER_SET,
            EventConfig.ORDER_CANCELLED,
            EventConfig.PING,
            EventConfig.OUTFLOW,
            EventConfig.ORDER_EXECUTED,
            EventConfig.ORDER_SKIPPED,
            EventConfig.TRANSFER,
            EventConfig.TRIGGER_OPTIONS,
            EventConfig.TRIGGER_AMENDED,
            EventConfig.TRIGGER_EXPIRED,
            EventConfig.BRACKET_LINKED,
            EventConfig.BRACKET_RESOLVED,
            EventConfig.LADDER_OPENED,
            EventConfig.CROSS_EXECUTED,
            EventConfig.OPEN_PAUSED,
            EventConfig.GUARDIAN_CHANGED,
            EventConfig.OWNER_LIMIT_SET,
            EventConfig.FEE_SET,
            EventConfig.FEES_WITHDRAWN,
            EventConfig.RESCUED,
            EventConfig.GAS_FEE_SET,
            EventConfig.GAS_CREDIT,
            EventConfig.REGIME_UPDATED,
            EventConfig.REGIME_UPDATE_IGNORED,
            EventConfig.ORACLE_SET,
            EventConfig.REGIME_PUSHED,
            EventConfig.FEE_SCHEDULE_SET,
            EventConfig.POLICY_ORACLE_SET,
            EventConfig.FEE_POLICY_SET,
            EventConfig.INFLOW,
            EventConfig.HOLDINGS,
            EventConfig.ALLOWLIST_UPDATED,
            EventConfig.ALLOWLIST_MODE_SET,
            EventConfig.ORDER_COMPLETED,
            EventConfig.ORDER_PAUSED,
            EventConfig.ORDER_AMENDED,
            EventConfig.RECOVERY_SET,
            EventConfig.OWNER_RECOVERED,
            EventConfig.REBALANCE_WATCH_STARTED,
            EventConfig.REBALANCE_PROPOSED,
            EventConfig.ORDER_REJECTED,
            EventConfig.LINK_MIRRORED,
            EventConfig.LINK_REJECTED,
            EventConfig.LINKED_SUCCESSION_PROPOSED
        ];
        for (uint256 i; i < t.length; ++i) {
            for (uint256 j = i + 1; j < t.length; ++j) {
                assertTrue(t[i] != t[j], "topic collision");
            }
        }
    }

    /// @notice Kind/action/reason codes match the values the scripts, dashboard and evidence tool
    ///         hardcode (web/app.js ORDER_KIND, ORDER_ACTION, SKIP_REASON).
    function test_codesBackwardCompatible() public pure {
        uint8[6] memory kinds = [ReflexCodes.STOP, ReflexCodes.TAKE, ReflexCodes.TRAIL, ReflexCodes.HF_GUARD, ReflexCodes.BUY_DIP, ReflexCodes.RANGE];
        for (uint256 i; i < kinds.length; ++i) assertEq(kinds[i], i, "trigger kind");
        uint8[8] memory reasons = [
            ReflexCodes.R_INACTIVE,
            ReflexCodes.R_ALREADY_FIRED,
            ReflexCodes.R_NOT_CROSSED,
            ReflexCodes.R_SLIPPAGE,
            ReflexCodes.R_STALE,
            ReflexCodes.R_TOO_OLD,
            ReflexCodes.R_TOXIC_WAIT,
            ReflexCodes.R_EXPIRED
        ];
        for (uint256 i; i < reasons.length; ++i) assertEq(reasons[i], i + 1, "skip reason");
        uint8[10] memory orderKinds = [
            OrderCodes.DCA,
            OrderCodes.SPLIT,
            OrderCodes.DEADMAN,
            OrderCodes.BREAKER,
            OrderCodes.RECURRING,
            OrderCodes.REBALANCE,
            OrderCodes.DCA_CAPPED,
            OrderCodes.DEADMAN_LINK,
            OrderCodes.PRICE_EXIT,
            OrderCodes.ALLOWANCE
        ];
        for (uint256 i; i < orderKinds.length; ++i) assertEq(orderKinds[i], i, "order kind");
        uint8[11] memory actions = [
            OrderCodes.A_DCA,
            OrderCodes.A_SPLIT,
            OrderCodes.A_ARM,
            OrderCodes.A_SUCCESSION,
            OrderCodes.A_FREEZE,
            OrderCodes.A_UNFREEZE,
            OrderCodes.A_PAY,
            OrderCodes.A_REBALANCE,
            OrderCodes.A_LINKED_SUCCESSION,
            OrderCodes.A_PRICE_EXIT,
            OrderCodes.A_PULL
        ];
        for (uint256 i; i < actions.length; ++i) assertEq(actions[i], i, "order action");
    }
}
