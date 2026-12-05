// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ReactiveHarness } from "./utils/ReactiveHarness.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { TickLib } from "../src/core/TickLib.sol";
import { IReflexEvents, IReflexOptionEvents, ReflexCodes as C } from "../src/core/Events.sol";
import { PronoiaReactive } from "../src/core/PronoiaReactive.sol";
import { LatencyLedger } from "../src/reflex/LatencyLedger.sol";
import { MockLender } from "../src/reflex/MockLender.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";
import { ReflexReactive } from "../src/reflex/ReflexReactive.sol";

/// @notice Trigger options end to end: executor logs -> RC mirror -> callback -> executor.
contract ReflexOptionsTest is ReactiveHarness {
    uint256 constant REMOTE = 84_532; // a second "chain" served by pool2
    uint128 constant L0 = 273_861_278_752_583_056_931_000;

    MockToken meth;
    MockToken musd;
    PronoiaPool pool;
    PronoiaPool pool2;
    ReflexExecutor ex;
    ReflexReactive rc;
    address user = makeAddr("user");
    address guardian = makeAddr("guardian");

    function setUp() public {
        _setUpReactive();
        vm.warp(1_800_000_000);
        vm.roll(1_000);
        meth = new MockToken("mETH", "mETH");
        musd = new MockToken("mUSD", "mUSD");
        pool = _newPool();
        pool2 = _newPool();
        LatencyLedger ledger = new LatencyLedger(pool);
        MockLender lender = new MockLender(meth, musd, pool);
        rc = new ReflexReactive();
        ex = new ReflexExecutor(IPayable(payable(address(proxy))), address(rc), pool, ledger, lender);
        ledger.setExecutor(address(ex));
        rc.addMarket(block.chainid, address(pool), address(ex), 1000);
        rc.addMarket(REMOTE, address(pool2), makeAddr("remoteExecutor"), 2000);

        meth.mint(user, 1_000e18);
        musd.mint(user, 10_000_000e18);
        vm.startPrank(user);
        meth.approve(address(ex), type(uint256).max);
        musd.approve(address(ex), type(uint256).max);
        vm.stopPrank();
        vm.recordLogs();
    }

    function _newPool() internal returns (PronoiaPool p) {
        p = new PronoiaPool(meth, musd, 3000, 3000e18, L0);
        meth.mint(address(this), 2_000_000e18);
        musd.mint(address(this), 10_000_000_000e18);
        meth.approve(address(p), type(uint256).max);
        musd.approve(address(p), type(uint256).max);
        p.fund(1_000_000e18, 3_000_000_000e18);
    }

    // ------------------------------------------------------------------ plumbing

    function _relayLogs(Vm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; ++i) {
            Vm.Log memory l = logs[i];
            uint256 chain;
            if (l.emitter == address(pool) || l.emitter == address(ex)) chain = block.chainid;
            else if (l.emitter == address(pool2)) chain = REMOTE;
            else continue;
            uint256 n = l.topics.length;
            IReactive.LogRecord memory r = _log(
                chain,
                l.emitter,
                uint256(l.topics[0]),
                n > 1 ? uint256(l.topics[1]) : 0,
                n > 2 ? uint256(l.topics[2]) : 0,
                n > 3 ? uint256(l.topics[3]) : 0,
                l.data,
                n
            );
            vm.prank(SYSTEM_ADDR);
            rc.react(r);
        }
    }

    /// @dev Relays recorded logs, delivers callbacks, relays the executor's answers.
    function _sync() internal {
        _relayLogs(vm.getRecordedLogs());
        vm.recordLogs();
        _deliverAll();
        _relayLogs(vm.getRecordedLogs());
        vm.recordLogs();
    }

    /// @dev Relays only (callbacks stay queued).
    function _observe() internal {
        _relayLogs(vm.getRecordedLogs());
        vm.recordLogs();
    }

    function _push(PronoiaPool p, int24 targetTick) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        p.swapToPrice(TickLib.priceX18AtTick(targetTick), address(this));
    }

    /// @dev Delivers queued callbacks, relays the executor's answers and returns those logs.
    function _deliverAndRecord() internal returns (Vm.Log[] memory out) {
        _deliverAll();
        out = vm.getRecordedLogs();
        _relayLogs(out);
        vm.recordLogs();
    }

    function _has(Vm.Log[] memory logs, bytes32 topic0, uint256 topic1) internal view returns (bool) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ex) && logs[i].topics[0] == topic0 && uint256(logs[i].topics[1]) == topic1) {
                return true;
            }
        }
        return false;
    }

    function _status(uint256 id) internal view returns (uint8 s) {
        (,, s,,,,,,,,,,,,) = ex.triggers(id);
    }

    function _params(uint8 kind, int24 level, uint128 amount) internal pure returns (ReflexExecutor.Params memory p) {
        p.kind = kind;
        p.level = level;
        p.amount = amount;
        p.slippageBps = 300;
    }

    function _armed(uint256 id) internal view returns (bool) {
        (, uint8 state,,,,,,,,,) = rc.mirror(id); // execMarket 0 => key == id
        return state == 1;
    }

    // ------------------------------------------------------------------ bracket / ladder

    function test_bracketStopLegFiresAndClosesTake() public {
        int24 t = pool.tick();
        uint256 before = meth.balanceOf(user);
        vm.prank(user);
        (uint256 s, uint256 k) = ex.openBracket(t - 50, t + 50, 10e18, 300, 0);
        assertEq(meth.balanceOf(user), before - 10e18, "one escrow for both legs");
        _sync();
        assertTrue(_armed(s) && _armed(k));

        _push(pool, t - 80);
        _observe();
        Vm.Log[] memory out = _deliverAndRecord();
        assertTrue(_has(out, IReflexOptionEvents.BracketResolved.selector, s), "BracketResolved");
        assertEq(_status(s), 2, "stop fired");
        assertEq(_status(k), 3, "take cancelled");
        assertFalse(_armed(k), "take retired on the RC");
        assertEq(ex.escrowed(address(meth)), 0);
        assertEq(ex.activeCountOf(user), 0);
        assertGt(musd.balanceOf(user), 10_000_000e18, "proceeds paid");
    }

    function test_bracketCancelRefundsOnce() public {
        int24 t = pool.tick();
        uint256 before = meth.balanceOf(user);
        vm.prank(user);
        (uint256 s, uint256 k) = ex.openBracket(t - 50, t + 50, 10e18, 300, 0);
        vm.prank(user);
        ex.cancel(k);
        assertEq(meth.balanceOf(user), before);
        assertEq(_status(s), 3);
        assertEq(_status(k), 3);
        vm.prank(user);
        vm.expectRevert(ReflexExecutor.BadParams.selector);
        ex.openBracket(t + 50, t - 50, 1e18, 300, 0);
    }

    function test_ladderFiresLegByLeg() public {
        int24 t = pool.tick();
        int24[] memory lv = new int24[](3);
        uint16[] memory sh = new uint16[](3);
        (lv[0], lv[1], lv[2]) = (t + 30, t + 60, t + 300);
        (sh[0], sh[1], sh[2]) = (5000, 3000, 2000);
        vm.prank(user);
        uint256 first = ex.openLadder(lv, sh, 10e18, 300);
        (,,,,,,,,,,,, uint128 a0,,) = ex.triggers(first);
        (,,,,,,,,,,,, uint128 a2,,) = ex.triggers(first + 2);
        assertEq(a0, 5e18);
        assertEq(a2, 2e18);
        _sync();
        _push(pool, t + 90);
        _sync();
        assertEq(_status(first), 2);
        assertEq(_status(first + 1), 2);
        assertEq(_status(first + 2), 1, "top leg still active");
        assertEq(ex.escrowed(address(meth)), 2e18);
    }

    function test_ladderRejectsBadShares() public {
        int24[] memory lv = new int24[](2);
        uint16[] memory sh = new uint16[](2);
        (lv[0], lv[1], sh[0], sh[1]) = (100, 200, 5000, 4000);
        vm.prank(user);
        vm.expectRevert(ReflexExecutor.BadParams.selector);
        ex.openLadder(lv, sh, 1e18, 300);
    }

    // ------------------------------------------------------------------ new kinds

    function test_buyDipBuysEth() public {
        int24 t = pool.tick();
        vm.prank(user);
        uint256 id = ex.openTriggerEx(_params(C.BUY_DIP, t - 50, 30_000e18));
        assertEq(ex.escrowed(address(musd)), 30_000e18);
        _sync();
        uint256 m0 = meth.balanceOf(user);
        _push(pool, t - 70);
        _sync();
        assertEq(_status(id), 2);
        assertGt(meth.balanceOf(user) - m0, 9.9e18, "~10 mETH bought near 2985");
        assertEq(ex.escrowed(address(musd)), 0);
    }

    function test_buyDipWaitsWhileToxic() public {
        int24 t = pool.tick();
        ReflexExecutor.Params memory p = _params(C.BUY_DIP, t + 10, 1000e18);
        p.toxicTighten = 1;
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        bytes memory payload = abi.encodeWithSelector(
            ReflexExecutor.execute.selector, address(0), id, block.chainid, 1, 1, uint8(2), t, t + 10, false, block.timestamp
        );
        vm.expectEmit(true, false, false, true, address(ex));
        emit IReflexEvents.Skipped(id, C.R_TOXIC_WAIT);
        (bool ok,) = proxy.deliver(address(rc), address(ex), 450_000, payload);
        assertTrue(ok);
        assertEq(_status(id), 1);
    }

    function test_rangeExitsOnTheUpside() public {
        int24 t = pool.tick();
        ReflexExecutor.Params memory p = _params(C.RANGE, t - 100, 5e18);
        p.upper = t + 40;
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        _sync();
        _push(pool, t + 20);
        _sync();
        assertEq(_status(id), 1, "inside the range");
        _push(pool, t + 60);
        _sync();
        assertEq(_status(id), 2, "left the range");
    }

    // ------------------------------------------------------------------ options

    function test_confirmNeedsConsecutiveSwaps() public {
        int24 t = pool.tick();
        ReflexExecutor.Params memory p = _params(C.STOP, t - 20, 1e18);
        p.confirm = 3;
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        _sync();
        _push(pool, t - 30); // 1
        _sync();
        _push(pool, t - 10); // back above: streak reset
        _sync();
        _push(pool, t - 30); // 1
        _sync();
        _push(pool, t - 35); // 2
        _sync();
        assertEq(_status(id), 1, "a wick does not fire");
        _push(pool, t - 40); // 3
        _sync();
        assertEq(_status(id), 2);
    }

    function test_expiryRefundsAndBlocksExecution() public {
        int24 t = pool.tick();
        ReflexExecutor.Params memory p = _params(C.STOP, t - 20, 2e18);
        p.validUntil = uint64(block.timestamp + 100);
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        _sync();
        vm.expectRevert(ReflexExecutor.NotExpired.selector);
        ex.expire(id);

        _push(pool, t - 40);
        _observe(); // RC proposes, callback queued
        vm.warp(block.timestamp + 200); // delivered after expiry
        uint256 before = meth.balanceOf(user);
        _deliverAll();
        _relayLogs(vm.getRecordedLogs());
        assertEq(_status(id), 3);
        assertEq(meth.balanceOf(user), before + 2e18, "refunded");
        assertFalse(_armed(id));
    }

    function test_anyoneCanExpire() public {
        ReflexExecutor.Params memory p = _params(C.TAKE, pool.tick() + 500, 1e18);
        p.validUntil = uint64(block.timestamp + 10);
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        vm.warp(block.timestamp + 11);
        ex.expire(id);
        assertEq(_status(id), 3);
        assertEq(ex.escrowed(address(meth)), 0);
    }

    function test_amendMovesTheLevel() public {
        int24 t = pool.tick();
        vm.prank(user);
        uint256 id = ex.openTrigger(C.STOP, t - 200, 0, 100, 1e18, 300);
        _sync();
        _push(pool, t - 60);
        _sync();
        assertEq(_status(id), 1);
        vm.prank(user);
        ex.amend(id, t - 50, 0, 0, 100, 300);
        _sync();
        (,, int24 level,,,,,,,,) = rc.mirror(id);
        assertEq(level, t - 50, "mirror follows the amendment");
        _push(pool, t - 70);
        _sync();
        assertEq(_status(id), 2);
    }

    // ------------------------------------------------------------------ cross-chain

    function test_crossChainTriggerFiresFromRemotePool() public {
        int24 t = pool2.tick();
        ReflexExecutor.Params memory p = _params(C.STOP, t - 30, 3e18);
        p.watchChainId = uint32(REMOTE);
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        _sync();
        assertEq(rc.activeCount(1), 1, "armed on the remote market");
        assertEq(rc.activeCount(0), 0);

        _push(pool, t - 100); // the local pool moving does not matter
        _sync();
        assertEq(_status(id), 1);

        _push(pool2, t - 50);
        _observe();
        Vm.Log[] memory out = _deliverAndRecord();
        assertTrue(_has(out, IReflexOptionEvents.CrossExecuted.selector, id), "CrossExecuted");
        assertEq(_status(id), 2);
    }

    function test_crossChainTooOldRearms() public {
        int24 t = pool2.tick();
        ReflexExecutor.Params memory p = _params(C.STOP, t - 30, 3e18);
        p.watchChainId = uint32(REMOTE);
        p.maxAge = 30;
        vm.prank(user);
        uint256 id = ex.openTriggerEx(p);
        _sync();
        _push(pool2, t - 50);
        _observe();
        vm.warp(block.timestamp + 60);
        _deliverAll();
        _relayLogs(vm.getRecordedLogs());
        vm.recordLogs();
        assertEq(_status(id), 1, "stale observation refused");
        assertTrue(_armed(id), "re-armed");
        _push(pool2, t - 55);
        _sync();
        assertEq(_status(id), 2);
    }

    function test_crossChainRejectsTrail() public {
        ReflexExecutor.Params memory p = _params(C.TRAIL, 0, 1e18);
        p.trailDist = 50;
        p.watchChainId = uint32(REMOTE);
        vm.prank(user);
        vm.expectRevert(ReflexExecutor.BadParams.selector);
        ex.openTriggerEx(p);
    }

    // ------------------------------------------------------------------ limits and admin

    function test_guardianPausesOpeningOnly() public {
        ex.setGuardian(guardian);
        int24 lv = pool.tick() - 100;
        vm.prank(user);
        uint256 id = ex.openTrigger(C.STOP, lv, 0, 100, 1e18, 300);
        vm.prank(guardian);
        ex.setOpenPaused(true);
        vm.prank(user);
        vm.expectRevert(ReflexExecutor.OpeningPaused.selector);
        ex.openTrigger(C.STOP, lv, 0, 100, 1e18, 300);
        vm.prank(user);
        ex.cancel(id); // cancel still works
        vm.prank(user);
        vm.expectRevert(ReflexExecutor.NotGuardianOrAdmin.selector);
        ex.setOpenPaused(false);
    }

    function test_ownerLimitAndCancelAll() public {
        ex.setOwnerLimit(3);
        int24 t = pool.tick();
        vm.startPrank(user);
        for (uint256 i; i < 3; ++i) ex.openTrigger(C.STOP, t - 100, 0, 100, 1e18, 300);
        vm.expectRevert(abi.encodeWithSelector(ReflexExecutor.OwnerLimit.selector, 3, 3));
        ex.openTrigger(C.STOP, t - 100, 0, 100, 1e18, 300);
        uint256[] memory ids = ex.triggersOf(user, 1, 10);
        assertEq(ids.length, 2);
        uint256 before = meth.balanceOf(user);
        assertEq(ex.cancelAll(10), 3);
        vm.stopPrank();
        assertEq(meth.balanceOf(user), before + 3e18);
        assertEq(ex.activeCountOf(user), 0);
    }

    function test_feeIsTakenAndWithdrawn() public {
        address treasury = makeAddr("treasury");
        ex.setFee(50, treasury);
        vm.expectRevert(ReflexExecutor.BadParams.selector);
        ex.setFee(101, treasury);
        int24 t = pool.tick();
        vm.prank(user);
        ex.openTrigger(C.STOP, t - 20, 0, 100, 10e18, 300);
        _sync();
        uint256 u0 = musd.balanceOf(user);
        _push(pool, t - 40);
        _sync();
        uint256 paid = musd.balanceOf(user) - u0;
        uint256 fee = ex.feesAccrued(address(musd));
        assertGt(fee, 0);
        assertApproxEqAbs(fee * 10_000, (paid + fee) * 50, 10_000);
        ex.withdrawFees(musd);
        assertEq(musd.balanceOf(treasury), fee);
    }

    function test_rescueNeverTouchesEscrow() public {
        int24 lv = pool.tick() - 100;
        vm.prank(user);
        ex.openTrigger(C.STOP, lv, 0, 100, 5e18, 300);
        meth.mint(address(ex), 1e18); // sent by mistake
        vm.expectRevert(abi.encodeWithSelector(ReflexExecutor.ExceedsFree.selector, 2e18, 1e18));
        ex.rescue(meth, address(this), 2e18);
        ex.rescue(meth, address(this), 1e18);
        assertEq(meth.balanceOf(address(ex)), 5e18);
    }

    // ------------------------------------------------------------------ reactive side

    function _fundingLows() internal view returns (uint256 n) {
        Vm.Log[] memory out = vm.getRecordedLogs();
        for (uint256 i; i < out.length; ++i) {
            if (out[i].topics[0] == PronoiaReactive.FundingLow.selector) ++n;
        }
    }

    function test_fundingLowSignalsOncePerDip() public {
        rc.setFundingFloor(1 ether);
        vm.recordLogs();
        _push(pool, pool.tick() + 1);
        _push(pool, pool.tick() + 1);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        _relayLogs(logs);
        assertEq(_fundingLows(), 1);
        vm.deal(address(rc), 2 ether);
        _push(pool, pool.tick() + 1);
        _observe(); // back above: latch cleared
        vm.deal(address(rc), 0);
        _push(pool, pool.tick() + 1);
        _relayLogs(vm.getRecordedLogs());
        assertEq(_fundingLows(), 1, "warns again after a new dip");
    }

    function test_statsCountEverySwap() public {
        int24 t = pool.tick();
        for (uint256 i; i < 5; ++i) _push(pool, t + int24(int256(i)));
        _sync();
        (uint32 calm, uint32 vol, uint32 tox,,) = rc.stats(0);
        assertEq(uint256(calm) + vol + tox, 5);
    }

    function test_marginIsOwnerOnly() public {
        vm.prank(user);
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        rc.setMinToxicMargin(100);
        rc.setMinToxicMargin(100);
        assertEq(rc.minToxicMargin(), 100);
    }

    function test_prepaidGasFeeIsCharged() public {
        ex.setGasFee(0.001 ether);
        int24 t = pool.tick();
        vm.prank(user);
        vm.expectRevert(abi.encodeWithSelector(ReflexExecutor.NoGasCredit.selector, 0, 0.001 ether));
        ex.openTrigger(C.STOP, t - 20, 0, 100, 1e18, 300);
        vm.deal(user, 1 ether);
        vm.prank(user);
        ex.depositGas{ value: 0.005 ether }();
        vm.prank(user);
        ex.openTrigger(C.STOP, t - 20, 0, 100, 1e18, 300);
        _sync();
        _push(pool, t - 40);
        _sync();
        assertEq(ex.gasCredit(user), 0.004 ether);
        assertEq(ex.totalGasCredit(), 0.004 ether);
        assertTrue(ex.gasCreditCovered());
        vm.prank(user);
        ex.withdrawGas(0.004 ether);
        assertEq(user.balance, 0.999 ether);
    }

    function test_missingGasCreditNeverBlocksAFire() public {
        ex.setGasFee(0.001 ether);
        int24 t = pool.tick();
        vm.deal(user, 1 ether);
        vm.startPrank(user);
        ex.depositGas{ value: 0.002 ether }();
        uint256 a = ex.openTrigger(C.STOP, t - 20, 0, 100, 1e18, 300);
        uint256 b = ex.openTrigger(C.STOP, t - 20, 0, 100, 1e18, 300);
        ex.withdrawGas(0.002 ether); // credit gone after opening
        vm.stopPrank();
        _sync();
        _push(pool, t - 40);
        _sync();
        assertEq(_status(a), 2, "fires without credit");
        assertEq(_status(b), 2);
        assertEq(ex.gasCredit(user), 0);
    }

    function test_lenderCollateralRoundTrip() public {
        MockLender lender = ex.lender();
        vm.startPrank(user);
        meth.approve(address(lender), type(uint256).max);
        uint256 id = lender.open(10e18, 10_000e18); // HF = 10 * 3000 * 0.8 / 10000 = 2.4
        vm.expectRevert("lender: unhealthy");
        lender.withdrawCollateral(id, 7e18);
        lender.withdrawCollateral(id, 5e18);
        musd.approve(address(lender), type(uint256).max);
        lender.repay(id, 10_000e18);
        lender.withdrawCollateral(id, 5e18);
        vm.stopPrank();
        (,, uint128 coll, uint128 debt) = lender.loans(id);
        assertEq(coll, 0);
        assertEq(debt, 0);
    }

    /// @notice HF_GUARD uses its softer health line only while Nous says TOXIC.
    function test_hfSoftLineOnlyInToxic() public {
        MockLender lender = ex.lender();
        vm.startPrank(user);
        meth.approve(address(lender), type(uint256).max);
        uint256 loanId = lender.open(10e18, uint128(uint256(10e18) * 3000 * 8000 / 13_000)); // HF 1.30
        lender.setGuardian(loanId, address(ex));
        uint256 id = ex.guardLoan(loanId, 11_000, 12_500, 3_000, 500);
        vm.stopPrank();
        _push(pool, lender.tickAtHealth(loanId, 12_200)); // HF 1.22: below soft, above hard
        int24 t = pool.tick();
        bytes memory calm = abi.encodeWithSelector(
            ReflexExecutor.execute.selector, address(0), id, block.chainid, 1, 1, uint8(0), t, t, false, block.timestamp
        );
        vm.recordLogs();
        (bool ok,) = proxy.deliver(address(rc), address(ex), 600_000, calm);
        assertTrue(ok);
        assertEq(_status(id), 1, "CALM: hard line not reached");
        bytes memory toxic = abi.encodeWithSelector(
            ReflexExecutor.execute.selector, address(0), id, block.chainid, 1, 1, uint8(2), t, t, false, block.timestamp
        );
        (ok,) = proxy.deliver(address(rc), address(ex), 600_000, toxic);
        assertTrue(ok);
        assertEq(_status(id), 2, "TOXIC: soft line fires");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bool toxicCaused;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter == address(ex) && logs[i].topics[0] == IReflexEvents.Fired.selector) {
                (,,,, toxicCaused) = abi.decode(logs[i].data, (uint8, int24, int24, uint256, bool));
            }
        }
        assertTrue(toxicCaused, "fired only because of TOXIC");
    }
}
