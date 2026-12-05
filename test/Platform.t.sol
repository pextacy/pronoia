// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ReactiveHarness } from "./utils/ReactiveHarness.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { TickLib } from "../src/core/TickLib.sol";
import { IReflexEvents, ReflexCodes, Regime } from "../src/core/Events.sol";
import { PronoiaReactive } from "../src/core/PronoiaReactive.sol";
import { PronoiaLens } from "../src/core/PronoiaLens.sol";
import { LatencyLedger } from "../src/reflex/LatencyLedger.sol";
import { MockLender } from "../src/reflex/MockLender.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";
import { ReflexReactive } from "../src/reflex/ReflexReactive.sol";
import { RegimeOracle } from "../src/nous/RegimeOracle.sol";
import { NousFeePolicy } from "../src/nous/NousFeePolicy.sol";
import { ModelCard } from "../src/nous/ModelCard.sol";
import { Nous } from "../src/nous/Nous.sol";
import { Weights } from "../src/nous/Weights.sol";
import { PronoiaRegistry } from "../src/registry/PronoiaRegistry.sol";

/// @notice Core, Reflex, Nous and registry features added on top of the original three modules.
contract PlatformTest is ReactiveHarness {
    MockToken meth;
    MockToken musd;
    PronoiaPool pool;
    LatencyLedger ledger;
    MockLender lender;
    ReflexExecutor ex;
    ReflexReactive rc;
    RegimeOracle oracle;
    PronoiaLens lens;

    address user = makeAddr("user");
    address bob = makeAddr("bob");
    address op = makeAddr("operator");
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
        oracle = new RegimeOracle(IPayable(payable(address(proxy))), address(rc));
        lens = new PronoiaLens();

        meth.mint(user, 1_000e18);
        vm.prank(user);
        meth.approve(address(ex), type(uint256).max);
    }

    // ------------------------------------------------------------------ helpers

    function _sync() internal {
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
        _deliverAll();
        _relayBoth(vm.getRecordedLogs());
        vm.recordLogs();
    }

    function _relayBoth(Vm.Log[] memory logs) internal {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != address(pool) && logs[i].emitter != address(ex)) continue;
            Vm.Log[] memory one = new Vm.Log[](1);
            one[0] = logs[i];
            _relay(address(rc), one, logs[i].emitter);
        }
    }

    function _push(int24 targetTick) internal {
        vm.roll(block.number + 1);
        vm.warp(block.timestamp + 1);
        pool.swapToPrice(TickLib.priceX18AtTick(targetTick), address(this));
    }

    function _stop(int24 level) internal returns (uint256 id) {
        vm.prank(user);
        id = ex.openTrigger(ReflexCodes.STOP, level, 0, 100, 1e18, 300);
    }

    function _status(uint256 id) internal view returns (uint8 s) {
        (,, s,,,,,,,,,,,,) = ex.triggers(id);
    }

    function _owner(uint256 id) internal view returns (address o) {
        (o,,,,,,,,,,,,,,) = ex.triggers(id);
    }

    function _push(RegimeOracle o, bytes32 poolId, uint64 seq, uint8 regime, int256 c, int256 v, int256 t) internal {
        bytes memory payload = abi.encodeWithSelector(
            RegimeOracle.update.selector, address(0), poolId, address(pool), block.chainid, block.number, seq, regime, 0, c, v, t
        );
        (bool ok,) = proxy.deliver(address(rc), address(o), 600_000, payload);
        require(ok, "push");
    }

    // ================================================================== core: PronoiaReactive

    function test_twoStepOwnershipOfReactive() public {
        rc.transferOwnership(bob);
        assertEq(rc.owner(), address(this), "nothing changes before accept");
        vm.prank(user);
        vm.expectRevert(PronoiaReactive.NotPendingOwner.selector);
        rc.acceptOwnership();
        vm.prank(bob);
        rc.acceptOwnership();
        assertEq(rc.owner(), bob);
        assertEq(rc.pendingOwner(), address(0));
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        rc.setFundingFloor(1);
    }

    /// @notice Over budget a callback is dropped, not the whole react(): the log's state
    ///         update survives and the dropped proposal is retried after the proposal timeout.
    function test_callbackBudgetDropsInsteadOfReverting() public {
        rc.setCallbackBudget(1, 1 hours);
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 a = _stop(t - 5);
        uint256 b = _stop(t - 6);
        _sync();
        uint256 before = sys.count();
        _push(t - 20);
        vm.expectEmit(false, false, false, false, address(rc));
        emit PronoiaReactive.CallbackDropped(0, address(0), bytes4(0), 0);
        _sync();
        assertEq(sys.count(), before + 1, "one callback fits the budget");
        assertEq(_status(a) == 2 ? _status(b) : _status(a), 1, "the other is still active on the executor");
        assertEq(rc.inflightCount(0), 1, "the dropped one waits in flight");
        // the budget window and the proposal timeout pass: it fires
        rc.setCallbackBudget(10, 1 hours);
        vm.warp(block.timestamp + rc.PROPOSAL_TIMEOUT());
        _push(t - 21);
        _sync();
        _push(t - 22);
        _sync();
        assertEq(_status(a), 2);
        assertEq(_status(b), 2);
    }

    function test_reactiveCountersAndStatus() public {
        vm.recordLogs();
        int24 t = pool.tick();
        _stop(t - 5);
        _sync();
        _push(t - 12);
        _sync();
        PronoiaReactive.Status memory s = rc.status();
        assertEq(s.owner, address(this));
        assertGt(s.reacts, 2, "every relayed log counted");
        assertEq(s.callbacks, 1);
        assertEq(rc.callbacksToChain(block.chainid), 1);
        assertEq(s.subscriptions, 2);
        assertEq(s.lastReactAt, block.timestamp);
    }

    // ================================================================== latency ledger

    function test_latencyHistogramAndPercentiles() public {
        vm.recordLogs();
        int24 t = pool.tick();
        for (uint256 i; i < 4; ++i) _stop(t - 5 - int24(int256(i)));
        _sync();
        _push(t - 30);
        _sync();
        assertEq(ledger.count(), 4);
        LatencyLedger.Summary memory s = ledger.summary();
        assertEq(s.count, 4);
        assertEq(s.minSec, 0);
        assertEq(s.p50Sec, 0);
        assertEq(s.p95Sec, 0);
        assertEq(ledger.histogram()[0], 4);
        LatencyLedger.Measurement memory m = ledger.measurementOf(2);
        assertEq(m.triggerId, 2);
        LatencyLedger.Measurement[] memory r = ledger.recent(10);
        assertEq(r.length, 4);
        assertEq(r[0].triggerId, ledger.measurementOf(r[0].triggerId).triggerId);
        vm.expectRevert(bytes("ledger: none"));
        ledger.measurementOf(99);
    }

    function test_latencyPercentileBuckets() public {
        // drive the ledger directly as its executor to place values in known buckets
        LatencyLedger l = new LatencyLedger(pool);
        l.setExecutor(address(this));
        uint256[5] memory lat = [uint256(1), 2, 3, 15, 90];
        for (uint256 i; i < 5; ++i) {
            uint256 ob = vm.getBlockNumber() + 1;
            vm.roll(ob);
            pool.swap(false, 1e18, 0, address(this)); // records swapTs for this block
            vm.warp(vm.getBlockTimestamp() + lat[i]);
            l.record(i + 1, ob, 0);
            vm.warp(vm.getBlockTimestamp() + 1000);
        }
        assertEq(l.percentile(50), 3);
        assertEq(l.percentile(80), 29, "15 s sits in the 10-29 bucket");
        assertEq(l.percentile(100), 90, "last bucket reports the max");
        LatencyLedger.Summary memory s = l.summary();
        assertEq(s.minSec, 1);
        assertEq(s.maxSec, 90);
        assertEq(s.meanMilli, 22_200);
    }

    // ================================================================== pool TWAP

    function test_twapTracksTimeWeightedTick() public {
        int24 t0 = pool.tick();
        vm.warp(block.timestamp + 100);
        _push(t0 + 200); // now t0+200 from here on
        vm.warp(block.timestamp + 99); // 100 s at t0+200 since the swap
        (int24 twap, uint32 covered) = pool.twapTick(200);
        assertEq(covered, 200);
        assertApproxEqAbs(int256(twap), int256(t0) + 100, 2, "half the window at each tick");
        (int24 recent,) = pool.twapTick(50);
        assertApproxEqAbs(int256(recent), int256(t0) + 200, 1);
        assertEq(pool.obsCount(), 2);
    }

    function test_twapObservationOncePerBlock() public {
        _push(pool.tick() + 50);
        uint16 n = pool.obsCount();
        pool.swap(true, 1e18, 0, address(this)); // same timestamp
        assertEq(pool.obsCount(), n, "same second updates the open observation");
        assertEq(pool.observation(pool.obsIndex()).tick, pool.tick());
        for (uint256 i; i < 70; ++i) _push(pool.tick() + (i % 2 == 0 ? int24(5) : int24(-5)));
        assertEq(pool.obsCount(), pool.OBSERVATIONS(), "ring is bounded");
        (, uint32 covered) = pool.twapTick(1 days);
        assertLt(covered, 1 days, "window shrinks to what the ring holds");
    }

    // ================================================================== executor

    function test_twapGuardSkipsManipulatedSpotAndRearms() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 id = _stop(t - 5);
        vm.prank(user);
        ex.setTwapGuard(id, 50);
        _sync();
        vm.warp(block.timestamp + 300); // long calm history at t
        _push(t - 200); // sudden 2% drop: spot far from the 60 s TWAP
        _sync();
        assertEq(_status(id), 1, "not filled on a spike");
        assertEq(ex.skipsByReason(ReflexCodes.R_TWAP), 1);
        assertEq(rc.activeCount(0), 1, "transient: re-armed");
        vm.warp(block.timestamp + 120); // the drop persists, TWAP catches up
        _push(t - 201);
        _sync();
        assertEq(_status(id), 2, "fires once the move is real");
        assertTrue(ex.twapOk(id));
    }

    function test_operatorManagesButCannotTakeFunds() public {
        int24 t = pool.tick();
        uint256 id = _stop(t - 5);
        vm.prank(op);
        vm.expectRevert(ReflexExecutor.NotTriggerOwner.selector);
        ex.cancel(id);
        vm.prank(user);
        ex.setOperator(op, true);
        vm.prank(op);
        ex.amend(id, t - 50, 0, 0, 100, 300);
        uint256 before = meth.balanceOf(user);
        vm.prank(op);
        ex.cancel(id);
        assertEq(meth.balanceOf(user), before + 1e18, "refund went to the owner");
        assertEq(meth.balanceOf(op), 0);
        uint256 other = _stop(t - 5);
        vm.prank(op);
        vm.expectRevert(ReflexExecutor.NotTriggerOwner.selector);
        ex.transferTrigger(other, op); // operators cannot move ownership
    }

    function test_transferTriggerMovesBracketAndProceeds() public {
        int24 t = pool.tick();
        vm.prank(user);
        (uint256 s, uint256 k) = ex.openBracket(t - 50, t + 50, 1e18, 300, 0);
        vm.prank(user);
        ex.transferTrigger(s, bob);
        assertEq(_owner(s), bob);
        assertEq(_owner(k), bob, "sibling moves too");
        assertEq(ex.activeCountOf(user), 0);
        assertEq(ex.activeCountOf(bob), 2);
        vm.prank(bob);
        ex.cancel(k);
        assertEq(meth.balanceOf(bob), 1e18, "escrow follows the trigger");
    }

    function test_labelsAndBatchRead() public {
        int24 t = pool.tick();
        uint256 a = _stop(t - 5);
        uint256 b = _stop(t - 9);
        vm.prank(user);
        ex.setLabel(a, "rent money");
        assertEq(ex.labelOf(a), bytes32("rent money"));
        uint256[] memory ids = new uint256[](3);
        (ids[0], ids[1], ids[2]) = (a, b, 77);
        ReflexExecutor.Trigger[] memory ts = ex.getTriggers(ids);
        assertEq(ts[0].level, t - 5);
        assertEq(ts[1].level, t - 9);
        assertEq(ts[2].owner, address(0), "unknown id is zeroed");
        vm.prank(bob);
        vm.expectRevert(ReflexExecutor.NotTriggerOwner.selector);
        ex.setLabel(a, "mine");
    }

    function test_executorStatsCountEveryOutcome() public {
        vm.recordLogs();
        int24 t = pool.tick();
        _stop(t - 5);
        uint256 c = _stop(t - 6);
        vm.prank(user);
        ex.cancel(c);
        _sync();
        _push(t - 20);
        _sync();
        (uint64 opened, uint64 fired, uint64 cancelled, uint64 skipped, uint128 volumeIn) = ex.stats();
        assertEq(opened, 2);
        assertEq(fired, 1);
        assertEq(cancelled, 1);
        assertEq(skipped, 0);
        assertEq(volumeIn, 1e18);
    }

    function test_twoStepAdminAndTwapWindow() public {
        ex.transferAdmin(bob);
        assertEq(ex.admin(), address(this));
        vm.prank(bob);
        ex.acceptAdmin();
        assertEq(ex.admin(), bob);
        vm.expectRevert(ReflexExecutor.NotAdmin.selector);
        ex.setTwapWindow(30);
        vm.prank(bob);
        vm.expectRevert(ReflexExecutor.BadParams.selector);
        ex.setTwapWindow(0);
        vm.prank(bob);
        ex.setTwapWindow(30);
        assertEq(ex.twapWindow(), 30);
    }

    // ================================================================== Nous oracle / fees / card

    function test_oracleRegimeAtReadsHistory() public {
        bytes32 pid = pool.poolId();
        uint64 t0 = uint64(vm.getBlockTimestamp());
        _push(oracle, pid, 1, Regime.VOLATILE, 0, 4096, 0);
        vm.warp(t0 + 100);
        _push(oracle, pid, 2, Regime.TOXIC, 0, 0, 4096);
        (uint8 r, bool found) = oracle.regimeAt(pid, t0 + 50);
        assertEq(r, Regime.VOLATILE);
        assertTrue(found);
        (r,) = oracle.regimeAt(pid, t0 + 100);
        assertEq(r, Regime.TOXIC);
        (r, found) = oracle.regimeAt(pid, t0 - 1);
        assertEq(r, Regime.CALM, "before the first push");
        assertTrue(found);
    }

    function test_oracleConfidenceAndSafeRead() public {
        bytes32 pid = pool.poolId();
        assertEq(oracle.safeRegimeOf(pid, 60), oracle.UNKNOWN(), "never pushed");
        _push(oracle, pid, 1, Regime.TOXIC, 1000, 3000, 5000);
        assertEq(oracle.confidenceOf(pid), 2000);
        assertEq(oracle.safeRegimeOf(pid, 60), Regime.TOXIC);
        vm.warp(block.timestamp + 61);
        assertEq(oracle.safeRegimeOf(pid, 60), oracle.UNKNOWN(), "too old");
    }

    function test_feePolicyPerPoolOverride() public {
        bytes32 pid = pool.poolId();
        NousFeePolicy fp = new NousFeePolicy(oracle, 500, 3000, 10_000, 3000, 0);
        _push(oracle, pid, 1, Regime.TOXIC, 0, 0, 4096);
        assertEq(fp.feeFor(pid), 10_000);
        fp.setPoolOverride(pid, true, 100, 2000, 50_000);
        assertEq(fp.feeFor(pid), 50_000);
        fp.setPoolOverride(pid, false, 0, 0, 0);
        assertEq(fp.feeFor(pid), 10_000);
        vm.prank(bob);
        vm.expectRevert(NousFeePolicy.NotAdmin.selector);
        fp.setPoolOverride(pid, true, 1, 1, 1);
        vm.expectRevert(NousFeePolicy.FeeTooHigh.selector);
        fp.setPoolOverride(pid, true, 1, 1, 100_001);
    }

    function _card() internal returns (ModelCard) {
        ModelCard.Metrics memory m;
        m.samples = 96_050;
        m.testAccuracyBps = 7712;
        m.macroF1Bps = 4628;
        m.confusion = [uint32(1124), 1890, 256, 638, 9956, 182, 59, 271, 32];
        return new ModelCard(m, "Uniswap v3 USDC/WETH 0.05%", "see ml/metrics.json");
    }

    function test_modelCardPinsWeightsAndMetrics() public {
        ModelCard card = _card();
        assertTrue(card.verify());
        assertEq(card.weightsHash(), Weights.HASH);
        assertEq(card.weightsHash(), vm.parseBytes32(vm.trim(vm.readFile("ml/WEIGHTS_HASH"))));
        assertEq(card.parameterCount(), 147, "matches the 147 packed values");
        uint16[3] memory r = card.recallBps();
        assertEq(r[1], 9239, "VOLATILE recall 9956/10776");
        assertEq(r[2], 883, "TOXIC recall reported as is");
        assertEq(card.metrics().macroF1Bps, 4628);
    }

    function test_modelCardRunsTheSameNetwork() public {
        ModelCard card = _card();
        int256[8][] memory xs = new int256[8][](3);
        xs[0] = [int256(0), 4096, 4096, 4096, 0, 0, 0, 4096];
        xs[1] = [int256(-20_000), 65_536, 65_536, 0, -16_384, -20_000, 0, 30_000];
        xs[2] = [int256(500), 2048, 1024, 8192, 4096, 100, 0, 2048];
        uint8[] memory batch = card.classifyBatch(xs);
        for (uint256 i; i < 3; ++i) {
            (uint8 c, int256[3] memory l) = card.classify(xs[i]);
            (uint8 c2, int256[3] memory l2) = Nous.classify(xs[i]);
            assertEq(c, c2);
            assertEq(batch[i], c);
            assertEq(l[0], l2[0]);
            assertEq(l[2], l2[2]);
            (uint8 c3, int256 lead) = card.margin(xs[i]);
            assertEq(c3, c);
            assertGe(lead, 0);
        }
    }

    // ================================================================== lender

    function test_lenderAddCollateralAndBorrowMore() public {
        meth.mint(bob, 10e18);
        vm.startPrank(bob);
        meth.approve(address(lender), type(uint256).max);
        uint256 id = lender.open(2e18, 3000e18);
        uint256 hf = lender.healthBps(id);
        lender.addCollateral(id, 1e18);
        assertGt(lender.healthBps(id), hf);
        lender.borrowMore(id, 1000e18);
        assertEq(musd.balanceOf(bob), 4000e18);
        vm.expectRevert(bytes("lender: unhealthy"));
        lender.borrowMore(id, 10_000e18);
        vm.stopPrank();
    }

    // ================================================================== registry

    function test_registryVersionsAndLookup() public {
        PronoiaRegistry reg = new PronoiaRegistry();
        reg.register("ReflexExecutor", address(ex), reg.REFLEX(), 1, 5318007, address(rc), "v1");
        assertEq(reg.addressOf("ReflexExecutor"), address(ex));
        address next = makeAddr("executor-v2");
        reg.register("ReflexExecutor", next, reg.REFLEX(), 2, 5318007, address(rc), "v2");
        assertEq(reg.addressOf("ReflexExecutor"), next);
        PronoiaRegistry.Entry[] memory v = reg.versionsOf("ReflexExecutor");
        assertEq(v.length, 2);
        assertTrue(v[0].deprecated);
        assertEq(v[1].version, 2);
        assertEq(reg.entryOf(address(ex)).version, 1);
        vm.expectRevert(abi.encodeWithSelector(PronoiaRegistry.AlreadyRegistered.selector, next));
        reg.register("Other", next, 0, 0, 0, address(0), "");
    }

    function test_registryDeprecateAndListing() public {
        PronoiaRegistry reg = new PronoiaRegistry();
        reg.register("PronoiaPool", address(pool), reg.MOCK(), 0, 0, address(0), "");
        reg.register("LatencyLedger", address(ledger), reg.REFLEX(), 0, 0, address(0), "");
        reg.register("RegimeOracle", address(oracle), reg.NOUS(), 0, 5318007, address(rc), "");
        reg.deprecate("LatencyLedger");
        vm.expectRevert(PronoiaRegistry.Unknown.selector);
        reg.addressOf("LatencyLedger");
        assertEq(reg.list(0, 10, false).length, 3);
        assertEq(reg.list(0, 10, true).length, 2);
        assertEq(reg.list(1, 1, false)[0].addr, address(ledger));
        assertEq(reg.listModule(reg.NOUS()).length, 1);
        assertEq(reg.nameCount(), 3);
    }

    function test_registryWritersAndAdmin() public {
        PronoiaRegistry reg = new PronoiaRegistry();
        vm.prank(bob);
        vm.expectRevert(PronoiaRegistry.NotWriter.selector);
        reg.register("X", address(1), 0, 0, 0, address(0), "");
        reg.setWriter(bob, true);
        vm.prank(bob);
        reg.register("X", address(1), 0, 0, 0, address(0), "");
        reg.transferAdmin(bob);
        vm.prank(bob);
        reg.acceptAdmin();
        assertEq(reg.admin(), bob);
        vm.expectRevert(PronoiaRegistry.NotAdmin.selector);
        reg.setWriter(user, true);
    }

    // ================================================================== lens

    function test_lensBatchReads() public {
        vm.recordLogs();
        int24 t = pool.tick();
        uint256 a = _stop(t - 5);
        _stop(t - 500);
        vm.prank(user);
        ex.setLabel(a, "a");
        _sync();
        _push(t - 12);
        _sync();
        (PronoiaLens.PoolView memory pv, PronoiaLens.ExecutorView memory ev) = lens.destination(pool, ex);
        assertEq(pv.tick, pool.tick());
        assertEq(pv.poolId, pool.poolId());
        assertEq(ev.triggerCount, 2);
        assertEq(ev.stats.fired, 1);
        assertEq(ev.escrow0, 1e18, "one trigger still escrowed");
        (uint256[] memory ids,, bytes32[] memory labels,) = lens.triggersOf(ex, user);
        assertEq(ids.length, 1);
        assertEq(labels[0], bytes32(0));
        (LatencyLedger.Summary memory s,) = lens.latency(ledger);
        assertEq(s.count, 1);
        PronoiaReactive[] memory rcs = new PronoiaReactive[](1);
        rcs[0] = rc;
        assertEq(lens.reactives(rcs)[0].callbacks, 1);
        bytes32[] memory pids = new bytes32[](1);
        pids[0] = pool.poolId();
        _push(oracle, pids[0], 1, Regime.VOLATILE, 0, 4096, 0);
        assertEq(lens.oracle(oracle, pids)[0].entry.regime, Regime.VOLATILE);
    }
}
