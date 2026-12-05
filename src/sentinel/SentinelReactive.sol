// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { PronoiaReactive } from "../core/PronoiaReactive.sol";
import { ISentinelEvents, ISentinelGuard, SentinelTopics as T } from "./SentinelEvents.sol";

/// @title SentinelReactive
/// @notice Reactive contract for Sentinel. Watches every registered ThreatFeed and, when a feed
///         flags a spender at or above `minSeverity`, asks every registered GuardedAllowance on
///         every chain to block it. A flag seen on one chain therefore blocks on all of them.
///         When every feed that flagged the spender has cleared it, every guard is told to
///         unblock. A flag from a feed that was not yet flagging the spender is broadcast even
///         if the spender is already blocked, so a guard whose admin lifted the block by hand is
///         brought back in line; a redelivered flag (same feed) is not.
/// @dev    Guards added later only see broadcasts made after they were added; the owner can
///         `resend` the current state of a spender to bring them in line.
contract SentinelReactive is PronoiaReactive, ISentinelEvents {
    /// @notice Cap on registered guards, so one react() requests at most this many callbacks.
    uint256 public constant MAX_GUARDS = 8;
    /// @notice Cap on registered feeds (one bit each in `Threat.feedMask`).
    uint256 public constant MAX_FEEDS = 8;
    /// @notice Gas limit of every block and unblock callback.
    uint64 public constant CALLBACK_GAS = 200_000;

    /// @notice A watched contract on a destination chain.
    struct Endpoint {
        uint256 chainId;
        address target;
    }

    /// @notice What this contract knows about a spender.
    struct Threat {
        uint8 feedMask; // bit i set while feed i flags it at or above minSeverity (when flagged)
        bool blocked;
        uint8 severity; // severity of the flag that caused the current block
        uint64 originChainId; // chain of that flag
        uint32 flags; // feed flags seen at or above minSeverity, all time
    }

    /// @notice Flags below this severity are ignored (1..3, default 2).
    uint8 public minSeverity = 2;
    /// @notice Number of spenders blocked right now.
    uint256 public blockedCount;
    /// @notice Number of broadcasts (block or unblock) made so far.
    uint256 public broadcastCount;

    Endpoint[] internal _feeds;
    Endpoint[] internal _guards;
    mapping(bytes32 => uint256) internal _feedIndex; // keccak(chainId, feed) => index + 1
    mapping(bytes32 => bool) internal _isGuard; // keccak(chainId, guard)
    mapping(address => Threat) internal _threats;

    error BadSeverity(uint8 severity);
    error BadAddress();
    error Duplicate();
    error TooMany(uint256 max);

    constructor() payable { }

    // ================================================================ admin

    /// @notice Watch the ThreatFeed `feed` on `chainId` (its SpenderFlagged and SpenderCleared logs).
    function addFeed(uint256 chainId, address feed) external onlyOwner {
        if (feed == address(0)) revert BadAddress();
        bytes32 k = keccak256(abi.encode(chainId, feed));
        if (_feedIndex[k] != 0) revert Duplicate();
        if (_feeds.length >= MAX_FEEDS) revert TooMany(MAX_FEEDS);
        _feeds.push(Endpoint(chainId, feed));
        _feedIndex[k] = _feeds.length;
        _subscribe(chainId, feed, T.SPENDER_FLAGGED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        _subscribe(chainId, feed, T.SPENDER_CLEARED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit FeedAdded(chainId, feed);
    }

    /// @notice Send future block and unblock callbacks to the GuardedAllowance `guard` on `chainId`.
    function addGuard(uint256 chainId, address guard) external onlyOwner {
        if (guard == address(0)) revert BadAddress();
        bytes32 k = keccak256(abi.encode(chainId, guard));
        if (_isGuard[k]) revert Duplicate();
        if (_guards.length >= MAX_GUARDS) revert TooMany(MAX_GUARDS);
        _guards.push(Endpoint(chainId, guard));
        _isGuard[k] = true;
        emit GuardAdded(chainId, guard);
    }

    /// @notice Flags below `severity` are ignored from now on. Existing blocks stay.
    function setMinSeverity(uint8 severity) external onlyOwner {
        if (severity < 1 || severity > 3) revert BadSeverity(severity);
        minSeverity = severity;
        emit MinSeveritySet(severity);
    }

    /// @notice Broadcast the current state of `spender` (blocked or not) to every guard again.
    ///         Use after adding a guard, or if a callback was lost.
    function resend(address spender) external onlyOwner {
        Threat storage t = _threats[spender];
        _broadcast(spender, t.blocked, t.originChainId, t.severity);
    }

    // ================================================================ views

    /// @notice Number of watched feeds.
    function feedCount() external view returns (uint256) {
        return _feeds.length;
    }

    /// @notice Number of guards that receive callbacks.
    function guardCount() external view returns (uint256) {
        return _guards.length;
    }

    /// @notice Feed `i`.
    function feedAt(uint256 i) external view returns (Endpoint memory) {
        return _feeds[i];
    }

    /// @notice Guard `i`.
    function guardAt(uint256 i) external view returns (Endpoint memory) {
        return _guards[i];
    }

    /// @notice What this contract knows about `spender`.
    function threatOf(address spender) external view returns (Threat memory) {
        return _threats[spender];
    }

    /// @notice True while this contract considers `spender` blocked.
    function isBlocked(address spender) external view returns (bool) {
        return _threats[spender].blocked;
    }

    // ================================================================ react

    /// @notice Entry point: the system contract delivers every subscribed log here.
    function react(LogRecord calldata log) external onlySystem {
        _checkFunding();
        uint256 fi = _feedIndex[keccak256(abi.encode(log.chainId, log.contractAddress))];
        if (fi == 0) return;
        address spender = address(uint160(log.topic1));
        uint8 bit = uint8(1 << (fi - 1));
        if (log.topic0 == T.SPENDER_FLAGGED) {
            (uint8 severity,) = abi.decode(log.data, (uint8, bytes32));
            _onFlag(spender, bit, log.chainId, severity);
        } else if (log.topic0 == T.SPENDER_CLEARED) {
            _onClear(spender, bit, log.chainId);
        }
    }

    // ================================================================ internals

    function _onFlag(address spender, uint8 bit, uint256 chainId, uint8 severity) internal {
        if (severity < minSeverity) {
            emit SignalIgnored(spender, chainId, severity, T.IGNORED_LOW_SEVERITY);
            return;
        }
        Threat storage t = _threats[spender];
        if (t.feedMask & bit != 0) {
            emit SignalIgnored(spender, chainId, severity, T.IGNORED_ALREADY_BLOCKED); // redelivery
            return;
        }
        t.feedMask |= bit;
        t.flags += 1;
        if (!t.blocked) {
            (t.blocked, t.severity, t.originChainId) = (true, severity, uint64(chainId));
            ++blockedCount;
        }
        _broadcast(spender, true, chainId, severity);
    }

    function _onClear(address spender, uint8 bit, uint256 chainId) internal {
        Threat storage t = _threats[spender];
        if (t.feedMask & bit == 0) {
            emit SignalIgnored(spender, chainId, 0, T.IGNORED_NOT_TRACKED);
            return;
        }
        t.feedMask &= ~bit;
        if (t.feedMask != 0) {
            emit SignalIgnored(spender, chainId, 0, T.IGNORED_STILL_FLAGGED);
            return;
        }
        (t.blocked, t.severity, t.originChainId) = (false, 0, 0);
        --blockedCount;
        _broadcast(spender, false, chainId, 0);
    }

    /// @dev One callback per guard, at most MAX_GUARDS.
    function _broadcast(address spender, bool blocked, uint256 chainId, uint8 severity) internal {
        bytes memory payload = blocked
            ? abi.encodeCall(ISentinelGuard.blockSpender, (address(0), spender, chainId, severity))
            : abi.encodeCall(ISentinelGuard.unblockSpender, (address(0), spender));
        uint256 n = _guards.length;
        for (uint256 i; i < n; ++i) {
            Endpoint storage g = _guards[i];
            _callback(g.chainId, g.target, CALLBACK_GAS, payload);
        }
        ++broadcastCount;
        emit SpenderBroadcast(spender, blocked, chainId, severity, n);
    }
}
