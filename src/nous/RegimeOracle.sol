// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IRegimeOracleEvents, IRegimeSink } from "../core/Events.sol";

/// @notice Implemented by contracts that want to be told about regime changes.
interface IRegimeListener {
    function onRegime(bytes32 poolId, uint8 regime, uint8 prevRegime) external;
}

/// @title RegimeOracle
/// @notice Destination-chain copy of the Nous regime. ReflexReactive pushes a callback each time
///         a pool's post-hysteresis regime changes; any contract on this chain can then read the
///         regime with a plain view call (`regimeOf`, `isFresh`), look at recent history, or
///         register as a listener and be called on every change.
/// @dev    Pushes carry a per-market sequence number; an older or repeated push is ignored, so
///         out-of-order delivery cannot roll the regime back.
contract RegimeOracle is AbstractCallback, IRegimeSink, IRegimeOracleEvents {
    uint256 public constant HISTORY = 32;
    uint256 public constant MAX_LISTENERS = 3;
    /// @dev Gas given to each listener. A listener that reverts or runs out is skipped.
    uint256 public constant LISTENER_GAS = 60_000;
    /// @notice Returned by `safeRegimeOf` when there is no recent enough regime.
    uint8 public constant UNKNOWN = 255;

    struct Entry {
        uint8 regime;
        uint8 prevRegime;
        uint64 seq;
        uint64 updatedAt;
        uint64 originBlock;
        bool known;
    }

    struct Change {
        uint8 regime;
        uint64 at;
    }

    address public admin;
    mapping(bytes32 => Entry) internal _entry;
    mapping(bytes32 => int256[3]) public logitsOf;
    /// @notice Seconds each pool has spent in CALM / VOLATILE / TOXIC, counted up to its last change.
    mapping(bytes32 => uint64[3]) internal _timeIn;
    mapping(bytes32 => Change[HISTORY]) internal _history;
    mapping(bytes32 => uint256) public changeCount;
    address[] public listeners;

    event ListenerAdded(address indexed listener);
    event ListenerRemoved(address indexed listener);
    event ListenerFailed(address indexed listener, bytes32 indexed poolId);

    error NotAdmin();
    error TooManyListeners();
    error UnknownListener();
    error DuplicateListener();

    constructor(IPayable callbackProxy_, address reactive_) payable AbstractCallback(callbackProxy_, reactive_) {
        admin = msg.sender;
    }

    // ================================================================ callback

    /// @inheritdoc IRegimeSink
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
    ) external onlyServiceProvider onlyCallbackSender(rc) {
        // an out-of-range regime would index past _timeIn on the next push and brick the pool
        require(regime < 3, "oracle: regime");
        Entry storage e = _entry[poolId];
        if (e.known && seq <= e.seq) {
            emit RegimeUpdateIgnored(poolId, seq, e.seq);
            return;
        }
        if (e.known && block.timestamp > e.updatedAt) {
            _timeIn[poolId][e.regime] += uint64(block.timestamp - e.updatedAt);
        }
        uint8 before = e.known ? e.regime : prevRegime;
        (e.regime, e.prevRegime, e.seq, e.updatedAt, e.originBlock, e.known) =
            (regime, before, seq, uint64(block.timestamp), uint64(originBlock), true);
        logitsOf[poolId] = [logitCalm, logitVolatile, logitToxic];
        uint256 n = changeCount[poolId]++;
        _history[poolId][n % HISTORY] = Change(regime, uint64(block.timestamp));
        emit RegimeUpdated(
            poolId, originChainId, pool, regime, before, logitCalm, logitVolatile, logitToxic, seq, originBlock
        );
        _notify(poolId, regime, before);
    }

    function _notify(bytes32 poolId, uint8 regime, uint8 prev) internal {
        uint256 n = listeners.length;
        for (uint256 i; i < n; ++i) {
            address l = listeners[i];
            try IRegimeListener(l).onRegime{ gas: LISTENER_GAS }(poolId, regime, prev) { }
            catch {
                emit ListenerFailed(l, poolId);
            }
        }
    }

    // ================================================================ views

    /// @return regime current regime (CALM if never pushed)
    /// @return updatedAt timestamp of the last change (0 if never pushed)
    function regimeOf(bytes32 poolId) external view returns (uint8 regime, uint64 updatedAt) {
        Entry storage e = _entry[poolId];
        return (e.regime, e.updatedAt);
    }

    function entryOf(bytes32 poolId) external view returns (Entry memory) {
        return _entry[poolId];
    }

    /// @notice True if the pool has a regime and the last change is at most `maxAge` seconds old.
    ///         The oracle only hears about changes, so a long quiet period also reads as stale:
    ///         callers that only care "is it TOXIC now" should use `regimeOf`.
    function isFresh(bytes32 poolId, uint256 maxAge) external view returns (bool) {
        Entry storage e = _entry[poolId];
        return e.known && block.timestamp - e.updatedAt <= maxAge;
    }

    /// @notice Seconds spent in each regime, including the time since the last change.
    function timeInRegime(bytes32 poolId) external view returns (uint64[3] memory t) {
        t = _timeIn[poolId];
        Entry storage e = _entry[poolId];
        if (e.known) t[e.regime] += uint64(block.timestamp - e.updatedAt);
    }

    /// @notice Up to `n` most recent changes, newest first.
    function history(bytes32 poolId, uint256 n) external view returns (Change[] memory out) {
        uint256 total = changeCount[poolId];
        if (n > total) n = total;
        if (n > HISTORY) n = HISTORY;
        out = new Change[](n);
        for (uint256 i; i < n; ++i) {
            out[i] = _history[poolId][(total - 1 - i) % HISTORY];
        }
    }

    function listenerCount() external view returns (uint256) {
        return listeners.length;
    }

    // ================================================================ admin

    function addListener(address l) external {
        if (msg.sender != admin) revert NotAdmin();
        if (listeners.length >= MAX_LISTENERS) revert TooManyListeners();
        for (uint256 i; i < listeners.length; ++i) {
            if (listeners[i] == l) revert DuplicateListener();
        }
        listeners.push(l);
        emit ListenerAdded(l);
    }

    function removeListener(address l) external {
        if (msg.sender != admin) revert NotAdmin();
        uint256 n = listeners.length;
        for (uint256 i; i < n; ++i) {
            if (listeners[i] == l) {
                listeners[i] = listeners[n - 1];
                listeners.pop();
                emit ListenerRemoved(l);
                return;
            }
        }
        revert UnknownListener();
    }

    /// @notice Regime in force at time `ts`, read from the change history.
    /// @return regime the regime then (CALM if before the first push)
    /// @return found false if `ts` is older than the oldest change still kept (HISTORY = 32)
    function regimeAt(bytes32 poolId, uint64 ts) external view returns (uint8 regime, bool found) {
        uint256 total = changeCount[poolId];
        uint256 n = total < HISTORY ? total : HISTORY;
        for (uint256 i; i < n; ++i) {
            Change memory c = _history[poolId][(total - 1 - i) % HISTORY];
            if (c.at <= ts) return (c.regime, true);
        }
        return (0, total <= HISTORY);
    }

    /// @notice Lead of the pushed regime's logit over the best other logit (Q12, from the
    ///         swap that caused the change). Small values mean the model was close to undecided.
    function confidenceOf(bytes32 poolId) external view returns (int256 lead) {
        Entry storage e = _entry[poolId];
        if (!e.known) return 0;
        int256[3] memory l = logitsOf[poolId];
        int256 best = type(int256).min;
        for (uint256 k; k < 3; ++k) {
            if (k != e.regime && l[k] > best) best = l[k];
        }
        lead = l[e.regime] - best;
    }

    /// @notice The regime only if the last change is at most `maxAge` seconds old; otherwise
    ///         UNKNOWN (255). For callers that would rather fall back than trust an old value.
    function safeRegimeOf(bytes32 poolId, uint256 maxAge) external view returns (uint8) {
        Entry storage e = _entry[poolId];
        if (!e.known || block.timestamp - e.updatedAt > maxAge) return UNKNOWN;
        return e.regime;
    }

    /// @notice Settles outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }
}
