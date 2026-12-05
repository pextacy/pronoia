// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IThreatFeedEvents } from "./SentinelEvents.sol";

/// @title ThreatFeed
/// @notice Destination-chain list of spender addresses that curators consider malicious. Every
///         flag and clear is a log that SentinelReactive watches; this contract moves no funds
///         and receives no callbacks.
contract ThreatFeed is IThreatFeedEvents {
    /// @notice Lowest and highest accepted severity.
    uint8 public constant MIN_SEVERITY = 1;
    uint8 public constant MAX_SEVERITY = 3;

    /// @notice One flag per spender.
    struct Flag {
        uint8 severity;
        uint64 flaggedAt;
        address curator;
        bytes32 reason;
    }

    /// @notice Manages curators and can clear any flag.
    address public admin;
    /// @notice Accounts allowed to flag spenders.
    mapping(address => bool) public isCurator;

    mapping(address => Flag) internal _flags;
    address[] internal _flagged;
    mapping(address => uint256) internal _flaggedPos; // spender => index + 1 in _flagged

    error NotAdmin();
    error NotCurator();
    error NotAdminOrFlagger();
    error BadSeverity(uint8 severity);
    error BadAddress();
    error AlreadyFlagged(address spender);
    error NotFlagged(address spender);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    constructor() {
        admin = msg.sender;
        emit FeedAdminTransferred(address(0), msg.sender);
    }

    // ================================================================ admin

    /// @notice Add (`enabled` true) or remove a curator.
    function setCurator(address curator, bool enabled) external onlyAdmin {
        if (curator == address(0)) revert BadAddress();
        isCurator[curator] = enabled;
        emit CuratorSet(curator, enabled);
    }

    /// @notice Hand the admin role to `next`.
    function transferAdmin(address next) external onlyAdmin {
        if (next == address(0)) revert BadAddress();
        emit FeedAdminTransferred(admin, next);
        admin = next;
    }

    // ================================================================ curate

    /// @notice Flag `spender`. A flagged spender must be cleared before it can be flagged again.
    /// @param severity 1 (low) to 3 (critical); SentinelReactive acts only at or above its threshold
    /// @param reason short reason code, e.g. "drainer" or a report id
    function flag(address spender, uint8 severity, bytes32 reason) external {
        if (!isCurator[msg.sender]) revert NotCurator();
        if (spender == address(0)) revert BadAddress();
        if (severity < MIN_SEVERITY || severity > MAX_SEVERITY) revert BadSeverity(severity);
        if (_flaggedPos[spender] != 0) revert AlreadyFlagged(spender);
        _flags[spender] = Flag(severity, uint64(block.timestamp), msg.sender, reason);
        _flagged.push(spender);
        _flaggedPos[spender] = _flagged.length;
        emit SpenderFlagged(spender, severity, reason, msg.sender);
    }

    /// @notice Remove the flag on `spender`. Allowed for the admin and for the curator who set it,
    ///         while it is still a curator (a removed, possibly compromised, curator cannot
    ///         unblock its old targets).
    function clear(address spender) external {
        uint256 pos = _flaggedPos[spender];
        if (pos == 0) revert NotFlagged(spender);
        if (msg.sender != admin && (msg.sender != _flags[spender].curator || !isCurator[msg.sender])) {
            revert NotAdminOrFlagger();
        }
        address last = _flagged[_flagged.length - 1];
        _flagged[pos - 1] = last;
        _flaggedPos[last] = pos;
        _flagged.pop();
        delete _flaggedPos[spender];
        delete _flags[spender];
        emit SpenderCleared(spender, msg.sender);
    }

    // ================================================================ views

    /// @notice True while `spender` carries a flag.
    function isFlagged(address spender) external view returns (bool) {
        return _flaggedPos[spender] != 0;
    }

    /// @notice The flag on `spender` (all zero when not flagged).
    function flagOf(address spender) external view returns (Flag memory) {
        return _flags[spender];
    }

    /// @notice Number of flagged spenders.
    function flaggedCount() external view returns (uint256) {
        return _flagged.length;
    }

    /// @notice Flagged spenders, paginated. Order changes when a flag is cleared.
    function flaggedList(uint256 offset, uint256 limit) external view returns (address[] memory list) {
        uint256 len = _flagged.length;
        if (offset >= len) return list;
        uint256 n = len - offset < limit ? len - offset : limit;
        list = new address[](n);
        for (uint256 i; i < n; ++i) list[i] = _flagged[offset + i];
    }
}
