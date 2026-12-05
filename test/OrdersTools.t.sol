// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IERC20 } from "../src/mocks/MockToken.sol";
import { PronoiaVault } from "../src/orders/PronoiaVault.sol";
import { OrdersBase } from "./Orders.t.sol";

/// @notice Owner tools added to PronoiaVault and VaultHub: panic pause, batch withdraw,
///         succession timeline, order listing and labels, per-owner vault index.
contract OrdersToolsTest is OrdersBase {
    function _heirs() internal returns (address[] memory h, uint16[] memory b) {
        h = new address[](1);
        h[0] = makeAddr("heir");
        b = new uint16[](1);
        b[0] = 10_000;
    }

    function test_pauseAllPausesEverythingButTheBreaker() public {
        musd.mint(address(vault), 10_000e18);
        uint256 a = _setOrder(vault, owner, DCA, _dcaParams(false, 100e18, 3600));
        uint256 b = _setOrder(vault, owner, DCA, _dcaParams(false, 50e18, 7200));
        uint256 br = _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(1_000e18), guardian));
        vm.prank(owner);
        uint256 n = vault.pauseAll(10);
        _sync();
        assertEq(n, 2);
        assertTrue(vault.order(a).paused);
        assertTrue(vault.order(b).paused);
        assertFalse(vault.order(br).paused, "the breaker keeps watching");
        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 2 hours);
        _cron();
        assertEq(sys.count(), cbs, "no DCA runs while paused (the RC mirrors OrderPaused)");
        vm.prank(stranger);
        vm.expectRevert(PronoiaVault.NotOwner.selector);
        vault.pauseAll(10);
    }

    function test_withdrawManyFollowsWithdrawRules() public {
        meth.mint(address(vault), 5e18);
        musd.mint(address(vault), 500e18);
        IERC20[] memory toks = new IERC20[](2);
        (toks[0], toks[1]) = (IERC20(address(meth)), IERC20(address(musd)));
        uint256[] memory amts = new uint256[](2);
        (amts[0], amts[1]) = (2e18, 200e18);
        vm.prank(owner);
        vault.withdrawMany(toks, amts, owner);
        assertEq(meth.balanceOf(owner), 2e18);
        assertEq(musd.balanceOf(owner), 200e18);
        vm.prank(owner);
        vault.setAllowlist(true);
        vm.prank(owner);
        vm.expectRevert(abi.encodeWithSelector(PronoiaVault.NotAllowed.selector, stranger));
        vault.withdrawMany(toks, amts, stranger);
    }

    function test_successionStatusTimeline() public {
        (address[] memory h, uint16[] memory b) = _heirs();
        uint256 id = _setOrder(vault, owner, DEADMAN, abi.encode(h, b, uint32(1 days), uint32(2 hours)));
        uint256 t0 = vault.lastPing();
        PronoiaVault.Succession[] memory s = vault.successionStatus();
        assertEq(s.length, 1);
        assertEq(s[0].orderId, id);
        assertEq(s[0].armAt, t0 + 1 days);
        assertFalse(s[0].armed);
        assertEq(s[0].payAt, t0 + 1 days + 2 hours);
        vm.warp(t0 + 1 days);
        _cron();
        s = vault.successionStatus();
        assertTrue(s[0].armed);
        assertEq(s[0].payAt, s[0].armedAt + 2 hours);
    }

    function test_activeOrdersAndLabels() public {
        uint256 a = _setOrder(vault, owner, DCA, _dcaParams(false, 100e18, 3600));
        uint256 b = _setOrder(vault, owner, DCA, _dcaParams(false, 10e18, 3600));
        vm.prank(owner);
        vault.cancelOrder(a);
        uint256[] memory ids = vault.activeOrders();
        assertEq(ids.length, 1);
        assertEq(ids[0], b);
        vm.prank(owner);
        vault.labelOrder(b, "weekly eth");
        assertEq(vault.labelOf(b), bytes32("weekly eth"));
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.BadOrder.selector);
        vault.labelOrder(99, "x");
    }

    function test_hubIndexesVaultsPerOwner() public {
        vm.prank(owner);
        address second = address(hub.createVault());
        vm.prank(stranger);
        hub.createVault();
        address[] memory mine = hub.vaultsOf(owner);
        assertEq(mine.length, 2);
        assertEq(mine[0], address(vault));
        assertEq(mine[1], second);
        assertEq(hub.vaultOf(owner), second, "latest kept as before");
        assertEq(hub.vaultsPage(1, 5).length, 2);
        assertEq(hub.vaultsPage(3, 5).length, 0);
    }
}
