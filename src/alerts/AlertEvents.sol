// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Alerts event surface
/// @notice Logs of AlertBook (destination) and AlertsReactive (Reactive Network), the hook ABI,
///         numeric codes, and topic0 constants. test/Alerts.t.sol checks every topic constant
///         against the compiler's `Event.selector`.

/// @notice Logs emitted by AlertBook. AlertsReactive subscribes to every log of a book and
///         rebuilds its alert mirror from these alone.
interface IAlertBookEvents {
    /// @param kind see `AlertCodes` (PRICE_ABOVE, PRICE_BELOW, REGIME_IS, MOVE_BPS)
    /// @param level tick (PRICE_ABOVE, PRICE_BELOW), target regime (REGIME_IS) or move size in
    ///        bps, read as ticks (MOVE_BPS)
    /// @param anchorTick pool tick at creation; the MOVE_BPS reference until the first fire
    /// @param cooldown seconds between two fires of a repeating alert
    /// @param validUntil unix time after which the alert can no longer fire (0 = never)
    /// @param hook contract called on each fire (0 = none)
    event AlertCreated(
        uint256 indexed id,
        address indexed owner,
        uint8 kind,
        int24 level,
        int24 anchorTick,
        bool repeat,
        uint32 cooldown,
        uint64 validUntil,
        address hook,
        bytes32 label
    );
    /// @notice New level and cooldown for an active alert; kind, anchor and options are kept.
    event AlertAmended(uint256 indexed id, int24 level, uint32 cooldown);
    /// @notice Cancelled by its owner.
    event AlertCancelled(uint256 indexed id);
    /// @notice Closed by anyone after `validUntil`, outside a callback.
    event AlertExpired(uint256 indexed id);
    /// @param tick live pool tick when the alert fired (new MOVE_BPS anchor for a repeating alert)
    /// @param regime Nous regime the reactive side reported
    /// @param originBlock origin-chain block of the log that caused the proposal
    event AlertTriggered(
        uint256 indexed id, address indexed owner, uint8 kind, int24 tick, uint8 regime, uint256 originBlock
    );
    /// @param reason see `AlertCodes.S_*`
    event AlertSkipped(uint256 indexed id, uint8 reason);
    /// @notice The hook reverted, ran out of its gas stipend, or has no code. The alert still fired.
    event AlertHookFailed(uint256 indexed id, address indexed hook);
}

/// @notice Logs emitted by AlertsReactive on Reactive Network.
interface IAlertsReactiveEvents {
    event AlertBookAdded(
        uint256 indexed index, uint256 indexed chainId, address book, address pool, address oracle
    );
    /// @param key book index << 128 | alert id
    event AlertMirrored(uint256 indexed key, uint8 kind, int24 level);
    /// @notice The book holds an alert this contract will not watch (book full or bad kind).
    event AlertRejected(uint256 indexed key, string why);
    event AlertProposed(uint256 indexed key, uint256 indexed chainId, int24 tick, uint8 regime);
    /// @notice A transient skip came back; the alert is watched again.
    event AlertRearmed(uint256 indexed key, uint8 reason);
    event AlertRetired(uint256 indexed key);
    /// @notice MAX_FIRES reached in one react(); `waiting` armed alerts are checked on the next log.
    event AlertsDeferred(uint256 indexed book, uint256 waiting);
}

/// @notice Implemented by contracts that want a call when an alert fires.
interface IAlertHook {
    function onAlert(uint256 id, address owner, uint8 kind, int24 tick, uint8 regime) external;
}

/// @notice Alert kinds and skip reasons, shared by both sides and off-chain readers.
library AlertCodes {
    uint8 internal constant PRICE_ABOVE = 0; // tick >= level
    uint8 internal constant PRICE_BELOW = 1; // tick <= level
    uint8 internal constant REGIME_IS = 2; // Nous regime == level
    uint8 internal constant MOVE_BPS = 3; // |tick - anchor| >= level (1 tick ~ 1 bp)

    uint8 internal constant S_INACTIVE = 1; // fired, cancelled or expired before: final
    uint8 internal constant S_EXPIRED = 2; // past validUntil, closed now: final
    uint8 internal constant S_COOLDOWN = 3; // repeating alert fired too recently: transient
    uint8 internal constant S_NOT_MET = 4; // condition no longer holds on this chain: transient

    /// @return true if the reactive side should watch the alert again after `reason`
    function isTransient(uint8 reason) internal pure returns (bool) {
        return reason == S_COOLDOWN || reason == S_NOT_MET;
    }
}

/// @notice topic0 of every Alerts log, as compile-time constants.
library AlertTopics {
    uint256 internal constant ALERT_CREATED =
        uint256(keccak256("AlertCreated(uint256,address,uint8,int24,int24,bool,uint32,uint64,address,bytes32)"));
    uint256 internal constant ALERT_AMENDED = uint256(keccak256("AlertAmended(uint256,int24,uint32)"));
    uint256 internal constant ALERT_CANCELLED = uint256(keccak256("AlertCancelled(uint256)"));
    uint256 internal constant ALERT_EXPIRED = uint256(keccak256("AlertExpired(uint256)"));
    uint256 internal constant ALERT_TRIGGERED =
        uint256(keccak256("AlertTriggered(uint256,address,uint8,int24,uint8,uint256)"));
    uint256 internal constant ALERT_SKIPPED = uint256(keccak256("AlertSkipped(uint256,uint8)"));
    uint256 internal constant ALERT_HOOK_FAILED = uint256(keccak256("AlertHookFailed(uint256,address)"));
    // AlertsReactive
    uint256 internal constant ALERT_BOOK_ADDED =
        uint256(keccak256("AlertBookAdded(uint256,uint256,address,address,address)"));
    uint256 internal constant ALERT_MIRRORED = uint256(keccak256("AlertMirrored(uint256,uint8,int24)"));
    uint256 internal constant ALERT_REJECTED = uint256(keccak256("AlertRejected(uint256,string)"));
    uint256 internal constant ALERT_PROPOSED = uint256(keccak256("AlertProposed(uint256,uint256,int24,uint8)"));
    uint256 internal constant ALERT_REARMED = uint256(keccak256("AlertRearmed(uint256,uint8)"));
    uint256 internal constant ALERT_RETIRED = uint256(keccak256("AlertRetired(uint256)"));
    uint256 internal constant ALERTS_DEFERRED = uint256(keccak256("AlertsDeferred(uint256,uint256)"));
    // Callback selector: AlertsReactive (encoder), AlertBook (implementer)
    bytes4 internal constant FIRE = bytes4(keccak256("fire(address,uint256,int24,uint8,uint256)"));
}
