// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { OrdersBase } from "./Orders.t.sol";
import { IERC20, MockToken } from "../src/mocks/MockToken.sol";
import { TickLib } from "../src/core/TickLib.sol";
import { IVaultHubEvents, IVaultHubOrderEvents, IOrdersReactiveEvents, OrderCodes as C } from "../src/core/Events.sol";
import { PronoiaVault } from "../src/orders/PronoiaVault.sol";

/// @notice Advanced order kinds end to end: RECURRING, DCA_CAPPED, REBALANCE, PRICE_EXIT, ALLOWANCE,
///         DEADMAN_LINK, allowlist, pause/resume, amend, recovery, deposits, native ETH, sweep.
contract OrdersKindsTest is OrdersBase {
    address payee = makeAddr("payee");
    address heirA = makeAddr("heirA");
    address heirB = makeAddr("heirB");

    function _fund(PronoiaVault v, uint256 ethAmt, uint256 usdAmt) internal {
        meth.mint(owner, ethAmt);
        musd.mint(owner, usdAmt);
        vm.startPrank(owner);
        meth.approve(address(v), ethAmt);
        musd.approve(address(v), usdAmt);
        if (ethAmt > 0) v.deposit(IERC20(address(meth)), ethAmt);
        if (usdAmt > 0) v.deposit(IERC20(address(musd)), usdAmt);
        vm.stopPrank();
        _sync();
    }

    function _paused(bytes32 key) internal view returns (bool p) {
        (,,,,,,,,,,,,,,,, p,,) = rc.orderMirror(key);
    }

    function _swapTo(int24 tick) internal {
        vm.roll(block.number + 1);
        pool.swapToPrice(TickLib.priceX18AtTick(tick), address(this));
        _sync();
    }

    function _heirs(address a) internal pure returns (address[] memory h, uint16[] memory b) {
        h = new address[](1);
        b = new uint16[](1);
        (h[0], b[0]) = (a, 10_000);
    }

    // ------------------------------------------------------------------ RECURRING

    function test_recurringPaysAndCompletes() public {
        _fund(vault, 0, 1_000e18);
        uint256 id = _setOrder(
            vault, owner, C.RECURRING, abi.encode(address(musd), payee, uint256(100e18), uint32(1 days), uint32(3))
        );
        _cron();
        assertEq(musd.balanceOf(payee), 100e18, "first payment right away");
        _cron();
        assertEq(musd.balanceOf(payee), 100e18, "not before `every`");
        for (uint256 i; i < 3; ++i) {
            vm.warp(block.timestamp + 1 days);
            _cron();
        }
        assertEq(musd.balanceOf(payee), 300e18, "stops at maxRuns");
        assertFalse(vault.order(id).active);
        assertEq(vault.order(id).runs, 3);
        assertFalse(_active(_key(address(vault), id)), "OrderCompleted retires the mirror");
        assertLt(cbGas[C.A_PAY], rc.GAS_PAY() - 130_000, "A_PAY fits its callback limit");
    }

    function test_recurringTripsTheBreaker() public {
        _fund(vault, 0, 1_000e18);
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(150e18), guardian));
        _setOrder(
            vault, owner, C.RECURRING, abi.encode(address(musd), payee, uint256(100e18), uint32(1 hours), uint32(0))
        );
        vm.warp(block.timestamp + 1 days + 1); // the order waits one breaker window
        _cron();
        vm.warp(block.timestamp + 1 hours);
        _cron();
        assertTrue(vault.frozen(), "200 out within the window > 150 limit");
        assertEq(musd.balanceOf(payee), 200e18);
        vm.warp(block.timestamp + 1 hours);
        _cron();
        assertEq(musd.balanceOf(payee), 200e18, "frozen vault pays nothing");
    }

    function test_recurringRespectsAllowlist() public {
        _fund(vault, 0, 1_000e18);
        vm.prank(owner);
        vault.setAllowlist(true);
        _setOrder(vault, owner, C.RECURRING, abi.encode(address(musd), payee, uint256(10e18), uint32(1 hours), uint32(0)));
        vm.recordLogs();
        _cron();
        assertEq(musd.balanceOf(payee), 0);
        vm.prank(owner);
        vault.setAllowed(payee, true);
        vm.warp(block.timestamp + rc.PENDING_TIMEOUT()); // past the RC's skip back-off
        _cron();
        assertEq(musd.balanceOf(payee), 10e18);
    }

    // ------------------------------------------------------------------ DCA_CAPPED

    function test_cappedDcaWaitsForPrice() public {
        _fund(vault, 0, 100_000e18);
        uint256 cap = 2950e18; // buy mETH only at or below 2950
        _setOrder(
            vault, owner, C.DCA_CAPPED, abi.encode(false, uint256(3_000e18), uint32(1 hours), uint16(300), cap)
        );
        vm.recordLogs();
        _cron();
        assertEq(meth.balanceOf(address(vault)), 0, "3000 > cap: skipped");
        _swapTo(TickLib.tickAtPriceX18(2900e18));
        vm.warp(block.timestamp + rc.PENDING_TIMEOUT());
        _cron();
        assertGt(meth.balanceOf(address(vault)), 1e18, "bought below the cap");
    }

    // ------------------------------------------------------------------ REBALANCE

    function test_rebalanceOnDrift() public {
        _fund(vault, 10e18, 0); // 100% mETH
        uint256 id = _setOrder(vault, owner, C.REBALANCE, abi.encode(uint16(5000), uint16(500), uint16(300), uint32(1 hours)));
        assertTrue(rc.watching(0));
        assertEq(rc.watchedCount(0), 1);
        _swapTo(pool.tick() + 1); // any pool swap prices the mirrored holdings
        uint256 share = vault.share0Bps();
        assertApproxEqAbs(share, 5000, 100, "back to ~50/50");
        assertEq(vault.order(id).runs, 1);
        assertLt(cbGas[C.A_REBALANCE], rc.GAS_REBALANCE() - 130_000, "A_REBALANCE fits its callback limit");

        _swapTo(pool.tick() + 50); // small move: inside the band
        assertEq(vault.order(id).runs, 1);
    }

    function test_rebalanceHonoursMinInterval() public {
        _fund(vault, 10e18, 0);
        uint256 id = _setOrder(vault, owner, C.REBALANCE, abi.encode(uint16(5000), uint16(200), uint16(500), uint32(1 hours)));
        _swapTo(pool.tick() + 1);
        assertEq(vault.order(id).runs, 1);
        _swapTo(pool.tick() + 1500); // ~16% up: drift beyond the band
        assertEq(vault.order(id).runs, 1, "too soon");
        vm.warp(block.timestamp + 1 hours);
        _swapTo(pool.tick() + 1);
        assertEq(vault.order(id).runs, 2);
    }

    // ------------------------------------------------------------------ DEADMAN_LINK

    function _linkedSetup() internal returns (PronoiaVault b, uint256 dmA) {
        vm.prank(owner);
        b = hub.createVault();
        _sync();
        _fund(vault, 1e18, 100e18);
        _fund(b, 2e18, 200e18);
        (address[] memory hb, uint16[] memory bb) = _heirs(heirB);
        (address[] memory ha, uint16[] memory ba) = _heirs(heirA);
        dmA = vault.orderCount() + 1;
        _setOrder(b, owner, C.DEADMAN_LINK, abi.encode(hb, bb, block.chainid, address(vault), dmA, uint32(1 days)));
        _setOrder(vault, owner, DEADMAN, abi.encode(ha, ba, uint32(1 days), uint32(1 hours)));
        assertEq(rc.linkCount(_key(address(vault), dmA)), 1);
    }

    function test_linkedSuccessionFollowsTheSource() public {
        (PronoiaVault b,) = _linkedSetup();
        vm.warp(block.timestamp + 1 days + 1);
        _cron(); // arm A
        vm.warp(block.timestamp + 1 hours + 1);
        _cron(); // A's succession -> B's linked succession
        assertEq(meth.balanceOf(heirA), 1e18);
        assertEq(meth.balanceOf(heirB), 2e18, "linked vault distributed too");
        assertEq(musd.balanceOf(heirB), 200e18);
        assertEq(meth.balanceOf(address(b)), 0);
        assertLt(cbGas[C.A_LINKED_SUCCESSION], rc.GAS_SUCCESSION() - 130_000, "linked succession fits");
    }

    function test_linkedSuccessionRefusedWhileOwnerActiveThere() public {
        (PronoiaVault b,) = _linkedSetup();
        vm.warp(block.timestamp + 1 days + 1);
        _cron();
        vm.warp(block.timestamp + 1 hours + 1);
        vm.prank(owner);
        b.ping(); // owner is alive on B
        _sync();
        vm.recordLogs();
        _cron();
        assertEq(meth.balanceOf(heirA), 1e18, "A still passes on");
        assertEq(meth.balanceOf(heirB), 0, "B refuses: owner pinged it");
        assertEq(meth.balanceOf(address(b)), 2e18);
    }

    // ------------------------------------------------------------------ allowlist

    function test_allowlistBlocksUnknownDestinations() public {
        _fund(vault, 0, 100e18);
        vm.startPrank(owner);
        vault.setAllowlist(true);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.NotAllowed.selector, stranger));
        vault.withdraw(IERC20(address(musd)), 1e18, stranger);
        vault.withdraw(IERC20(address(musd)), 1e18, owner); // the owner is always allowed
        vault.setAllowed(stranger, true);
        vault.withdraw(IERC20(address(musd)), 1e18, stranger);
        vault.setAllowed(stranger, false);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.NotAllowed.selector, stranger));
        vault.withdraw(IERC20(address(musd)), 1e18, stranger);
        vm.stopPrank();
    }

    function test_loosenWaitsForTheBreakerWindow() public {
        _fund(vault, 0, 100e18);
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(1_000e18), guardian));
        vm.startPrank(owner);
        vault.setAllowlist(true);
        vault.setAllowed(stranger, true);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.NotAllowed.selector, stranger));
        vault.withdraw(IERC20(address(musd)), 1e18, stranger);
        vault.setAllowlist(false);
        assertTrue(vault.allowlistActive(), "switching off waits too");
        vm.warp(block.timestamp + 1 days);
        assertFalse(vault.allowlistActive());
        vault.setAllowlist(true);
        vault.withdraw(IERC20(address(musd)), 1e18, stranger);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ pause / deposit / holdings

    function test_pausedOrderIsNotProposed() public {
        _fund(vault, 0, 100_000e18);
        uint256 id = _setOrder(vault, owner, DCA, _dcaParams(false, 1_000e18, 1 hours));
        vm.prank(owner);
        vault.pauseOrder(id, true);
        _sync();
        assertTrue(_paused(_key(address(vault), id)));
        uint256 before = sys.count();
        _cron();
        assertEq(sys.count(), before, "no callback for a paused order");
        vm.prank(owner);
        vault.pauseOrder(id, false);
        _sync();
        _cron();
        assertEq(vault.order(id).runs, 1);
    }

    function test_breakerCannotBePaused() public {
        uint256 b = _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(1e18), guardian));
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.BadOrder.selector);
        vault.pauseOrder(b, true);
    }

    function test_ownerDepositIsNotAPaycheck() public {
        address[] memory to = new address[](1);
        uint16[] memory bps = new uint16[](1);
        (to[0], bps[0]) = (payee, 5000);
        _setOrder(vault, owner, SPLIT, abi.encode(address(musd), to, bps));
        vm.recordLogs();
        _fund(vault, 0, 1_000e18);
        assertEq(musd.balanceOf(payee), 0, "owner top-up kept whole");
        musd.mint(stranger, 500e18);
        vm.prank(stranger);
        musd.transfer(address(vault), 500e18); // an employer paying in
        _sync();
        assertEq(musd.balanceOf(payee), 250e18, "paycheck split");
    }

    function test_depositAndPokeUpdateHoldings() public {
        vm.recordLogs();
        _fund(vault, 3e18, 7e18);
        (,,,,,,, uint128 b0, uint128 b1) = rc.vaultMirror(_vk(address(vault)));
        assertEq(b0, 3e18);
        assertEq(b1, 7e18);
        meth.mint(address(vault), 1e18); // plain transfer: no Holdings yet
        vault.poke();
        _sync();
        (,,,,,,, b0,) = rc.vaultMirror(_vk(address(vault)));
        assertEq(b0, 4e18);
    }

    function test_depositRejectsOtherTokens() public {
        vm.expectRevert(PronoiaVault.BadOrder.selector);
        vault.deposit(IERC20(makeAddr("junk")), 1);
    }

    // ------------------------------------------------------------------ PRICE_EXIT

    function test_priceExitSellsBelowFloor() public {
        _fund(vault, 10e18, 0);
        uint256 id = _setOrder(vault, owner, C.PRICE_EXIT, abi.encode(uint256(2900e18), uint16(5000), uint16(300)));
        _swapTo(TickLib.tickAtPriceX18(2950e18));
        assertEq(meth.balanceOf(address(vault)), 10e18, "above the floor: nothing");
        _swapTo(TickLib.tickAtPriceX18(2880e18));
        assertEq(meth.balanceOf(address(vault)), 5e18, "half sold");
        assertGt(musd.balanceOf(address(vault)), 14_000e18);
        assertFalse(vault.order(id).active, "one-shot");
        assertLt(cbGas[C.A_PRICE_EXIT], rc.GAS_PRICE_EXIT() - 130_000, "A_PRICE_EXIT fits its callback limit");
        _swapTo(TickLib.tickAtPriceX18(2800e18));
        assertEq(meth.balanceOf(address(vault)), 5e18);
    }

    /// @notice One vault cannot fill the hub's shared watch list (8) for everyone.
    function test_vaultWatchCap() public {
        uint256 cap = rc.MAX_WATCHED_PER_VAULT();
        bytes memory exitP = abi.encode(uint256(1), uint16(5000), uint16(300)); // floor never reached
        uint256 last;
        for (uint256 i; i <= cap; ++i) last = _setOrder(vault, owner, C.PRICE_EXIT, exitP);
        assertEq(rc.watchedCount(0), cap);
        assertFalse(_active(_key(address(vault), last)), "the vault's extra order is rejected");
        vm.prank(stranger);
        PronoiaVault v2 = hub.createVault();
        _sync();
        uint256 id2 = _setOrder(v2, stranger, C.PRICE_EXIT, exitP);
        assertTrue(_active(_key(address(v2), id2)), "other vaults still get in");
        // a cancelled order frees its slot at the next swap
        vm.prank(owner);
        vault.cancelOrder(1);
        _sync();
        _swapTo(pool.tick() + 1);
        assertEq(rc.watchedOf(_vk(address(vault))), cap - 1);
    }

    // ------------------------------------------------------------------ ALLOWANCE

    function test_allowancePullsPerPeriod() public {
        _fund(vault, 0, 1_000e18);
        uint256 id = _setOrder(
            vault, owner, C.ALLOWANCE, abi.encode(address(musd), payee, uint256(100e18), uint32(1 days))
        );
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(2 days), uint256(1_000e18), guardian));
        vm.prank(stranger);
        vm.expectRevert(PronoiaVault.NotSpender.selector);
        vault.pull(id, 1e18);
        vm.startPrank(payee);
        vault.pull(id, 60e18);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.OverAllowance.selector, 50e18, 40e18));
        vault.pull(id, 50e18);
        vault.pull(id, 40e18);
        vm.warp(block.timestamp + 1 days);
        vault.pull(id, 100e18);
        vm.stopPrank();
        assertEq(musd.balanceOf(payee), 200e18);
        assertEq(vault.order(id).runs, 3);
        assertEq(vault.breakerOutflow(), 200e18, "pulls count for the breaker");
    }

    function test_allowanceLoweredMidPeriodRevertsCleanly() public {
        _fund(vault, 0, 1_000e18);
        uint256 id = _setOrder(vault, owner, C.ALLOWANCE, abi.encode(address(musd), payee, uint256(100e18), uint32(1 days)));
        vm.prank(payee);
        vault.pull(id, 80e18);
        vm.prank(owner);
        vault.amendOrder(id, abi.encode(address(musd), payee, uint256(50e18), uint32(1 days)));
        vm.prank(payee);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.OverAllowance.selector, 1, 0));
        vault.pull(id, 1);
    }

    // ------------------------------------------------------------------ amend

    function test_amendChangesScheduleEverywhere() public {
        _fund(vault, 0, 100_000e18);
        uint256 id = _setOrder(vault, owner, DCA, _dcaParams(false, 1_000e18, 1 days));
        _cron();
        assertEq(vault.order(id).runs, 1);
        vm.prank(owner);
        vault.amendOrder(id, _dcaParams(false, 500e18, 1 hours));
        _sync();
        vm.warp(block.timestamp + 1 hours);
        _cron();
        assertEq(vault.order(id).runs, 2, "new interval in force");
        (,,,,,,,, uint32 every,,,,,,,,,,) = rc.orderMirror(_key(address(vault), id));
        assertEq(every, 1 hours);
    }

    function test_breakerCannotBeAmended() public {
        uint256 b = _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(1e18), guardian));
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.BadOrder.selector);
        vault.amendOrder(b, abi.encode(address(musd), uint32(1), uint256(1e30), guardian));
    }

    // ------------------------------------------------------------------ recovery

    function test_recoveryTakesOverAfterSilence() public {
        address backup = makeAddr("backup");
        vm.prank(owner);
        vault.setRecovery(backup, 2 days);
        _sync();
        vm.prank(backup);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.NotDue.selector, block.timestamp, block.timestamp + 2 days));
        vault.recover();
        vm.warp(block.timestamp + 2 days);
        vm.prank(backup);
        vault.recover();
        _sync();
        assertEq(vault.owner(), backup);
        assertEq(hub.vaultOf(backup), address(vault));
        (,,,,,, address mirrored,,) = rc.vaultMirror(_vk(address(vault)));
        assertEq(mirrored, backup, "RC follows the new owner");
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.NotOwner.selector);
        vault.ping();
    }

    function test_recoveryBlockedWhileFrozen() public {
        address backup = makeAddr("backup");
        vm.prank(owner);
        vault.setRecovery(backup, 1 days);
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(1e18), guardian));
        vm.prank(guardian);
        vault.guardianFreeze();
        vm.warp(block.timestamp + 2 days);
        vm.prank(backup);
        vm.expectRevert(PronoiaVault.Frozen.selector);
        vault.recover();
    }

    // ------------------------------------------------------------------ native ETH / sweep

    function test_ethOutflowsTripAnEthBreaker() public {
        vm.deal(address(vault), 10 ether);
        _setOrder(vault, owner, BREAKER, abi.encode(address(0), uint32(1 days), uint256(3 ether), guardian));
        vm.startPrank(owner);
        vault.withdrawETH(2 ether, payable(owner));
        vault.withdrawETH(2 ether, payable(owner));
        vm.stopPrank();
        _sync();
        assertTrue(vault.frozen(), "ETH outflows trip an ETH breaker");
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.Frozen.selector);
        vault.withdrawETH(1 ether, payable(owner));
    }

    function test_ethGoesToHeirs() public {
        vm.deal(address(vault), 3 ether);
        (address[] memory h, uint16[] memory b) = _heirs(heirA);
        _setOrder(vault, owner, DEADMAN, abi.encode(h, b, uint32(1 days), uint32(1 hours)));
        vm.warp(block.timestamp + 1 days + 1);
        _cron();
        vm.warp(block.timestamp + 1 hours + 1);
        _cron();
        assertEq(heirA.balance, 3 ether);
    }

    function test_heirRefusingEthDoesNotBlockSuccession() public {
        _fund(vault, 0, 100e18);
        vm.deal(address(vault), 1 ether);
        address refuser = address(new MockToken("noEth", "X")); // no receive(): refuses ETH
        (address[] memory h, uint16[] memory b) = _heirs(refuser);
        _setOrder(vault, owner, DEADMAN, abi.encode(h, b, uint32(1 days), uint32(1 hours)));
        vm.warp(block.timestamp + 1 days + 1);
        _cron();
        vm.warp(block.timestamp + 1 hours + 1);
        _cron();
        assertEq(musd.balanceOf(refuser), 100e18, "tokens still passed on");
        assertEq(address(vault).balance, 1 ether, "refused ETH stays in the vault");
    }

    function test_sweepOnlyStrayTokens() public {
        MockToken junk = new MockToken("junk", "J");
        junk.mint(address(vault), 5e18);
        vm.startPrank(owner);
        vault.sweep(IERC20(address(junk)));
        vm.expectRevert(PronoiaVault.PoolToken.selector);
        vault.sweep(IERC20(address(musd)));
        vm.stopPrank();
        assertEq(junk.balanceOf(owner), 5e18);
    }
}
