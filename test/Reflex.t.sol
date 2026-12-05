// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { ReactiveHarness, MockSystem } from "./utils/ReactiveHarness.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { TickLib } from "../src/core/TickLib.sol";
import { EventConfig } from "../src/core/EventConfig.sol";
import { IReflexEvents, Regime } from "../src/core/Events.sol";
import { LatencyLedger } from "../src/reflex/LatencyLedger.sol";
import { MockLender } from "../src/reflex/MockLender.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";
import { ReflexReactive } from "../src/reflex/ReflexReactive.sol";
import { PronoiaReactive } from "../src/core/PronoiaReactive.sol";

contract ReflexTest is ReactiveHarness {
    MockToken meth;
    MockToken musd;
    PronoiaPool pool;
    LatencyLedger ledger;
    MockLender lender;
    ReflexExecutor ex;
    ReflexReactive rc;

    address user = makeAddr("user");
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
        ledger = new LatencyLedger(pool);
        lender = new MockLender(meth, musd, pool);
        rc = new ReflexReactive();
        ex = new ReflexExecutor(IPayable(payable(address(proxy))), address(rc), pool, ledger, lender);
        ledger.setExecutor(address(ex));
        rc.addMarket(block.chainid, address(pool), address(ex), 1000);

        meth.mint(user, 1_000e18);
        vm.prank(user);
        meth.approve(address(ex), type(uint256).max);
    }

    // ------------------------------------------------------------------ helpers

    /// @dev relays pool + executor logs of the last recorded window to the RC, then delivers
    ///      callbacks and relays the executor's resulting logs (Fired/Skipped) back as well.
    function _sync() internal returns (uint256 reactGas) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        reactGas = _relayBoth(logs);
        vm.recordLogs();
        _deliverAll();
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
    }

    function _relayBoth(Vm.Log[] memory logs) internal returns (uint256 gasMax) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool) && logs[i].emitter != address(ex)) continue;
            Vm.Log[] memory one = new Vm.Log[](1);
            one[0] = logs[i];
            uint256 g = _relay(address(rc), one, logs[i].emitter);
            if (g > gasMax) gasMax = g;
        }
    }

    function _push(int24 targetTick) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        pool.swapToPrice(TickLib.priceX18AtTick(targetTick), address(this));
    }

    function _open(uint8 kind, int24 level, uint24 dist, uint8 tighten, uint128 amt) internal returns (uint256 id) {
        vm.prank(user);
        id = ex.openTrigger(kind, level, dist, tighten, amt, 300);
    }

    // ------------------------------------------------------------------ tests

    function test_tickLibRoundTrip() public view {
        int24 t = pool.tick();
        assertApproxEqAbs(int256(t), 80067, 1); // log_1.0001(3000) = 80067.5
        for (int24 k = -50_000; k <= 150_000; k += 12_345) {
            int24 back = TickLib.tickAtPriceX18(TickLib.priceX18AtTick(k));
            assertApproxEqAbs(int256(back), int256(k), 1);
        }
    }

    function test_subscriptionsCreated() public view {
        uint256 ig = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
        assertTrue(sys.isSubscribed(address(rc), block.chainid, address(pool), EventConfig.SWAP, ig, ig, ig));
        assertTrue(sys.isSubscribed(address(rc), block.chainid, address(ex), ig, ig, ig, ig));
        assertEq(rc.subscriptionCount(), 2);
    }

    function test_stopFiresOnceAndMeasuresLatency() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 id = _open(ex.STOP(), t - 5, 0, 100, 1e18);
        _sync();
        _push(t - 12);
        _sync();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 2, "fired");
        assertGt(musd.balanceOf(user), 2_900e18, "owner received proceeds");
        assertEq(ledger.count(), 1);
        (,,, uint64 originTs,, uint64 cbTs) = ledger.measurements(0);
        assertEq(cbTs - originTs, 0, "same-block delivery in the harness");

        // I1: replaying the same callback is a no-op Skipped(ALREADY_FIRED)
        MockSystem.Cb memory c = sys.cb(0);
        vm.recordLogs();
        proxy.deliver(c.requester, c.recipient, c.gasLimit, c.payload);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool skipped;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == IReflexEvents.Skipped.selector) {
                assertEq(abi.decode(logs[i].data, (uint8)), 2);
                skipped = true;
            }
        }
        assertTrue(skipped);
        assertEq(ledger.count(), 1);
    }

    function test_takeProfit() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 id = _open(ex.TAKE(), t + 15, 0, 100, 1e18);
        _sync();
        _push(t + 10);
        _sync();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 1, "not yet");
        _push(t + 25);
        _sync();
        (,, status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 2, "fired");
    }

    function test_notCrossedIsSkippedAndRearmed() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 id = _open(ex.STOP(), t - 5, 0, 100, 1e18);
        _sync();
        _push(t - 12);
        // RC sees the swap and proposes, but the price recovers before the callback lands
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
        _push(t);
        _relayBoth(vm.getRecordedLogs()); // up-move: nothing crossed
        vm.recordLogs();
        _deliverAll();
        _relayBoth(vm.getRecordedLogs()); // Skipped(NOT_CROSSED) -> re-arm
        vm.recordLogs();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 1, "still active on destination");
        assertEq(rc.activeCount(0), 1, "re-armed on the reactive side");
        // the network redelivers the old Skipped log: the re-armed trigger must stay armed
        uint256 skippedTopic = uint256(IReflexEvents.Skipped.selector);
        IReactive.LogRecord memory dup = _log(block.chainid, address(ex), skippedTopic, id, 0, 0, abi.encode(uint8(3)), 2);
        vm.prank(SYSTEM_ADDR);
        rc.react(dup);
        assertEq(rc.activeCount(0), 1, "duplicate Skipped does not retire an armed trigger");
        _push(t - 12);
        _sync();
        (,, status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 2, "fires on the next crossing");
    }

    /// @notice A lost callback (no Fired, no Skipped) must not disable a stop-loss for good: after
    ///         PROPOSAL_TIMEOUT the trigger is armed again, and the late original is refused.
    function test_lostCallbackRearmsAfterTimeout() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 id = _open(ex.STOP(), t - 5, 0, 100, 1e18);
        _sync();
        _push(t - 12);
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
        uint256 lost = delivered; // index of the callback that is lost
        delivered = sys.count();
        assertEq(rc.inflightCount(0), 1);
        assertEq(rc.activeCount(0), 0);

        uint256 cbs = sys.count();
        _push(t - 14);
        _sync();
        assertEq(sys.count(), cbs, "in flight: no duplicate proposal");

        vm.warp(block.timestamp + rc.PROPOSAL_TIMEOUT());
        _push(t - 16);
        _sync(); // this swap re-arms it
        assertEq(rc.activeCount(0), 1, "armed again");
        _push(t - 18);
        _sync();
        assertEq(sys.count(), cbs + 1, "proposed again after the timeout");
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 2, "fired");
        assertEq(rc.inflightCount(0), 0);

        // the lost callback finally lands: refused, nothing sold twice
        uint256 bal = mUSD().balanceOf(user);
        MockSystem.Cb memory c = sys.cb(lost);
        proxy.deliver(c.requester, c.recipient, c.gasLimit, c.payload);
        assertEq(mUSD().balanceOf(user), bal);
    }

    function mUSD() internal view returns (MockToken) {
        return MockToken(address(pool.token1()));
    }

    /// @notice One address cannot fill a market's shared trigger list for everyone.
    function test_ownerCapPerMarket() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 cap = rc.MAX_PER_OWNER();
        uint256 last;
        for (uint256 i; i <= cap; ++i) last = _open(ex.STOP(), t - 1000, 0, 100, 1);
        _sync();
        assertEq(rc.activeCount(0), cap, "the owner's extra trigger is rejected");
        assertEq(rc.liveOf(0, user), cap);
        (, uint8 state,,,,,,,,,) = rc.mirror(last);
        assertEq(state, 0, "not mirrored");
        // someone else still gets in
        address other = makeAddr("other");
        meth.mint(other, 1e18);
        vm.startPrank(other);
        meth.approve(address(ex), 1e18);
        ex.openTrigger(ex.STOP(), t - 1000, 0, 100, 1e18, 300);
        vm.stopPrank();
        _sync();
        assertEq(rc.activeCount(0), cap + 1);
        // cancelling frees the owner's slot
        vm.prank(user);
        ex.cancel(1);
        _sync();
        assertEq(rc.liveOf(0, user), cap - 1);
    }

    function test_cancelRefundsAndRetires() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 id = _open(ex.STOP(), t - 5, 0, 100, 1e18);
        uint256 bal = meth.balanceOf(user);
        vm.prank(user);
        ex.cancel(id);
        _sync();
        assertEq(meth.balanceOf(user), bal + 1e18);
        assertEq(rc.activeCount(0), 0);
        vm.prank(makeAddr("stranger"));
        vm.expectRevert(ReflexExecutor.NotTriggerOwner.selector);
        ex.cancel(id);
    }

    function test_maxFiresDefersRest() public {
        vm.recordLogs();
        int24 t = pool.tick();
        for (uint256 i; i < 6; ++i) _open(ex.STOP(), t - 5, 0, 100, 0.1e18);
        _sync();
        uint256 before = sys.count();
        _push(t - 12);
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
        assertEq(sys.count() - before, rc.MAX_FIRES(), "capped per react");
        assertEq(rc.activeCount(0), 2, "rest stay armed");
        _deliverAll();
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
        _push(t - 14); // the next swap picks them up
        _sync();
        assertEq(rc.activeCount(0), 0);
        assertEq(ledger.count(), 6);
    }

    function test_hfGuardDeleverages() public {
        vm.recordLogs();
        meth.mint(user, 10e18);
        vm.startPrank(user);
        meth.approve(address(lender), type(uint256).max);
        uint256 debt = uint256(10e18) * 3000 * 8000 / 13_000;
        uint256 loanId = lender.open(10e18, uint128(debt));
        lender.setGuardian(loanId, address(ex));
        uint256 id = ex.guardLoan(loanId, 11_000, 12_000, 3_000, 500);
        vm.stopPrank();
        _sync();
        uint256 hfBefore = lender.healthBps(loanId);
        assertApproxEqAbs(hfBefore, 13_000, 2);
        vm.roll(block.number + 1);
        pool.swapToPrice(pool.priceX18() * 84 / 100, address(this));
        _sync();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 2, "guard fired");
        assertGt(lender.healthBps(loanId), 11_000, "deleveraged above the hard line");
    }

    function _guardedLoan(uint256 hfOpen) internal returns (uint256 loanId, uint256 id) {
        meth.mint(user, 10e18);
        vm.startPrank(user);
        meth.approve(address(lender), type(uint256).max);
        musd.approve(address(lender), type(uint256).max);
        loanId = lender.open(10e18, uint128(uint256(10e18) * 3000 * 8000 / hfOpen));
        lender.setGuardian(loanId, address(ex));
        id = ex.guardLoan(loanId, 11_000, 12_000, 3_000, 500);
        vm.stopPrank();
        _sync();
    }

    /// @notice A repaid loan is never sold: the repayment closes its guard on both sides.
    function test_hfGuardClosesWhenLoanRepaid() public {
        vm.recordLogs();
        (uint256 loanId, uint256 id) = _guardedLoan(13_000);
        (,,, uint128 debt) = lender.loans(loanId);
        vm.prank(user);
        lender.repay(loanId, debt);
        _sync();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 3, "guard closed by the repayment");
        assertEq(rc.activeCount(0), 0, "retired on the reactive side");
        vm.roll(block.number + 1);
        pool.swapToPrice(pool.priceX18() * 80 / 100, address(this));
        _sync();
        (,, uint128 coll,) = lender.loans(loanId);
        assertEq(coll, 10e18, "no collateral sold");
    }

    /// @notice Borrowing more raises the guard's ticks on both sides, so it fires in time.
    function test_hfGuardFollowsRiskierLoan() public {
        vm.recordLogs();
        (uint256 loanId, uint256 id) = _guardedLoan(13_000);
        (,,, int24 hardBefore,,,,,,,,,,,) = ex.triggers(id);
        vm.prank(user);
        lender.borrowMore(loanId, uint128(uint256(10e18) * 3000 * 8000 / 12_000 - uint256(10e18) * 3000 * 8000 / 13_000));
        _sync();
        (,,, int24 hardAfter,,,,,,,,,,,) = ex.triggers(id);
        assertGt(hardAfter, hardBefore, "hard tick moved up with the debt");
        (,, int24 mirrored,,,,,,,,) = rc.mirror(id);
        assertEq(mirrored, hardAfter, "reactive mirror follows TriggerAmended");
        // a 10% drop takes HF from 1.20 to ~1.08: below the 1.10 hard line only with fresh ticks
        vm.roll(block.number + 1);
        pool.swapToPrice(pool.priceX18() * 90 / 100, address(this));
        _sync();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 2, "guard fired");
    }

    /// @notice Moving the loan to another guardian closes this executor's guard.
    function test_hfGuardClosesWhenGuardianChanges() public {
        vm.recordLogs();
        (uint256 loanId, uint256 id) = _guardedLoan(13_000);
        vm.prank(user);
        lender.setGuardian(loanId, makeAddr("otherGuardian"));
        _sync();
        (,, uint8 status,,,,,,,,,,,,) = ex.triggers(id);
        assertEq(status, 3);
        assertEq(rc.activeCount(0), 0);
    }

    function test_onlySystemCanReact() public {
        IReactive.LogRecord memory r = _log(block.chainid, address(pool), EventConfig.SWAP, 0, 0, 0, "", 3);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        rc.react(r);
    }

    function test_executorRejectsForgedCallbacks() public {
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        ex.execute(address(rc), 1, block.chainid, 1, 1, 0, 0, 0, false, block.timestamp);
        bytes memory p = abi.encodeWithSelector(
            ReflexExecutor.execute.selector, address(0), 1, block.chainid, 1, 1, 0, 0, 0, false, block.timestamp
        );
        address evil = makeAddr("evilRc");
        (bool ok,) = proxy.deliver(evil, address(ex), 450_000, p);
        assertFalse(ok, "wrong reactive contract rejected");
        AbstractCallback cbk = AbstractCallback(payable(address(ex)));
        assertEq(cbk._CALLBACK_SENDER(), address(rc));
    }

    function test_pauseResume() public {
        uint256 subsBefore = sys.activeSubs();
        rc.pause();
        assertEq(sys.activeSubs(), subsBefore - 2, "all unsubscribed (I6)");
        assertTrue(rc.paused());
        rc.resume();
        assertEq(sys.activeSubs(), subsBefore);
        vm.prank(user);
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        rc.pause();
    }

    /// @notice I4: worst case react() = full market (32 armed triggers) + MLP + MAX_FIRES callbacks.
    function test_reactWorstCaseGas() public {
        vm.recordLogs();
        ex.setOwnerLimit(64);
        int24 t = pool.tick();
        for (uint256 i; i < 32; ++i) _open(i % 2 == 0 ? ex.STOP() : ex.TRAIL(), t - 5, 50, 50, 0.01e18);
        _sync();
        _push(t + 3); // warm the feature state
        _sync();
        _push(t - 120);
        uint256 g = _sync();
        emit log_named_uint("react() worst-case gas", g);
        assertLt(g, 900_000);
    }

    function test_nousStepGas() public {
        vm.recordLogs();
        int24 t = pool.tick();
        _push(t + 2);
        _sync();
        _push(t - 2);
        uint256 g = _sync();
        emit log_named_uint("react() swap with Nous, no triggers", g);
        assertLt(g, 350_000);
    }

    /// @notice The Nous demo: replay of real mainnet flow (config/replay.json). Regimes seen by
    ///         the reactive contract must match the offline integer simulation, and the TRAIL
    ///         stop must fire *because of* TOXIC (toxicCaused = true).
    function test_replayToxicTightensTrail() public {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/config/replay.json"));
        string memory expected = vm.parseJsonString(json, ".expected");
        bytes memory exp = bytes(expected);
        vm.recordLogs();
        uint256 id = _open(ex.TRAIL(), 0, 10, 20, 1e18);
        _sync();
        bytes memory seen = new bytes(exp.length);
        bool firedToxic;
        for (uint256 i; i < exp.length; ++i) {
            string memory k = string.concat(".steps[", vm.toString(i), "]");
            uint256 L = vm.parseUint(vm.parseJsonString(json, string.concat(k, ".L")));
            bool zfo = vm.parseJsonBool(json, string.concat(k, ".zeroForOne"));
            uint256 amountIn = vm.parseUint(vm.parseJsonString(json, string.concat(k, ".amountIn")));
            vm.roll(block.number + 2);
            vm.warp(block.timestamp + 2);
            if (L != 0) pool.setLiquidity(uint128(L));
            pool.swap(zfo, amountIn, 0, address(this));
            Vm.Log[] memory logs = vm.getRecordedLogs();
            _relayBoth(logs);
            seen[i] = i == 0 ? bytes1("-") : bytes1(uint8(48 + _regime()));
            vm.recordLogs();
            _deliverAll();
            Vm.Log[] memory cbLogs = vm.getRecordedLogs();
            for (uint256 j; j < cbLogs.length; ++j) {
                if (cbLogs[j].topics[0] == IReflexEvents.Fired.selector && uint256(cbLogs[j].topics[1]) == id) {
                    (uint8 regime,,,, bool toxicCaused) = abi.decode(cbLogs[j].data, (uint8, int24, int24, uint256, bool));
                    assertEq(regime, Regime.TOXIC);
                    assertTrue(toxicCaused, "fired only because Nous said TOXIC");
                    firedToxic = true;
                }
            }
            _relayBoth(cbLogs);
            vm.recordLogs();
        }
        emit log_string(string(seen));
        assertEq(string(seen), expected, "on-chain regimes == offline integer sim");
        assertTrue(firedToxic);
    }

    function _regime() internal view returns (uint8) {
        (,,,, uint8 regime,,,,,,) = rc.nous(0);
        return regime;
    }
}
