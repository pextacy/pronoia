// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Sentinel event surface
/// @notice Events of the Sentinel module (ThreatFeed, GuardedAllowance, SentinelReactive), the
///         callback interface SentinelReactive calls on every guard, and the topic0 constants
///         the reactive side subscribes to. The test suite checks each constant against the
///         compiler's `Event.selector`.

/// @notice Events of ThreatFeed (destination chains).
interface IThreatFeedEvents {
    /// @notice `curator` flagged `spender`. `severity` is 1 (low) to 3 (critical).
    event SpenderFlagged(address indexed spender, uint8 severity, bytes32 reason, address indexed curator);
    /// @notice A flag was removed by the admin or by the curator who set it.
    event SpenderCleared(address indexed spender, address indexed by);
    /// @notice `curator` was added (`enabled` true) or removed.
    event CuratorSet(address indexed curator, bool enabled);
    /// @notice The feed admin changed.
    event FeedAdminTransferred(address indexed previous, address indexed next);
}

/// @notice Events of GuardedAllowance (destination chains).
interface IGuardedAllowanceEvents {
    /// @notice `owner` set (or replaced) the allowance of `spender` on `token`.
    event AllowanceGranted(
        address indexed owner,
        address indexed token,
        address indexed spender,
        uint128 capPerPeriod,
        uint32 period,
        uint64 validUntil
    );
    /// @notice An allowance was removed by its owner.
    event AllowanceRevoked(address indexed owner, address indexed token, address indexed spender);
    /// @notice `spender` moved `amount` of `owner`'s `token` to `to`; `remaining` is left in this window.
    event AllowanceSpent(
        address indexed owner, address indexed token, address indexed spender, address to, uint256 amount, uint256 remaining
    );
    /// @notice `spender` is blocked on this chain after a flag seen on `flagChainId`.
    event SpenderBlocked(address indexed spender, uint256 indexed flagChainId, uint8 severity);
    /// @notice `spender` is no longer blocked. `by` is the reactive contract or the admin.
    event SpenderUnblocked(address indexed spender, address indexed by);
    /// @notice The guard admin changed.
    event GuardAdminTransferred(address indexed previous, address indexed next);
}

/// @notice Events of SentinelReactive (Reactive Network).
interface ISentinelEvents {
    /// @notice A ThreatFeed on `chainId` is now watched.
    event FeedAdded(uint256 indexed chainId, address indexed feed);
    /// @notice A GuardedAllowance on `chainId` now receives block and unblock callbacks.
    event GuardAdded(uint256 indexed chainId, address indexed guard);
    /// @notice Flags below `minSeverity` are ignored.
    event MinSeveritySet(uint8 minSeverity);
    /// @notice Callbacks were requested to every guard: block (`blocked` true) or unblock.
    /// @param originChainId chain of the feed log behind the broadcast (0 when an owner resends an unblock)
    /// @param guards number of callbacks requested
    event SpenderBroadcast(
        address indexed spender, bool indexed blocked, uint256 indexed originChainId, uint8 severity, uint256 guards
    );
    /// @notice A feed log caused no broadcast; `reason` is one of the SentinelTopics.IGNORED_* codes.
    event SignalIgnored(address indexed spender, uint256 indexed originChainId, uint8 severity, uint8 reason);
}

/// @notice Callbacks SentinelReactive sends to every registered guard. The first argument is the
///         address placeholder the network overwrites with the reactive contract's address.
interface ISentinelGuard {
    /// @notice Block `spender` on this chain.
    function blockSpender(address rc, address spender, uint256 flagChainId, uint8 severity) external;
    /// @notice Lift the block on `spender` on this chain.
    function unblockSpender(address rc, address spender) external;
}

/// @notice topic0 values SentinelReactive subscribes to, and its `SignalIgnored` reason codes.
library SentinelTopics {
    uint256 internal constant SPENDER_FLAGGED = uint256(keccak256("SpenderFlagged(address,uint8,bytes32,address)"));
    uint256 internal constant SPENDER_CLEARED = uint256(keccak256("SpenderCleared(address,address)"));

    /// @notice Flag severity was below `minSeverity`.
    uint8 internal constant IGNORED_LOW_SEVERITY = 1;
    /// @notice Spender was already blocked; the flag is recorded but not re-broadcast.
    uint8 internal constant IGNORED_ALREADY_BLOCKED = 2;
    /// @notice Clear of a flag this contract never acted on (low severity, or unknown).
    uint8 internal constant IGNORED_NOT_TRACKED = 3;
    /// @notice Clear on one feed while another feed still flags the spender.
    uint8 internal constant IGNORED_STILL_FLAGGED = 4;
}
