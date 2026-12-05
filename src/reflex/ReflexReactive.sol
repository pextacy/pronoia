// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { PronoiaReactive } from "../core/PronoiaReactive.sol";
import { INousEvents, INousPushEvents, IRegimeSink, Regime, ReflexCodes as C } from "../core/Events.sol";
import { EventConfig } from "../core/EventConfig.sol";
import { Features } from "../nous/Features.sol";
import { Nous } from "../nous/Nous.sol";
import { Weights } from "../nous/Weights.sol";
import { ReflexExecutor } from "./ReflexExecutor.sol";

/// @title ReflexReactive
/// @notice Reactive contract on Reactive Network for Reflex and Nous. On every pool `Swap` it
///         (1) advances the pool's feature state, (2) runs the Nous MLP and the hysteresis vote,
///         emitting `RegimeClassified` and pushing regime changes to the destination
///         RegimeOracle, and (3) matches the mirrored triggers that watch this pool, requesting
///         at most `MAX_FIRES` executor callbacks. A trigger may watch one chain's pool and act
///         through another chain's executor (cross-chain protection).
///         Trigger configuration is event-sourced from the executors' logs; nothing done on
///         this side can move funds, because the executor re-validates every call.
contract ReflexReactive is PronoiaReactive, INousEvents, INousPushEvents {
    uint8 internal constant ARMED = 1;
    uint8 internal constant PROPOSED = 2;
    uint8 internal constant DONE = 3;

    /// @notice Hard cap of callbacks per react() (I4). Leftovers stay armed for the next swap.
    uint256 public constant MAX_FIRES = 4;
    /// @notice Cap on armed triggers watching one market; bounds the scan cost (I4).
    uint256 public constant MAX_ACTIVE = 32;
    /// @notice Cap on live triggers one owner may have mirrored per watch market, so a single
    ///         address cannot fill MAX_ACTIVE for everyone. (Sybil resistance needs a cost on the
    ///         executor side: `gasFeeWei` prepaid credit.)
    uint256 public constant MAX_PER_OWNER = 8;

    /// @notice A proposed trigger with no Fired/Skipped after this long is armed again, so a lost
    ///         callback cannot disable it for good (the executor refuses a second fill).
    uint256 public constant PROPOSAL_TIMEOUT = 600;
    /// @notice `Rearmed` reason used when a proposal timed out.
    uint8 public constant REARM_TIMEOUT = 255;

    uint64 public constant GAS_EXECUTE = 750_000; // swap + first-time LatencyLedger slots, cold: ~430k
    uint64 public constant GAS_HF = 900_000;
    uint64 public constant GAS_ORACLE = 600_000;

    struct Market {
        uint256 chainId;
        address pool;
        address executor;
        address oracle; // RegimeOracle on the same chain; 0 = no push
        uint32 blockTimeMs;
        int24 lastTick;
        uint64 swaps;
        uint64 pushSeq;
    }

    /// @dev One slot per mirrored trigger.
    struct Mirror {
        uint8 kind;
        uint8 state;
        int24 level;
        int24 soft;
        int24 peak;
        uint24 trailDist;
        uint8 toxicTighten;
        uint8 confirm;
        uint8 streak; // consecutive crossing swaps seen so far
        uint8 execMarket; // market whose executor holds the trigger
        uint8 watchMarket; // market whose swaps are matched against it
    }

    /// @dev Options can arrive before or after `TriggerSet`; they wait here until both exist.
    struct PendingOptions {
        bool set;
        uint8 confirm;
        uint32 watchChainId;
    }

    /// @notice Per-market regime statistics (one slot).
    struct Stats {
        uint32 calmSwaps;
        uint32 volatileSwaps;
        uint32 toxicSwaps;
        uint32 flips;
        uint64 lastFlipBlock;
    }

    Market[] public markets;
    mapping(bytes32 => uint256) internal _poolMarket; // keccak(chainId, pool) => index + 1
    mapping(bytes32 => uint256) internal _execMarket; // keccak(chainId, executor) => index + 1
    mapping(uint256 => uint256) internal _chainMarket; // chainId => first market index + 1
    mapping(uint256 => uint256) public regimeOfChain; // chainId => regime of its first market

    /// @notice A raw TOXIC vote counts only if logitToxic beats the best other logit by at least
    ///         this much (Q12). 0 = plain argmax.
    int256 public minToxicMargin;

    mapping(uint256 => Features.State) public nous; // market => feature/regime state
    mapping(uint256 => Stats) public stats; // market => regime statistics
    mapping(uint256 => Mirror) public mirror; // key = execMarket << 128 | triggerId
    mapping(uint256 => PendingOptions) internal _pendingOptions;
    mapping(uint256 => uint256[]) internal _active; // watch market => armed keys
    mapping(uint256 => uint256[]) internal _inflight; // watch market => proposed keys
    /// @notice key => Reactive Network time of its last proposal.
    mapping(uint256 => uint256) public proposedAt;
    /// @notice watch market => owner => live (armed or proposed) triggers.
    mapping(uint256 => mapping(address => uint256)) public liveOf;
    mapping(uint256 => address) internal _ownerOf; // key => owner at TriggerSet
    mapping(uint256 => uint256) internal _activePos; // key => index + 1 in its _active or _inflight list

    event MarketAdded(uint256 indexed market, uint256 indexed chainId, address pool, address executor);
    event MarginSet(int256 minToxicMargin);
    event TriggerMirrored(uint256 indexed key, uint8 kind, int24 level, int24 soft, uint256 watchMarket);
    event TriggerRejected(uint256 indexed key, string why);
    event Proposed(
        uint256 indexed key, uint256 indexed chainId, uint8 regime, int24 tick, int24 effLevel, bool toxicCaused
    );
    /// @notice MAX_FIRES reached; `armed` triggers remain for the next swap.
    event Deferred(uint256 indexed market, uint256 armed);
    event Rearmed(uint256 indexed key, uint8 reason);

    constructor() payable { }

    // ================================================================ admin

    /// @notice Registers a destination market (pool + executor) and subscribes to its logs.
    function addMarket(uint256 chainId, address pool, address executor, uint32 blockTimeMs) external onlyOwner {
        bytes32 pk = keccak256(abi.encode(chainId, pool));
        bytes32 ek = keccak256(abi.encode(chainId, executor));
        require(_poolMarket[pk] == 0 && _execMarket[ek] == 0, "reflex: dup");
        require(markets.length < type(uint8).max, "reflex: markets");
        markets.push(Market(chainId, pool, executor, address(0), blockTimeMs, 0, 0, 0));
        uint256 m = markets.length;
        _poolMarket[pk] = m;
        _execMarket[ek] = m;
        if (_chainMarket[chainId] == 0) _chainMarket[chainId] = m;
        _subscribe(chainId, pool, EventConfig.SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        _subscribe(chainId, executor, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit MarketAdded(m - 1, chainId, pool, executor);
    }

    /// @notice Push regime changes of `market` to a RegimeOracle on the same chain (0 disables).
    function setOracle(uint256 market, address oracle) external onlyOwner {
        markets[market].oracle = oracle;
        emit OracleSet(market, oracle);
    }

    function setMinToxicMargin(int256 margin) external onlyOwner {
        require(margin >= 0, "reflex: margin");
        minToxicMargin = margin;
        emit MarginSet(margin);
    }

    // ================================================================ views

    function marketCount() external view returns (uint256) {
        return markets.length;
    }

    function activeCount(uint256 market) external view returns (uint256) {
        return _active[market].length;
    }

    /// @notice Triggers of `market` proposed and waiting for the executor's answer.
    function inflightCount(uint256 market) external view returns (uint256) {
        return _inflight[market].length;
    }

    /// @notice keccak256 of the packed Nous weights running in this contract.
    function weightsHash() external pure returns (bytes32) {
        return Weights.HASH;
    }

    // ================================================================ react

    /// @notice Entry point: the system contract delivers every subscribed log here.
    function react(LogRecord calldata log) external onlySystem {
        _checkFunding();
        if (log.topic0 == EventConfig.SWAP) {
            uint256 m = _poolMarket[keccak256(abi.encode(log.chainId, log.contractAddress))];
            if (m != 0) {
                _onSwap(m - 1, log);
                _rearmTimedOut(m - 1); // takes part from the next swap on
            }
            return;
        }
        uint256 em = _execMarket[keccak256(abi.encode(log.chainId, log.contractAddress))];
        if (em == 0) return;
        uint256 key = ((em - 1) << 128) | log.topic1;
        uint256 t0 = log.topic0;
        if (t0 == EventConfig.TRIGGER_SET) _onSet(em - 1, key, address(uint160(log.topic2)), log.data);
        else if (t0 == EventConfig.TRIGGER_OPTIONS) _onOptions(key, log.data);
        else if (t0 == EventConfig.TRIGGER_AMENDED) _onAmended(key, log.data);
        else if (t0 == EventConfig.TRIGGER_CANCELLED || t0 == EventConfig.FIRED) _retire(key);
        else if (t0 == EventConfig.SKIPPED) _onSkipped(key, abi.decode(log.data, (uint8)));
    }

    function _onSwap(uint256 m, LogRecord calldata log) internal {
        (int128 amount0,,, uint128 liq, int24 tick,) =
            abi.decode(log.data, (int128, int128, uint160, uint128, int24, uint24));
        Market storage mk = markets[m];
        Features.State storage st = nous[m];

        uint256 size = amount0 < 0 ? uint256(int256(-amount0)) : uint256(int256(amount0));
        (int256[8] memory x, bool ok) = Features.step(st, tick, size, liq, log.blockNumber, mk.blockTimeMs);
        uint8 prev = st.regime;
        uint8 regime = prev;
        if (ok) {
            (uint8 raw, int256[3] memory logits) = Nous.classify(x);
            if (raw == Regime.TOXIC && minToxicMargin > 0) {
                int256 best = logits[1] > logits[0] ? logits[1] : logits[0];
                if (logits[2] - best < minToxicMargin) raw = logits[1] > logits[0] ? Regime.VOLATILE : Regime.CALM;
            }
            regime = Features.vote(st, raw);
            emit RegimeClassified(log.chainId, log.contractAddress, raw, regime, logits[0], logits[1], logits[2]);
            if (regime != prev && mk.oracle != address(0)) _push(m, mk, log, regime, prev, logits);
        }
        _count(m, regime, regime != prev, log.blockNumber);
        if (_chainMarket[mk.chainId] == m + 1 && regimeOfChain[mk.chainId] != regime) {
            regimeOfChain[mk.chainId] = regime;
        }
        mk.lastTick = tick;
        mk.swaps += 1;

        _match(m, tick, regime, log);
    }

    function _count(uint256 m, uint8 regime, bool flipped, uint256 blockNumber) internal {
        Stats storage s = stats[m];
        if (regime == Regime.CALM) s.calmSwaps += 1;
        else if (regime == Regime.VOLATILE) s.volatileSwaps += 1;
        else s.toxicSwaps += 1;
        if (flipped) {
            s.flips += 1;
            s.lastFlipBlock = uint64(blockNumber);
        }
    }

    function _push(uint256 m, Market storage mk, LogRecord calldata log, uint8 regime, uint8 prev, int256[3] memory lg)
        internal
    {
        uint64 seq = ++mk.pushSeq;
        bytes32 poolId = bytes32(log.topic1);
        bytes memory payload = abi.encodeWithSelector(
            IRegimeSink.update.selector,
            address(0), // overwritten with this contract's address by the network
            poolId,
            mk.pool,
            mk.chainId,
            log.blockNumber,
            seq,
            regime,
            prev,
            lg[0],
            lg[1],
            lg[2]
        );
        _callback(mk.chainId, mk.oracle, GAS_ORACLE, payload);
        emit RegimePushed(m, poolId, regime, prev, seq);
    }

    function _match(uint256 m, int24 tick, uint8 regime, LogRecord calldata log) internal {
        uint256 fires;
        // Scan the armed triggers watching this market. After MAX_FIRES proposals the rest stay
        // armed and are evaluated again on the next swap; the executor re-validates "still
        // crossed" anyway, so an overflow queue would add cost without changing outcomes.
        uint256[] storage act = _active[m];
        for (uint256 i = act.length; i > 0; --i) {
            uint256 key = act[i - 1];
            Mirror storage t = mirror[key];
            if (t.kind == C.TRAIL && tick > t.peak) t.peak = tick;
            if (fires >= MAX_FIRES) continue; // keep trail peaks current, propose no more
            if (!_ready(t, tick, regime)) continue;
            _toInflight(m, key);
            _propose(key, t, regime, tick, log);
            ++fires;
            if (fires == MAX_FIRES) emit Deferred(m, act.length);
        }
    }

    /// @dev True when `t` should be proposed now: crossed, and confirmed by enough swaps.
    function _ready(Mirror storage t, int24 tick, uint8 regime) internal returns (bool) {
        (, bool crossed,) = _evaluate(t, tick, regime);
        if (!crossed) {
            if (t.streak != 0) t.streak = 0;
            return false;
        }
        if (t.confirm > 1) {
            uint8 s = t.streak + 1;
            t.streak = s;
            if (s < t.confirm) return false; // anti-wick: wait for more crossing swaps
        }
        return true;
    }

    /// @dev Proposals older than PROPOSAL_TIMEOUT go back to the armed list (bounded by MAX_ACTIVE).
    function _rearmTimedOut(uint256 m) internal {
        uint256[] storage inf = _inflight[m];
        for (uint256 i = inf.length; i > 0; --i) {
            uint256 key = inf[i - 1];
            Mirror storage t = mirror[key];
            if (block.timestamp < proposedAt[key] + PROPOSAL_TIMEOUT) continue;
            if (_active[m].length >= MAX_ACTIVE) return;
            _removeFrom(inf, key);
            t.state = ARMED;
            _addActive(m, key);
            emit Rearmed(key, REARM_TIMEOUT);
        }
    }

    /// @return eff effective level; crossed whether to fire; toxicCaused whether only TOXIC made it fire
    function _evaluate(Mirror storage t, int24 tick, uint8 regime)
        internal
        view
        returns (int24 eff, bool crossed, bool toxicCaused)
    {
        bool toxic = regime == Regime.TOXIC;
        uint8 k = t.kind;
        if (k == C.STOP) {
            eff = t.level;
            crossed = tick <= eff;
        } else if (k == C.TAKE) {
            eff = t.level;
            crossed = tick >= eff;
        } else if (k == C.BUY_DIP) {
            eff = t.level;
            crossed = tick <= eff && !(toxic && t.toxicTighten == 1);
        } else if (k == C.RANGE) {
            eff = tick <= t.level ? t.level : t.soft;
            crossed = tick <= t.level || tick >= t.soft;
        } else if (k == C.TRAIL) {
            int24 normal = t.peak - int24(t.trailDist);
            eff = toxic ? t.peak - int24(int256(uint256(t.trailDist) * t.toxicTighten / 100)) : normal;
            crossed = tick <= eff;
            toxicCaused = crossed && toxic && tick > normal;
        } else {
            eff = toxic ? t.soft : t.level;
            crossed = tick <= eff;
            toxicCaused = crossed && toxic && tick > t.level;
        }
    }

    function _propose(uint256 key, Mirror storage t, uint8 regime, int24 tick, LogRecord calldata log) internal {
        (int24 eff,, bool toxicCaused) = _evaluate(t, tick, regime);
        t.state = PROPOSED;
        t.streak = 0;

        Market storage ex = markets[t.execMarket];
        bytes memory payload = abi.encodeWithSelector(
            ReflexExecutor.execute.selector,
            address(0), // overwritten with this contract's address by the network
            uint256(uint128(key)),
            log.chainId,
            log.blockNumber,
            log.txHash,
            regime,
            tick,
            eff,
            toxicCaused,
            block.timestamp
        );
        _callback(ex.chainId, ex.executor, t.kind == C.HF_GUARD ? GAS_HF : GAS_EXECUTE, payload);
        emit Proposed(key, ex.chainId, regime, tick, eff, toxicCaused);
    }

    // ================================================================ trigger mirror

    function _onSet(uint256 em, uint256 key, address owner, bytes calldata data) internal {
        if (mirror[key].state != 0) return; // duplicate delivery
        (uint8 kind, int24 level, int24 soft, uint24 trailDist, uint8 toxicTighten, int24 tickAtSet) =
            abi.decode(data, (uint8, int24, int24, uint24, uint8, int24));
        PendingOptions memory o = _pendingOptions[key];
        uint256 wm = em;
        if (o.set && o.watchChainId != 0) {
            uint256 w = _chainMarket[o.watchChainId];
            if (w == 0) {
                emit TriggerRejected(key, "unknown watch chain");
                return;
            }
            wm = w - 1;
        }
        if (_active[wm].length >= MAX_ACTIVE) {
            emit TriggerRejected(key, "market full");
            return;
        }
        if (liveOf[wm][owner] >= MAX_PER_OWNER) {
            emit TriggerRejected(key, "owner cap");
            return;
        }
        liveOf[wm][owner] += 1;
        _ownerOf[key] = owner;
        if (o.set) delete _pendingOptions[key];
        mirror[key] = Mirror({
            kind: kind,
            state: ARMED,
            level: level,
            soft: soft,
            peak: tickAtSet,
            trailDist: trailDist,
            toxicTighten: toxicTighten,
            confirm: o.set ? o.confirm : 1,
            streak: 0,
            execMarket: uint8(em),
            watchMarket: uint8(wm)
        });
        _addActive(wm, key);
        emit TriggerMirrored(key, kind, level, soft, wm);
    }

    function _onOptions(uint256 key, bytes calldata data) internal {
        (uint8 confirm, uint32 watchChainId,,) = abi.decode(data, (uint8, uint32, uint64, uint32));
        Mirror storage t = mirror[key];
        if (t.state == 0) {
            _pendingOptions[key] = PendingOptions(true, confirm, watchChainId);
            return;
        }
        if (t.state != ARMED) return;
        t.confirm = confirm;
        if (watchChainId == 0) return;
        uint256 w = _chainMarket[watchChainId];
        if (w == 0 || (w - 1 != t.watchMarket && _active[w - 1].length >= MAX_ACTIVE)) {
            _retire(key);
            emit TriggerRejected(key, w == 0 ? "unknown watch chain" : "market full");
            return;
        }
        if (w - 1 != t.watchMarket) {
            _removeActive(t.watchMarket, key);
            address o = _ownerOf[key];
            liveOf[t.watchMarket][o] -= 1;
            liveOf[w - 1][o] += 1;
            t.watchMarket = uint8(w - 1);
            _addActive(w - 1, key);
        }
    }

    function _onAmended(uint256 key, bytes calldata data) internal {
        Mirror storage t = mirror[key];
        if (t.state != ARMED && t.state != PROPOSED) return;
        (int24 level, int24 soft, uint24 trailDist, uint8 toxicTighten,) =
            abi.decode(data, (int24, int24, uint24, uint8, uint16));
        (t.level, t.soft, t.trailDist, t.toxicTighten, t.streak) = (level, soft, trailDist, toxicTighten, 0);
    }

    function _onSkipped(uint256 key, uint8 reason) internal {
        Mirror storage t = mirror[key];
        bool transient = reason == C.R_NOT_CROSSED || reason == C.R_SLIPPAGE || reason == C.R_TOO_OLD
            || reason == C.R_TOXIC_WAIT || reason == C.R_TWAP;
        if (transient && t.state == ARMED) return; // redelivered after a re-arm: nothing to do
        if (transient && t.state == PROPOSED && _active[t.watchMarket].length < MAX_ACTIVE) {
            _removeFrom(_inflight[t.watchMarket], key);
            t.state = ARMED;
            _addActive(t.watchMarket, key);
            emit Rearmed(key, reason);
        } else {
            _retire(key);
        }
    }

    function _retire(uint256 key) internal {
        Mirror storage t = mirror[key];
        if (t.state == 0 || t.state == DONE) return;
        if (t.state == PROPOSED) _removeFrom(_inflight[t.watchMarket], key);
        else _removeActive(t.watchMarket, key);
        liveOf[t.watchMarket][_ownerOf[key]] -= 1;
        t.state = DONE;
    }

    function _addActive(uint256 m, uint256 key) internal {
        _active[m].push(key);
        _activePos[key] = _active[m].length;
    }

    /// @dev Moves an armed key of watch market `m` to its in-flight list and stamps the proposal.
    function _toInflight(uint256 m, uint256 key) internal {
        _removeFrom(_active[m], key);
        _inflight[m].push(key);
        _activePos[key] = _inflight[m].length;
        proposedAt[key] = block.timestamp;
    }

        function _removeActive(uint256 m, uint256 key) internal {
        _removeFrom(_active[m], key);
    }

    function _removeFrom(uint256[] storage list, uint256 key) internal {
        uint256 pos = _activePos[key];
        if (pos == 0) return;
        uint256 last = list[list.length - 1];
        list[pos - 1] = last;
        _activePos[last] = pos;
        list.pop();
        delete _activePos[key];
    }
}
