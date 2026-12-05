// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { ReactiveHarness, MockSystem } from "./utils/ReactiveHarness.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { TickLib } from "../src/core/TickLib.sol";
import { EventConfig } from "../src/core/EventConfig.sol";
import { IRegimeSink, Regime } from "../src/core/Events.sol";
import { RegimeOracle } from "../src/nous/RegimeOracle.sol";
import { AlertBook } from "../src/alerts/AlertBook.sol";
import { AlertsReactive } from "../src/alerts/AlertsReactive.sol";
import {
    IAlertBookEvents,
    IAlertsReactiveEvents,
    IAlertHook,
    AlertCodes as C,
    AlertTopics as T
} from "../src/alerts/AlertEvents.sol";

/// @dev Packs its record into one slot so a first call fits the 60k stipend.
contract CountingHook is IAlertHook {
    uint64 public calls;
    uint128 public lastId;
    int24 public lastTick;

    function onAlert(uint256 id, address, uint8, int24 tick, uint8) external {
        (calls, lastId, lastTick) = (calls + 1, uint128(id), tick);
    }
}

contract RevertingHook is IAlertHook {
    function onAlert(uint256, address, uint8, int24, uint8) external pure {
        revert("no");
    }
}

contract GasHogHook is IAlertHook {
    uint256 public sink;

    function onAlert(uint256, address, uint8, int24, uint8) external {
        while (true) sink += 1;
    }
}

