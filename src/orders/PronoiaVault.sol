// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { OrderCodes as K } from "../core/Events.sol";
import { IERC20 } from "../mocks/MockToken.sol";
import { PronoiaPool } from "../mocks/PronoiaPool.sol";

interface IVaultHub {
    function onOrderSet(uint256 orderId, uint8 kind, bytes calldata params) external;
    function onOrderCancelled(uint256 orderId) external;
    function onPing() external;
    function onOutflow(address token, uint256 amount) external;
    function onExecuted(uint256 orderId, uint8 action) external;
    function onInflow(address token, address from, uint256 amount) external;
    function onHoldings(uint256 bal0, uint256 bal1) external;
    function onAllowlist(address to, bool allowed, uint256 effectiveAt) external;
    function onAllowlistMode(bool enabled, uint256 effectiveAt) external;
    function onCompleted(uint256 orderId, uint32 runs) external;
    function onPaused(uint256 orderId, bool paused) external;
    function onAmended(uint256 orderId, bytes calldata params) external;
    function onRecoverySet(address recovery, uint32 delay) external;
    function onRecovered(address previous, address next) external;
}

/// @title PronoiaVault
/// @notice A user-owned vault (EIP-1167 clone deployed by VaultHub) that runs standing orders:
///         DCA (optionally price-capped), paycheck SPLIT, RECURRING payments, REBALANCE to a
///         target mix, PRICE_EXIT (sell below a floor), ALLOWANCE (a spender may pull up to a
///         limit per period), DEADMAN succession (also linked to a vault on another chain) and
///         an outflow BREAKER. It holds the pool's two tokens and native ETH.
///         Configuration is event-sourced: every owner action is mirrored as a VaultHub log that
///         OrdersReactive subscribes to. The reactive side can only ask for an order to run
///         (through the hub's callback); each action re-checks its own preconditions with this
///         chain's `block.timestamp` and balances, and can only pay the vault itself or the
///         recipients the owner listed in the order (I2).
///
///         BREAKER hardening (a stolen owner key must not be able to route around it): while a
///         breaker is active it can only be cancelled by its guardian, no second breaker can
///         replace it, every order set after it waits one breaker `window` before it can run,
///         and loosening the withdrawal allowlist waits one window too, so the guardian sees the
///         change and can `guardianFreeze()` first. A frozen vault pays nothing out and accepts
///         no new orders.
contract PronoiaVault {
    uint8 public constant DCA = K.DCA;
    uint8 public constant SPLIT = K.SPLIT;
    uint8 public constant DEADMAN = K.DEADMAN;
    uint8 public constant BREAKER = K.BREAKER;
    uint8 public constant RECURRING = K.RECURRING;
    uint8 public constant REBALANCE = K.REBALANCE;
    uint8 public constant DCA_CAPPED = K.DCA_CAPPED;
    uint8 public constant DEADMAN_LINK = K.DEADMAN_LINK;
    uint8 public constant PRICE_EXIT = K.PRICE_EXIT;
    uint8 public constant ALLOWANCE = K.ALLOWANCE;

    uint8 public constant A_DCA = K.A_DCA;
    uint8 public constant A_SPLIT = K.A_SPLIT;
    uint8 public constant A_ARM = K.A_ARM;
    uint8 public constant A_SUCCESSION = K.A_SUCCESSION;
    uint8 public constant A_FREEZE = K.A_FREEZE;
    uint8 public constant A_UNFREEZE = K.A_UNFREEZE;
    uint8 public constant A_PAY = K.A_PAY;
    uint8 public constant A_REBALANCE = K.A_REBALANCE;
    uint8 public constant A_LINKED_SUCCESSION = K.A_LINKED_SUCCESSION;
    uint8 public constant A_PRICE_EXIT = K.A_PRICE_EXIT;
    uint8 public constant A_PULL = K.A_PULL;
    /// @notice Outflow ring / breaker key for native ETH.
    address public constant ETH = address(0);

    /// @dev The breaker sums outflows in BUCKETS time buckets of window / (BUCKETS - 1) each, so it
    ///      always covers the whole window (and at most one bucket more). Unlike a ring of the last
    ///      N outflows, many dust withdrawals cannot push a large one out of the sum.
    uint256 internal constant BUCKETS = 17;

    struct Order {
        uint8 kind;
        bool active;
        uint64 lastRun;
        uint64 armedAt;
        uint64 notBefore; // set while a breaker is active: the guardian's review window
        bytes params;
        bool paused;
        uint32 runs;
    }

    struct Bucket {
        uint64 id; // block.timestamp / bucket length
        uint256 amount;
    }

    address public owner;
    IVaultHub public hub;
    PronoiaPool public pool;
    IERC20 public token0;
    IERC20 public token1;

    uint64 public lastPing;
    bool public frozen;
    address public guardian; // set by the active BREAKER order; only it can unfreeze
    uint256 public breakerId; // the active BREAKER order (0: none)
    uint32 public breakerWindow;
    address public breakerToken;

    /// @notice When on, `withdraw` may only pay the owner or an allowed address.
    bool public allowlistOn;
    /// @notice Pending switch-off time of the allowlist (0 = none pending).
    uint64 public allowlistOffAt;
    /// @notice to => time from which it is allowed (0 = not allowed).
    mapping(address => uint64) public allowedFrom;

    /// @notice May take ownership after the owner has been silent for `recoveryDelay`.
    address public recovery;
    uint32 public recoveryDelay;

    /// @notice ALLOWANCE bookkeeping: start of the current period and amount pulled in it.
    mapping(uint256 => uint64) public periodStart;
    mapping(uint256 => uint256) public pulledInPeriod;

    uint256 public orderCount;
    mapping(uint256 => Order) internal _orders;
    mapping(bytes32 => bool) public splitDone; // transfer ref => processed (no double split)
    Bucket[BUCKETS] internal _buckets; // outflows of breakerToken while a breaker is active

    event EthShareKept(address indexed heir, uint256 amount);
    event OrderLabeled(uint256 indexed orderId, bytes32 label);
    event AllOrdersPaused(uint256 count);

    /// @notice Owner's name for an order (vault-local, the reactive side does not need it).
    mapping(uint256 => bytes32) public labelOf;

    /// @notice State of one DEADMAN order, for "how long until my heirs get paid".
    struct Succession {
        uint256 orderId;
        uint64 armAt; // lastPing + silence: earliest time the switch can arm
        uint64 armedAt; // 0 while not armed (or disarmed by a later ping)
        uint64 payAt; // armedAt + grace once armed, else armAt + grace
        bool armed;
    }

    error NotOwner();
    error NotHub();
    error Frozen();
    error NotDue(uint256 nowTs, uint256 dueTs);
    error BadOrder();
    error Duplicate();
    error UnderLimit(uint256 sum, uint256 limit);
    error NotGuardian();
    error BreakerActive();
    error OrderIsPaused();
    error PriceAboveCap(uint256 price, uint256 cap);
    error PriceBelowFloor(uint256 price, uint256 floor);
    error InBand(uint256 share0Bps, uint256 targetBps);
    error NotAllowed(address to);
    error OwnerActive(uint256 lastPing, uint256 minSilence);
    error OverAllowance(uint256 requested, uint256 left);
    error NotSpender();
    error PoolToken();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
        _ping();
    }

    modifier onlyHub() {
        if (msg.sender != address(hub)) revert NotHub();
        _;
    }

    /// @notice Called once by the hub right after cloning.
    function initialize(address owner_, PronoiaPool pool_) external {
        require(address(hub) == address(0), "vault: init");
        owner = owner_;
        hub = IVaultHub(msg.sender);
        pool = pool_;
        token0 = pool_.token0();
        token1 = pool_.token1();
        lastPing = uint64(block.timestamp);
    }

    // ================================================================ owner

    function ping() external onlyOwner { }

    receive() external payable { }

    function withdrawETH(uint256 amount, address payable to) external onlyOwner {
        if (frozen) revert Frozen();
        if (to != owner && allowlistActive() && !isAllowed(to)) revert NotAllowed(to);
        _record(ETH, amount);
        (bool ok,) = to.call{ value: amount }("");
        require(ok, "vault: eth");
    }

    /// @notice Send the whole balance of a token that is not one of the pool's (sent here by
    ///         mistake or airdropped) to the owner. Pool tokens leave only through `withdraw`.
    function sweep(IERC20 token) external onlyOwner {
        if (frozen) revert Frozen();
        if (_isPoolToken(address(token))) revert PoolToken();
        require(token.transfer(owner, token.balanceOf(address(this))), "vault: sweep");
    }

    /// @notice Name a recovery address that may take over after `delay` seconds of owner
    ///         silence (at least 1 day). address(0) removes it. Any owner action resets the clock.
    function setRecovery(address recovery_, uint32 delay) external onlyOwner {
        require(recovery_ == address(0) || (delay >= 1 days && recovery_ != owner), "vault: recovery");
        (recovery, recoveryDelay) = (recovery_, delay);
        hub.onRecoverySet(recovery_, delay);
    }

    /// @notice Lost key: the recovery address becomes the owner. Not while frozen, so a breaker's
    ///         guardian still has the last word on a vault that is being drained.
    function recover() external {
        if (msg.sender != recovery || recovery == address(0)) revert NotOwner();
        if (frozen) revert Frozen();
        uint256 due = uint256(lastPing) + recoveryDelay;
        if (block.timestamp < due) revert NotDue(block.timestamp, due);
        address prev = owner;
        (owner, recovery) = (msg.sender, address(0));
        hub.onRecovered(prev, msg.sender);
        _ping();
    }

    /// @notice ALLOWANCE: the order's spender pulls up to `amount` per period to itself.
    function pull(uint256 id, uint256 amount) external {
        Order storage o = _orders[id];
        if (!o.active || o.kind != ALLOWANCE) revert BadOrder();
        if (o.paused) revert OrderIsPaused();
        if (frozen) revert Frozen();
        if (block.timestamp < o.notBefore) revert NotDue(block.timestamp, o.notBefore);
        (address token, address spender, uint256 limit, uint32 period) =
            abi.decode(o.params, (address, address, uint256, uint32));
        if (msg.sender != spender) revert NotSpender();
        if (allowlistActive() && !isAllowed(spender)) revert NotAllowed(spender);
        if (block.timestamp >= uint256(periodStart[id]) + period) {
            periodStart[id] = uint64(block.timestamp);
            pulledInPeriod[id] = 0;
        }
        uint256 used = pulledInPeriod[id];
        uint256 left = used >= limit ? 0 : limit - used; // an amendment may lower the limit mid-period
        if (amount > left) revert OverAllowance(amount, left);
        pulledInPeriod[id] += amount;
        o.runs += 1;
        o.lastRun = uint64(block.timestamp);
        _payOut(IERC20(token), spender, amount);
        hub.onExecuted(id, A_PULL);
        _holdings();
    }

    /// @notice Pull `amount` of a pool token from the caller into the vault.
    function deposit(IERC20 token, uint256 amount) external {
        if (token != token0 && token != token1) revert BadOrder();
        require(token.transferFrom(msg.sender, address(this), amount), "vault: deposit");
        hub.onInflow(address(token), msg.sender, amount);
        _holdings();
        if (msg.sender == owner) _ping();
    }

    function withdraw(IERC20 token, uint256 amount, address to) external onlyOwner {
        if (frozen) revert Frozen();
        if (to != owner && allowlistActive() && !isAllowed(to)) revert NotAllowed(to);
        _payOut(token, to, amount);
        _holdings();
    }

    /// @notice Allow or disallow a withdrawal destination. Removing is immediate; adding waits one
    ///         breaker window while a breaker is active.
    function setAllowed(address to, bool allowed) external onlyOwner {
        uint64 at = allowed ? _loosenAt() : 0;
        allowedFrom[to] = at;
        hub.onAllowlist(to, allowed, at);
    }

    /// @notice Turning the allowlist on is immediate; turning it off waits one breaker window
    ///         while a breaker is active.
    function setAllowlist(bool on) external onlyOwner {
        uint64 at;
        if (on) {
            (allowlistOn, allowlistOffAt) = (true, 0);
            at = uint64(block.timestamp);
        } else {
            at = _loosenAt();
            if (at == block.timestamp) (allowlistOn, allowlistOffAt) = (false, 0);
            else allowlistOffAt = at;
        }
        hub.onAllowlistMode(on, at);
    }

    /// @param params DCA: (bool zeroForOne, uint256 amount, uint32 every, uint16 slippageBps)
    ///               SPLIT: (address token, address[] to, uint16[] bps)
    ///               DEADMAN: (address[] heirs, uint16[] bps, uint32 silence, uint32 grace)
    ///               BREAKER: (address token, uint32 window, uint256 limit, address guardian)
    ///               RECURRING: (address token, address to, uint256 amount, uint32 every, uint32 maxRuns)
    ///               REBALANCE: (uint16 target0Bps, uint16 bandBps, uint16 slippageBps, uint32 minInterval)
    ///               DCA_CAPPED: DCA params + (uint256 limitPriceX18): buy at/below, sell at/above it
    ///               DEADMAN_LINK: (address[] heirs, uint16[] bps, uint256 srcChainId, address srcVault,
    ///                              uint256 srcOrderId, uint32 minSilence)
    ///               PRICE_EXIT: (uint256 floorPriceX18, uint16 sellBps, uint16 slippageBps)
    ///               ALLOWANCE: (address token, address spender, uint256 limit, uint32 period)
    function setOrder(uint8 kind, bytes calldata params) external onlyOwner returns (uint256 id) {
        if (frozen) revert Frozen();
        _validate(kind, params);
        id = ++orderCount;
        uint64 notBefore;
        if (kind == BREAKER) {
            if (breakerId != 0) revert BreakerActive();
            (breakerToken, breakerWindow,, guardian) = abi.decode(params, (address, uint32, uint256, address));
            breakerId = id;
            delete _buckets;
        } else if (breakerId != 0) {
            notBefore = uint64(block.timestamp + breakerWindow);
        }
        Order storage o = _orders[id];
        (o.kind, o.active, o.notBefore, o.params) = (kind, true, notBefore, params);
        hub.onOrderSet(id, kind, params);
    }

    /// @notice The owner cancels any order except the active breaker, which only its guardian can
    ///         retire (otherwise a stolen owner key would cancel it and then drain the vault).
    function cancelOrder(uint256 id) external {
        Order storage o = _orders[id];
        if (id == breakerId && id != 0) {
            if (msg.sender != guardian) revert NotGuardian();
            breakerId = 0;
        } else if (msg.sender != owner) {
            revert NotOwner();
        }
        if (!o.active) revert BadOrder();
        o.active = false;
        hub.onOrderCancelled(id);
        if (msg.sender == owner) _ping();
    }

    /// @notice Replace an order's parameters, keeping its kind, schedule and run count. The
    ///         breaker and linked successions cannot be amended (cancel and re-create them).
    ///         While a breaker is active the amended order waits one window again.
    function amendOrder(uint256 id, bytes calldata params) external onlyOwner {
        Order storage o = _orders[id];
        if (frozen) revert Frozen();
        if (!o.active || o.kind == BREAKER || o.kind == DEADMAN_LINK) revert BadOrder();
        _validate(o.kind, params);
        o.params = params;
        if (breakerId != 0) o.notBefore = uint64(block.timestamp + breakerWindow);
        hub.onAmended(id, params);
    }

    /// @notice Pause or resume an order without losing its schedule. The breaker cannot be paused.
    function pauseOrder(uint256 id, bool paused_) external onlyOwner {
        Order storage o = _orders[id];
        if (!o.active || id == breakerId || o.paused == paused_) revert BadOrder();
        o.paused = paused_;
        hub.onPaused(id, paused_);
    }

    /// @notice The guardian can freeze on sight (e.g. an unexpected `OrderSet` during the review window).
    function guardianFreeze() external {
        if (msg.sender != guardian || breakerId == 0) revert NotGuardian();
        if (frozen) revert Frozen();
        frozen = true;
        hub.onExecuted(breakerId, A_FREEZE);
    }

    /// @notice Only the breaker's guardian (a second key) can lift a freeze.
    function unfreeze(uint256 id) external {
        require(msg.sender == guardian && frozen, "vault: guardian");
        frozen = false;
        hub.onExecuted(id, A_UNFREEZE);
    }

    function labelOrder(uint256 id, bytes32 label) external onlyOwner {
        if (id == 0 || id > orderCount) revert BadOrder();
        labelOf[id] = label;
        emit OrderLabeled(id, label);
    }

    /// @notice Panic button: pause up to `max` active orders (never the breaker), newest first.
    ///         Withdrawals are untouched; resume each order with `pauseOrder(id, false)`.
    function pauseAll(uint256 max) external onlyOwner returns (uint256 n) {
        for (uint256 id = orderCount; id > 0 && n < max; --id) {
            Order storage o = _orders[id];
            if (!o.active || o.paused || id == breakerId) continue;
            o.paused = true;
            hub.onPaused(id, true);
            ++n;
        }
        emit AllOrdersPaused(n);
    }

    /// @notice Several withdrawals to one address in one call (same rules as `withdraw`).
    function withdrawMany(IERC20[] calldata tokens, uint256[] calldata amounts, address to) external onlyOwner {
        if (frozen) revert Frozen();
        if (tokens.length != amounts.length) revert BadOrder();
        if (to != owner && allowlistActive() && !isAllowed(to)) revert NotAllowed(to);
        for (uint256 i; i < tokens.length; ++i) _payOut(tokens[i], to, amounts[i]);
        _holdings();
    }

    /// @notice Re-emits the balance snapshot (e.g. after a plain token transfer into the vault).
    function poke() external {
        _holdings();
    }

    // ================================================================ hub (callback) entry

    /// @notice Runs one action of one order. Reverts (caught by the hub as `OrderSkipped`) when a
    ///         precondition does not hold on this chain.
    function runOrder(uint256 id, uint8 action, uint256 amount, bytes32 ref) external onlyHub {
        Order storage o = _orders[id];
        if (!o.active) revert BadOrder();
        if (o.paused) revert OrderIsPaused();
        if (block.timestamp < o.notBefore) revert NotDue(block.timestamp, o.notBefore);
        uint8 k = o.kind;
        if (action == A_DCA && (k == DCA || k == DCA_CAPPED)) _dca(o);
        else if (action == A_SPLIT && k == SPLIT) _split(o, amount, ref);
        else if (action == A_ARM && k == DEADMAN) _arm(o);
        else if (action == A_SUCCESSION && k == DEADMAN) _succession(o);
        else if (action == A_FREEZE && k == BREAKER) _freeze(o);
        else if (action == A_PAY && k == RECURRING) _pay(o);
        else if (action == A_REBALANCE && k == REBALANCE) _rebalance(o);
        else if (action == A_LINKED_SUCCESSION && k == DEADMAN_LINK) _linkedSuccession(o);
        else if (action == A_PRICE_EXIT && k == PRICE_EXIT) _priceExit(o);
        else revert BadOrder();
        o.runs += 1;
        hub.onExecuted(id, action);
        if (k == RECURRING && !o.active) hub.onCompleted(id, o.runs);
        _holdings();
    }

    function _dca(Order storage o) internal {
        if (frozen) revert Frozen();
        (bool zeroForOne, uint256 amount, uint32 every, uint16 slippageBps) =
            abi.decode(o.params, (bool, uint256, uint32, uint16));
        uint256 due = o.lastRun == 0 ? 0 : uint256(o.lastRun) + every;
        if (block.timestamp < due) revert NotDue(block.timestamp, due);
        uint256 p = pool.priceX18();
        if (o.kind == DCA_CAPPED) {
            (,,,, uint256 limit) = abi.decode(o.params, (bool, uint256, uint32, uint16, uint256));
            if (zeroForOne && p < limit) revert PriceBelowFloor(p, limit); // selling token0
            if (!zeroForOne && p > limit) revert PriceAboveCap(p, limit); // buying token0
        }
        o.lastRun = uint64(block.timestamp);
        _swap(zeroForOne, amount, p, slippageBps);
    }

    function _split(Order storage o, uint256 amount, bytes32 ref) internal {
        if (frozen) revert Frozen();
        if (splitDone[ref]) revert Duplicate();
        splitDone[ref] = true;
        (address token, address[] memory to, uint16[] memory bps) = abi.decode(o.params, (address, address[], uint16[]));
        uint256 bal = IERC20(token).balanceOf(address(this));
        if (amount > bal) amount = bal;
        for (uint256 i; i < to.length; ++i) {
            require(IERC20(token).transfer(to[i], amount * bps[i] / 10_000), "vault: split");
        }
    }

    function _arm(Order storage o) internal {
        (,, uint32 silence,) = abi.decode(o.params, (address[], uint16[], uint32, uint32));
        uint256 due = uint256(lastPing) + silence;
        if (block.timestamp < due) revert NotDue(block.timestamp, due);
        if (o.armedAt > lastPing) revert Duplicate();
        o.armedAt = uint64(block.timestamp);
    }

    function _succession(Order storage o) internal {
        (address[] memory heirs, uint16[] memory bps,, uint32 grace) =
            abi.decode(o.params, (address[], uint16[], uint32, uint32));
        // Any owner action after arming cancels: lastPing would be newer than armedAt.
        if (frozen) revert Frozen();
        if (o.armedAt == 0 || lastPing >= o.armedAt) revert BadOrder();
        uint256 due = uint256(o.armedAt) + grace;
        if (block.timestamp < due) revert NotDue(block.timestamp, due);
        o.active = false;
        _distribute(heirs, bps);
    }

    /// @dev Runs when the linked DEADMAN on another chain executed its succession. That event is
    ///      relayed by the reactive contract only; as a local safeguard the owner must also have
    ///      been silent here for `minSilence`.
    function _linkedSuccession(Order storage o) internal {
        if (frozen) revert Frozen();
        (address[] memory heirs, uint16[] memory bps,,,, uint32 minSilence) =
            abi.decode(o.params, (address[], uint16[], uint256, address, uint256, uint32));
        if (block.timestamp < uint256(lastPing) + minSilence) revert OwnerActive(lastPing, minSilence);
        o.active = false;
        _distribute(heirs, bps);
    }

    function _freeze(Order storage o) internal {
        (,, uint256 limit,) = abi.decode(o.params, (address, uint32, uint256, address));
        uint256 sum = breakerOutflow();
        if (sum <= limit) revert UnderLimit(sum, limit);
        frozen = true;
    }

    function _pay(Order storage o) internal {
        if (frozen) revert Frozen();
        (address token, address to, uint256 amount, uint32 every, uint32 maxRuns) =
            abi.decode(o.params, (address, address, uint256, uint32, uint32));
        uint256 due = o.lastRun == 0 ? 0 : uint256(o.lastRun) + every;
        if (block.timestamp < due) revert NotDue(block.timestamp, due);
        if (allowlistActive() && !isAllowed(to)) revert NotAllowed(to);
        o.lastRun = uint64(block.timestamp);
        if (maxRuns != 0 && o.runs + 1 >= maxRuns) o.active = false;
        _payOut(IERC20(token), to, amount); // counts towards the breaker like any withdrawal
    }

    function _rebalance(Order storage o) internal {
        if (frozen) revert Frozen();
        (uint16 target, uint16 band, uint16 slippageBps, uint32 minInterval) =
            abi.decode(o.params, (uint16, uint16, uint16, uint32));
        uint256 due = o.lastRun == 0 ? 0 : uint256(o.lastRun) + minInterval;
        if (block.timestamp < due) revert NotDue(block.timestamp, due);
        uint256 p = pool.priceX18();
        uint256 v0 = token0.balanceOf(address(this)) * p / 1e18;
        uint256 total = v0 + token1.balanceOf(address(this));
        if (total == 0) revert InBand(0, target);
        uint256 share = v0 * 10_000 / total;
        uint256 want = total * target / 10_000;
        if (share > uint256(target) + band) {
            o.lastRun = uint64(block.timestamp);
            _swap(true, (v0 - want) * 1e18 / p, p, slippageBps); // sell token0
        } else if (share + band < target) {
            o.lastRun = uint64(block.timestamp);
            _swap(false, want - v0, p, slippageBps); // buy token0
        } else {
            revert InBand(share, target);
        }
    }

    /// @dev One-shot: sells `sellBps` of the token0 balance once the pool price is at or below
    ///      the floor.
    function _priceExit(Order storage o) internal {
        if (frozen) revert Frozen();
        (uint256 floor, uint16 sellBps, uint16 slippageBps) = abi.decode(o.params, (uint256, uint16, uint16));
        uint256 p = pool.priceX18();
        if (p > floor) revert PriceAboveCap(p, floor);
        uint256 amount = token0.balanceOf(address(this)) * sellBps / 10_000;
        if (amount == 0) revert BadOrder();
        o.active = false;
        o.lastRun = uint64(block.timestamp);
        _swap(true, amount, p, slippageBps);
    }

    // ================================================================ views

    function order(uint256 id) external view returns (Order memory) {
        return _orders[id];
    }

    /// @notice Ids of active orders (paused ones included), oldest first.
    function activeOrders() external view returns (uint256[] memory ids) {
        uint256 n = orderCount;
        uint256 k;
        for (uint256 id = 1; id <= n; ++id) {
            if (_orders[id].active) ++k;
        }
        ids = new uint256[](k);
        k = 0;
        for (uint256 id = 1; id <= n; ++id) {
            if (_orders[id].active) ids[k++] = id;
        }
    }

    /// @notice Timeline of every active DEADMAN order.
    function successionStatus() external view returns (Succession[] memory out) {
        uint256 n = orderCount;
        uint256 k;
        for (uint256 id = 1; id <= n; ++id) {
            if (_orders[id].active && _orders[id].kind == DEADMAN) ++k;
        }
        out = new Succession[](k);
        k = 0;
        for (uint256 id = 1; id <= n; ++id) {
            Order storage o = _orders[id];
            if (!o.active || o.kind != DEADMAN) continue;
            (,, uint32 silence, uint32 grace) = abi.decode(o.params, (address[], uint16[], uint32, uint32));
            Succession memory x;
            x.orderId = id;
            x.armAt = lastPing + silence;
            x.armed = o.armedAt > lastPing;
            x.armedAt = x.armed ? o.armedAt : 0;
            x.payAt = (x.armed ? x.armedAt : x.armAt) + grace;
            out[k++] = x;
        }
    }

    /// @notice Outflows of the breaker token within the breaker window (0 without a breaker).
    function breakerOutflow() public view returns (uint256 sum) {
        if (breakerId == 0) return 0;
        uint256 id = block.timestamp / _bucketLen();
        for (uint256 i; i < BUCKETS; ++i) {
            Bucket memory b = _buckets[i];
            if (b.amount != 0 && id - b.id < BUCKETS) sum += b.amount;
        }
    }

    function allowlistActive() public view returns (bool) {
        return allowlistOn && (allowlistOffAt == 0 || block.timestamp < allowlistOffAt);
    }

    function isAllowed(address to) public view returns (bool) {
        uint64 from = allowedFrom[to];
        return from != 0 && block.timestamp >= from;
    }

    /// @notice Share of the vault's value held in token0, in bps, at the pool price.
    function share0Bps() external view returns (uint256) {
        uint256 v0 = token0.balanceOf(address(this)) * pool.priceX18() / 1e18;
        uint256 total = v0 + token1.balanceOf(address(this));
        return total == 0 ? 0 : v0 * 10_000 / total;
    }

    // ================================================================ internals

    function _ping() internal {
        lastPing = uint64(block.timestamp);
        hub.onPing();
    }

    function _holdings() internal {
        hub.onHoldings(token0.balanceOf(address(this)), token1.balanceOf(address(this)));
    }

    /// @dev Time from which a loosening change applies: one breaker window later while a breaker
    ///      is active, otherwise now.
    function _loosenAt() internal view returns (uint64) {
        return uint64(breakerId != 0 ? block.timestamp + breakerWindow : block.timestamp);
    }

    function _payOut(IERC20 token, address to, uint256 amount) internal {
        _record(address(token), amount);
        require(token.transfer(to, amount), "vault: transfer");
    }

    /// @dev Withdrawals, ETH withdrawals, RECURRING payments and ALLOWANCE pulls go through here
    ///      so the breaker sees them.
    function _record(address token, uint256 amount) internal {
        if (breakerId != 0 && token == breakerToken) {
            uint64 id = uint64(block.timestamp / _bucketLen());
            Bucket storage b = _buckets[id % BUCKETS];
            if (b.id != id) (b.id, b.amount) = (id, 0);
            b.amount += amount;
        }
        hub.onOutflow(token, amount);
    }

    function _bucketLen() internal view returns (uint256 len) {
        len = breakerWindow / (BUCKETS - 1);
        if (len == 0) len = 1;
    }

    /// @dev Swap with proceeds kept in the vault; `p` is the pool price used for the bound.
    function _swap(bool zeroForOne, uint256 amount, uint256 p, uint16 slippageBps) internal {
        uint256 fair = zeroForOne ? amount * p / 1e18 : amount * 1e18 / p;
        uint256 minOut = fair * (10_000 - slippageBps) / 10_000;
        (zeroForOne ? token0 : token1).approve(address(pool), amount);
        pool.swap(zeroForOne, amount, minOut, address(this));
    }

    function _distribute(address[] memory heirs, uint16[] memory bps) internal {
        uint256 b0 = token0.balanceOf(address(this));
        uint256 b1 = token1.balanceOf(address(this));
        uint256 bE = address(this).balance;
        for (uint256 i; i < heirs.length; ++i) {
            if (b0 > 0) require(token0.transfer(heirs[i], b0 * bps[i] / 10_000), "vault: heir0");
            if (b1 > 0) require(token1.transfer(heirs[i], b1 * bps[i] / 10_000), "vault: heir1");
            // an heir that refuses ETH keeps its share in the vault rather than blocking the
            // tokens for everyone
            if (bE == 0) continue;
            // capped gas: an heir contract cannot burn the callback's gas and block everyone
            (bool sent,) = heirs[i].call{ value: bE * bps[i] / 10_000, gas: 50_000 }("");
            if (!sent) emit EthShareKept(heirs[i], bE * bps[i] / 10_000);
        }
    }

    function _validate(uint8 kind, bytes calldata params) internal view {
        if (kind == DCA) {
            (, uint256 amount, uint32 every, uint16 slip) = abi.decode(params, (bool, uint256, uint32, uint16));
            require(amount > 0 && every > 0 && slip <= 5000, "vault: dca");
        } else if (kind == DCA_CAPPED) {
            (, uint256 amount, uint32 every, uint16 slip, uint256 limit) =
                abi.decode(params, (bool, uint256, uint32, uint16, uint256));
            require(amount > 0 && every > 0 && slip <= 5000 && limit > 0, "vault: dca");
        } else if (kind == SPLIT) {
            (address token, address[] memory to, uint16[] memory bps) = abi.decode(params, (address, address[], uint16[]));
            require(_isPoolToken(token), "vault: token");
            _checkShares(to, bps);
        } else if (kind == DEADMAN) {
            (address[] memory heirs, uint16[] memory bps,,) = abi.decode(params, (address[], uint16[], uint32, uint32));
            _checkShares(heirs, bps);
        } else if (kind == DEADMAN_LINK) {
            (address[] memory heirs, uint16[] memory bps,, address srcVault,, uint32 minSilence) =
                abi.decode(params, (address[], uint16[], uint256, address, uint256, uint32));
            _checkShares(heirs, bps);
            require(srcVault != address(0) && minSilence > 0, "vault: link");
        } else if (kind == BREAKER) {
            (address token, uint32 window, uint256 limit, address g) =
                abi.decode(params, (address, uint32, uint256, address));
            require(
                (_isPoolToken(token) || token == ETH) && window > 0 && limit > 0 && g != address(0) && g != owner,
                "vault: breaker"
            );
        } else if (kind == RECURRING) {
            (address token, address to, uint256 amount, uint32 every,) =
                abi.decode(params, (address, address, uint256, uint32, uint32));
            require(_isPoolToken(token) && to != address(0) && amount > 0 && every >= 60, "vault: recurring");
        } else if (kind == PRICE_EXIT) {
            (uint256 floor, uint16 sellBps, uint16 slip) = abi.decode(params, (uint256, uint16, uint16));
            require(floor > 0 && sellBps > 0 && sellBps <= 10_000 && slip <= 1000, "vault: exit");
        } else if (kind == ALLOWANCE) {
            (address token, address spender, uint256 limit, uint32 period) =
                abi.decode(params, (address, address, uint256, uint32));
            require(_isPoolToken(token) && spender != address(0) && limit > 0 && period >= 60, "vault: allowance");
        } else if (kind == REBALANCE) {
            (uint16 target, uint16 band, uint16 slip,) = abi.decode(params, (uint16, uint16, uint16, uint32));
            require(target <= 10_000 && band >= 50 && band <= 5000 && slip <= 500, "vault: rebalance");
        } else {
            revert BadOrder();
        }
    }

    function _isPoolToken(address token) internal view returns (bool) {
        return token == address(token0) || token == address(token1);
    }

    function _checkShares(address[] memory to, uint16[] memory bps) internal pure {
        require(to.length > 0 && to.length <= 4 && to.length == bps.length, "vault: shares");
        uint256 total;
        for (uint256 i; i < bps.length; ++i) total += bps[i];
        require(total <= 10_000, "vault: bps");
    }
}
