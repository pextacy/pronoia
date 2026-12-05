// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IERC20 } from "../mocks/MockToken.sol";
import { IGuardedAllowanceEvents, ISentinelGuard } from "./SentinelEvents.sol";

/// @title GuardedAllowance
/// @notice Destination half of Sentinel. A user approves this contract on an ERC-20 once, then
///         gives each spender a capped, renewing, expiring allowance here instead of a raw
///         ERC-20 approval. SentinelReactive blocks a spender on every chain as soon as a
///         ThreatFeed flags it; while blocked it cannot spend and cannot receive new grants.
/// @dev    A block only stops spending through this contract. Raw ERC-20 approvals the user gave
///         elsewhere are out of its reach.
contract GuardedAllowance is AbstractCallback, IGuardedAllowanceEvents, ISentinelGuard {
    /// @notice Cap on live grants per owner; bounds `revokeAll` and the views.
    uint256 public constant MAX_GRANTS_PER_OWNER = 64;

    /// @notice One allowance of a spender on an owner's token.
    struct Grant {
        uint128 capPerPeriod;
        uint128 spentInWindow;
        uint32 period; // seconds
        uint64 validUntil; // 0 = no expiry
        uint64 windowStart;
        address token;
        address spender;
    }

    /// @notice A grant as returned by `grantsOf`.
    struct GrantView {
        address token;
        address spender;
        uint128 capPerPeriod;
        uint32 period;
        uint64 validUntil;
        uint256 remaining;
    }

    /// @notice Block state of a spender on this chain.
    struct BlockInfo {
        bool blocked;
        uint8 severity;
        uint64 flagChainId;
        uint64 blockedAt;
    }

    /// @notice Can lift a block by hand (after a false positive) and hand over the role.
    address public admin;
    /// @notice Number of spenders blocked right now.
    uint256 public blockedCount;

    mapping(bytes32 => Grant) internal _grants; // keccak(owner, token, spender)
    mapping(address => bytes32[]) internal _ownerGrants;
    mapping(bytes32 => uint256) internal _grantPos; // key => index + 1 in _ownerGrants[owner]
    mapping(address => BlockInfo) internal _blocks;

    error NotAdmin();
    error BadParams();
    error SpenderIsBlocked(address spender);
    error NoGrant();
    error GrantExpired(uint64 validUntil);
    error CapExceeded(uint256 requested, uint256 remaining);
    error TooManyGrants(uint256 max);
    error TokenTransferFailed();
    error NotBlocked(address spender);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    /// @param callbackProxy_ Reactive Network callback proxy on this chain
    /// @param reactive_ the SentinelReactive contract allowed to send callbacks
    constructor(IPayable callbackProxy_, address reactive_) payable AbstractCallback(callbackProxy_, reactive_) {
        admin = msg.sender;
        emit GuardAdminTransferred(address(0), msg.sender);
    }

    // ================================================================ owner

    /// @notice Let `spender` move up to `capPerPeriod` of your `token` per `period` seconds until
    ///         `validUntil` (0 = no expiry). Replaces an existing grant and starts a new window.
    ///         This contract needs an ERC-20 approval from you on `token`.
    function grant(IERC20 token, address spender, uint128 capPerPeriod, uint32 period, uint64 validUntil) external {
        if (
            address(token) == address(0) || spender == address(0) || capPerPeriod == 0 || period == 0
                || (validUntil != 0 && validUntil <= block.timestamp)
        ) revert BadParams();
        if (_blocks[spender].blocked) revert SpenderIsBlocked(spender);
        bytes32 key = _key(msg.sender, address(token), spender);
        if (_grantPos[key] == 0) {
            bytes32[] storage list = _ownerGrants[msg.sender];
            if (list.length >= MAX_GRANTS_PER_OWNER) revert TooManyGrants(MAX_GRANTS_PER_OWNER);
            list.push(key);
            _grantPos[key] = list.length;
        }
        _grants[key] =
            Grant(capPerPeriod, 0, period, validUntil, uint64(block.timestamp), address(token), spender);
        emit AllowanceGranted(msg.sender, address(token), spender, capPerPeriod, period, validUntil);
    }

    /// @notice Remove the grant of `spender` on your `token`.
    function revoke(IERC20 token, address spender) external {
        bytes32 key = _key(msg.sender, address(token), spender);
        if (_grantPos[key] == 0) revert NoGrant();
        _remove(msg.sender, key);
    }

    /// @notice Remove up to `max` of your grants, newest first.
    /// @return n number of grants removed
    function revokeAll(uint256 max) external returns (uint256 n) {
        bytes32[] storage list = _ownerGrants[msg.sender];
        while (list.length > 0 && n < max) {
            _remove(msg.sender, list[list.length - 1]);
            ++n;
        }
    }

    // ================================================================ spender

    /// @notice Move `amount` of `owner`'s `token` to `to`, within the caller's remaining cap for
    ///         the current window.
    function spend(address owner, IERC20 token, address to, uint256 amount) external {
        if (_blocks[msg.sender].blocked) revert SpenderIsBlocked(msg.sender);
        bytes32 key = _key(owner, address(token), msg.sender);
        if (_grantPos[key] == 0) revert NoGrant();
        Grant storage g = _grants[key];
        if (g.validUntil != 0 && block.timestamp > g.validUntil) revert GrantExpired(g.validUntil);
        _roll(g);
        uint256 left = uint256(g.capPerPeriod) - g.spentInWindow;
        if (amount > left) revert CapExceeded(amount, left);
        g.spentInWindow += uint128(amount);
        if (!token.transferFrom(owner, to, amount)) revert TokenTransferFailed();
        emit AllowanceSpent(owner, address(token), msg.sender, to, amount, left - amount);
    }

    // ================================================================ admin

    /// @notice Lift a block by hand. SentinelReactive is not told; a flag from another feed, or a
    ///         new flag after the current one is cleared, blocks again.
    function adminUnblock(address spender) external onlyAdmin {
        if (!_blocks[spender].blocked) revert NotBlocked(spender);
        _unblock(spender, msg.sender);
    }

    /// @notice Hand the admin role to `next`.
    function transferAdmin(address next) external onlyAdmin {
        if (next == address(0)) revert BadParams();
        emit GuardAdminTransferred(admin, next);
        admin = next;
    }

    // ================================================================ callbacks

    /// @notice Called through the callback proxy by SentinelReactive when a feed flags `spender`.
    ///         Repeats are no-ops.
    /// @param rc injected by the network: the reactive contract that requested the callback
    /// @param flagChainId chain of the ThreatFeed that flagged the spender
    function blockSpender(address rc, address spender, uint256 flagChainId, uint8 severity)
        external
        onlyServiceProvider
        onlyCallbackSender(rc)
    {
        BlockInfo storage b = _blocks[spender];
        if (b.blocked) return;
        (b.blocked, b.severity, b.flagChainId, b.blockedAt) =
            (true, severity, uint64(flagChainId), uint64(block.timestamp));
        ++blockedCount;
        emit SpenderBlocked(spender, flagChainId, severity);
    }

    /// @notice Called through the callback proxy by SentinelReactive when every flag on
    ///         `spender` is cleared. A no-op if the spender is not blocked.
    /// @param rc injected by the network: the reactive contract that requested the callback
    function unblockSpender(address rc, address spender) external onlyServiceProvider onlyCallbackSender(rc) {
        if (_blocks[spender].blocked) _unblock(spender, rc);
    }

    /// @notice Settles outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }

    // ================================================================ views

    /// @notice True while `spender` is blocked on this chain.
    function isBlocked(address spender) external view returns (bool) {
        return _blocks[spender].blocked;
    }

    /// @notice Block details of `spender` (all zero when never blocked).
    function blockOf(address spender) external view returns (BlockInfo memory) {
        return _blocks[spender];
    }

    /// @notice Raw grant of `spender` on `owner`'s `token` (all zero when none).
    function grantOf(address owner, address token, address spender) external view returns (Grant memory) {
        return _grants[_key(owner, token, spender)];
    }

    /// @notice What `spender` can still move of `owner`'s `token` right now. 0 when blocked,
    ///         expired or without a grant.
    function remaining(address owner, address token, address spender) public view returns (uint256) {
        bytes32 key = _key(owner, token, spender);
        if (_grantPos[key] == 0 || _blocks[spender].blocked) return 0;
        return _remaining(_grants[key]);
    }

    /// @notice Number of live grants of `owner`.
    function grantCount(address owner) external view returns (uint256) {
        return _ownerGrants[owner].length;
    }

    /// @notice Grants of `owner`, paginated. Order changes when a grant is revoked.
    function grantsOf(address owner, uint256 offset, uint256 limit) external view returns (GrantView[] memory out) {
        bytes32[] storage list = _ownerGrants[owner];
        uint256 len = list.length;
        if (offset >= len) return out;
        uint256 n = len - offset < limit ? len - offset : limit;
        out = new GrantView[](n);
        for (uint256 i; i < n; ++i) {
            Grant storage g = _grants[list[offset + i]];
            out[i] = GrantView(
                g.token,
                g.spender,
                g.capPerPeriod,
                g.period,
                g.validUntil,
                _blocks[g.spender].blocked ? 0 : _remaining(g)
            );
        }
    }

    // ================================================================ internals

    function _key(address owner, address token, address spender) internal pure returns (bytes32) {
        return keccak256(abi.encode(owner, token, spender));
    }

    /// @dev Windows are fixed `period`-long slices starting at the grant time.
    function _roll(Grant storage g) internal {
        uint256 start = g.windowStart;
        if (block.timestamp < start + g.period) return;
        g.windowStart = uint64(start + (block.timestamp - start) / g.period * g.period);
        g.spentInWindow = 0;
    }

    function _remaining(Grant storage g) internal view returns (uint256) {
        if (g.validUntil != 0 && block.timestamp > g.validUntil) return 0;
        if (block.timestamp >= uint256(g.windowStart) + g.period) return g.capPerPeriod;
        return uint256(g.capPerPeriod) - g.spentInWindow;
    }

    function _remove(address owner, bytes32 key) internal {
        Grant storage g = _grants[key];
        emit AllowanceRevoked(owner, g.token, g.spender);
        bytes32[] storage list = _ownerGrants[owner];
        uint256 pos = _grantPos[key];
        bytes32 last = list[list.length - 1];
        list[pos - 1] = last;
        _grantPos[last] = pos;
        list.pop();
        delete _grantPos[key];
        delete _grants[key];
    }

    function _unblock(address spender, address by) internal {
        delete _blocks[spender];
        --blockedCount;
        emit SpenderUnblocked(spender, by);
    }
}
