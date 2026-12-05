// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReflexEvents, IReflexOptionEvents, Regime, ReflexCodes as C } from "../core/Events.sol";
import { TickLib } from "../core/TickLib.sol";
import { MockToken } from "../mocks/MockToken.sol";
import { PronoiaPool } from "../mocks/PronoiaPool.sol";
import { LatencyLedger } from "./LatencyLedger.sol";
import { MockLender } from "./MockLender.sol";

/// @title ReflexExecutor
/// @notice Destination half of Reflex. Users escrow a position and arm a trigger here; the logs
///         this contract emits are the only configuration ReflexReactive sees. When the reactive
///         side decides a trigger is crossed it calls `execute` through the callback proxy, and
///         this contract re-checks everything against its own chain before moving funds.
///
///         Trigger kinds: STOP, TAKE, TRAIL and RANGE sell escrowed mETH; BUY_DIP spends escrowed
///         mUSD on mETH; HF_GUARD deleverages a MockLender loan. Options: OCO brackets (two legs,
///         one escrow), take-profit ladders, expiry, K-swap confirmation, cross-chain watching,
///         a TWAP deviation guard against a manipulated spot price, labels, operators that may
///         manage (never withdraw) an owner's triggers, and transfer of a trigger to a new owner.
/// @dev    I1: a trigger leaves ACTIVE exactly once. I2: proceeds go only to the trigger owner
///         (minus the fee, capped at 1%), or repay the owner's own loan.
contract ReflexExecutor is AbstractCallback, IReflexEvents, IReflexOptionEvents {
    uint8 public constant STOP = C.STOP;
    uint8 public constant TAKE = C.TAKE;
    uint8 public constant TRAIL = C.TRAIL;
    uint8 public constant HF_GUARD = C.HF_GUARD;
    uint8 public constant BUY_DIP = C.BUY_DIP;
    uint8 public constant RANGE = C.RANGE;

    uint8 internal constant ACTIVE = 1;
    uint8 internal constant FIRED = 2;
    uint8 internal constant CANCELLED = 3;

    uint16 public constant MAX_FEE_BPS = 100;
    uint256 public constant MAX_LADDER = 8;
    uint32 public constant DEFAULT_MAX_AGE = 120;

    struct Trigger {
        address owner;
        uint8 kind;
        uint8 status;
        int24 level; // STOP/TAKE/BUY_DIP level; RANGE lower bound; TRAIL anchor; HF hard tick
        int24 soft; // RANGE upper bound; HF soft tick (TOXIC regime)
        uint24 trailDist;
        uint8 toxicTighten; // TRAIL: % of trailDist kept in TOXIC. BUY_DIP: 1 = wait while TOXIC
        uint16 slippageBps;
        uint8 confirm;
        uint32 watchChainId; // 0 = this chain's pool
        uint32 maxAge; // cross-chain freshness bound, seconds
        uint64 validUntil; // 0 = no expiry
        uint128 amount; // escrow: mETH (sells), mUSD (BUY_DIP); collateral to sell (HF_GUARD)
        uint256 loanId; // HF_GUARD
        uint256 link; // OCO sibling id (0 = none)
    }

    /// @notice Parameters for `openTriggerEx`.
    struct Params {
        uint8 kind;
        int24 level;
        int24 upper; // RANGE only
        uint24 trailDist;
        uint8 toxicTighten;
        uint16 slippageBps;
        uint8 confirm; // 0 or 1 = fire on the first crossing swap
        uint32 watchChainId;
        uint32 maxAge; // 0 = DEFAULT_MAX_AGE (cross-chain only)
        uint64 validUntil;
        uint128 amount;
    }

    PronoiaPool public immutable pool;
    MockToken public immutable token0;
    MockToken public immutable token1;
    LatencyLedger public immutable ledger;
    MockLender public immutable lender;

    address public admin;
    address public guardian;
    bool public openPaused;
    uint16 public maxActivePerOwner = 16;
    uint16 public feeBps;
    address public feeRecipient;
    /// @notice Native-token charge per fired trigger, taken from the owner's prepaid credit and
    ///         kept here to pay the callback proxy (0 = off). Makes the executor self-funding.
    ///         Unspent credit sits in the same balance the proxy charges, so the operator keeps
    ///         that balance at or above `totalGasCredit` (see `gasCreditCovered`).
    uint256 public gasFeeWei;
    mapping(address => uint256) public gasCredit;
    uint256 public totalGasCredit;

    /// @notice Pending admin of a two-step transfer.
    address public pendingAdmin;
    /// @notice Window of the TWAP guard, seconds (admin-set, default 60).
    uint32 public twapWindow = 60;

    /// @notice Lifetime counters, for dashboards.
    struct Stats {
        uint64 opened;
        uint64 fired;
        uint64 cancelled;
        uint64 skipped;
        uint128 volumeIn; // escrow spent by fired sells and buys, both tokens summed (18 decimals)
    }

    Stats public stats;
    mapping(uint8 => uint64) public skipsByReason;
    /// @notice owner => operator => allowed. Operators can cancel, amend, label and guard the
    ///         owner's triggers; refunds and proceeds still go only to the owner (I2).
    mapping(address => mapping(address => bool)) public isOperator;
    /// @notice trigger id => max |spot - TWAP| in ticks allowed at execution (0 = off).
    mapping(uint256 => uint24) public twapGuard;
    /// @notice HF_GUARD id => hfHardBps << 16 | hfSoftBps; the ticks are re-derived from the live
    ///         loan whenever it changes and at execution.
    mapping(uint256 => uint256) public hfBpsOf;
    /// @notice loanId => the HF_GUARD trigger that protects it (newest guard wins).
    mapping(uint256 => uint256) public guardOfLoan;
    /// @notice trigger id => free-form label set by its owner.
    mapping(uint256 => bytes32) public labelOf;

    uint256 public triggerCount;
    mapping(uint256 => Trigger) public triggers;
    mapping(address => uint256) public escrowed; // token => amount owed to trigger owners
    mapping(address => uint256) public feesAccrued; // token => fees not yet withdrawn
    mapping(address => uint256[]) internal _ownerActive;
    mapping(uint256 => uint256) internal _ownerPos; // id => index + 1 in _ownerActive[owner]

    error NotAdmin();
    error NotGuardianOrAdmin();
    error OpeningPaused();
    error OwnerLimit(uint256 active, uint256 max);
    error BadParams();
    error NotTriggerOwner();
    error NotActive();
    error NotExpired();
    error ExceedsFree(uint256 requested, uint256 free);
    error NoGasCredit(uint256 credit, uint256 needed);
    error NotPendingAdmin();

    event OperatorSet(address indexed owner, address indexed operator, bool allowed);
    event TriggerTransferred(uint256 indexed id, address indexed from, address indexed to);
    event TriggerLabeled(uint256 indexed id, bytes32 label);
    event TwapGuardSet(uint256 indexed id, uint24 maxDeviationTicks);
    event TwapWindowSet(uint32 window);
    event AdminTransferStarted(address indexed previous, address indexed next);
    event AdminTransferred(address indexed previous, address indexed next);

    modifier onlyAdmin() {
        if (msg.sender != admin) revert NotAdmin();
        _;
    }

    constructor(IPayable callbackProxy_, address reactive_, PronoiaPool pool_, LatencyLedger ledger_, MockLender lender_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        pool = pool_;
        token0 = MockToken(address(pool_.token0()));
        token1 = MockToken(address(pool_.token1()));
        ledger = ledger_;
        lender = lender_;
        admin = msg.sender;
        feeRecipient = msg.sender;
    }

    // ================================================================ open

    /// @notice STOP / TAKE / TRAIL / BUY_DIP on this chain's pool, no extra options.
    /// @param level tick to fire at (STOP, BUY_DIP: at/below; TAKE: at/above); ignored for TRAIL
    /// @param trailDist TRAIL distance below the running peak, in ticks (100 ticks ~ 1%)
    /// @param toxicTighten TRAIL: % of trailDist kept while Nous reports TOXIC (100 = unchanged);
    ///        BUY_DIP: 1 = do not buy while TOXIC
    function openTrigger(
        uint8 kind,
        int24 level,
        uint24 trailDist,
        uint8 toxicTighten,
        uint128 amount,
        uint16 slippageBps
    ) external returns (uint256 id) {
        Params memory p;
        (p.kind, p.level, p.trailDist, p.toxicTighten, p.amount, p.slippageBps) =
            (kind, level, trailDist, toxicTighten, amount, slippageBps);
        return _open(p, true);
    }

    /// @notice Any non-loan kind with every option: RANGE bounds, confirmation, expiry, watching
    ///         another chain's pool. Cross-chain triggers support STOP, TAKE, BUY_DIP and RANGE.
    function openTriggerEx(Params calldata p) external returns (uint256 id) {
        return _open(p, true);
    }

    /// @notice OCO bracket: one escrow of `amount` mETH, a STOP leg and a TAKE leg. Whichever
    ///         fires first sells the whole amount and closes the other.
    function openBracket(int24 stopLevel, int24 takeLevel, uint128 amount, uint16 slippageBps, uint64 validUntil)
        external
        returns (uint256 stopId, uint256 takeId)
    {
        if (stopLevel >= takeLevel) revert BadParams();
        Params memory p;
        (p.kind, p.level, p.amount, p.slippageBps, p.validUntil) = (STOP, stopLevel, amount, slippageBps, validUntil);
        stopId = _open(p, true);
        (p.kind, p.level) = (TAKE, takeLevel);
        takeId = _open(p, false); // shares the stop leg's escrow
        triggers[stopId].link = takeId;
        triggers[takeId].link = stopId;
        emit BracketLinked(stopId, takeId, msg.sender, amount);
    }

    /// @notice Take-profit ladder: escrow `amount` mETH split over up to 8 TAKE legs.
    /// @param levels ascending tick levels; @param shareBps share of `amount` per leg (sum 10000)
    function openLadder(int24[] calldata levels, uint16[] calldata shareBps, uint128 amount, uint16 slippageBps)
        external
        returns (uint256 firstId)
    {
        uint256 n = levels.length;
        if (n == 0 || n > MAX_LADDER || n != shareBps.length) revert BadParams();
        uint256 total;
        for (uint256 i; i < n; ++i) {
            total += shareBps[i];
            if (i > 0 && levels[i] <= levels[i - 1]) revert BadParams();
        }
        if (total != 10_000) revert BadParams();
        Params memory p;
        (p.kind, p.slippageBps) = (TAKE, slippageBps);
        uint128 left = amount;
        for (uint256 i; i < n; ++i) {
            p.level = levels[i];
            p.amount = i == n - 1 ? left : uint128(uint256(amount) * shareBps[i] / 10_000);
            left -= p.amount;
            uint256 id = _open(p, true);
            if (i == 0) firstId = id;
        }
        emit LadderOpened(firstId, n, msg.sender, amount);
    }

    /// @notice Guard a MockLender loan: deleverage when HF falls to `hfHardBps`, or to the softer
    ///         `hfSoftBps` while Nous reports TOXIC. The loan's guardian must be this contract.
    /// @param sellBps share of the collateral to sell when the guard fires
    function guardLoan(uint256 loanId, uint16 hfHardBps, uint16 hfSoftBps, uint16 sellBps, uint16 slippageBps)
        external
        returns (uint256 id)
    {
        _checkOpen(msg.sender);
        (address loanOwner, address loanGuardian, uint128 collateral,) = lender.loans(loanId);
        if (loanOwner != msg.sender || loanGuardian != address(this)) revert NotTriggerOwner();
        if (hfSoftBps < hfHardBps || hfHardBps <= 10_000 || sellBps > 10_000 || slippageBps > 5000) {
            revert BadParams();
        }
        int24 hard = lender.tickAtHealth(loanId, hfHardBps);
        int24 soft = lender.tickAtHealth(loanId, hfSoftBps);
        id = ++triggerCount;
        stats.opened += 1;
        Trigger storage t = triggers[id];
        (t.owner, t.kind, t.status, t.level, t.soft, t.slippageBps, t.confirm) =
            (msg.sender, HF_GUARD, ACTIVE, hard, soft, slippageBps, 1);
        t.amount = uint128(uint256(collateral) * sellBps / 10_000);
        t.loanId = loanId;
        hfBpsOf[id] = uint256(hfHardBps) << 16 | hfSoftBps;
        guardOfLoan[loanId] = id;
        _track(msg.sender, id);
        emit TriggerSet(id, msg.sender, HF_GUARD, hard, soft, 0, 0, pool.tick());
    }

    // ================================================================ manage

    /// @notice Cancel an active trigger and refund its escrow. Cancelling one bracket leg
    ///         cancels both and refunds once.
    function cancel(uint256 id) external {
        Trigger storage t = triggers[id];
        _auth(t.owner);
        if (t.status != ACTIVE) revert NotActive();
        _closeAndRefund(id);
    }

    /// @notice Cancel up to `max` of the caller's active triggers, newest first.
    function cancelAll(uint256 max) external returns (uint256 n) {
        uint256[] storage list = _ownerActive[msg.sender];
        while (list.length > 0 && n < max) {
            _closeAndRefund(list[list.length - 1]); // also removes it (and a bracket sibling) from list
            ++n;
        }
    }

    /// @notice Anyone may close a trigger past its `validUntil`; the escrow goes back to the owner.
    function expire(uint256 id) external {
        Trigger storage t = triggers[id];
        if (t.status != ACTIVE) revert NotActive();
        if (t.validUntil == 0 || block.timestamp <= t.validUntil) revert NotExpired();
        emit TriggerExpired(id);
        _closeAndRefund(id);
    }

    /// @notice Change the levels or risk settings of an active trigger without re-escrowing.
    ///         TRAIL keeps its anchor (`level` is ignored); HF_GUARD cannot be amended (re-guard).
    function amend(uint256 id, int24 level, int24 upper, uint24 trailDist, uint8 toxicTighten, uint16 slippageBps)
        external
    {
        Trigger storage t = triggers[id];
        _auth(t.owner);
        if (t.status != ACTIVE) revert NotActive();
        if (t.kind == HF_GUARD || slippageBps > 5000 || toxicTighten > 100) revert BadParams();
        if (t.kind == TRAIL) {
            if (trailDist == 0) revert BadParams();
            level = t.level;
        } else if (t.kind == RANGE) {
            if (level >= upper) revert BadParams();
        } else {
            upper = 0;
            trailDist = 0;
        }
        if (t.kind == BUY_DIP && toxicTighten > 1) revert BadParams();
        uint256 sib = t.link;
        if (sib != 0) {
            // keep bracket legs ordered: stop below take
            Trigger storage s = triggers[sib];
            if (t.kind == STOP ? level >= s.level : level <= s.level) revert BadParams();
        }
        (t.level, t.soft, t.trailDist, t.toxicTighten, t.slippageBps) = (level, upper, trailDist, toxicTighten, slippageBps);
        emit TriggerAmended(id, level, upper, trailDist, toxicTighten, slippageBps);
    }

    /// @notice Let `operator` manage your triggers (cancel, amend, label, TWAP guard). It can
    ///         never send funds anywhere but to you.
    function setOperator(address operator, bool allowed) external {
        isOperator[msg.sender][operator] = allowed;
        emit OperatorSet(msg.sender, operator, allowed);
    }

    /// @notice Hand an active trigger (and its escrow claim) to `to`. A bracket moves both legs.
    ///         HF_GUARD cannot move, because the loan stays with its owner.
    function transferTrigger(uint256 id, address to) external {
        Trigger storage t = triggers[id];
        if (t.owner != msg.sender) revert NotTriggerOwner();
        if (t.status != ACTIVE) revert NotActive();
        if (to == address(0) || to == msg.sender || t.kind == HF_GUARD) revert BadParams();
        uint256 sib = t.link;
        uint256 moving = sib != 0 && triggers[sib].status == ACTIVE ? 2 : 1;
        uint256 active = _ownerActive[to].length;
        if (active + moving > maxActivePerOwner) revert OwnerLimit(active, maxActivePerOwner);
        _moveTrigger(id, to);
        if (moving == 2) _moveTrigger(sib, to);
    }

    function setLabel(uint256 id, bytes32 label) external {
        _auth(triggers[id].owner);
        labelOf[id] = label;
        emit TriggerLabeled(id, label);
    }

    /// @notice Refuse to fill while the spot tick is more than `maxDeviationTicks` away from the
    ///         pool's TWAP over `twapWindow` (0 turns the guard off). The refusal is a transient
    ///         skip, so the trigger stays armed and fires once the price settles. Same-chain only.
    function setTwapGuard(uint256 id, uint24 maxDeviationTicks) external {
        Trigger storage t = triggers[id];
        _auth(t.owner);
        if (t.status != ACTIVE) revert NotActive();
        if (t.watchChainId != 0) revert BadParams();
        twapGuard[id] = maxDeviationTicks;
        emit TwapGuardSet(id, maxDeviationTicks);
    }

    /// @notice Re-derives an HF_GUARD's ticks from the live loan (anyone may call; MockLender calls
    ///         it on every loan change). Closes the guard, without selling, once the loan is repaid,
    ///         emptied or no longer guarded by this contract.
    /// @return live false if the guard was closed
    function refreshGuard(uint256 id) public returns (bool live) {
        Trigger storage t = triggers[id];
        if (t.kind != HF_GUARD || t.status != ACTIVE) revert NotActive();
        (, address g, uint128 collateral, uint128 debt) = lender.loans(t.loanId);
        if (g != address(this) || debt == 0 || collateral == 0) {
            _close(id, CANCELLED);
            stats.cancelled += 1;
            emit TriggerCancelled(id);
            return false;
        }
        uint256 bps = hfBpsOf[id];
        int24 hard = lender.tickAtHealth(t.loanId, bps >> 16);
        int24 soft = lender.tickAtHealth(t.loanId, bps & 0xffff);
        if (hard != t.level || soft != t.soft) {
            (t.level, t.soft) = (hard, soft);
            emit TriggerAmended(id, hard, soft, 0, 0, t.slippageBps);
        }
        return true;
    }

    /// @notice MockLender hook: the loan changed (repay, collateral, borrow, guardian).
    function onLoanChanged(uint256 loanId) external {
        if (msg.sender != address(lender)) revert NotTriggerOwner();
        uint256 id = guardOfLoan[loanId];
        if (id != 0 && triggers[id].status == ACTIVE) refreshGuard(id);
    }

    // ================================================================ admin

    function setTwapWindow(uint32 window) external onlyAdmin {
        if (window == 0 || window > 1 days) revert BadParams();
        twapWindow = window;
        emit TwapWindowSet(window);
    }

    function setGuardian(address next) external onlyAdmin {
        emit GuardianChanged(guardian, next);
        guardian = next;
    }

    /// @notice Step one of an admin change; `next` must call `acceptAdmin`.
    function transferAdmin(address next) external onlyAdmin {
        pendingAdmin = next;
        emit AdminTransferStarted(admin, next);
    }

    function acceptAdmin() external {
        if (msg.sender != pendingAdmin || msg.sender == address(0)) revert NotPendingAdmin();
        emit AdminTransferred(admin, msg.sender);
        admin = msg.sender;
        pendingAdmin = address(0);
    }

    /// @notice Pause or resume opening of new triggers (admin or guardian). Never affects
    ///         cancel, expire or execution of armed triggers.
    function setOpenPaused(bool paused_) external {
        if (msg.sender != admin && msg.sender != guardian) revert NotGuardianOrAdmin();
        openPaused = paused_;
        emit OpenPaused(paused_, msg.sender);
    }

    function setOwnerLimit(uint16 maxActive) external onlyAdmin {
        if (maxActive == 0) revert BadParams();
        maxActivePerOwner = maxActive;
        emit OwnerLimitSet(maxActive);
    }

    /// @notice Fee on trigger proceeds (not on HF_GUARD repayments), at most 1%.
    function setFee(uint16 bps, address recipient) external onlyAdmin {
        if (bps > MAX_FEE_BPS || recipient == address(0)) revert BadParams();
        (feeBps, feeRecipient) = (bps, recipient);
        emit FeeSet(bps, recipient);
    }

    function withdrawFees(MockToken token) external {
        uint256 amt = feesAccrued[address(token)];
        feesAccrued[address(token)] = 0;
        require(token.transfer(feeRecipient, amt), "reflex: fee");
        emit FeesWithdrawn(address(token), feeRecipient, amt);
    }

    function setGasFee(uint256 weiPerFire) external onlyAdmin {
        gasFeeWei = weiPerFire;
        emit GasFeeSet(weiPerFire);
    }

    /// @notice Prepay callback costs for your triggers.
    function depositGas() external payable {
        gasCredit[msg.sender] += msg.value;
        totalGasCredit += msg.value;
        emit GasCredit(msg.sender, int256(msg.value), gasCredit[msg.sender]);
    }

    function withdrawGas(uint256 amount) external {
        gasCredit[msg.sender] -= amount;
        totalGasCredit -= amount;
        emit GasCredit(msg.sender, -int256(amount), gasCredit[msg.sender]);
        (bool ok,) = payable(msg.sender).call{ value: amount }("");
        require(ok, "reflex: gas refund");
    }

    /// @notice Return tokens sent here by mistake. Escrow and accrued fees cannot be touched.
    function rescue(MockToken token, address to, uint256 amount) external onlyAdmin {
        uint256 free = token.balanceOf(address(this)) - escrowed[address(token)] - feesAccrued[address(token)];
        if (amount > free) revert ExceedsFree(amount, free);
        require(token.transfer(to, amount), "reflex: rescue");
        emit Rescued(address(token), to, amount);
    }

    // ================================================================ views

    /// @notice True while the balance can refund every owner's unspent gas credit.
    function gasCreditCovered() external view returns (bool) {
        return address(this).balance >= totalGasCredit;
    }

    /// @notice Full trigger records for `ids` in one call (unknown ids come back zeroed).
    function getTriggers(uint256[] calldata ids) external view returns (Trigger[] memory out) {
        out = new Trigger[](ids.length);
        for (uint256 i; i < ids.length; ++i) out[i] = triggers[ids[i]];
    }

    /// @notice Whether the TWAP guard of `id` would let it fill right now.
    function twapOk(uint256 id) public view returns (bool) {
        uint24 g = twapGuard[id];
        return g == 0 || pool.twapDeviation(twapWindow) <= g;
    }

    function activeCountOf(address owner) external view returns (uint256) {
        return _ownerActive[owner].length;
    }

    /// @notice Active trigger ids of `owner`, paginated.
    function triggersOf(address owner, uint256 offset, uint256 limit) external view returns (uint256[] memory ids) {
        uint256[] storage list = _ownerActive[owner];
        if (offset >= list.length) return ids;
        uint256 n = list.length - offset < limit ? list.length - offset : limit;
        ids = new uint256[](n);
        for (uint256 i; i < n; ++i) ids[i] = list[offset + i];
    }

    // ================================================================ callback

    /// @notice Called by the callback proxy on behalf of ReflexReactive.
    /// @param rc injected by the network: the reactive contract that requested the callback
    /// @param tickSeen tick of the swap the reactive side reacted to (the only tick available
    ///        for a cross-chain trigger)
    /// @param effLevel level the reactive side fired at (TRAIL peak-based, regime-adjusted)
    /// @param seenTs Reactive Network block time of the react() that proposed this call
    function execute(
        address rc,
        uint256 id,
        uint256 originChainId,
        uint256 originBlock,
        uint256 originTx,
        uint8 regime,
        int24 tickSeen,
        int24 effLevel,
        bool toxicCaused,
        uint256 seenTs
    ) external onlyServiceProvider onlyCallbackSender(rc) {
        Trigger storage t = triggers[id];
        if (t.status != ACTIVE) {
            _skip(id, t.status == FIRED ? C.R_ALREADY_FIRED : C.R_INACTIVE);
            return;
        }
        if (t.validUntil != 0 && block.timestamp > t.validUntil) {
            emit TriggerExpired(id);
            _closeAndRefund(id);
            _skip(id, C.R_EXPIRED);
            return;
        }
        bool cross = t.watchChainId != 0;
        if (originChainId != (cross ? t.watchChainId : block.chainid)) {
            _skip(id, C.R_STALE);
            return;
        }
        if (cross && block.timestamp > seenTs + t.maxAge) {
            _skip(id, C.R_TOO_OLD);
            return;
        }
        if (t.kind == BUY_DIP && t.toxicTighten == 1 && regime == Regime.TOXIC) {
            _skip(id, C.R_TOXIC_WAIT);
            return;
        }

        if (t.kind == HF_GUARD && !refreshGuard(id)) {
            _skip(id, C.R_INACTIVE); // loan repaid or no longer ours: closed, nothing sold
            return;
        }
        int24 tick = cross ? tickSeen : pool.tick();
        (bool crossed, int24 eff, bool toxicOnly) = _crossed(t, tick, regime, effLevel);
        if (!crossed) {
            _skip(id, C.R_NOT_CROSSED);
            return;
        }
        if (t.kind == TRAIL) toxicCaused = toxicCaused && regime == Regime.TOXIC;
        else toxicCaused = toxicOnly;
        if (!cross && !twapOk(id)) {
            _skip(id, C.R_TWAP);
            return;
        }

        uint128 spent = t.kind == HF_GUARD ? 0 : t.amount;
        uint256 out = _settle(id, t, tick, eff, cross);
        if (out == type(uint256).max) {
            _skip(id, C.R_SLIPPAGE);
            return;
        }
        stats.fired += 1;
        stats.volumeIn += spent;
        if (cross) {
            emit CrossExecuted(id, originChainId, originBlock, seenTs, block.timestamp > seenTs ? block.timestamp - seenTs : 0);
        } else {
            ledger.record(id, originBlock, originTx);
        }
        _chargeGas(t.owner);
        emit Fired(id, regime, tick, eff, out, toxicCaused);
    }

    /// @notice Settles outstanding callback debt from this contract's balance.
    function coverDebt() external {
        _coverDebt();
    }

    // ================================================================ internals

    function _auth(address owner) internal view {
        if (msg.sender != owner && !isOperator[owner][msg.sender]) revert NotTriggerOwner();
    }

    function _skip(uint256 id, uint8 reason) internal {
        stats.skipped += 1;
        skipsByReason[reason] += 1;
        emit Skipped(id, reason);
    }

    function _moveTrigger(uint256 id, address to) internal {
        Trigger storage t = triggers[id];
        address from = t.owner;
        _untrack(from, id);
        t.owner = to;
        _track(to, id);
        emit TriggerTransferred(id, from, to);
    }

    function _checkOpen(address owner) internal view {
        if (openPaused) revert OpeningPaused();
        uint256 active = _ownerActive[owner].length;
        if (active >= maxActivePerOwner) revert OwnerLimit(active, maxActivePerOwner);
        uint256 fee = gasFeeWei;
        if (fee != 0 && gasCredit[owner] < fee * (active + 1)) revert NoGasCredit(gasCredit[owner], fee * (active + 1));
    }

    /// @dev A fire is never blocked by missing credit (protection first); it takes what is there.
    function _chargeGas(address owner) internal {
        uint256 fee = gasFeeWei;
        if (fee == 0) return;
        uint256 c = gasCredit[owner];
        uint256 take = c < fee ? c : fee;
        gasCredit[owner] = c - take;
        totalGasCredit -= take;
        emit GasCredit(owner, -int256(take), c - take);
    }

    /// @param escrow false for the second bracket leg, which shares the first leg's escrow
    function _open(Params memory p, bool escrow) internal returns (uint256 id) {
        _checkOpen(msg.sender);
        bool cross = p.watchChainId != 0 && p.watchChainId != block.chainid;
        if (
            p.kind == HF_GUARD || p.kind > RANGE || p.amount == 0 || p.slippageBps > 5000 || p.toxicTighten > 100
                || (p.kind == TRAIL && (p.trailDist == 0 || cross)) || (p.kind == RANGE && p.level >= p.upper)
                || (p.kind == BUY_DIP && p.toxicTighten > 1) || (p.validUntil != 0 && p.validUntil <= block.timestamp)
        ) revert BadParams();
        int24 tickNow = pool.tick();
        if (p.kind == TRAIL) p.level = tickNow;
        if (p.kind != RANGE) p.upper = 0;
        if (p.kind != TRAIL) p.trailDist = 0;
        if (escrow) {
            MockToken tok = p.kind == BUY_DIP ? token1 : token0;
            require(tok.transferFrom(msg.sender, address(this), p.amount), "reflex: escrow");
            escrowed[address(tok)] += p.amount;
        }
        id = ++triggerCount;
        stats.opened += 1;
        Trigger storage t = triggers[id];
        (t.owner, t.kind, t.status, t.level, t.soft, t.trailDist, t.toxicTighten, t.slippageBps) =
            (msg.sender, p.kind, ACTIVE, p.level, p.upper, p.trailDist, p.toxicTighten, p.slippageBps);
        t.confirm = p.confirm == 0 ? 1 : p.confirm;
        t.watchChainId = cross ? p.watchChainId : 0;
        t.maxAge = cross ? (p.maxAge == 0 ? DEFAULT_MAX_AGE : p.maxAge) : 0;
        t.validUntil = p.validUntil;
        t.amount = p.amount;
        _track(msg.sender, id);
        if (t.confirm > 1 || cross || p.validUntil != 0) {
            emit TriggerOptions(id, t.confirm, t.watchChainId, p.validUntil, t.maxAge);
        }
        emit TriggerSet(id, msg.sender, p.kind, p.level, p.upper, p.trailDist, p.toxicTighten, tickNow);
    }

    /// @return crossed whether the trigger condition holds at `tick`
    /// @return eff the level that was crossed
    /// @return toxicOnly true when it holds only because of the TOXIC regime (HF_GUARD)
    function _crossed(Trigger storage t, int24 tick, uint8 regime, int24 effLevel)
        internal
        view
        returns (bool crossed, int24 eff, bool toxicOnly)
    {
        uint8 k = t.kind;
        if (k == STOP || k == BUY_DIP) {
            eff = t.level;
            crossed = tick <= eff;
        } else if (k == TAKE) {
            eff = t.level;
            crossed = tick >= eff;
        } else if (k == RANGE) {
            eff = tick <= t.level ? t.level : t.soft;
            crossed = tick <= t.level || tick >= t.soft;
        } else if (k == TRAIL) {
            // The peak lives on the reactive side; it can raise the stop above the anchor minus
            // the full distance, never lower it below that floor.
            eff = effLevel;
            crossed = eff >= t.level - int24(t.trailDist) && tick <= eff;
        } else {
            eff = regime == Regime.TOXIC ? t.soft : t.level;
            crossed = tick <= eff;
            toxicOnly = crossed && tick > t.level;
        }
    }

    /// @dev Performs the swap/deleverage, closes the trigger (and a bracket sibling) and pays the
    ///      owner. Returns type(uint256).max, changing nothing, if the slippage bound fails.
    function _settle(uint256 id, Trigger storage t, int24 tick, int24 eff, bool cross) internal returns (uint256 out) {
        // Reference price for the slippage bound. Sells below a level (STOP, RANGE floor,
        // HF_GUARD) use the lower of level and live tick, since the price already moved past
        // the level; TAKE, RANGE ceiling and BUY_DIP use the level itself. Cross-chain levels
        // belong to another pool, so those use this pool's spot price.
        bool atLevel = t.kind == TAKE || t.kind == BUY_DIP || (t.kind == RANGE && tick >= t.soft);
        uint256 ref = cross ? pool.priceX18() : TickLib.priceX18AtTick(atLevel || eff < tick ? eff : tick);
        uint256 keep = 10_000 - t.slippageBps;
        uint128 amount = t.amount;

        if (t.kind == HF_GUARD) {
            (,, uint128 collateral,) = lender.loans(t.loanId);
            if (amount > collateral) amount = collateral;
            if (amount == 0 || pool.quote(true, amount) < uint256(amount) * ref / 1e18 * keep / 10_000) {
                return type(uint256).max;
            }
            _close(id, FIRED);
            return lender.deleverage(t.loanId, amount, 0);
        }

        bool buy = t.kind == BUY_DIP;
        uint256 minOut = buy ? uint256(amount) * 1e18 / ref * keep / 10_000 : uint256(amount) * ref / 1e18 * keep / 10_000;
        if (pool.quote(!buy, amount) < minOut) return type(uint256).max;

        MockToken tokIn = buy ? token1 : token0;
        MockToken tokOut = buy ? token0 : token1;
        escrowed[address(tokIn)] -= amount;
        _close(id, FIRED);
        tokIn.approve(address(pool), amount);
        out = pool.swap(!buy, amount, minOut, address(this));
        uint256 fee = out * feeBps / 10_000;
        if (fee > 0) feesAccrued[address(tokOut)] += fee;
        require(tokOut.transfer(t.owner, out - fee), "reflex: payout");
    }

    /// @dev Cancels `id` (and its bracket sibling) and refunds the escrow once.
    function _closeAndRefund(uint256 id) internal {
        Trigger storage t = triggers[id];
        if (t.kind != HF_GUARD) {
            MockToken tok = t.kind == BUY_DIP ? token1 : token0;
            escrowed[address(tok)] -= t.amount;
            require(tok.transfer(t.owner, t.amount), "reflex: refund");
        }
        _close(id, CANCELLED);
        stats.cancelled += 1;
        emit TriggerCancelled(id);
    }

    /// @dev Moves trigger `id` out of ACTIVE and closes an active bracket sibling without
    ///      refunding it (the legs share one escrow).
    function _close(uint256 id, uint8 status) internal {
        Trigger storage t = triggers[id];
        t.status = status;
        _untrack(t.owner, id);
        uint256 sib = t.link;
        if (sib != 0 && triggers[sib].status == ACTIVE) {
            triggers[sib].status = CANCELLED;
            _untrack(t.owner, sib);
            emit TriggerCancelled(sib);
            if (status == FIRED) emit BracketResolved(id, sib);
        }
    }

    function _track(address owner, uint256 id) internal {
        _ownerActive[owner].push(id);
        _ownerPos[id] = _ownerActive[owner].length;
    }

    function _untrack(address owner, uint256 id) internal {
        uint256 pos = _ownerPos[id];
        if (pos == 0) return;
        uint256[] storage list = _ownerActive[owner];
        uint256 last = list[list.length - 1];
        list[pos - 1] = last;
        _ownerPos[last] = pos;
        list.pop();
        delete _ownerPos[id];
    }
}
