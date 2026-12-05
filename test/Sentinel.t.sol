// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm, console2 } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { ReactiveHarness, MockSystem } from "./utils/ReactiveHarness.sol";
import { MockToken, IERC20 } from "../src/mocks/MockToken.sol";
import { PronoiaReactive } from "../src/core/PronoiaReactive.sol";
import {
    IThreatFeedEvents,
    IGuardedAllowanceEvents,
    ISentinelEvents,
    ISentinelGuard,
    SentinelTopics
} from "../src/sentinel/SentinelEvents.sol";
import { ThreatFeed } from "../src/sentinel/ThreatFeed.sol";
import { GuardedAllowance } from "../src/sentinel/GuardedAllowance.sol";
import { SentinelReactive } from "../src/sentinel/SentinelReactive.sol";

contract SentinelTest is ReactiveHarness {
    uint256 constant UNI = 1301;
    uint256 constant BASE = 84532;

    MockToken token;
    SentinelReactive rc;
    ThreatFeed feedU; // ThreatFeed on Unichain Sepolia
    ThreatFeed feedB; // ThreatFeed on Base Sepolia
    GuardedAllowance guardU;
    GuardedAllowance guardB;

    address user = makeAddr("user");
    address curator = makeAddr("curator");
    address curator2 = makeAddr("curator2");
    address drainer = makeAddr("drainer");
    address payee = makeAddr("payee");

    function setUp() public {
        _setUpReactive();
        vm.warp(1_800_000_000);
        vm.roll(1_000);
        token = new MockToken("mUSD", "mUSD");
        rc = new SentinelReactive();
        feedU = new ThreatFeed();
        feedB = new ThreatFeed();
        guardU = new GuardedAllowance(IPayable(payable(address(proxy))), address(rc));
        guardB = new GuardedAllowance(IPayable(payable(address(proxy))), address(rc));
        rc.addFeed(UNI, address(feedU));
        rc.addFeed(BASE, address(feedB));
        rc.addGuard(UNI, address(guardU));
        rc.addGuard(BASE, address(guardB));
        feedU.setCurator(curator, true);
        feedB.setCurator(curator, true);

        token.mint(user, 1_000_000e18);
        vm.startPrank(user);
        token.approve(address(guardU), type(uint256).max);
        token.approve(address(guardB), type(uint256).max);
        vm.stopPrank();
    }

    // ------------------------------------------------------------------ helpers

    /// @dev Relays the recorded logs of `feed` to the RC as if emitted on `chainId`.
    function _relayFeed(uint256 chainId, address feed) internal returns (uint256 gasMax) {
        gasMax = _relayLogs(chainId, feed, vm.getRecordedLogs());
        vm.recordLogs();
    }

    function _relayLogs(uint256 chainId, address feed, Vm.Log[] memory logs) internal returns (uint256 gasMax) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != feed) continue;
            Vm.Log memory l = logs[i];
            uint256 n = l.topics.length;
            IReactive.LogRecord memory r = _log(
                chainId,
                l.emitter,
                uint256(l.topics[0]),
                n > 1 ? uint256(l.topics[1]) : 0,
                n > 2 ? uint256(l.topics[2]) : 0,
                n > 3 ? uint256(l.topics[3]) : 0,
                l.data,
                n
            );
            uint256 m0 = sys.mockGas();
            uint256 g = gasleft();
            vm.prank(SYSTEM_ADDR);
            rc.react(r);
            uint256 used = g - gasleft() - (sys.mockGas() - m0);
            if (used > gasMax) gasMax = used;
        }
    }

    /// @dev Flags on `feed` without relaying; call `_relayFeed` next.
    function _emitFlag(ThreatFeed feed, address spender, uint8 severity) internal {
        vm.recordLogs();
        vm.prank(curator);
        feed.flag(spender, severity, "drainer");
    }

    function _emitClear(ThreatFeed feed, address spender) internal {
        vm.recordLogs();
        vm.prank(curator);
        feed.clear(spender);
    }

    function _flag(ThreatFeed feed, uint256 chainId, address spender, uint8 severity) internal returns (uint256) {
        _emitFlag(feed, spender, severity);
        return _relayFeed(chainId, address(feed));
    }

    function _clear(ThreatFeed feed, uint256 chainId, address spender) internal returns (uint256) {
        _emitClear(feed, spender);
        return _relayFeed(chainId, address(feed));
    }

    function _grant(GuardedAllowance g, address spender, uint128 cap, uint32 period, uint64 until) internal {
        vm.prank(user);
        g.grant(IERC20(address(token)), spender, cap, period, until);
    }

    function _spend(GuardedAllowance g, address spender, uint256 amount) internal {
        vm.prank(spender);
        g.spend(user, IERC20(address(token)), payee, amount);
    }

    // ------------------------------------------------------------------ tests

    function test_sentinelTopicsMatchSelectors() public view {
        assertEq(SentinelTopics.SPENDER_FLAGGED, uint256(IThreatFeedEvents.SpenderFlagged.selector));
        assertEq(SentinelTopics.SPENDER_CLEARED, uint256(IThreatFeedEvents.SpenderCleared.selector));
        uint256 ig = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
        assertTrue(sys.isSubscribed(address(rc), UNI, address(feedU), SentinelTopics.SPENDER_FLAGGED, ig, ig, ig));
        assertTrue(sys.isSubscribed(address(rc), BASE, address(feedB), SentinelTopics.SPENDER_CLEARED, ig, ig, ig));
        assertEq(rc.subscriptionCount(), 4);
    }

    function test_feedCuratorsFlagAndClear() public {
        vm.expectRevert(ThreatFeed.NotCurator.selector);
        vm.prank(drainer);
        feedU.flag(drainer, 3, "x");

        vm.startPrank(curator);
        vm.expectRevert(abi.encodeWithSelector(ThreatFeed.BadSeverity.selector, uint8(0)));
        feedU.flag(drainer, 0, "x");
        vm.expectRevert(abi.encodeWithSelector(ThreatFeed.BadSeverity.selector, uint8(4)));
        feedU.flag(drainer, 4, "x");
        vm.expectEmit(address(feedU));
        emit IThreatFeedEvents.SpenderFlagged(drainer, 3, "phish", curator);
        feedU.flag(drainer, 3, "phish");
        vm.expectRevert(abi.encodeWithSelector(ThreatFeed.AlreadyFlagged.selector, drainer));
        feedU.flag(drainer, 2, "again");
        feedU.flag(payee, 1, "spam");
        vm.stopPrank();

        assertTrue(feedU.isFlagged(drainer));
        ThreatFeed.Flag memory f = feedU.flagOf(drainer);
        assertEq(f.severity, 3);
        assertEq(f.curator, curator);
        assertEq(f.reason, bytes32("phish"));
        assertEq(feedU.flaggedCount(), 2);
        address[] memory list = feedU.flaggedList(1, 10);
        assertEq(list.length, 1);
        assertEq(list[0], payee);
        assertEq(feedU.flaggedList(5, 10).length, 0);

        // another curator cannot clear someone else's flag; the admin and the flagger can
        feedU.setCurator(curator2, true);
        vm.expectRevert(ThreatFeed.NotAdminOrFlagger.selector);
        vm.prank(curator2);
        feedU.clear(drainer);
        vm.prank(curator);
        feedU.clear(drainer);
        feedU.clear(payee); // admin (this contract)
        assertFalse(feedU.isFlagged(drainer));
        assertEq(feedU.flaggedCount(), 0);
        vm.expectRevert(abi.encodeWithSelector(ThreatFeed.NotFlagged.selector, drainer));
        feedU.clear(drainer);

        // removed curator can no longer flag; only the admin manages curators
        feedU.setCurator(curator2, false);
        vm.expectRevert(ThreatFeed.NotCurator.selector);
        vm.prank(curator2);
        feedU.flag(drainer, 3, "x");
        vm.expectRevert(ThreatFeed.NotAdmin.selector);
        vm.prank(curator);
        feedU.setCurator(curator2, true);
    }

    function test_grantCapsSpending() public {
        _grant(guardU, drainer, 100e18, 1 days, 0);
        assertEq(guardU.remaining(user, address(token), drainer), 100e18);

        _spend(guardU, drainer, 60e18);
        assertEq(token.balanceOf(payee), 60e18);
        assertEq(guardU.remaining(user, address(token), drainer), 40e18);

        vm.expectRevert(abi.encodeWithSelector(GuardedAllowance.CapExceeded.selector, 50e18, 40e18));
        vm.prank(drainer);
        guardU.spend(user, IERC20(address(token)), payee, 50e18);

        // a spender without a grant gets nothing
        vm.expectRevert(GuardedAllowance.NoGrant.selector);
        vm.prank(payee);
        guardU.spend(user, IERC20(address(token)), payee, 1);

        // bad params
        vm.startPrank(user);
        vm.expectRevert(GuardedAllowance.BadParams.selector);
        guardU.grant(IERC20(address(token)), drainer, 0, 1 days, 0);
        vm.expectRevert(GuardedAllowance.BadParams.selector);
        guardU.grant(IERC20(address(token)), drainer, 1, 0, 0);
        vm.stopPrank();

        GuardedAllowance.GrantView[] memory gv = guardU.grantsOf(user, 0, 10);
        assertEq(gv.length, 1);
        assertEq(gv[0].spender, drainer);
        assertEq(gv[0].token, address(token));
        assertEq(gv[0].capPerPeriod, 100e18);
        assertEq(gv[0].remaining, 40e18);
    }

    function test_periodCapResets() public {
        _grant(guardU, drainer, 100e18, 1 days, 0);
        _spend(guardU, drainer, 100e18);
        assertEq(guardU.remaining(user, address(token), drainer), 0);

        vm.warp(block.timestamp + 1 days - 1);
        vm.expectRevert(abi.encodeWithSelector(GuardedAllowance.CapExceeded.selector, 1, 0));
        vm.prank(drainer);
        guardU.spend(user, IERC20(address(token)), payee, 1);

        vm.warp(block.timestamp + 1);
        assertEq(guardU.remaining(user, address(token), drainer), 100e18);
        _spend(guardU, drainer, 70e18);

        // skipping several windows still gives one full cap, not an accumulation
        vm.warp(block.timestamp + 2 days + 12 hours);
        assertEq(guardU.remaining(user, address(token), drainer), 100e18);
        _spend(guardU, drainer, 100e18);
        assertEq(token.balanceOf(payee), 270e18);
        GuardedAllowance.Grant memory g = guardU.grantOf(user, address(token), drainer);
        assertEq(g.windowStart, 1_800_000_000 + 3 days);
    }

    function test_grantExpires() public {
        _grant(guardU, drainer, 100e18, 1 days, uint64(block.timestamp + 1 hours));
        _spend(guardU, drainer, 10e18);
        vm.warp(block.timestamp + 1 hours + 1);
        assertEq(guardU.remaining(user, address(token), drainer), 0);
        vm.expectRevert(abi.encodeWithSelector(GuardedAllowance.GrantExpired.selector, uint64(1_800_000_000 + 1 hours)));
        vm.prank(drainer);
        guardU.spend(user, IERC20(address(token)), payee, 1);

        vm.expectRevert(GuardedAllowance.BadParams.selector);
        _grant(guardU, drainer, 100e18, 1 days, uint64(block.timestamp));
    }

    function test_ownerRevokeAndRevokeAll() public {
        address s2 = makeAddr("s2");
        address s3 = makeAddr("s3");
        _grant(guardU, drainer, 1e18, 1 days, 0);
        _grant(guardU, s2, 1e18, 1 days, 0);
        _grant(guardU, s3, 1e18, 1 days, 0);
        assertEq(guardU.grantCount(user), 3);

        vm.prank(user);
        guardU.revoke(IERC20(address(token)), drainer);
        assertEq(guardU.grantCount(user), 2);
        assertEq(guardU.remaining(user, address(token), drainer), 0);
        vm.expectRevert(GuardedAllowance.NoGrant.selector);
        vm.prank(drainer);
        guardU.spend(user, IERC20(address(token)), payee, 1);
        vm.expectRevert(GuardedAllowance.NoGrant.selector);
        vm.prank(user);
        guardU.revoke(IERC20(address(token)), drainer);

        vm.prank(user);
        assertEq(guardU.revokeAll(1), 1);
        assertEq(guardU.grantCount(user), 1);
        vm.prank(user);
        assertEq(guardU.revokeAll(10), 1);
        assertEq(guardU.grantCount(user), 0);
        assertEq(guardU.grantsOf(user, 0, 10).length, 0);
        vm.expectRevert(GuardedAllowance.NoGrant.selector);
        vm.prank(s2);
        guardU.spend(user, IERC20(address(token)), payee, 1);
    }

    function test_flagOnOneChainBlocksEveryChain() public {
        _grant(guardU, drainer, 100e18, 1 days, 0);
        _grant(guardB, drainer, 100e18, 1 days, 0);
        _spend(guardU, drainer, 1e18);

        _flag(feedB, BASE, drainer, 3); // flagged on Base only
        assertTrue(rc.isBlocked(drainer));
        assertEq(rc.blockedCount(), 1);
        assertEq(sys.count(), 2, "one callback per guard");
        MockSystem.Cb memory c0 = sys.cb(0);
        MockSystem.Cb memory c1 = sys.cb(1);
        assertEq(c0.chainId, UNI);
        assertEq(c0.recipient, address(guardU));
        assertEq(c1.chainId, BASE);
        assertEq(c1.recipient, address(guardB));
        assertEq(c0.gasLimit, rc.CALLBACK_GAS());

        (uint256 n,) = _deliverAll();
        assertEq(n, 2);
        assertTrue(guardU.isBlocked(drainer), "blocked on Unichain");
        assertTrue(guardB.isBlocked(drainer), "blocked on Base");
        GuardedAllowance.BlockInfo memory b = guardU.blockOf(drainer);
        assertEq(b.flagChainId, BASE);
        assertEq(b.severity, 3);
        assertEq(guardU.remaining(user, address(token), drainer), 0);

        vm.expectRevert(abi.encodeWithSelector(GuardedAllowance.SpenderIsBlocked.selector, drainer));
        vm.prank(drainer);
        guardU.spend(user, IERC20(address(token)), payee, 1);
        vm.expectRevert(abi.encodeWithSelector(GuardedAllowance.SpenderIsBlocked.selector, drainer));
        vm.prank(drainer);
        guardB.spend(user, IERC20(address(token)), payee, 1);
        vm.expectRevert(abi.encodeWithSelector(GuardedAllowance.SpenderIsBlocked.selector, drainer));
        _grant(guardU, drainer, 1, 1 days, 0);

        // a redelivered flag log (same feed) is ignored
        _emitFlag(feedU, drainer, 3);
        Vm.Log[] memory flagLogs = vm.getRecordedLogs();
        vm.recordLogs();
        _relayLogs(UNI, address(feedU), flagLogs); // a second feed flags: broadcast again
        assertEq(sys.count(), 4);
        assertEq(rc.threatOf(drainer).feedMask, 3);
        assertEq(rc.broadcastCount(), 2);
        assertEq(rc.blockedCount(), 1, "still one blocked spender");
        vm.expectEmit(address(rc));
        emit ISentinelEvents.SignalIgnored(drainer, UNI, 3, SentinelTopics.IGNORED_ALREADY_BLOCKED);
        _relayLogs(UNI, address(feedU), flagLogs);
        assertEq(sys.count(), 4, "redelivery not broadcast");

        // a replayed block callback is a no-op
        proxy.deliver(c0.requester, c0.recipient, c0.gasLimit, c0.payload);
        assertEq(guardU.blockedCount(), 1);
    }

    function test_lowSeverityIsIgnored() public {
        _grant(guardU, drainer, 100e18, 1 days, 0);
        _emitFlag(feedB, drainer, 1);
        vm.expectEmit(address(rc));
        emit ISentinelEvents.SignalIgnored(drainer, BASE, 1, SentinelTopics.IGNORED_LOW_SEVERITY);
        _relayFeed(BASE, address(feedB));
        assertEq(sys.count(), 0);
        assertFalse(rc.isBlocked(drainer));
        _spend(guardU, drainer, 5e18);

        // its clear is ignored too
        _clear(feedB, BASE, drainer);
        assertEq(sys.count(), 0);

        // with the threshold lowered to 1 the same flag blocks
        rc.setMinSeverity(1);
        _flag(feedB, BASE, drainer, 1);
        assertEq(sys.count(), 2);
        vm.expectRevert(abi.encodeWithSelector(SentinelReactive.BadSeverity.selector, uint8(4)));
        rc.setMinSeverity(4);
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        vm.prank(drainer);
        rc.setMinSeverity(3);
    }

    function test_clearUnblocksEverywhere() public {
        _grant(guardU, drainer, 100e18, 1 days, 0);
        _grant(guardB, drainer, 100e18, 1 days, 0);
        _flag(feedU, UNI, drainer, 2);
        _flag(feedB, BASE, drainer, 3);
        _deliverAll();
        assertTrue(guardU.isBlocked(drainer) && guardB.isBlocked(drainer));

        // one feed clears, the other still flags: stays blocked, nothing sent
        _emitClear(feedB, drainer);
        vm.expectEmit(address(rc));
        emit ISentinelEvents.SignalIgnored(drainer, BASE, 0, SentinelTopics.IGNORED_STILL_FLAGGED);
        _relayFeed(BASE, address(feedB));
        assertEq(sys.count(), 4, "two flags, two broadcasts; the clear sends nothing");
        assertTrue(rc.isBlocked(drainer));

        // last flag cleared: unblock on every guard
        _emitClear(feedU, drainer);
        vm.expectEmit(address(rc));
        emit ISentinelEvents.SpenderBroadcast(drainer, false, UNI, 0, 2);
        _relayFeed(UNI, address(feedU));
        assertEq(sys.count(), 6);
        assertEq(rc.blockedCount(), 0);
        assertEq(bytes4(sys.cb(4).payload), ISentinelGuard.unblockSpender.selector);
        _deliverAll();
        assertFalse(guardU.isBlocked(drainer));
        assertFalse(guardB.isBlocked(drainer));
        assertEq(guardU.blockedCount(), 0);
        _spend(guardU, drainer, 1e18);
        _spend(guardB, drainer, 1e18);

        // the guard admin can also lift a block by hand
        _flag(feedU, UNI, drainer, 3);
        _deliverAll();
        vm.expectRevert(GuardedAllowance.NotAdmin.selector);
        vm.prank(user);
        guardU.adminUnblock(drainer);
        vm.expectEmit(address(guardU));
        emit IGuardedAllowanceEvents.SpenderUnblocked(drainer, address(this));
        guardU.adminUnblock(drainer);
        _spend(guardU, drainer, 1e18);
        assertTrue(guardB.isBlocked(drainer));
    }

    /// @notice A guard whose admin lifted a block by hand is blocked again when another feed
    ///         flags the spender (the RC already counted it as blocked).
    function test_newFeedFlagReblocksAfterAdminUnblock() public {
        _flag(feedU, UNI, drainer, 3);
        _deliverAll();
        guardU.adminUnblock(drainer);
        assertFalse(guardU.isBlocked(drainer));
        assertTrue(rc.isBlocked(drainer));
        _flag(feedB, BASE, drainer, 3);
        _deliverAll();
        assertTrue(guardU.isBlocked(drainer), "blocked again");
    }

    /// @notice A curator that was removed cannot clear its old flags (and so unblock everywhere).
    function test_removedCuratorCannotClear() public {
        _flag(feedU, UNI, drainer, 3);
        feedU.setCurator(curator, false);
        vm.expectRevert(ThreatFeed.NotAdminOrFlagger.selector);
        vm.prank(curator);
        feedU.clear(drainer);
        feedU.clear(drainer); // the admin still can
        assertFalse(feedU.isFlagged(drainer));
    }

    /// @notice SentinelReactive counts its reacts like every other RC (status/FundingLow).
    function test_sentinelCountsReacts() public {
        uint256 before = rc.reactCount();
        _flag(feedU, UNI, drainer, 3);
        assertEq(rc.reactCount(), before + 1);
    }

    function test_onlyReactiveCanBlock() public {
        // direct call: not the proxy
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, drainer, address(proxy)));
        vm.prank(drainer);
        guardU.blockSpender(address(rc), payee, UNI, 3);

        // through the proxy but requested by another reactive contract
        address forger = makeAddr("forger");
        bytes memory payload = abi.encodeCall(ISentinelGuard.blockSpender, (address(0), payee, UNI, 3));
        (bool ok,) = proxy.deliver(forger, address(guardU), 200_000, payload);
        assertFalse(ok);
        payload = abi.encodeCall(ISentinelGuard.unblockSpender, (address(0), payee));
        (ok,) = proxy.deliver(forger, address(guardU), 200_000, payload);
        assertFalse(ok);
        assertFalse(guardU.isBlocked(payee));

        // react() is system-only, admin calls owner-only
        IReactive.LogRecord memory r =
            _log(UNI, address(feedU), SentinelTopics.SPENDER_FLAGGED, uint256(uint160(payee)), 0, 0, abi.encode(uint8(3), bytes32(0)), 3);
        vm.expectRevert();
        vm.prank(drainer);
        rc.react(r);
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        vm.prank(drainer);
        rc.addGuard(UNI, drainer);

        // logs from an unregistered feed are dropped
        r.contractAddress = drainer;
        vm.prank(SYSTEM_ADDR);
        rc.react(r);
        assertEq(sys.count(), 0);
    }

    function test_registrationBounds() public {
        vm.expectRevert(SentinelReactive.Duplicate.selector);
        rc.addGuard(UNI, address(guardU));
        vm.expectRevert(SentinelReactive.Duplicate.selector);
        rc.addFeed(BASE, address(feedB));
        for (uint256 i = 2; i < 8; ++i) rc.addGuard(UNI, address(uint160(0x1000 + i)));
        vm.expectRevert(abi.encodeWithSelector(SentinelReactive.TooMany.selector, 8));
        rc.addGuard(UNI, address(0x2000));
        assertEq(rc.guardCount(), 8);
    }

    /// @dev Worst react(): a flag that fans out to MAX_GUARDS guards. Callback gas is measured
    ///      through the mock proxy (first write to a cold slot, the costly case).
    function test_gasWorstReactAndCallbacks() public {
        GuardedAllowance[] memory extra = new GuardedAllowance[](6);
        for (uint256 i; i < 6; ++i) {
            extra[i] = new GuardedAllowance(IPayable(payable(address(proxy))), address(rc));
            rc.addGuard(i % 2 == 0 ? UNI : BASE, address(extra[i]));
        }
        uint256 flagGas = _flag(feedB, BASE, drainer, 3);
        assertEq(sys.count(), 8);
        (, uint256 blockCbGas) = _deliverAll();
        uint256 clearGas = _clear(feedB, BASE, drainer);
        (, uint256 unblockCbGas) = _deliverAll();
        console2.log("react(flag)  8 guards", flagGas);
        console2.log("react(clear) 8 guards", clearGas);
        console2.log("blockSpender  callback", blockCbGas);
        console2.log("unblockSpender callback", unblockCbGas);
        assertLt(flagGas, 400_000);
        assertLt(blockCbGas, rc.CALLBACK_GAS());
        assertFalse(extra[5].isBlocked(drainer));
    }
}
