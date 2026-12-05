// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PronoiaPool } from "../mocks/PronoiaPool.sol";
import { IAlertBookEvents, IAlertHook, AlertCodes as C } from "./AlertEvents.sol";

/// @title AlertBook
/// @notice Destination half of Alerts, one per chain. Users register alerts on this chain's
///         PronoiaPool here; the logs this contract emits are the only configuration
///         AlertsReactive sees. When the reactive side decides an alert's condition holds it
///         calls `fire` through the callback proxy, and this contract re-checks the alert
///         against its own state and the live pool tick before emitting `AlertTriggered`
///         (REGIME_IS uses the regime passed by AlertsReactive, the only allowed caller).
///         No funds move. A fire may also call an owner-chosen hook with a fixed gas stipend;
///         a failing hook never blocks the alert.
/// @dev    Kinds: PRICE_ABOVE (tick >= level), PRICE_BELOW (tick <= level), REGIME_IS (Nous
///         regime == level), MOVE_BPS (|tick - anchor| >= level, 1 tick ~ 1 bp; the anchor is
///         the tick at creation, then the tick at the last fire).
contract AlertBook is AbstractCallback, IAlertBookEvents {
    uint8 public constant PRICE_ABOVE = C.PRICE_ABOVE;
    uint8 public constant PRICE_BELOW = C.PRICE_BELOW;
    uint8 public constant REGIME_IS = C.REGIME_IS;
    uint8 public constant MOVE_BPS = C.MOVE_BPS;

    uint8 public constant ACTIVE = 1;
    uint8 public constant FIRED = 2; // one-shot alert done
    uint8 public constant CANCELLED = 3;
    uint8 public constant EXPIRED = 4;

    /// @notice Most active alerts one owner may hold.
    uint256 public constant MAX_PER_OWNER = 32;
    /// @notice Gas given to a hook call. A hook that reverts or runs out is reported and skipped.
    uint256 public constant HOOK_GAS = 60_000;
    /// @notice Longest move a MOVE_BPS alert may ask for (ticks ~ bps).
    int24 public constant MAX_MOVE = 100_000;

    struct Alert {
        address owner;
        uint8 kind;
        uint8 status;
        bool repeat;
        int24 level;
        int24 anchor;
        uint32 cooldown;
        uint32 fireCount;
        uint64 validUntil;
        uint64 lastFireAt;
        address hook;
        bytes32 label;
    }

    PronoiaPool public immutable pool;

    uint256 public alertCount;
    mapping(uint256 => Alert) internal _alerts;
    mapping(address => uint256[]) internal _ownerActive;
    mapping(uint256 => uint256) internal _ownerPos; // id => index + 1 in _ownerActive[owner]

    error BadAlert();
    error AlertCapReached(uint256 max);
    error NotAlertOwner();
    error AlertNotActive();
    error AlertNotExpired();

    /// @param callbackProxy_ Reactive Network callback proxy on this chain
    /// @param reactive_ AlertsReactive, the only contract allowed to call `fire`
    /// @param pool_ pool whose tick the price alerts watch
    constructor(IPayable callbackProxy_, address reactive_, PronoiaPool pool_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        pool = pool_;
    }

    // ================================================================ manage

    /// @notice Register an alert.
    /// @param kind see `AlertCodes`
    /// @param level tick (PRICE_*), target regime 0..2 (REGIME_IS) or move size in bps (MOVE_BPS)
    /// @param repeat re-arm after each fire instead of closing
    /// @param cooldown seconds between two fires of a repeating alert (ignored for one-shots)
    /// @param validUntil unix time after which the alert cannot fire (0 = never)
    /// @param hook contract implementing `IAlertHook` (0 = none)
    /// @param label free-form tag for the owner's own use
    function create(
        uint8 kind,
        int24 level,
        bool repeat,
        uint32 cooldown,
        uint64 validUntil,
        address hook,
        bytes32 label
    ) external returns (uint256 id) {
        _checkLevel(kind, level);
        if (validUntil != 0 && validUntil <= block.timestamp) revert BadAlert();
        if (hook != address(0) && hook.code.length == 0) revert BadAlert();
        if (!repeat) cooldown = 0;
        uint256[] storage list = _ownerActive[msg.sender];
        if (list.length >= MAX_PER_OWNER) revert AlertCapReached(MAX_PER_OWNER);

        int24 anchor = pool.tick();
        id = ++alertCount;
        _alerts[id] = Alert({
            owner: msg.sender,
            kind: kind,
            status: ACTIVE,
            repeat: repeat,
            level: level,
            anchor: anchor,
            cooldown: cooldown,
            fireCount: 0,
            validUntil: validUntil,
            lastFireAt: 0,
            hook: hook,
            label: label
        });
        list.push(id);
        _ownerPos[id] = list.length;
        emit AlertCreated(id, msg.sender, kind, level, anchor, repeat, cooldown, validUntil, hook, label);
    }

    /// @notice Change the level and cooldown of an active alert. Kind, anchor and options stay.
    function amend(uint256 id, int24 level, uint32 cooldown) external {
        Alert storage a = _alerts[id];
        if (a.owner != msg.sender) revert NotAlertOwner();
        if (a.status != ACTIVE) revert AlertNotActive();
        _checkLevel(a.kind, level);
        if (!a.repeat) cooldown = 0;
        (a.level, a.cooldown) = (level, cooldown);
        emit AlertAmended(id, level, cooldown);
    }

    /// @notice Cancel one of your active alerts.
    function cancel(uint256 id) external {
        Alert storage a = _alerts[id];
        if (a.owner != msg.sender) revert NotAlertOwner();
        if (a.status != ACTIVE) revert AlertNotActive();
        _close(id, a, CANCELLED);
        emit AlertCancelled(id);
    }

    /// @notice Anyone may close an alert past its `validUntil`, freeing the owner's slot.
    function expire(uint256 id) external {
        Alert storage a = _alerts[id];
        if (a.status != ACTIVE) revert AlertNotActive();
        if (a.validUntil == 0 || block.timestamp <= a.validUntil) revert AlertNotExpired();
        _close(id, a, EXPIRED);
        emit AlertExpired(id);
    }

    /// @notice Settles outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }

    // ================================================================ views

    function getAlert(uint256 id) external view returns (Alert memory) {
        return _alerts[id];
    }

    function activeCountOf(address owner) external view returns (uint256) {
        return _ownerActive[owner].length;
    }

    /// @notice Active alert ids of `owner`, paginated. Order changes when alerts close.
    function alertsOf(address owner, uint256 offset, uint256 limit) external view returns (uint256[] memory ids) {
        uint256[] storage list = _ownerActive[owner];
        if (offset >= list.length) return ids;
        uint256 n = list.length - offset < limit ? list.length - offset : limit;
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) ids[i] = list[offset + i];
    }

    // ================================================================ callback

    /// @notice Called by the callback proxy on behalf of AlertsReactive. The second unnamed
    ///         argument is the tick the reactive side saw; this contract uses the live pool tick.
    /// @param rc injected by the network: the reactive contract that requested the callback
    /// @param regime Nous regime known to the reactive side (decides REGIME_IS alerts)
    /// @param originBlock origin-chain block of the log that caused the proposal
    function fire(address rc, uint256 id, int24, /* tickSeen */ uint8 regime, uint256 originBlock)
        external
        onlyServiceProvider
        onlyCallbackSender(rc)
    {
        Alert storage a = _alerts[id];
        if (a.status != ACTIVE) {
            emit AlertSkipped(id, C.S_INACTIVE);
            return;
        }
        if (a.validUntil != 0 && block.timestamp > a.validUntil) {
            _close(id, a, EXPIRED);
            emit AlertSkipped(id, C.S_EXPIRED);
            return;
        }
        if (a.lastFireAt != 0 && block.timestamp < uint256(a.lastFireAt) + a.cooldown) {
            emit AlertSkipped(id, C.S_COOLDOWN);
            return;
        }
        int24 tick = pool.tick();
        if (!_met(a, tick, regime)) {
            emit AlertSkipped(id, C.S_NOT_MET);
            return;
        }

        address owner = a.owner;
        uint8 kind = a.kind;
        a.fireCount += 1;
        a.lastFireAt = uint64(block.timestamp);
        if (a.repeat) a.anchor = tick;
        else _close(id, a, FIRED);
        emit AlertTriggered(id, owner, kind, tick, regime, originBlock);

        address hook = a.hook;
        if (hook == address(0)) return;
        // 63/64 rule: without this margin the hook could get less than HOOK_GAS
        if (hook.code.length == 0 || gasleft() < HOOK_GAS + HOOK_GAS / 63 + 5_000) {
            emit AlertHookFailed(id, hook);
            return;
        }
        try IAlertHook(hook).onAlert{ gas: HOOK_GAS }(id, owner, kind, tick, regime) { }
        catch {
            emit AlertHookFailed(id, hook);
        }
    }

    // ================================================================ internals

    function _met(Alert storage a, int24 tick, uint8 regime) internal view returns (bool) {
        uint8 k = a.kind;
        int24 level = a.level;
        if (k == C.PRICE_ABOVE) return tick >= level;
        if (k == C.PRICE_BELOW) return tick <= level;
        if (k == C.REGIME_IS) return regime == uint8(uint24(level));
        int256 d = int256(tick) - int256(a.anchor);
        return (d < 0 ? -d : d) >= int256(level);
    }

    function _checkLevel(uint8 kind, int24 level) internal pure {
        if (kind > C.MOVE_BPS) revert BadAlert();
        if (kind == C.REGIME_IS && (level < 0 || level > 2)) revert BadAlert();
        if (kind == C.MOVE_BPS && (level <= 0 || level > MAX_MOVE)) revert BadAlert();
    }

    function _close(uint256 id, Alert storage a, uint8 status) internal {
        a.status = status;
        uint256 pos = _ownerPos[id];
        uint256[] storage list = _ownerActive[a.owner];
        uint256 last = list[list.length - 1];
        list[pos - 1] = last;
        _ownerPos[last] = pos;
        list.pop();
        delete _ownerPos[id];
    }
}
