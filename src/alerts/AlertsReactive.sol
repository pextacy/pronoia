// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { PronoiaReactive } from "../core/PronoiaReactive.sol";
import { EventConfig } from "../core/EventConfig.sol";
import { IAlertsReactiveEvents, AlertCodes as C, AlertTopics as T } from "./AlertEvents.sol";
import { AlertBook } from "./AlertBook.sol";

/// @title AlertsReactive
/// @notice Reactive contract on Reactive Network for Alerts. For each registered AlertBook it
///         watches the pool's `Swap` logs, every log of the book, and the `RegimeUpdated` logs
///         of the RegimeOracle on the same chain. Alert configuration is event-sourced from the
///         book's logs. On a swap it checks the armed price and move alerts; on a regime update
///         it checks the armed REGIME_IS alerts; at most `MAX_FIRES` `fire` callbacks go out per
///         react(). A proposed alert waits for the book's answer: a repeating alert re-arms
///         after `AlertTriggered` with the new anchor and cooldown, a one-shot retires.
/// @dev    The book re-checks price and move alerts against the live pool tick. For REGIME_IS it
///         takes the regime this contract read from the RegimeOracle logs, so those alerts trust
///         the reactive side (the book only accepts calls from it).
contract AlertsReactive is PronoiaReactive, IAlertsReactiveEvents {
    uint8 internal constant ARMED = 1;
    uint8 internal constant PROPOSED = 2;
    uint8 internal constant DONE = 3;

    /// @notice Cap on live (armed or proposed) alerts mirrored per book; bounds the scan cost.
    uint256 public constant MAX_ARMED = 32;
    /// @notice Cap on live alerts one owner may have mirrored per book, so a single address
    ///         cannot fill MAX_ARMED for everyone.
    uint256 public constant MAX_PER_OWNER = 8;
    /// @notice Cap on callbacks per react(). Leftovers stay armed for the next log.
    uint256 public constant MAX_FIRES = 4;
    /// @notice Gas limit of each `fire` callback (hook stipend included).
    uint64 public constant GAS_FIRE = 400_000;
    /// @notice A proposed alert with no answer from the book after this long is armed again, so
    ///         a lost callback can neither silence it nor hold its slot for good.
    uint256 public constant PROPOSAL_TIMEOUT = 600;

    struct Book {
        uint256 chainId;
        address book;
        address pool;
        address oracle; // RegimeOracle on the same chain; 0 = no REGIME_IS alerts fire
        int24 lastTick;
        uint8 regime;
        uint64 regimeSeq;
    }

    /// @dev One slot per mirrored alert.
    struct Mirror {
        uint8 kind;
        uint8 state;
        bool repeat;
        int24 level;
        int24 anchor;
        uint32 cooldown;
        uint64 validUntil;
        uint64 nextAt; // no proposal before this Reactive Network time (cooldown)
    }

    Book[] public books;
    mapping(bytes32 => uint256) internal _poolBook; // keccak(chainId, pool) => index + 1
    mapping(bytes32 => uint256) internal _bookIdx; // keccak(chainId, book) => index + 1
    mapping(bytes32 => uint256) internal _oracleBook; // keccak(chainId, oracle) => index + 1

    /// @notice key = book index << 128 | alert id
    mapping(uint256 => Mirror) public mirror;
    /// @notice Armed or proposed alerts per book (capped at MAX_ARMED).
    mapping(uint256 => uint256) public liveCount;
    mapping(uint256 => uint256[]) internal _armedPrice; // book => armed price/move keys
    mapping(uint256 => uint256[]) internal _armedRegime; // book => armed REGIME_IS keys
    mapping(uint256 => uint256[]) internal _inflight; // book => proposed keys
    mapping(uint256 => uint256) internal _armedPos; // key => index + 1 in its list
    /// @notice key => Reactive Network time of its last proposal.
    mapping(uint256 => uint256) public proposedAt;
    /// @notice book => owner => live (armed or proposed) alerts.
    mapping(uint256 => mapping(address => uint256)) public liveOf;
    mapping(uint256 => address) internal _ownerOf; // key => owner

    constructor() payable { }

    // ================================================================ admin

    /// @notice Registers a book and subscribes to its pool's swaps, all of its logs, and the
    ///         oracle's regime updates (skipped when `oracle` is 0).
    function addBook(uint256 chainId, address book, address pool, address oracle) external onlyOwner {
        bytes32 pk = keccak256(abi.encode(chainId, pool));
        bytes32 bk = keccak256(abi.encode(chainId, book));
        bytes32 ok = keccak256(abi.encode(chainId, oracle));
        require(_poolBook[pk] == 0 && _bookIdx[bk] == 0, "alerts: dup");
        require(oracle == address(0) || _oracleBook[ok] == 0, "alerts: dup oracle");
        books.push(Book(chainId, book, pool, oracle, 0, 0, 0));
        uint256 b = books.length;
        _poolBook[pk] = b;
        _bookIdx[bk] = b;
        _subscribe(chainId, pool, EventConfig.SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        _subscribe(chainId, book, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        if (oracle != address(0)) {
            _oracleBook[ok] = b;
            _subscribe(chainId, oracle, EventConfig.REGIME_UPDATED, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        emit AlertBookAdded(b - 1, chainId, book, pool, oracle);
    }

    // ================================================================ views

    function bookCount() external view returns (uint256) {
        return books.length;
    }

    /// @return price armed price/move alerts of `book`; regime armed REGIME_IS alerts
    function armedCount(uint256 book) external view returns (uint256 price, uint256 regime) {
        return (_armedPrice[book].length, _armedRegime[book].length);
    }

    /// @notice Mirror key of alert `id` in book `book`.
    function keyOf(uint256 book, uint256 id) public pure returns (uint256) {
        return (book << 128) | id;
    }

    // ================================================================ react

    /// @notice Entry point: the system contract delivers every subscribed log here.
    function react(LogRecord calldata log) external onlySystem {
        _checkFunding();
        uint256 t0 = log.topic0;
        if (t0 == EventConfig.SWAP) {
            uint256 b = _poolBook[keccak256(abi.encode(log.chainId, log.contractAddress))];
            if (b != 0) {
                _onSwap(b - 1, log);
                _rearmTimedOut(b - 1);
            }
            return;
        }
        if (t0 == EventConfig.REGIME_UPDATED) {
            uint256 o = _oracleBook[keccak256(abi.encode(log.chainId, log.contractAddress))];
            if (o != 0) {
                _onRegime(o - 1, log);
                _rearmTimedOut(o - 1);
            }
            return;
        }
        uint256 bi = _bookIdx[keccak256(abi.encode(log.chainId, log.contractAddress))];
        if (bi == 0) return;
        uint256 key = keyOf(bi - 1, log.topic1);
        if (t0 == T.ALERT_CREATED) _onCreated(bi - 1, key, address(uint160(log.topic2)), log.data);
        else if (t0 == T.ALERT_TRIGGERED) _onTriggered(key, log.data);
        else if (t0 == T.ALERT_SKIPPED) _onSkipped(key, abi.decode(log.data, (uint8)));
        else if (t0 == T.ALERT_AMENDED) _onAmended(key, log.data);
        else if (t0 == T.ALERT_CANCELLED || t0 == T.ALERT_EXPIRED) _retire(key);
    }

    function _onSwap(uint256 b, LogRecord calldata log) internal {
        (,,,, int24 tick,) = abi.decode(log.data, (int128, int128, uint160, uint128, int24, uint24));
        Book storage bk = books[b];
        bk.lastTick = tick;
        _scan(b, bk, _armedPrice[b], tick, log.blockNumber);
    }

    function _onRegime(uint256 b, LogRecord calldata log) internal {
        Book storage bk = books[b];
        if (address(uint160(log.topic3)) != bk.pool) return; // another pool's regime
        (uint8 regime,,,,, uint64 seq,) =
            abi.decode(log.data, (uint8, uint8, int256, int256, int256, uint64, uint256));
        if (seq <= bk.regimeSeq) return; // stale or duplicate delivery
        (bk.regime, bk.regimeSeq) = (regime, seq);
        _scan(b, bk, _armedRegime[b], bk.lastTick, log.blockNumber);
    }

    /// @dev Walks one armed list newest first. Expired alerts are proposed too, so the book
    ///      closes them and the slot frees up.
    function _scan(uint256 b, Book storage bk, uint256[] storage list, int24 tick, uint256 originBlock) internal {
        uint8 regime = bk.regime;
        uint256 fires;
        for (uint256 i = list.length; i > 0; --i) {
            uint256 key = list[i - 1];
            Mirror storage m = mirror[key];
            bool expired = m.validUntil != 0 && block.timestamp > m.validUntil;
            if (!expired && (m.nextAt > block.timestamp || !_met(m, tick, regime))) continue;
            if (fires == MAX_FIRES) {
                emit AlertsDeferred(b, list.length);
                return;
            }
            _removeArmed(list, key);
            m.state = PROPOSED;
            _inflight[b].push(key);
            _armedPos[key] = _inflight[b].length;
            proposedAt[key] = block.timestamp;
            bytes memory payload = abi.encodeWithSelector(
                AlertBook.fire.selector,
                address(0), // overwritten with this contract's address by the network
                uint256(uint128(key)),
                tick,
                regime,
                originBlock
            );
            _callback(bk.chainId, bk.book, GAS_FIRE, payload);
            emit AlertProposed(key, bk.chainId, tick, regime);
            ++fires;
        }
    }

    function _met(Mirror storage m, int24 tick, uint8 regime) internal view returns (bool) {
        uint8 k = m.kind;
        if (k == C.PRICE_ABOVE) return tick >= m.level;
        if (k == C.PRICE_BELOW) return tick <= m.level;
        if (k == C.REGIME_IS) return regime == uint8(uint24(m.level));
        int256 d = int256(tick) - int256(m.anchor);
        return (d < 0 ? -d : d) >= int256(m.level);
    }

    // ================================================================ alert mirror

    function _onCreated(uint256 b, uint256 key, address owner, bytes calldata data) internal {
        if (mirror[key].state != 0) return; // duplicate delivery
        (uint8 kind, int24 level, int24 anchor, bool repeat, uint32 cooldown, uint64 validUntil,,) =
            abi.decode(data, (uint8, int24, int24, bool, uint32, uint64, address, bytes32));
        if (kind > C.MOVE_BPS) {
            emit AlertRejected(key, "unknown kind");
            return;
        }
        if (liveCount[b] >= MAX_ARMED) {
            emit AlertRejected(key, "book full");
            return;
        }
        if (liveOf[b][owner] >= MAX_PER_OWNER) {
            emit AlertRejected(key, "owner cap");
            return;
        }
        liveCount[b] += 1;
        liveOf[b][owner] += 1;
        _ownerOf[key] = owner;
        mirror[key] = Mirror({
            kind: kind,
            state: ARMED,
            repeat: repeat,
            level: level,
            anchor: anchor,
            cooldown: cooldown,
            validUntil: validUntil,
            nextAt: 0
        });
        _arm(key, kind);
        emit AlertMirrored(key, kind, level);
    }

    function _onTriggered(uint256 key, bytes calldata data) internal {
        Mirror storage m = mirror[key];
        if (m.state != PROPOSED) return; // duplicate delivery
        _removeArmed(_inflight[key >> 128], key);
        if (!m.repeat) {
            _retire(key);
            return;
        }
        (, int24 tick,,) = abi.decode(data, (uint8, int24, uint8, uint256));
        m.anchor = tick;
        m.nextAt = uint64(block.timestamp + m.cooldown);
        m.state = ARMED;
        _arm(key, m.kind);
    }

    function _onSkipped(uint256 key, uint8 reason) internal {
        Mirror storage m = mirror[key];
        if (C.isTransient(reason)) {
            if (m.state != PROPOSED) return; // redelivered after a re-arm
            _removeArmed(_inflight[key >> 128], key);
            m.state = ARMED;
            _arm(key, m.kind);
            emit AlertRearmed(key, reason);
        } else {
            _retire(key);
        }
    }

    function _onAmended(uint256 key, bytes calldata data) internal {
        Mirror storage m = mirror[key];
        if (m.state != ARMED && m.state != PROPOSED) return;
        (int24 level, uint32 cooldown) = abi.decode(data, (int24, uint32));
        (m.level, m.cooldown) = (level, cooldown);
    }

    function _retire(uint256 key) internal {
        Mirror storage m = mirror[key];
        uint8 s = m.state;
        if (s == 0 || s == DONE) return;
        uint256 b = key >> 128;
        if (s == ARMED) _removeArmed(m.kind == C.REGIME_IS ? _armedRegime[b] : _armedPrice[b], key);
        else _removeArmed(_inflight[b], key);
        m.state = DONE;
        liveCount[b] -= 1;
        liveOf[b][_ownerOf[key]] -= 1;
        emit AlertRetired(key);
    }

    /// @dev Proposals older than PROPOSAL_TIMEOUT go back to their armed list.
    function _rearmTimedOut(uint256 b) internal {
        uint256[] storage inf = _inflight[b];
        for (uint256 i = inf.length; i > 0; --i) {
            uint256 key = inf[i - 1];
            if (block.timestamp < proposedAt[key] + PROPOSAL_TIMEOUT) continue;
            _removeArmed(inf, key);
            Mirror storage m = mirror[key];
            m.state = ARMED;
            _arm(key, m.kind);
            emit AlertRearmed(key, REARM_TIMEOUT);
        }
    }

    /// @notice `AlertRearmed` reason used when a proposal timed out.
    uint8 public constant REARM_TIMEOUT = 255;

    /// @notice Alerts of `book` proposed and waiting for the book's answer.
    function inflightCount(uint256 book) external view returns (uint256) {
        return _inflight[book].length;
    }

    function _arm(uint256 key, uint8 kind) internal {
        uint256 b = key >> 128;
        uint256[] storage list = kind == C.REGIME_IS ? _armedRegime[b] : _armedPrice[b];
        list.push(key);
        _armedPos[key] = list.length;
    }

    function _removeArmed(uint256[] storage list, uint256 key) internal {
        uint256 pos = _armedPos[key];
        if (pos == 0) return;
        uint256 last = list[list.length - 1];
        list[pos - 1] = last;
        _armedPos[last] = pos;
        list.pop();
        delete _armedPos[key];
    }
}
