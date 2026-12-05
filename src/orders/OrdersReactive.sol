// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { PronoiaReactive } from "../core/PronoiaReactive.sol";
import { EventConfig } from "../core/EventConfig.sol";
import { IOrdersReactiveEvents, OrderCodes as C, Regime } from "../core/Events.sol";
import { VaultHub } from "./VaultHub.sol";

interface IRegimeSource {
    function regimeOfChain(uint256 chainId) external view returns (uint256);
}

/// @title OrdersReactive
/// @notice Reactive contract on Reactive Network for Standing Orders (Set It and Forget It).
///         It mirrors every vault's orders from VaultHub logs (event-sourced), subscribes at
///         runtime to stablecoin `Transfer`s into each new vault (paycheck SPLIT), runs a cron
///         cursor for time-based orders (DCA, RECURRING, DEADMAN), keeps a rolling outflow sum
///         per vault (BREAKER), watches the hub's pool for REBALANCE drift, relays a DEADMAN
///         succession on one chain to linked vaults on other chains, and reads the Nous regime
///         from ReflexReactive to defer DCA in TOXIC markets.
contract OrdersReactive is PronoiaReactive, IOrdersReactiveEvents {
    uint8 internal constant DCA = C.DCA;
    uint8 internal constant SPLIT = C.SPLIT;
    uint8 internal constant DEADMAN = C.DEADMAN;
    uint8 internal constant BREAKER = C.BREAKER;
    uint8 internal constant RECURRING = C.RECURRING;
    uint8 internal constant REBALANCE = C.REBALANCE;
    uint8 internal constant DCA_CAPPED = C.DCA_CAPPED;
    uint8 internal constant DEADMAN_LINK = C.DEADMAN_LINK;
    uint8 internal constant PRICE_EXIT = C.PRICE_EXIT;

    uint8 internal constant A_DCA = C.A_DCA;
    uint8 internal constant A_SPLIT = C.A_SPLIT;
    uint8 internal constant A_ARM = C.A_ARM;
    uint8 internal constant A_SUCCESSION = C.A_SUCCESSION;
    uint8 internal constant A_FREEZE = C.A_FREEZE;
    uint8 internal constant A_UNFREEZE = C.A_UNFREEZE;
    uint8 internal constant A_PAY = C.A_PAY;
    uint8 internal constant A_REBALANCE = C.A_REBALANCE;
    uint8 internal constant A_LINKED_SUCCESSION = C.A_LINKED_SUCCESSION;
    uint8 internal constant A_PRICE_EXIT = C.A_PRICE_EXIT;

    /// @notice Price-driven orders (REBALANCE, PRICE_EXIT) watched per hub, and linked vaults
    ///         per DEADMAN (I4).
    uint256 public constant MAX_WATCHED = 8;
    /// @notice Price-driven orders one vault may have watched, so a single vault cannot fill
    ///         MAX_WATCHED for everyone (a PRICE_EXIT with an unreachable floor never leaves).
    uint256 public constant MAX_WATCHED_PER_VAULT = 2;
    uint256 public constant MAX_LINKS = 4;
    uint64 public constant GAS_PRICE_EXIT = 400_000;
    uint256 internal constant Q96 = 1 << 96;

    /// @notice At most K order proposals per cron tick, scanning at most SCAN entries (I4).
    uint256 public constant K = 4;
    uint256 public constant SCAN = 16;
    /// @dev Same breaker buckets as PronoiaVault: BUCKETS buckets of window / (BUCKETS - 1).
    uint256 internal constant BUCKETS = 17;
    /// @notice A proposal with no OrderExecuted/OrderSkipped after this long may be retried.
    uint256 public constant PENDING_TIMEOUT = 600;

    /// @notice Callback gas limits. The destination proxy withholds 130k (80k extra + 50k charge)
    ///         from each, so the rest must cover hub.run's cold cost, measured in test/Orders.t.sol.
    uint64 public constant GAS_DCA = 400_000; // swap incl. TickLib, cold: ~122k
    uint64 public constant GAS_SPLIT = 450_000; // 4 fresh recipients + ref slot, cold: ~176k
    uint64 public constant GAS_ARM_FREEZE = 300_000; // FREEZE summing all 17 buckets, cold
    uint64 public constant GAS_SUCCESSION = 700_000; // 4 fresh heirs x (2 tokens + ETH), cold: ~414k
    uint64 public constant GAS_PAY = 350_000;
    uint64 public constant GAS_REBALANCE = 450_000;

    struct Hub {
        uint256 chainId;
        address hub;
        address stable; // token whose inbound transfers feed SPLIT orders
        address pool;
    }

    struct VaultM {
        uint32 hub; // index + 1
        uint64 lastPing;
        bool frozen;
        bytes32 splitKey;
        bytes32 deadmanKey;
        bytes32 breakerKey;
        address owner; // deposits from the owner are not paychecks
        uint128 bal0; // last Holdings snapshot (REBALANCE)
        uint128 bal1;
    }

    struct OrderM {
        uint256 chainId;
        address vault;
        uint64 orderId;
        uint8 kind;
        bool active;
        bool pending; // a callback is in flight
        uint64 pendingAt; // when it was proposed; stale after PENDING_TIMEOUT
        uint64 nextDue; // DCA
        uint32 every; // DCA
        uint32 silence; // DEADMAN
        uint32 grace; // DEADMAN
        uint64 armedAt; // DEADMAN
        address token; // BREAKER: watched token; SPLIT: split token
        uint32 window; // BREAKER
        uint64 notBefore; // orders set under an active breaker wait one window (mirrors the vault)
        uint256 limit; // BREAKER: outflow limit; PRICE_EXIT: floor price (1e18)
        bool paused;
        uint16 target; // REBALANCE: token0 share of value, bps
        uint16 band; // REBALANCE: tolerated drift, bps
    }

    struct Bucket {
        uint64 id;
        uint256 amount;
    }

    address public immutable regimeSource;

    Hub[] public hubs;
    mapping(bytes32 => uint256) internal _hubOf; // keccak(chainId, hub) => index + 1
    mapping(bytes32 => VaultM) public vaultMirror; // keccak(chainId, vault)
    mapping(bytes32 => OrderM) public orderMirror; // keccak(chainId, vault, orderId)
    mapping(bytes32 => Bucket[BUCKETS]) internal _buckets; // vault key => breaker-token outflows
    bytes32[] public timed; // DCA, RECURRING and DEADMAN order keys, scanned by the cron cursor
    mapping(bytes32 => uint256) internal _poolHub; // keccak(chainId, pool) => hub index + 1
    mapping(uint256 => bool) public watching; // hub index => pool Swap subscribed
    mapping(uint256 => bytes32[]) internal _watched; // hub index => REBALANCE / PRICE_EXIT keys
    /// @notice vault key => its entries in the watch lists (dropped lazily once inactive).
    mapping(bytes32 => uint256) public watchedOf;
    mapping(bytes32 => bytes32[]) internal _links; // source DEADMAN key => DEADMAN_LINK keys
    uint256 public cursor;
    uint256 public cronTopic;
    uint256 public ticks;

    event HubAdded(uint256 indexed chainId, address hub, address stable);
    event CronSet(uint256 topic);
    event OrderMirrored(bytes32 indexed key, uint8 kind);
    event ActionProposed(bytes32 indexed key, uint256 indexed chainId, address vault, uint8 action, uint256 amount);
    event DcaDeferred(bytes32 indexed key, uint256 regime);

    constructor(address regimeSource_) payable {
        regimeSource = regimeSource_;
    }

    // ---------------------------------------------------------------- admin

    function addHub(uint256 chainId, address hub, address stable, address pool) external onlyOwner {
        bytes32 hk = keccak256(abi.encode(chainId, hub));
        require(_hubOf[hk] == 0, "orders: dup");
        hubs.push(Hub(chainId, hub, stable, pool));
        _hubOf[hk] = hubs.length;
        _subscribe(chainId, hub, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        emit HubAdded(chainId, hub, stable);
    }

    /// @notice Switch the cron cadence (e.g. Cron10 for a demo, Cron100/1000 for steady state),
    ///         or pass 0 to stop cron billing entirely.
    function setCron(uint256 topic) external onlyOwner {
        uint256 n = _subs.length;
        for (uint256 i; i < n; ++i) {
            if (_subs[i].target == EventConfig.CRON_SOURCE) {
                _unsubscribeAt(i);
                break;
            }
        }
        cronTopic = topic;
        if (topic != 0) {
            _subscribe(block.chainid, EventConfig.CRON_SOURCE, topic, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
        }
        emit CronSet(topic);
    }

    function hubCount() external view returns (uint256) {
        return hubs.length;
    }

    function timedCount() external view returns (uint256) {
        return timed.length;
    }

    // ---------------------------------------------------------------- react

    /// @notice Entry point: the system contract delivers every subscribed log here.
    function react(LogRecord calldata log) external onlySystem {
        _checkFunding();
        if (log.contractAddress == EventConfig.CRON_SOURCE) {
            if (log.topic0 == cronTopic) _onCron();
            return;
        }
        if (log.topic0 == EventConfig.TRANSFER) {
            _onTransfer(log);
            return;
        }
        if (log.topic0 == EventConfig.SWAP) {
            uint256 ph = _poolHub[keccak256(abi.encode(log.chainId, log.contractAddress))];
            if (ph != 0) _onPoolSwap(ph - 1, log.data);
            return;
        }
        uint256 h = _hubOf[keccak256(abi.encode(log.chainId, log.contractAddress))];
        if (h == 0) return;
        uint256 t0 = log.topic0;
        address vault = address(uint160(log.topic1));
        if (t0 == EventConfig.VAULT_CREATED) _onVaultCreated(h, log.chainId, vault, address(uint160(log.topic2)));
        else if (t0 == EventConfig.ORDER_SET) _onOrderSet(h, log.chainId, vault, log.topic2, log.data);
        else if (t0 == EventConfig.ORDER_CANCELLED || t0 == EventConfig.ORDER_COMPLETED) {
            orderMirror[_ok(log.chainId, vault, log.topic2)].active = false;
        } else if (t0 == EventConfig.ORDER_PAUSED) {
            orderMirror[_ok(log.chainId, vault, log.topic2)].paused = abi.decode(log.data, (bool));
        } else if (t0 == EventConfig.ORDER_AMENDED) {
            _onAmended(log.chainId, vault, log.topic2, abi.decode(log.data, (bytes)));
        } else if (t0 == EventConfig.OWNER_RECOVERED) {
            VaultM storage rv = vaultMirror[_vk(log.chainId, vault)];
            rv.owner = address(uint160(log.topic3));
            rv.lastPing = uint64(block.timestamp);
        } else if (t0 == EventConfig.HOLDINGS) {
            (uint256 b0, uint256 b1,) = abi.decode(log.data, (uint256, uint256, uint256));
            VaultM storage vm_ = vaultMirror[_vk(log.chainId, vault)];
            (vm_.bal0, vm_.bal1) = (uint128(b0), uint128(b1));
        }
        else if (t0 == EventConfig.PING) _onPing(log.chainId, vault, abi.decode(log.data, (uint256)));
        else if (t0 == EventConfig.OUTFLOW) _onOutflow(log.chainId, vault, address(uint160(log.topic2)), log.data);
        else if (t0 == EventConfig.ORDER_EXECUTED) _onExecuted(log.chainId, vault, log.topic2, log.data);
        else if (t0 == EventConfig.ORDER_SKIPPED) _onSkipped(log.chainId, vault, log.topic2);
    }

    // ---------------------------------------------------------------- hub events

    function _onVaultCreated(uint256 h, uint256 chainId, address vault, address vaultOwner) internal {
        VaultM storage v = vaultMirror[_vk(chainId, vault)];
        if (v.hub != 0) return;
        v.hub = uint32(h);
        v.owner = vaultOwner;
        v.lastPing = uint64(block.timestamp);
        // Runtime subscription: stablecoin transfers *to this vault* only (topic2 = to).
        _subscribe(chainId, hubs[h - 1].stable, EventConfig.TRANSFER, REACTIVE_IGNORE, uint256(uint160(vault)), REACTIVE_IGNORE);
    }

    function _onOrderSet(uint256 h, uint256 chainId, address vault, uint256 orderId, bytes calldata data) internal {
        (uint8 kind, bytes memory params) = abi.decode(data, (uint8, bytes));
        bytes32 key = _ok(chainId, vault, orderId);
        bytes32 vk = _vk(chainId, vault);
        OrderM storage o = orderMirror[key];
        if (o.vault != address(0)) return; // duplicate delivery
        o.chainId = chainId;
        o.vault = vault;
        o.orderId = uint64(orderId);
        o.kind = kind;
        o.active = true;
        bytes32 bk = vaultMirror[vk].breakerKey;
        if (kind != BREAKER && bk != bytes32(0) && orderMirror[bk].active) {
            o.notBefore = uint64(block.timestamp + orderMirror[bk].window);
        }
        uint64 start = o.notBefore > block.timestamp ? o.notBefore : uint64(block.timestamp);
        if (kind == DCA || kind == DCA_CAPPED) {
            (,, uint32 every,) = abi.decode(params, (bool, uint256, uint32, uint16));
            o.every = every;
            o.nextDue = start;
            timed.push(key);
        } else if (kind == RECURRING) {
            (address token,,, uint32 every,) = abi.decode(params, (address, address, uint256, uint32, uint32));
            o.token = token;
            o.every = every;
            o.nextDue = start;
            timed.push(key);
        } else if (kind == REBALANCE) {
            (uint16 target, uint16 band,, uint32 minInterval) = abi.decode(params, (uint16, uint16, uint16, uint32));
            (o.target, o.band, o.every, o.nextDue) = (target, band, minInterval, start);
            _watch(h - 1, key);
        } else if (kind == PRICE_EXIT) {
            (uint256 floor,,) = abi.decode(params, (uint256, uint16, uint16));
            (o.limit, o.nextDue) = (floor, start);
            _watch(h - 1, key);
        } else if (kind == DEADMAN_LINK) {
            (,, uint256 srcChain, address srcVault, uint256 srcOrder,) =
                abi.decode(params, (address[], uint16[], uint256, address, uint256, uint32));
            bytes32 srcKey = _ok(srcChain, srcVault, srcOrder);
            if (_links[srcKey].length >= MAX_LINKS) {
                o.active = false;
                emit LinkRejected(key, "too many links");
            } else {
                _links[srcKey].push(key);
                emit LinkMirrored(key, srcChain, srcVault);
            }
        } else if (kind == SPLIT) {
            (address token,,) = abi.decode(params, (address, address[], uint16[]));
            o.token = token;
            vaultMirror[vk].splitKey = key;
        } else if (kind == DEADMAN) {
            (,, uint32 silence, uint32 grace) = abi.decode(params, (address[], uint16[], uint32, uint32));
            o.silence = silence;
            o.grace = grace;
            vaultMirror[vk].deadmanKey = key;
            timed.push(key);
        } else if (kind == BREAKER) {
            (address token, uint32 window, uint256 limit,) = abi.decode(params, (address, uint32, uint256, address));
            o.token = token;
            o.window = window;
            o.limit = limit;
            vaultMirror[vk].breakerKey = key;
            delete _buckets[vk];
        }
        emit OrderMirrored(key, kind);
    }

    /// @dev Re-reads the schedule fields of an amended order. The vault only allows amending
    ///      kinds whose list membership does not change, so no list is touched here.
    function _onAmended(uint256 chainId, address vault, uint256 orderId, bytes memory params) internal {
        OrderM storage o = orderMirror[_ok(chainId, vault, orderId)];
        if (!o.active) return;
        uint8 k = o.kind;
        if (k == DCA || k == DCA_CAPPED) {
            (,, o.every,) = abi.decode(params, (bool, uint256, uint32, uint16));
        } else if (k == RECURRING) {
            (o.token,,, o.every,) = abi.decode(params, (address, address, uint256, uint32, uint32));
        } else if (k == REBALANCE) {
            (o.target, o.band,, o.every) = abi.decode(params, (uint16, uint16, uint16, uint32));
        } else if (k == PRICE_EXIT) {
            (o.limit,,) = abi.decode(params, (uint256, uint16, uint16));
        } else if (k == SPLIT) {
            (o.token,,) = abi.decode(params, (address, address[], uint16[]));
        } else if (k == DEADMAN) {
            (,, o.silence, o.grace) = abi.decode(params, (address[], uint16[], uint32, uint32));
        }
        // a shorter period applies from now; a longer one from the next run
        if (o.every != 0 && o.nextDue > block.timestamp + o.every) o.nextDue = uint64(block.timestamp + o.every);
        bytes32 bk = vaultMirror[_vk(chainId, vault)].breakerKey;
        if (bk != bytes32(0) && orderMirror[bk].active) {
            o.notBefore = uint64(block.timestamp + orderMirror[bk].window);
            if (o.nextDue < o.notBefore) o.nextDue = o.notBefore;
        }
        o.pending = false;
    }

    function _onPing(uint256 chainId, address vault, uint256 ts) internal {
        VaultM storage v = vaultMirror[_vk(chainId, vault)];
        v.lastPing = uint64(ts);
        bytes32 dk = v.deadmanKey;
        if (dk != bytes32(0)) {
            OrderM storage o = orderMirror[dk];
            o.armedAt = 0; // owner is alive: any armed succession is void on the vault too
            o.pending = false;
        }
    }

    function _onOutflow(uint256 chainId, address vault, address token, bytes calldata data) internal {
        (uint256 amount, uint256 ts) = abi.decode(data, (uint256, uint256));
        bytes32 vk = _vk(chainId, vault);
        VaultM storage v = vaultMirror[vk];
        bytes32 bk = v.breakerKey;
        if (bk == bytes32(0)) return;
        OrderM storage o = orderMirror[bk];
        if (!o.active || o.token != token) return;
        uint256 len = o.window / (BUCKETS - 1);
        if (len == 0) len = 1;
        uint64 id = uint64(ts / len);
        Bucket[BUCKETS] storage bs = _buckets[vk];
        Bucket storage b = bs[id % BUCKETS];
        if (b.id != id) (b.id, b.amount) = (id, 0);
        b.amount += amount;
        if (v.frozen) return;
        // a lost FREEZE callback must not disable the breaker forever
        if (o.pending && block.timestamp < uint256(o.pendingAt) + PENDING_TIMEOUT) return;
        uint256 sum;
        for (uint256 i; i < BUCKETS; ++i) {
            if (bs[i].amount != 0 && id - bs[i].id < BUCKETS) sum += bs[i].amount;
        }
        if (sum > o.limit) _propose(bk, o, A_FREEZE, 0, bytes32(0), GAS_ARM_FREEZE);
    }

    function _onExecuted(uint256 chainId, address vault, uint256 orderId, bytes calldata data) internal {
        (uint8 action, uint256 ts) = abi.decode(data, (uint8, uint256));
        OrderM storage o = orderMirror[_ok(chainId, vault, orderId)];
        o.pending = false;
        if (action == A_DCA || action == A_PAY || action == A_REBALANCE) {
            o.nextDue = uint64(ts + o.every);
        } else if (action == A_ARM) {
            o.armedAt = uint64(ts);
        } else if (action == A_SUCCESSION) {
            o.active = false;
            _relayLinks(_ok(chainId, vault, orderId), chainId);
        } else if (action == A_LINKED_SUCCESSION || action == A_PRICE_EXIT) {
            o.active = false;
        } else if (action == A_FREEZE) {
            vaultMirror[_vk(chainId, vault)].frozen = true;
        } else if (action == A_UNFREEZE) {
            vaultMirror[_vk(chainId, vault)].frozen = false;
        }
    }

    /// @dev Time- and price-driven orders back off for PENDING_TIMEOUT after a skip instead of
    ///      re-proposing on every tick or swap (e.g. a succession refused while the vault is
    ///      frozen); SPLIT and BREAKER are released at once so the next transfer/outflow counts.
    function _onSkipped(uint256 chainId, address vault, uint256 orderId) internal {
        OrderM storage o = orderMirror[_ok(chainId, vault, orderId)];
        if (o.kind != SPLIT && o.kind != BREAKER) {
            o.pending = true;
            o.pendingAt = uint64(block.timestamp);
            // the run did not happen: retry once the back-off ends, not a whole period later
            if (o.nextDue > block.timestamp) o.nextDue = uint64(block.timestamp);
        } else {
            o.pending = false;
        }
    }

    // ---------------------------------------------------------------- transfers (SPLIT)

    function _onTransfer(LogRecord calldata log) internal {
        address from = address(uint160(log.topic1));
        address vault = address(uint160(log.topic2));
        VaultM storage v = vaultMirror[_vk(log.chainId, vault)];
        if (v.hub == 0 || v.splitKey == bytes32(0)) return;
        Hub storage hb = hubs[v.hub - 1];
        // not a paycheck: pool proceeds, the vault itself, or the owner topping up
        if (log.contractAddress != hb.stable || from == hb.pool || from == vault || from == v.owner) return;
        OrderM storage o = orderMirror[v.splitKey];
        if (!o.active || o.paused || o.token != log.contractAddress || v.frozen || block.timestamp < o.notBefore) {
            return;
        }
        uint256 amount = abi.decode(log.data, (uint256));
        bytes32 ref = keccak256(abi.encode(log.chainId, log.txHash, log.logIndex));
        _propose(v.splitKey, o, A_SPLIT, amount, ref, GAS_SPLIT);
        o.pending = false; // splits are independent per transfer; the vault dedupes by ref
    }

    // ---------------------------------------------------------------- cron

    function _onCron() internal {
        ++ticks;
        uint256 n = timed.length;
        if (n == 0) return;
        uint256 proposals;
        uint256 scan = n < SCAN ? n : SCAN;
        uint256 c = cursor;
        for (uint256 s; s < scan && proposals < K; ++s) {
            bytes32 key = timed[c % n];
            c++;
            OrderM storage o = orderMirror[key];
            if (!o.active || o.paused || (o.pending && block.timestamp < uint256(o.pendingAt) + PENDING_TIMEOUT)) {
                continue;
            }
            if (block.timestamp < o.notBefore) continue;
            VaultM storage v = vaultMirror[_vk(o.chainId, o.vault)];
            bool frozen = v.frozen;
            if (o.kind == RECURRING) {
                if (frozen || block.timestamp < o.nextDue) continue;
                o.nextDue = uint64(block.timestamp + o.every);
                _propose(key, o, A_PAY, 0, bytes32(0), GAS_PAY);
                ++proposals;
            } else if (o.kind == DCA || o.kind == DCA_CAPPED) {
                if (frozen || block.timestamp < o.nextDue) continue;
                uint256 regime = _regime(o.chainId);
                if (regime == Regime.TOXIC) {
                    emit DcaDeferred(key, regime);
                    continue;
                }
                o.nextDue = uint64(block.timestamp + o.every); // optimistic; resynced on OrderExecuted
                _propose(key, o, A_DCA, 0, bytes32(0), GAS_DCA);
                ++proposals;
            } else if (o.kind == DEADMAN) {
                // a Ping after arming voids it on the vault; _onPing only clears the latest DEADMAN
                if (o.armedAt != 0 && v.lastPing >= o.armedAt) o.armedAt = 0;
                if (o.armedAt == 0) {
                    if (block.timestamp >= uint256(v.lastPing) + o.silence) {
                        _propose(key, o, A_ARM, 0, bytes32(0), GAS_ARM_FREEZE);
                        ++proposals;
                    }
                } else if (!frozen && block.timestamp >= uint256(o.armedAt) + o.grace) {
                    _propose(key, o, A_SUCCESSION, 0, bytes32(0), GAS_SUCCESSION);
                    ++proposals;
                }
            }
        }
        cursor = c % n;
    }

    // ---------------------------------------------------------------- price-driven orders (pool swaps)

    function _watch(uint256 h, bytes32 key) internal {
        OrderM storage o = orderMirror[key];
        bytes32 vk = _vk(o.chainId, o.vault);
        if (_watched[h].length >= MAX_WATCHED || watchedOf[vk] >= MAX_WATCHED_PER_VAULT) {
            o.active = false;
            emit OrderRejected(key, _watched[h].length >= MAX_WATCHED ? "watch list full" : "vault watch cap");
            return;
        }
        watchedOf[vk] += 1;
        _watched[h].push(key);
        if (!watching[h]) {
            Hub storage hb = hubs[h];
            watching[h] = true;
            _poolHub[keccak256(abi.encode(hb.chainId, hb.pool))] = h + 1;
            _subscribe(hb.chainId, hb.pool, EventConfig.SWAP, REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE);
            emit RebalanceWatchStarted(hb.chainId, hb.pool);
        }
    }

    /// @dev On each pool swap: PRICE_EXIT orders fire once the price is at or below their floor;
    ///      REBALANCE orders price the mirrored holdings and fire when the token0 share left its
    ///      band. Inactive entries are dropped here.
    function _onPoolSwap(uint256 h, bytes calldata data) internal {
        (,, uint160 sp,,,) = abi.decode(data, (int128, int128, uint160, uint128, int24, uint24));
        uint256 price = (uint256(sp) * sp / Q96) * 1e18 / Q96;
        bytes32[] storage list = _watched[h];
        uint256 proposals;
        for (uint256 i = list.length; i > 0 && proposals < K; --i) {
            bytes32 key = list[i - 1];
            OrderM storage o = orderMirror[key];
            if (!o.active) {
                watchedOf[_vk(o.chainId, o.vault)] -= 1;
                list[i - 1] = list[list.length - 1];
                list.pop();
                continue;
            }
            if (o.paused || block.timestamp < o.nextDue || block.timestamp < o.notBefore) continue;
            if (o.pending && block.timestamp < uint256(o.pendingAt) + PENDING_TIMEOUT) continue;
            VaultM storage v = vaultMirror[_vk(o.chainId, o.vault)];
            if (v.frozen) continue;
            if (o.kind == PRICE_EXIT) {
                if (price <= o.limit && v.bal0 > 0) {
                    _propose(key, o, A_PRICE_EXIT, 0, bytes32(0), GAS_PRICE_EXIT);
                    ++proposals;
                }
                continue;
            }
            uint256 v0 = uint256(v.bal0) * price / 1e18;
            uint256 total = v0 + v.bal1;
            if (total == 0) continue;
            uint256 share = v0 * 10_000 / total;
            if (share > uint256(o.target) + o.band || share + o.band < o.target) {
                _propose(key, o, A_REBALANCE, 0, bytes32(0), GAS_REBALANCE);
                emit RebalanceProposed(key, price, share);
                ++proposals;
            }
        }
    }

    // ---------------------------------------------------------------- linked succession

    function _relayLinks(bytes32 srcKey, uint256 srcChain) internal {
        bytes32[] storage links = _links[srcKey];
        for (uint256 i; i < links.length; ++i) {
            OrderM storage l = orderMirror[links[i]];
            if (!l.active || l.paused) continue;
            _propose(links[i], l, A_LINKED_SUCCESSION, 0, bytes32(0), GAS_SUCCESSION);
            emit LinkedSuccessionProposed(srcKey, links[i], srcChain);
        }
    }

    function linkCount(bytes32 srcKey) external view returns (uint256) {
        return _links[srcKey].length;
    }

    function watchedCount(uint256 hubIndex) external view returns (uint256) {
        return _watched[hubIndex].length;
    }

    function _regime(uint256 chainId) internal view returns (uint256) {
        if (regimeSource == address(0)) return Regime.CALM;
        try IRegimeSource(regimeSource).regimeOfChain(chainId) returns (uint256 r) {
            return r;
        } catch {
            return Regime.CALM;
        }
    }

    // ---------------------------------------------------------------- internals

    function _propose(bytes32 key, OrderM storage o, uint8 action, uint256 amount, bytes32 ref, uint64 gas) internal {
        o.pending = true;
        o.pendingAt = uint64(block.timestamp);
        Hub storage hb = hubs[vaultMirror[_vk(o.chainId, o.vault)].hub - 1];
        bytes memory payload =
            abi.encodeWithSelector(VaultHub.run.selector, address(0), o.vault, uint256(o.orderId), action, amount, ref);
        _callback(o.chainId, hb.hub, gas, payload);
        emit ActionProposed(key, o.chainId, o.vault, action, amount);
    }

    function _vk(uint256 chainId, address vault) internal pure returns (bytes32) {
        return keccak256(abi.encode(chainId, vault));
    }

    function _ok(uint256 chainId, address vault, uint256 orderId) internal pure returns (bytes32) {
        return keccak256(abi.encode(chainId, vault, orderId));
    }
}
