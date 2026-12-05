// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { console2 } from "forge-std/Script.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { TickLib } from "../src/core/TickLib.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";
import { MockLender } from "../src/reflex/MockLender.sol";

/// @notice Reflex demo flows on a destination chain (run with --slow so each tx lands before
///         the next one is sent, which spaces swaps like real flow).
///   batch(n):   n cycles of "arm a STOP 5 ticks below, push the price 12 ticks down". Each cycle
///               produces one origin swap -> one reactive tx -> one executor callback, measured
///               by LatencyLedger. The price ratchets down, so no restore swap can race a fire.
///   take():     TAKE-profit 15 ticks above, then push up through it.
///   hfGuard():  open a MockLender loan, guard it at HF 1.10 (1.20 in TOXIC), crash the price.
///   bracket():  OCO stop 30 ticks below / take 30 above on one escrow, then push down.
///   buyDip():   escrow mUSD, buy mETH 40 ticks below, then push down through it.
///   crossArm(watchChain): arm a STOP here that watches the other chain's pool. Push that pool
///               with `push(int24)` run on the other chain; the stop fires on this one.
contract DemoReflex is Base {
    function _ctx() internal view returns (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) {
        uint256 c = block.chainid;
        pool = PronoiaPool(_addr(c, "pool"));
        ex = ReflexExecutor(payable(_addr(c, "executor")));
        meth = MockToken(_addr(c, "mETH"));
        musd = MockToken(_addr(c, "mUSD"));
    }

    function _prep(PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) internal {
        meth.mint(msg.sender, 100_000e18);
        musd.mint(msg.sender, 1_000_000_000e18);
        meth.approve(address(ex), type(uint256).max);
        meth.approve(address(pool), type(uint256).max);
        musd.approve(address(pool), type(uint256).max);
    }

    function batch(uint256 n) external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        for (uint256 i; i < n; ++i) {
            int24 t = pool.tick();
            uint256 id = ex.openTrigger(ex.STOP(), t - 5, 0, 100, 0.1e18, 300);
            pool.swapToPrice(TickLib.priceX18AtTick(t - 12), msg.sender);
            console2.log("stop trigger", id);
        }
        vm.stopBroadcast();
    }

    function take() external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        int24 t = pool.tick();
        uint256 id = ex.openTrigger(ex.TAKE(), t + 15, 0, 100, 0.5e18, 300);
        pool.swapToPrice(TickLib.priceX18AtTick(t + 25), msg.sender);
        vm.stopBroadcast();
        console2.log("take", id);
    }

    function hfGuard() external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        MockLender lender = ex.lender();
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        meth.approve(address(lender), type(uint256).max);
        uint256 p = pool.priceX18();
        // HF = coll * p * 0.8 / debt = 1.30
        uint128 debt = uint128(10e18 * p / 1e18 * 8000 / 13_000);
        uint256 loanId = lender.open(10e18, debt);
        lender.setGuardian(loanId, address(ex));
        uint256 id = ex.guardLoan(loanId, 11_000, 12_000, 3_000, 500);
        // crash ~16%: HF 1.30 -> ~1.09, below the hard 1.10 line
        pool.swapToPrice(p * 84 / 100, msg.sender);
        vm.stopBroadcast();
        console2.log("loan", loanId, "guard", id);
    }

    function bracket() external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        int24 t = pool.tick();
        (uint256 s, uint256 k) = ex.openBracket(t - 30, t + 30, 0.5e18, 300, 0);
        pool.swapToPrice(TickLib.priceX18AtTick(t - 45), msg.sender);
        vm.stopBroadcast();
        console2.log("stop leg", s, "take leg", k);
    }

    function buyDip() external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        musd.approve(address(ex), type(uint256).max);
        int24 t = pool.tick();
        uint256 id = ex.openTrigger(ex.BUY_DIP(), t - 40, 0, 0, 1_500e18, 300);
        pool.swapToPrice(TickLib.priceX18AtTick(t - 55), msg.sender);
        vm.stopBroadcast();
        console2.log("buy-dip", id);
    }

    function crossArm(uint32 watchChain, int24 level) external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        ReflexExecutor.Params memory p;
        (p.kind, p.level, p.amount, p.slippageBps, p.watchChainId) = (ex.STOP(), level, 0.2e18, 300, watchChain);
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        uint256 id = ex.openTriggerEx(p);
        vm.stopBroadcast();
        console2.log("cross-chain stop", id);
    }

    /// @notice Move this chain's pool to `tick` (used to fire a cross-chain trigger elsewhere).
    function push(int24 tick) external {
        (PronoiaPool pool, ReflexExecutor ex, MockToken meth, MockToken musd) = _ctx();
        vm.startBroadcast();
        _prep(pool, ex, meth, musd);
        pool.swapToPrice(TickLib.priceX18AtTick(tick), msg.sender);
        vm.stopBroadcast();
    }
}