contract AlertsTest is ReactiveHarness {
    MockToken meth;
    MockToken musd;
    PronoiaPool pool;
    RegimeOracle oracle;
    AlertBook book;
    AlertsReactive rc;

    address user = makeAddr("user");
    address nousRc = makeAddr("nousRc"); // stands in for ReflexReactive pushing regimes
    uint64 regimeSeq;
    uint128 constant L0 = 273_861_278_752_583_056_931_000;

    function setUp() public {
        _setUpReactive();
        vm.warp(1_800_000_000);
        vm.roll(1_000);
        meth = new MockToken("mETH", "mETH");
        musd = new MockToken("mUSD", "mUSD");
        pool = new PronoiaPool(meth, musd, 3000, 3000e18, L0);
        meth.mint(address(this), 2_000_000e18);
        musd.mint(address(this), 10_000_000_000e18);
        meth.approve(address(pool), type(uint256).max);
        musd.approve(address(pool), type(uint256).max);
        pool.fund(1_000_000e18, 3_000_000_000e18);
        oracle = new RegimeOracle(IPayable(payable(address(proxy))), nousRc);
        rc = new AlertsReactive();
        book = new AlertBook(IPayable(payable(address(proxy))), address(rc), pool);
        rc.addBook(block.chainid, address(book), address(pool), address(oracle));
        vm.recordLogs();
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Relays pool, book and oracle logs to the RC, delivers the callbacks, then relays the
    ///      book's answers (AlertTriggered / AlertSkipped) back.
    function _sync() internal returns (uint256 reactGas, uint256 cbGas) {
        reactGas = _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        (, cbGas) = _deliverAll();
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
    }

    function _relayAll(Vm.Log[] memory logs) internal returns (uint256 gasMax) {
        for (uint256 i; i < logs.length; ++i) {
            address e = logs[i].emitter;
            if (e != address(pool) && e != address(book) && e != address(oracle)) continue;
            Vm.Log[] memory one = new Vm.Log[](1);
            one[0] = logs[i];
            uint256 g = _relay(address(rc), one, e);
            if (g > gasMax) gasMax = g;
        }
    }

    function _push(int24 targetTick) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        pool.swapToPrice(TickLib.priceX18AtTick(targetTick), address(this));
    }

    /// @dev What ReflexReactive does on a regime change: a callback into RegimeOracle.update.
    function _pushRegime(uint8 regime) internal {
        vm.roll(block.number + 1);
        bytes memory p = abi.encodeWithSelector(
            IRegimeSink.update.selector,
            address(0),
            pool.poolId(),
            address(pool),
            block.chainid,
            block.number,
            ++regimeSeq,
            regime,
            uint8(0),
            int256(0),
            int256(0),
            int256(0)
        );
        (bool ok,) = proxy.deliver(nousRc, address(oracle), 600_000, p);
        require(ok, "oracle push failed");
    }

    function _create(uint8 kind, int24 level, bool repeat, uint32 cooldown, uint64 validUntil, address hook)
        internal
        returns (uint256 id)
    {
        vm.prank(user);
        id = book.create(kind, level, repeat, cooldown, validUntil, hook, bytes32("test"));
    }

    function _status(uint256 id) internal view returns (uint8) {
        return book.getAlert(id).status;
    }

    function _mirrorState(uint256 id) internal view returns (uint8 state) {
        (, state,,,,,,) = rc.mirror(rc.keyOf(0, id));
    }

    function _armed() internal view returns (uint256 price, uint256 regime) {
        return rc.armedCount(0);
    }

    function _count(Vm.Log[] memory logs, bytes32 topic) internal view returns (uint256 n) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(book) && logs[i].topics[0] == topic) ++n;
        }
    }

    // ------------------------------------------------------------------ tests

    function test_alertTopicsMatchSelectors() public pure {
        assertEq(T.ALERT_CREATED, uint256(IAlertBookEvents.AlertCreated.selector));
        assertEq(T.ALERT_AMENDED, uint256(IAlertBookEvents.AlertAmended.selector));
        assertEq(T.ALERT_CANCELLED, uint256(IAlertBookEvents.AlertCancelled.selector));
        assertEq(T.ALERT_EXPIRED, uint256(IAlertBookEvents.AlertExpired.selector));
        assertEq(T.ALERT_TRIGGERED, uint256(IAlertBookEvents.AlertTriggered.selector));
        assertEq(T.ALERT_SKIPPED, uint256(IAlertBookEvents.AlertSkipped.selector));
        assertEq(T.ALERT_HOOK_FAILED, uint256(IAlertBookEvents.AlertHookFailed.selector));
        assertEq(T.ALERT_BOOK_ADDED, uint256(IAlertsReactiveEvents.AlertBookAdded.selector));
        assertEq(T.ALERT_MIRRORED, uint256(IAlertsReactiveEvents.AlertMirrored.selector));
        assertEq(T.ALERT_REJECTED, uint256(IAlertsReactiveEvents.AlertRejected.selector));
        assertEq(T.ALERT_PROPOSED, uint256(IAlertsReactiveEvents.AlertProposed.selector));
        assertEq(T.ALERT_REARMED, uint256(IAlertsReactiveEvents.AlertRearmed.selector));
        assertEq(T.ALERT_RETIRED, uint256(IAlertsReactiveEvents.AlertRetired.selector));
        assertEq(T.ALERTS_DEFERRED, uint256(IAlertsReactiveEvents.AlertsDeferred.selector));
        assertEq(T.FIRE, AlertBook.fire.selector);
    }

    function test_subscriptions() public view {
        uint256 ig = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
        assertTrue(sys.isSubscribed(address(rc), block.chainid, address(pool), EventConfig.SWAP, ig, ig, ig));
        assertTrue(sys.isSubscribed(address(rc), block.chainid, address(book), ig, ig, ig, ig));
        assertTrue(
            sys.isSubscribed(address(rc), block.chainid, address(oracle), EventConfig.REGIME_UPDATED, ig, ig, ig)
        );
        assertEq(rc.subscriptionCount(), 3);
    }

    function test_priceAboveFires() public {
        int24 t = pool.tick();
        uint256 id = _create(C.PRICE_ABOVE, t + 15, false, 0, 0, address(0));
        _sync();
        (uint256 armed,) = _armed();
        assertEq(armed, 1, "mirrored");
        _push(t + 10);
        _sync();
        assertEq(_status(id), book.ACTIVE(), "below level: quiet");
        _push(t + 25);
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        assertEq(_mirrorState(id), 2, "proposed while the callback is in flight");
        _deliverAll();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, IAlertBookEvents.AlertTriggered.selector), 1);
        _relayAll(logs);
        vm.recordLogs();
        assertEq(_status(id), book.FIRED(), "one-shot closed");
        assertEq(book.getAlert(id).fireCount, 1);
        assertEq(_mirrorState(id), 3, "retired on the reactive side");
        assertEq(rc.liveCount(0), 0);
        assertEq(book.activeCountOf(user), 0);
    }

    /// @notice A lost `fire` callback re-arms after PROPOSAL_TIMEOUT instead of leaking the slot.
    function test_lostFireRearmsAfterTimeout() public {
        int24 t = pool.tick();
        uint256 id = _create(C.PRICE_ABOVE, t + 15, false, 0, 0, address(0));
        _sync();
        _push(t + 25);
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        delivered = sys.count(); // the fire callback is lost
        assertEq(rc.inflightCount(0), 1);
        uint256 cbs = sys.count();
        _push(t + 26);
        _sync();
        assertEq(sys.count(), cbs, "in flight: not proposed twice");
        vm.warp(block.timestamp + rc.PROPOSAL_TIMEOUT());
        _push(t + 27);
        _sync(); // re-armed after this swap
        assertEq(_mirrorState(id), 1);
        _push(t + 28);
        _sync();
        assertEq(_status(id), book.FIRED(), "fires on the next swap");
        assertEq(rc.inflightCount(0), 0);
        assertEq(rc.liveCount(0), 0, "slot freed");
    }

    function test_priceBelowFires() public {
        int24 t = pool.tick();
        uint256 id = _create(C.PRICE_BELOW, t - 15, false, 0, 0, address(0));
        _sync();
        _push(t - 5);
        _sync();
        assertEq(_status(id), book.ACTIVE());
        _push(t - 30);
        _sync();
        assertEq(_status(id), book.FIRED());
        assertLe(int256(book.getAlert(id).anchor), int256(t), "anchor untouched for one-shots");
        assertEq(_mirrorState(id), 3);
    }

    function test_regimeAlertFiresOnOracleUpdate() public {
        int24 t = pool.tick();
        uint256 id = _create(C.REGIME_IS, int24(uint24(Regime.TOXIC)), false, 0, 0, address(0));
        _sync();
        (uint256 price, uint256 regime) = _armed();
        assertEq(price, 0);
        assertEq(regime, 1, "watched on regime updates, not swaps");
        _push(t - 40);
        _sync();
        _pushRegime(Regime.VOLATILE);
        _sync();
        assertEq(_status(id), book.ACTIVE(), "VOLATILE is not the target");
        _pushRegime(Regime.TOXIC);
        _sync();
        assertEq(_status(id), book.FIRED());
        assertEq(_mirrorState(id), 3);
    }

    function test_moveBpsAlertFires() public {
        int24 t = pool.tick();
        uint256 id = _create(C.MOVE_BPS, 50, true, 0, 0, address(0));
        assertEq(book.getAlert(id).anchor, t);
        _sync();
        _push(t + 30);
        _sync();
        assertEq(book.getAlert(id).fireCount, 0, "30 bps < 50");
        _push(t + 60);
        _sync();
        AlertBook.Alert memory a = book.getAlert(id);
        assertEq(a.fireCount, 1);
        assertEq(a.anchor, pool.tick(), "re-anchored at the fire tick");
        (,,,, int24 mAnchor,,,) = rc.mirror(rc.keyOf(0, id));
        assertEq(mAnchor, a.anchor, "mirror follows the book's anchor");
        _push(t + 90);
        _sync();
        assertEq(book.getAlert(id).fireCount, 1, "30 bps from the new anchor");
        _push(t + 5);
        _sync();
        assertEq(book.getAlert(id).fireCount, 2, "55 bps down from the new anchor");
        assertEq(_status(id), book.ACTIVE(), "repeating alert stays active");
    }

    function test_repeatingAlertRespectsCooldown() public {
        int24 t = pool.tick();
        uint256 id = _create(C.PRICE_ABOVE, t + 10, true, 60, 0, address(0));
        _sync();
        _push(t + 20);
        _sync();
        assertEq(book.getAlert(id).fireCount, 1);
        assertEq(_mirrorState(id), 1, "re-armed");
        uint256 firstCb = sys.count() - 1;

        uint256 before = sys.count();
        _push(t + 25);
        _sync();
        assertEq(sys.count(), before, "no proposal inside the cooldown");
        assertEq(book.getAlert(id).fireCount, 1);

        // the book enforces the cooldown on its own: replay the first callback
        MockSystem.Cb memory c = sys.cb(firstCb);
        proxy.deliver(c.requester, c.recipient, c.gasLimit, c.payload);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool cooled;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IAlertBookEvents.AlertSkipped.selector) {
                assertEq(abi.decode(logs[i].data, (uint8)), C.S_COOLDOWN);
                cooled = true;
            }
        }
        assertTrue(cooled);
        _relayAll(logs); // transient skip on an armed mirror: ignored
        vm.recordLogs();
        assertEq(_mirrorState(id), 1);

        vm.warp(block.timestamp + 61);
        _push(t + 30);
        _sync();
        assertEq(book.getAlert(id).fireCount, 2, "fires again after the cooldown");
    }

    function test_expiredAlertIsSkippedAndRetired() public {
        int24 t = pool.tick();
        uint256 id = _create(C.PRICE_BELOW, t - 50, false, 0, uint64(block.timestamp + 100), address(0));
        _sync();
        vm.warp(block.timestamp + 200);
        _push(t + 5); // condition not met, but the alert is expired: proposed so the book closes it
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        _deliverAll();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool expired;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IAlertBookEvents.AlertSkipped.selector) {
                assertEq(abi.decode(logs[i].data, (uint8)), C.S_EXPIRED);
                expired = true;
            }
        }
        assertTrue(expired);
        assertEq(_count(logs, IAlertBookEvents.AlertTriggered.selector), 0);
        _relayAll(logs);
        vm.recordLogs();
        assertEq(_status(id), book.EXPIRED());
        assertEq(book.activeCountOf(user), 0, "slot freed");
        assertEq(_mirrorState(id), 3, "retired");
        assertEq(rc.liveCount(0), 0);

        // expire() lets anyone close a stale alert without a callback
        uint256 id2 = _create(C.PRICE_ABOVE, t + 500, false, 0, uint64(block.timestamp + 10), address(0));
        _sync();
        vm.expectRevert(AlertBook.AlertNotExpired.selector);
        book.expire(id2);
        vm.warp(block.timestamp + 11);
        book.expire(id2);
        _sync();
        assertEq(_mirrorState(id2), 3);
    }

    function test_hookIsCalledAndFailureIsIsolated() public {
        CountingHook good = new CountingHook();
        RevertingHook bad = new RevertingHook();
        GasHogHook hog = new GasHogHook();
        int24 t = pool.tick();
        uint256 a = _create(C.PRICE_ABOVE, t + 10, false, 0, 0, address(good));
        uint256 b = _create(C.PRICE_ABOVE, t + 10, false, 0, 0, address(bad));
        uint256 h = _create(C.PRICE_ABOVE, t + 10, false, 0, 0, address(hog));
        _sync();
        _push(t + 20);
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        vm.cool(address(book)); // cold storage, as in a real callback transaction
        vm.cool(address(pool));
        (uint256 n, uint256 cbGas) = _deliverAll();
        assertEq(n, 3);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(_count(logs, IAlertBookEvents.AlertTriggered.selector), 3, "every alert fired");
        assertEq(_count(logs, IAlertBookEvents.AlertHookFailed.selector), 2, "two hooks failed");
        assertEq(good.calls(), 1);
        assertEq(good.lastId(), a);
        assertEq(good.lastTick(), pool.tick());
        assertEq(_status(b), book.FIRED());
        assertEq(_status(h), book.FIRED());
        emit log_named_uint("fire() callback gas, hook burning its full stipend", cbGas);
        assertLt(cbGas, rc.GAS_FIRE());

        vm.expectRevert(AlertBook.BadAlert.selector);
        _create(C.PRICE_ABOVE, t, false, 0, 0, makeAddr("eoaHook"));
    }

    function test_ownerCapAndPagination() public {
        int24 t = pool.tick();
        uint256 cap = book.MAX_PER_OWNER();
        for (uint256 i; i < cap; ++i) _create(C.PRICE_ABOVE, t + 100 + int24(int256(i)), false, 0, 0, address(0));
        vm.expectRevert(abi.encodeWithSelector(AlertBook.AlertCapReached.selector, cap));
        _create(C.PRICE_ABOVE, t + 1, false, 0, 0, address(0));

        uint256[] memory page = book.alertsOf(user, 0, 10);
        assertEq(page.length, 10);
        assertEq(page[0], 1);
        assertEq(page[9], 10);
        page = book.alertsOf(user, 30, 10);
        assertEq(page.length, 2);
        assertEq(page[1], 32);
        assertEq(book.alertsOf(user, 40, 10).length, 0);

        vm.prank(makeAddr("stranger"));
        vm.expectRevert(AlertBook.NotAlertOwner.selector);
        book.cancel(5);
        vm.prank(user);
        book.cancel(5);
        assertEq(book.activeCountOf(user), cap - 1);
        uint256 id = _create(C.PRICE_ABOVE, t + 1, false, 0, 0, address(0));
        assertEq(id, cap + 1);

        // amend is owner-only and validated per kind
        vm.prank(user);
        book.amend(id, t + 7, 0);
        assertEq(book.getAlert(id).level, t + 7);
        uint256 mv = _createOther(C.MOVE_BPS, 20);
        vm.prank(makeAddr("other"));
        vm.expectRevert(AlertBook.BadAlert.selector);
        book.amend(mv, 0, 0);
        _sync();
        (,,, int24 lvl,,,,) = rc.mirror(rc.keyOf(0, id));
        assertEq(lvl, t + 7, "amend mirrored");
        (,uint8 st,,,,,,) = rc.mirror(rc.keyOf(0, 5));
        assertEq(st, 3, "cancel mirrored");
    }

    function _createOther(uint8 kind, int24 level) internal returns (uint256 id) {
        vm.prank(makeAddr("other"));
        id = book.create(kind, level, false, 0, 0, address(0), bytes32(0));
    }

    function test_onlyReactiveCanFire() public {
        uint256 id = _create(C.PRICE_ABOVE, pool.tick() - 1, false, 0, 0, address(0));
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        book.fire(address(rc), id, 0, 0, 1);
        bytes memory p = abi.encodeWithSelector(AlertBook.fire.selector, address(0), id, int24(0), uint8(0), 1);
        (bool ok,) = proxy.deliver(makeAddr("evilRc"), address(book), 250_000, p);
        assertFalse(ok, "wrong reactive contract rejected");
        assertEq(_status(id), book.ACTIVE());
        (ok,) = proxy.deliver(address(rc), address(book), 250_000, p);
        assertTrue(ok);
        assertEq(_status(id), book.FIRED(), "the bound reactive contract may fire");

        IReactive.LogRecord memory r = _log(block.chainid, address(pool), EventConfig.SWAP, 0, 0, 0, "", 3);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        rc.react(r);
    }

    function test_maxFiresDefersRest() public {
        int24 t = pool.tick();
        for (uint256 i; i < 6; ++i) _create(C.PRICE_ABOVE, t + 10, false, 0, 0, address(0));
        _sync();
        uint256 before = sys.count();
        _push(t + 20);
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        assertEq(sys.count() - before, rc.MAX_FIRES(), "capped per react");
        (uint256 armed,) = _armed();
        assertEq(armed, 2, "rest stay armed");
        _deliverAll();
        _relayAll(vm.getRecordedLogs());
        vm.recordLogs();
        _push(t + 22); // the next swap picks them up
        _sync();
        (armed,) = _armed();
        assertEq(armed, 0);
        assertEq(rc.liveCount(0), 0);
        assertEq(book.activeCountOf(user), 0, "all six fired");
    }

    /// @dev Alert number `i` of a large set, spread over owners of MAX_PER_OWNER alerts each.
    function _ownerFor(uint256 i) internal view returns (address) {
        return address(uint160(0xA1E700 + i / rc.MAX_PER_OWNER()));
    }

    function _createN(uint256 i, uint8 kind, int24 level, bool repeat, uint32 cooldown) internal {
        vm.prank(_ownerFor(i));
        book.create(kind, level, repeat, cooldown, 0, address(0), bytes32(0));
    }

    function test_rejectsBeyondMaxArmed() public {
        int24 t = pool.tick();
        for (uint256 i; i < 32; ++i) _createN(i, C.PRICE_ABOVE, t + 500, false, 0);
        uint256 extra = _createOther(C.PRICE_ABOVE, t + 500);
        _sync();
        assertEq(rc.liveCount(0), rc.MAX_ARMED());
        assertEq(_mirrorState(extra), 0, "not mirrored");
    }

    /// @notice Worst case: 32 armed alerts, the 28 newest not met (full scan), the 4 oldest met.
    function test_reactWorstCaseGas() public {
        int24 t = pool.tick();
        for (uint256 i; i < 4; ++i) _createN(i, C.PRICE_BELOW, t - 50, false, 0);
        for (uint256 i = 4; i < 32; ++i) {
            if (i % 2 == 0) _createN(i, C.MOVE_BPS, 500, true, 30);
            else _createN(i, C.PRICE_ABOVE, t + 500, false, 0);
        }
        _sync();
        (uint256 armed,) = _armed();
        assertEq(armed, 32);
        _push(t - 120);
        // every alert slot cold, as in a real react() transaction
        vm.cool(address(rc));
        vm.cool(address(book));
        (uint256 g, uint256 cbGas) = _sync();
        emit log_named_uint("react() worst-case gas (32 armed, 4 fires)", g);
        emit log_named_uint("fire() callback gas, no hook", cbGas);
        assertLt(g, 900_000);
        uint256 open;
        for (uint256 o; o < 4; ++o) open += book.activeCountOf(_ownerFor(o * rc.MAX_PER_OWNER()));
        assertEq(open, 28);
    }

    /// @notice One address cannot fill a book's shared alert list for everyone.
    function test_ownerCapPerBook() public {
        int24 t = pool.tick();
        uint256 cap = rc.MAX_PER_OWNER();
        for (uint256 i; i <= cap; ++i) _create(C.PRICE_ABOVE, t + 500, false, 0, 0, address(0));
        _sync();
        assertEq(rc.liveCount(0), cap, "the extra alert is rejected");
        assertEq(_mirrorState(cap + 1), 0);
        uint256 other = _createOther(C.PRICE_ABOVE, t + 500);
        _sync();
        assertEq(_mirrorState(other), 1, "others still get in");
        vm.prank(user);
        book.cancel(1);
        _sync();
        assertEq(rc.liveOf(0, user), cap - 1, "cancelling frees the slot");
    }
}
