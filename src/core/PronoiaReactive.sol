// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractReactive } from "@reactive/src/base/AbstractReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @title PronoiaReactive
/// @notice Shared base for Pronoia's reactive contracts on Reactive Network (Lasna / mainnet).
///         - keeps its own registry of subscriptions (the node does not expose them on-chain), so
///           the owner can pause (unsubscribe all) and resume (resubscribe all) atomically;
///         - wraps `requestCallbackV_1_0` and enforces the network's 100k minimum callback gas;
///         - exposes `coverDebt()` so anyone can restart the contract after topping it up;
///         - optionally caps callbacks per time window, so a bug or a flood of origin logs cannot
///           drain the contract's balance;
///         - counts reacts and callbacks per destination chain for monitoring.
abstract contract PronoiaReactive is AbstractReactive {
    struct Sub {
        uint256 chainId;
        address target;
        uint256 topic0;
        uint256 topic1;
        uint256 topic2;
        uint256 topic3;
    }

    /// @notice Callbacks with a lower gas limit are dropped by the network.
    uint64 internal constant MIN_CALLBACK_GAS = 100_000;

    address public owner;
    bool public paused;
    /// @dev Latched while the balance is below `fundingFloor`, so `FundingLow` fires once per dip.
    bool internal _fundingLow;
    /// @notice Below this balance react() emits `FundingLow` once (0 = disabled).
    uint128 public fundingFloor;
    Sub[] internal _subs;

    /// @notice Proposed next owner; becomes owner only by calling `acceptOwnership`.
    address public pendingOwner;

    /// @notice Callback budget: at most `maxCallbacksPerWindow` requests per `callbackWindow`
    ///         seconds (0 = unlimited). Over budget a request is dropped with `CallbackDropped`
    ///         instead of reverting react(): the network does not redeliver a reverted log, so a
    ///         revert would also lose the state update the log carried. Dropped proposals are
    ///         retried by each contract's pending/proposal timeout.
    uint32 public maxCallbacksPerWindow;
    uint32 public callbackWindow;
    uint64 internal _windowStart;
    uint32 internal _windowCount;

    /// @notice Logs delivered to react() (counted by `_checkFunding`).
    uint64 public reactCount;
    /// @notice Callbacks requested in total and per destination chain.
    uint64 public callbackCount;
    mapping(uint256 => uint64) public callbacksToChain;
    /// @notice Reactive Network time of the last react().
    uint64 public lastReactAt;

    /// @notice One-call health snapshot for dashboards and scripts.
    struct Status {
        address owner;
        bool paused;
        bool fundingLow;
        uint256 balance;
        uint256 debt;
        uint256 fundingFloor;
        uint256 subscriptions;
        uint64 reacts;
        uint64 callbacks;
        uint64 lastReactAt;
        uint32 maxCallbacksPerWindow;
        uint32 callbackWindow;
        uint32 callbacksInWindow;
    }

    event Subscribed(uint256 indexed chainId, address indexed target, uint256 topic0);
    event Paused();
    event Resumed();
    event FundingFloorSet(uint256 floor);
    /// @notice Balance fell below `fundingFloor`; top up before callbacks start failing.
    event FundingLow(uint256 balance, uint256 floor);
    event CallbackRequested(uint256 indexed chainId, address indexed recipient, uint64 gasLimit, bytes4 selector);
    event OwnershipTransferStarted(address indexed previous, address indexed next);
    event OwnershipTransferred(address indexed previous, address indexed next);
    event CallbackBudgetSet(uint32 maxPerWindow, uint32 window);
    /// @notice Over the callback budget: this request was not sent.
    event CallbackDropped(uint256 indexed chainId, address indexed recipient, bytes4 selector, uint256 used);

    error NotOwner();
    error AlreadyPaused();
    error NotPaused();
    error NotPendingOwner();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    constructor() payable {
        owner = msg.sender;
    }

    // ---------------------------------------------------------------- admin

    /// @notice Step one of an ownership change: `next` must call `acceptOwnership`. Passing
    ///         address(0) cancels a pending transfer.
    function transferOwnership(address next) external onlyOwner {
        pendingOwner = next;
        emit OwnershipTransferStarted(owner, next);
    }

    /// @notice Step two: the proposed owner takes over. A typo in step one cannot lock the
    ///         contract, because a wrong address never accepts.
    function acceptOwnership() external {
        if (msg.sender != pendingOwner || msg.sender == address(0)) revert NotPendingOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    /// @notice Cap callbacks to `maxPerWindow` per `window` seconds; (0, 0) removes the cap.
    function setCallbackBudget(uint32 maxPerWindow, uint32 window) external onlyOwner {
        require((maxPerWindow == 0) == (window == 0), "reactive: budget");
        (maxCallbacksPerWindow, callbackWindow, _windowStart, _windowCount) =
            (maxPerWindow, window, uint64(block.timestamp), 0);
        emit CallbackBudgetSet(maxPerWindow, window);
    }

    function setFundingFloor(uint128 floor) external onlyOwner {
        fundingFloor = floor;
        _fundingLow = false;
        emit FundingFloorSet(floor);
    }

    /// @notice Unsubscribes every registered subscription. A paused RC emits no callbacks (I6).
    function pause() external onlyOwner {
        if (paused) revert AlreadyPaused();
        paused = true;
        uint256 n = _subs.length;
        for (uint256 i; i < n; ++i) {
            Sub storage s = _subs[i];
            SYSTEM.unsubscribe(s.chainId, s.target, s.topic0, s.topic1, s.topic2, s.topic3);
        }
        emit Paused();
    }

    /// @notice Settles debt from the balance and resubscribes everything.
    function resume() external onlyOwner {
        if (!paused) revert NotPaused();
        paused = false;
        _coverDebt();
        uint256 n = _subs.length;
        for (uint256 i; i < n; ++i) {
            Sub storage s = _subs[i];
            SYSTEM.subscribe(s.chainId, s.target, s.topic0, s.topic1, s.topic2, s.topic3);
        }
        emit Resumed();
    }

    /// @notice Settles outstanding debt to the system contract from this contract's own balance.
    function coverDebt() external {
        _coverDebt();
    }

    /// @notice Returns spare lREACT/REACT to the owner.
    function withdraw(uint256 amount) external onlyOwner {
        _pay(payable(owner), amount);
    }

    function subscriptionCount() external view returns (uint256) {
        return _subs.length;
    }

    function subscriptionAt(uint256 i) external view returns (Sub memory) {
        return _subs[i];
    }

    /// @notice Callbacks already requested in the current budget window.
    function callbacksInWindow() public view returns (uint32) {
        uint32 w = callbackWindow;
        if (w == 0 || block.timestamp >= uint256(_windowStart) + w) return 0;
        return _windowCount;
    }

    function status() external view returns (Status memory s) {
        s.owner = owner;
        s.paused = paused;
        s.fundingLow = _fundingLow;
        s.balance = address(this).balance;
        try SYSTEM.debt(address(this)) returns (uint256 d) {
            s.debt = d;
        } catch { }
        s.fundingFloor = fundingFloor;
        s.subscriptions = _subs.length;
        s.reacts = reactCount;
        s.callbacks = callbackCount;
        s.lastReactAt = lastReactAt;
        s.maxCallbacksPerWindow = maxCallbacksPerWindow;
        s.callbackWindow = callbackWindow;
        s.callbacksInWindow = callbacksInWindow();
    }

    // ---------------------------------------------------------------- internals

    /// @dev Call at the top of react(): counts the log and emits one warning per dip below the
    ///      funding floor, re-armed once the balance is back above it.
    function _checkFunding() internal {
        unchecked {
            ++reactCount;
        }
        lastReactAt = uint64(block.timestamp);
        uint256 floor = fundingFloor;
        if (floor == 0) return;
        uint256 bal = address(this).balance;
        if (bal < floor) {
            if (!_fundingLow) {
                _fundingLow = true;
                emit FundingLow(bal, floor);
            }
        } else if (_fundingLow) {
            _fundingLow = false;
        }
    }

    function _subscribe(uint256 chainId, address target, uint256 t0, uint256 t1, uint256 t2, uint256 t3) internal {
        _subs.push(Sub(chainId, target, t0, t1, t2, t3));
        if (!paused) SYSTEM.subscribe(chainId, target, t0, t1, t2, t3);
        emit Subscribed(chainId, target, t0);
    }

    function _unsubscribeAt(uint256 i) internal {
        Sub memory s = _subs[i];
        _subs[i] = _subs[_subs.length - 1];
        _subs.pop();
        if (!paused) SYSTEM.unsubscribe(s.chainId, s.target, s.topic0, s.topic1, s.topic2, s.topic3);
    }

    /// @dev Requests a callback. The payload's first argument must be an `address` placeholder
    ///      (pass address(0)); the network overwrites it with this contract's address.
    function _callback(uint256 chainId, address recipient, uint64 gasLimit, bytes memory payload) internal {
        if (gasLimit < MIN_CALLBACK_GAS) gasLimit = MIN_CALLBACK_GAS;
        uint32 max = maxCallbacksPerWindow;
        if (max != 0) {
            if (block.timestamp >= uint256(_windowStart) + callbackWindow) {
                (_windowStart, _windowCount) = (uint64(block.timestamp), 0);
            }
            if (_windowCount >= max) {
                emit CallbackDropped(chainId, recipient, bytes4(payload), _windowCount);
                return;
            }
            ++_windowCount;
        }
        unchecked {
            ++callbackCount;
            ++callbacksToChain[chainId];
        }
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: chainId,
                recipient: recipient,
                gasLimit: gasLimit,
                payload: payload
            })
        );
        emit CallbackRequested(chainId, recipient, gasLimit, bytes4(payload));
    }
}
