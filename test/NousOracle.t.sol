// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { ReactiveHarness } from "./utils/ReactiveHarness.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { IRegimeSink, IRegimeOracleEvents, Regime } from "../src/core/Events.sol";
import { LatencyLedger } from "../src/reflex/LatencyLedger.sol";
import { MockLender } from "../src/reflex/MockLender.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";
import { ReflexReactive } from "../src/reflex/ReflexReactive.sol";
import { RegimeOracle, IRegimeListener } from "../src/nous/RegimeOracle.sol";
import { NousFeePolicy, IFeePolicy } from "../src/nous/NousFeePolicy.sol";

contract CountingListener is IRegimeListener {
    uint256 public calls;
    uint8 public last;

    function onRegime(bytes32, uint8 regime, uint8) external {
        ++calls;
        last = regime;
    }
}

contract GasBurner is IRegimeListener {
    function onRegime(bytes32, uint8, uint8) external pure {
        while (true) { }
    }
}

/// @notice Nous regime push (RC -> RegimeOracle) and the regime-dependent pool fee.
contract NousOracleTest is ReactiveHarness {
    uint128 constant L0 = 273_861_278_752_583_056_931_000;

    MockToken meth;
    MockToken musd;
    PronoiaPool pool;
    ReflexReactive rc;
    RegimeOracle oracle;
    NousFeePolicy policy;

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
        LatencyLedger ledger = new LatencyLedger(pool);
        MockLender lender = new MockLender(meth, musd, pool);
        rc = new ReflexReactive();
        ReflexExecutor ex = new ReflexExecutor(IPayable(payable(address(proxy))), address(rc), pool, ledger, lender);
        ledger.setExecutor(address(ex));
        rc.addMarket(block.chainid, address(pool), address(ex), 1000);
        oracle = new RegimeOracle(IPayable(payable(address(proxy))), address(rc));
        rc.setOracle(0, address(oracle));
        policy = new NousFeePolicy(oracle, 500, 3000, 10_000, 3000, 0);
    }

    function _regime() internal view returns (uint8 r) {
        (,,,, r,,,,,,) = rc.nous(0);
    }

    function _update(uint64 seq, uint8 regime) internal returns (bool ok) {
        bytes memory p = abi.encodeWithSelector(
            IRegimeSink.update.selector, address(0), pool.poolId(), address(pool), block.chainid, 1, seq, regime, 0, 0, 0, 0
        );
        (ok,) = proxy.deliver(address(rc), address(oracle), 600_000, p);
    }

    /// @notice Replays the real-flow segment; every regime change the RC computes reaches the
    ///         oracle, in order, and nothing else does.
    function test_replayPushesEveryChange() public {
        CountingListener listener = new CountingListener();
        oracle.addListener(address(listener));
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/config/replay.json"));
        uint256 steps = bytes(vm.parseJsonString(json, ".expected")).length;
        vm.recordLogs();
        uint256 flips;
        uint8 prev = Regime.CALM;
        for (uint256 i; i < steps; ++i) {
            string memory k = string.concat(".steps[", vm.toString(i), "]");
            uint256 L = vm.parseUint(vm.parseJsonString(json, string.concat(k, ".L")));
            bool zfo = vm.parseJsonBool(json, string.concat(k, ".zeroForOne"));
            uint256 amountIn = vm.parseUint(vm.parseJsonString(json, string.concat(k, ".amountIn")));
            vm.roll(block.number + 2);
            vm.warp(block.timestamp + 2);
            if (L != 0) pool.setLiquidity(uint128(L));
            pool.swap(zfo, amountIn, 0, address(this));
            _relay(address(rc), vm.getRecordedLogs(), address(pool));
            (, uint256 cbGas) = _deliverAll();
            assertLt(cbGas, rc.GAS_ORACLE(), "oracle callback fits its limit");
            if (_regime() != prev) {
                ++flips;
                prev = _regime();
            }
            (uint8 onDest,) = oracle.regimeOf(pool.poolId());
            assertEq(onDest, _regime(), "destination copy tracks the RC");
        }
        assertGt(flips, 0, "segment contains regime changes");
        assertEq(oracle.changeCount(pool.poolId()), flips);
        assertEq(listener.calls(), flips);
        assertEq(listener.last(), _regime());
        RegimeOracle.Change[] memory h = oracle.history(pool.poolId(), 100);
        assertEq(h.length, flips);
        assertEq(h[0].regime, _regime(), "newest first");
        (,,, uint32 rcFlips,) = rc.stats(0);
        assertEq(rcFlips, flips);
    }

    function test_oldPushIsIgnored() public {
        assertTrue(_update(5, Regime.TOXIC));
        vm.recordLogs();
        assertTrue(_update(4, Regime.CALM));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs[0].topics[0], IRegimeOracleEvents.RegimeUpdateIgnored.selector);
        (uint8 r,) = oracle.regimeOf(pool.poolId());
        assertEq(r, Regime.TOXIC);
        assertEq(oracle.changeCount(pool.poolId()), 1);
    }

    function test_onlyTheReactiveContractCanPush() public {
        bytes memory p = abi.encodeWithSelector(
            IRegimeSink.update.selector, address(0), pool.poolId(), address(pool), block.chainid, 1, 1, 2, 0, 0, 0, 0
        );
        (bool ok,) = proxy.deliver(makeAddr("other rc"), address(oracle), 600_000, p);
        assertFalse(ok);
        bytes32 id = pool.poolId();
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        oracle.update(address(rc), id, address(pool), block.chainid, 1, 1, 2, 0, 0, 0, 0);
    }

    function test_timeInRegimeAndFreshness() public {
        bytes32 id = pool.poolId();
        assertFalse(oracle.isFresh(id, 1 days));
        _update(1, Regime.VOLATILE);
        vm.warp(block.timestamp + 100);
        _update(2, Regime.TOXIC);
        vm.warp(block.timestamp + 30);
        uint64[3] memory t = oracle.timeInRegime(id);
        assertEq(t[1], 100);
        assertEq(t[2], 30);
        assertTrue(oracle.isFresh(id, 60));
        assertFalse(oracle.isFresh(id, 10));
    }

    function test_brokenListenerCannotBlockUpdates() public {
        oracle.addListener(address(new GasBurner()));
        CountingListener good = new CountingListener();
        oracle.addListener(address(good));
        assertTrue(_update(1, Regime.TOXIC));
        assertEq(good.calls(), 1);
        (uint8 r,) = oracle.regimeOf(pool.poolId());
        assertEq(r, Regime.TOXIC);
    }

    function test_listenerCapAndRemoval() public {
        oracle.addListener(address(1));
        vm.expectRevert(RegimeOracle.DuplicateListener.selector);
        oracle.addListener(address(1));
        for (uint256 i = 1; i < 3; ++i) oracle.addListener(address(uint160(i + 1)));
        vm.expectRevert(RegimeOracle.TooManyListeners.selector);
        oracle.addListener(address(4));
        oracle.removeListener(address(2));
        assertEq(oracle.listenerCount(), 2);
        vm.expectRevert(RegimeOracle.UnknownListener.selector);
        oracle.removeListener(address(2));
    }

    // ------------------------------------------------------------------ dynamic fee

    function test_feeFollowsRegime() public {
        bytes32 id = pool.poolId();
        assertEq(policy.feeFor(id), 3000, "no regime yet: stale fee");
        _update(1, Regime.CALM);
        assertEq(policy.feeFor(id), 500);
        _update(2, Regime.TOXIC);
        assertEq(policy.feeFor(id), 10_000);
        _update(3, Regime.VOLATILE);
        assertEq(policy.feeFor(id), 3000);
    }

    function test_staleRegimeFallsBack() public {
        policy.setSchedule(500, 3000, 10_000, 2500, 60);
        _update(1, Regime.TOXIC);
        assertEq(policy.feeFor(pool.poolId()), 10_000);
        vm.warp(block.timestamp + 61);
        assertEq(policy.feeFor(pool.poolId()), 2500, "an old elevated regime is not charged forever");
        _update(2, Regime.CALM);
        vm.warp(block.timestamp + 1 days);
        assertEq(policy.feeFor(pool.poolId()), 500, "a long calm stretch keeps the calm fee");
    }

    function test_poolChargesThePolicyFee() public {
        uint256 staticOut = pool.quote(true, 1e18);
        pool.setFeePolicy(IFeePolicy(address(policy)));
        _update(1, Regime.TOXIC);
        assertEq(pool.currentFee(), 10_000);
        uint256 toxicOut = pool.quote(true, 1e18);
        assertLt(toxicOut, staticOut, "toxic flow pays more");
        vm.recordLogs();
        pool.swap(true, 1e18, 0, address(this));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        (,,,,, uint24 feeLogged) = abi.decode(logs[logs.length - 1].data, (int128, int128, uint160, uint128, int24, uint24));
        assertEq(feeLogged, 10_000, "Swap log carries the fee actually charged");
        pool.setFeePolicy(IFeePolicy(address(0)));
        assertEq(pool.currentFee(), 3000);
    }

    function test_feeScheduleBounds() public {
        vm.expectRevert(NousFeePolicy.FeeTooHigh.selector);
        policy.setSchedule(500, 3000, 100_001, 3000, 0);
        vm.prank(makeAddr("x"));
        vm.expectRevert(NousFeePolicy.NotAdmin.selector);
        policy.setSchedule(1, 1, 1, 1, 0);
        vm.prank(makeAddr("x"));
        vm.expectRevert("pool: owner");
        pool.setFeePolicy(IFeePolicy(address(policy)));
    }
}
