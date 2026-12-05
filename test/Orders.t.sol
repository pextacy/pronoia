// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Vm } from "forge-std/Test.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { AbstractPayer } from "@reactive/src/base/AbstractPayer.sol";
import { ReactiveHarness, MockSystem } from "./utils/ReactiveHarness.sol";
import { MockToken, IERC20 } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { EventConfig } from "../src/core/EventConfig.sol";
import { IVaultHubEvents, Regime } from "../src/core/Events.sol";
import { PronoiaReactive } from "../src/core/PronoiaReactive.sol";
import { OrdersReactive } from "../src/orders/OrdersReactive.sol";
import { VaultHub } from "../src/orders/VaultHub.sol";
import { PronoiaVault } from "../src/orders/PronoiaVault.sol";

/// @notice Stand-in for ReflexReactive's `regimeOfChain` (the Nous regime OrdersReactive reads).
contract MockRegimeSource {
    mapping(uint256 => uint256) public regimeOfChain;

    function set(uint256 chainId, uint256 regime) external {
        regimeOfChain[chainId] = regime;
    }
}

/// @notice Shared deployment and relay helpers for the Standing Orders suites.
abstract contract OrdersBase is ReactiveHarness {
    uint256 internal constant IGNORE = 0xa65f96fc951c35ead38878e0f0b7a3c744a6f5ccc1476b313353ce31712313ad;
    uint128 internal constant L0 = 273_861_278_752_583_056_931_000;

    uint8 internal constant DCA = 0;
    uint8 internal constant SPLIT = 1;
    uint8 internal constant DEADMAN = 2;
    uint8 internal constant BREAKER = 3;
    uint8 internal constant A_DCA = 0;
    uint8 internal constant A_SPLIT = 1;
    uint8 internal constant A_ARM = 2;
    uint8 internal constant A_SUCCESSION = 3;
    uint8 internal constant A_FREEZE = 4;
    uint8 internal constant A_UNFREEZE = 5;

    MockToken meth;
    MockToken musd;
    PronoiaPool pool;
    MockRegimeSource regime;
    OrdersReactive rc;
    VaultHub hub;
    PronoiaVault vault;

    address owner = makeAddr("owner");
    address stranger = makeAddr("stranger");
    address guardian = makeAddr("guardian");

    /// @dev max gas used by a hub.run callback, per action (measured with cold storage).
    uint256[11] internal cbGas;
    uint256 internal reactGasMax;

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

        regime = new MockRegimeSource();
        rc = new OrdersReactive(address(regime));
        hub = new VaultHub(IPayable(payable(address(proxy))), address(rc), pool);
        rc.addHub(block.chainid, address(hub), address(musd), address(pool));
        rc.setCron(EventConfig.CRON10);

        vm.recordLogs();
        vm.prank(owner);
        vault = hub.createVault();
        _sync();
    }

    // ================================================================== harness helpers

    /// @dev Emulates the network's subscription filter using the RC's own registry.
    function _matches(uint256 chainId, address emitter, bytes32[] memory topics) internal view returns (bool) {
        if (rc.paused()) return false;
        uint256 n = rc.subscriptionCount();
        for (uint256 i; i < n; ++i) {
            PronoiaReactive.Sub memory s = rc.subscriptionAt(i);
            if (s.chainId != chainId || s.target != emitter) continue;
            if (!_tm(s.topic0, topics, 0) || !_tm(s.topic1, topics, 1)) continue;
            if (!_tm(s.topic2, topics, 2) || !_tm(s.topic3, topics, 3)) continue;
            return true;
        }
        return false;
    }

    function _tm(uint256 want, bytes32[] memory topics, uint256 i) internal pure returns (bool) {
        if (want == IGNORE) return true;
        return i < topics.length && uint256(topics[i]) == want;
    }

    function _react(IReactive.LogRecord memory r) internal {
        uint256 m0 = sys.mockGas();
        uint256 g = gasleft();
        vm.prank(SYSTEM_ADDR);
        rc.react(r);
        uint256 used = g - gasleft() - (sys.mockGas() - m0);
        if (used > reactGasMax) reactGasMax = used;
    }

    function _toRecord(Vm.Log memory l) internal returns (IReactive.LogRecord memory) {
        uint256 n = l.topics.length;
        return _log(
            block.chainid,
            l.emitter,
            n > 0 ? uint256(l.topics[0]) : 0,
            n > 1 ? uint256(l.topics[1]) : 0,
            n > 2 ? uint256(l.topics[2]) : 0,
            n > 3 ? uint256(l.topics[3]) : 0,
            l.data,
            n
        );
    }

    /// @dev Relays every recorded log the RC is subscribed to.
    function _relayMatching(Vm.Log[] memory logs) internal returns (uint256 relayed) {
        for (uint256 i; i < logs.length; ++i) {
            if (!_matches(block.chainid, logs[i].emitter, logs[i].topics)) continue;
            _react(_toRecord(logs[i]));
            ++relayed;
        }
    }

    function _actionOf(bytes memory payload) internal pure returns (uint8 a) {
        assembly {
            // [len][sel 4][rc][vault][orderId][action]: action word at +32+4+96
            a := mload(add(payload, 132))
        }
    }

    /// @dev Delivers pending callbacks through the proxy with every touched account cold, so the
    ///      gas numbers match a fresh destination tx.
    function _deliverMeasured() internal returns (uint256 n) {
        uint256 total = sys.count();
        for (; delivered < total; ++delivered) {
            MockSystem.Cb memory c = sys.cb(delivered);
            _coolAll();
            (bool ok, uint256 used) = proxy.deliver(c.requester, c.recipient, c.gasLimit, c.payload);
            require(ok, "callback failed");
            uint8 a = _actionOf(c.payload);
            if (used > cbGas[a]) cbGas[a] = used;
            ++n;
        }
    }

    function _coolAll() internal {
        vm.cool(address(hub));
        vm.cool(address(vault));
        vm.cool(address(meth));
        vm.cool(address(musd));
        vm.cool(address(pool));
    }

    /// @dev origin logs -> RC -> callbacks -> hub logs -> RC ... until quiescent.
    function _sync() internal {
        for (uint256 i; i < 8; ++i) {
            Vm.Log[] memory logs = vm.getRecordedLogs();
            vm.recordLogs();
            _relayMatching(logs);
            if (_deliverMeasured() == 0) return;
        }
        revert("sync: no quiescence");
    }

    /// @dev One cron tick from the legacy cron source, then the full round trip.
    function _cron() internal {
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = bytes32(rc.cronTopic());
        vm.roll(block.number + 1);
        if (_matches(block.chainid, EventConfig.CRON_SOURCE, topics)) {
            _react(_log(block.chainid, EventConfig.CRON_SOURCE, uint256(topics[0]), 0, 0, 0, "", 1));
        }
        _sync();
    }

    function _setOrder(PronoiaVault v, address who, uint8 kind, bytes memory params) internal returns (uint256 id) {
        vm.prank(who);
        id = v.setOrder(kind, params);
        _sync();
    }

    function _key(address v, uint256 id) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, v, id));
    }

    function _vk(address v) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, v));
    }

    function _pending(bytes32 key) internal view returns (bool p) {
        (,,,,, p,,,,,,,,,,,,,) = rc.orderMirror(key);
    }

    function _active(bytes32 key) internal view returns (bool a) {
        (,,,, a,,,,,,,,,,,,,,) = rc.orderMirror(key);
    }

    function _nextDue(bytes32 key) internal view returns (uint64 d) {
        (,,,,,,, d,,,,,,,,,,,) = rc.orderMirror(key);
    }

    function _armedAt(bytes32 key) internal view returns (uint64 a) {
        (,,,,,,,,,,, a,,,,,,,) = rc.orderMirror(key);
    }

    function _notBefore(bytes32 key) internal view returns (uint64 nb) {
        (,,,,,,,,,,,,,, nb,,,,) = rc.orderMirror(key);
    }

    function _pendingAt(bytes32 key) internal view returns (uint64 t) {
        (,,,,,, t,,,,,,,,,,,,) = rc.orderMirror(key);
    }

    function _frozenMirror(address v) internal view returns (bool f) {
        (,, f,,,,,,) = rc.vaultMirror(_vk(v));
    }

    function _skippedReason(Vm.Log[] memory logs) internal pure returns (bool found, bytes memory reason) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == IVaultHubEvents.OrderSkipped.selector) {
                (, reason) = abi.decode(logs[i].data, (uint8, bytes));
                return (true, reason);
            }
        }
    }

    function _count(Vm.Log[] memory logs, bytes32 t0) internal pure returns (uint256 c) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics.length > 0 && logs[i].topics[0] == t0) ++c;
        }
    }

    /// @dev Delivers a forged-but-authentic (right proxy, right rc) callback; returns its logs.
    function _forge(address v, uint256 id, uint8 action, uint256 amount, bytes32 ref)
        internal
        returns (Vm.Log[] memory logs)
    {
        bytes memory p = abi.encodeWithSelector(VaultHub.run.selector, address(0), v, id, action, amount, ref);
        vm.recordLogs();
        (bool ok,) = proxy.deliver(address(rc), address(hub), 400_000, p);
        assertTrue(ok);
        logs = vm.getRecordedLogs();
        vm.recordLogs();
    }

    function _dcaParams(bool zeroForOne, uint256 amount, uint32 every) internal pure returns (bytes memory) {
        return abi.encode(zeroForOne, amount, every, uint16(100));
    }
}

contract OrdersTest is OrdersBase {
    // ================================================================== DCA

    function test_dcaRunsOnCronAndRespectsEvery() public {
        musd.mint(address(vault), 10_000e18);
        uint256 id = _setOrder(vault, owner, DCA, _dcaParams(false, 1_000e18, 3600));
        bytes32 key = _key(address(vault), id);
        assertEq(rc.timedCount(), 1);

        uint256 cbs = sys.count();
        _cron();
        assertEq(sys.count(), cbs + 1, "proposed on the first tick");
        assertEq(musd.balanceOf(address(vault)), 9_000e18, "spent one tranche");
        uint256 m1 = meth.balanceOf(address(vault));
        assertGt(m1, 0.32e18, "bought mETH, proceeds stay in the vault");
        assertEq(_nextDue(key), block.timestamp + 3600, "resynced from OrderExecuted");
        assertFalse(_pending(key));

        vm.warp(block.timestamp + 1800);
        _cron();
        assertEq(sys.count(), cbs + 1, "not again before every");

        // the vault enforces `every` on its own clock too
        (, bytes memory reason) = _skippedReason(_forge(address(vault), id, A_DCA, 0, 0));
        assertEq(bytes4(reason), PronoiaVault.NotDue.selector);

        vm.warp(block.timestamp + 1800);
        _cron();
        assertEq(sys.count(), cbs + 2, "second tranche after every");
        assertEq(musd.balanceOf(address(vault)), 8_000e18);
        assertGt(meth.balanceOf(address(vault)), m1);
    }

    function test_dcaDeferredWhileToxic() public {
        musd.mint(address(vault), 10_000e18);
        uint256 id = _setOrder(vault, owner, DCA, _dcaParams(false, 1_000e18, 3600));
        bytes32 key = _key(address(vault), id);
        regime.set(block.chainid, Regime.TOXIC);

        uint256 cbs = sys.count();
        vm.expectEmit(address(rc));
        emit OrdersReactive.DcaDeferred(key, Regime.TOXIC);
        _cron();
        assertEq(sys.count(), cbs, "deferred, no callback");
        assertEq(musd.balanceOf(address(vault)), 10_000e18);

        vm.warp(block.timestamp + 60);
        regime.set(block.chainid, Regime.VOLATILE);
        _cron();
        assertEq(sys.count(), cbs + 1, "VOLATILE does not defer");
        assertEq(musd.balanceOf(address(vault)), 9_000e18);

        vm.warp(block.timestamp + 3600);
        regime.set(block.chainid, Regime.TOXIC);
        _cron();
        assertEq(sys.count(), cbs + 1, "deferred again");
        regime.set(block.chainid, Regime.CALM);
        _cron();
        assertEq(sys.count(), cbs + 2, "runs once CALM");
        assertEq(musd.balanceOf(address(vault)), 8_000e18);
    }

    /// @notice I4: K proposals per tick at most, react() under the 900k reactive-tx cap.
    function test_cronCapsProposalsPerTick() public {
        PronoiaVault[] memory vs = new PronoiaVault[](20);
        for (uint256 i; i < 20; ++i) {
            address o = address(uint160(0xA000 + i));
            vm.prank(o);
            vs[i] = hub.createVault();
            musd.mint(address(vs[i]), 10_000e18);
            vm.prank(o);
            vs[i].setOrder(DCA, _dcaParams(false, 100e18, 3600));
        }
        _sync();
        assertEq(rc.timedCount(), 20);
        uint256 cbs = sys.count();
        reactGasMax = 0;
        vm.recordLogs();
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = bytes32(rc.cronTopic());
        _react(_log(block.chainid, EventConfig.CRON_SOURCE, uint256(topics[0]), 0, 0, 0, "", 1));
        assertEq(sys.count() - cbs, rc.K(), "K per tick");
        emit log_named_uint("react() cron tick, K=4 DCA proposals", reactGasMax);
        assertLt(reactGasMax, 900_000);
        _sync();
        for (uint256 t; t < 4; ++t) _cron();
        assertEq(sys.count() - cbs, 20, "round-robin cursor reaches every order");
        for (uint256 i; i < 20; ++i) {
            assertEq(musd.balanceOf(address(vs[i])), 9_900e18);
        }
    }

    // ================================================================== SPLIT

    function test_splitPaysByBpsAndRejectsDuplicateRef() public {
        address a = makeAddr("rent");
        address b = makeAddr("savings");
        address c = makeAddr("fun");
        address[] memory to = new address[](3);
        (to[0], to[1], to[2]) = (a, b, c);
        uint16[] memory bps = new uint16[](3);
        (bps[0], bps[1], bps[2]) = (5000, 3000, 1500);
        uint256 id = _setOrder(vault, owner, SPLIT, abi.encode(address(musd), to, bps));

        address employer = makeAddr("employer");
        musd.mint(employer, 1_000e18);
        uint256 cbs = sys.count();
        vm.prank(employer);
        musd.transfer(address(vault), 1_000e18);
        _sync();
        assertEq(sys.count(), cbs + 1);
        assertEq(musd.balanceOf(a), 500e18);
        assertEq(musd.balanceOf(b), 300e18);
        assertEq(musd.balanceOf(c), 150e18);
        assertEq(musd.balanceOf(address(vault)), 50e18, "unassigned bps stay in the vault");
        assertFalse(_pending(_key(address(vault), id)), "splits do not block each other");

        // the same callback delivered twice (same transfer ref) is rejected by the vault
        MockSystem.Cb memory cb = sys.cb(cbs);
        musd.mint(address(vault), 1_000e18); // a fresh balance it could wrongly split
        _sync();
        uint256 aBal = musd.balanceOf(a);
        vm.recordLogs();
        proxy.deliver(cb.requester, cb.recipient, cb.gasLimit, cb.payload);
        (bool skipped, bytes memory reason) = _skippedReason(vm.getRecordedLogs());
        vm.recordLogs();
        assertTrue(skipped);
        assertEq(bytes4(reason), PronoiaVault.Duplicate.selector);
        assertEq(musd.balanceOf(a), aBal, "no double split");

        // a second paycheck (new tx, new ref) splits again
        musd.mint(employer, 100e18);
        vm.prank(employer);
        musd.transfer(address(vault), 100e18);
        _sync();
        assertEq(musd.balanceOf(a), aBal + 50e18);
    }

    function test_transfersFromPoolOrVaultDoNotSplit() public {
        address a = makeAddr("bucket");
        address[] memory to = new address[](1);
        to[0] = a;
        uint16[] memory bps = new uint16[](1);
        bps[0] = 10_000;
        _setOrder(vault, owner, SPLIT, abi.encode(address(musd), to, bps));
        uint256 cbs = sys.count();

        // from the pool (e.g. DCA proceeds when selling mETH)
        vm.prank(address(pool));
        musd.transfer(address(vault), 10e18);
        _sync();
        assertEq(sys.count(), cbs, "pool transfer is not a paycheck");

        // from the vault to itself
        vm.prank(owner);
        vault.withdraw(musd, 5e18, address(vault));
        _sync();
        assertEq(sys.count(), cbs, "self transfer is not a paycheck");

        // real path: a DCA selling mETH for mUSD pays mUSD from the pool into the vault
        meth.mint(address(vault), 1e18);
        _sync();
        assertEq(sys.count(), cbs, "mETH is not the split token");
        _setOrder(vault, owner, DCA, _dcaParams(true, 0.5e18, 3600));
        uint256 before = musd.balanceOf(address(vault));
        _cron();
        assertEq(sys.count(), cbs + 1, "only the DCA callback");
        assertGt(musd.balanceOf(address(vault)), before + 1_400e18, "proceeds stay");
        assertEq(musd.balanceOf(a), 0);
    }

    // ================================================================== DEADMAN

    function _deadman(uint256 nHeirs) internal returns (uint256 id, address[] memory heirs) {
        heirs = new address[](nHeirs);
        uint16[] memory bps = new uint16[](nHeirs);
        for (uint256 i; i < nHeirs; ++i) {
            heirs[i] = address(uint160(0xBEEF00 + i));
            bps[i] = uint16(10_000 / nHeirs);
        }
        id = _setOrder(vault, owner, DEADMAN, abi.encode(heirs, bps, uint32(1 days), uint32(1 days)));
    }

    function test_deadmanArmsCancelsThenSucceeds() public {
        meth.mint(address(vault), 10e18);
        musd.mint(address(vault), 3_000e18);
        address h1 = makeAddr("heir1");
        address h2 = makeAddr("heir2");
        address[] memory heirs = new address[](2);
        (heirs[0], heirs[1]) = (h1, h2);
        uint16[] memory bps = new uint16[](2);
        (bps[0], bps[1]) = (6000, 4000);
        uint256 id = _setOrder(vault, owner, DEADMAN, abi.encode(heirs, bps, uint32(1 days), uint32(2 hours)));
        bytes32 key = _key(address(vault), id);
        uint256 cbs = sys.count();

        vm.warp(block.timestamp + 1 days - 10);
        _cron();
        assertEq(sys.count(), cbs, "silence not yet elapsed");

        vm.warp(block.timestamp + 10);
        _cron();
        assertEq(sys.count(), cbs + 1, "armed");
        assertEq(_armedAt(key), block.timestamp);
        assertEq(vault.order(id).armedAt, block.timestamp);

        // owner is alive: any owner call cancels the armed succession
        vm.warp(block.timestamp + 1 hours);
        vm.prank(owner);
        vault.ping();
        _sync();
        assertEq(_armedAt(key), 0, "mirror disarmed by Ping");
        vm.warp(block.timestamp + 2 hours);
        _cron();
        assertEq(sys.count(), cbs + 1, "nothing to do after a ping");
        // even a stale succession request is refused by the vault
        (, bytes memory reason) = _skippedReason(_forge(address(vault), id, A_SUCCESSION, 0, 0));
        assertEq(bytes4(reason), PronoiaVault.BadOrder.selector);

        // silence again -> arm -> grace -> succession
        vm.warp(block.timestamp + 1 days);
        _cron();
        assertEq(sys.count(), cbs + 2, "re-armed");
        vm.warp(block.timestamp + 2 hours - 1);
        _cron();
        assertEq(sys.count(), cbs + 2, "grace not over");
        vm.warp(block.timestamp + 1);
        _cron();
        assertEq(sys.count(), cbs + 3, "succession");
        assertEq(meth.balanceOf(h1), 6e18);
        assertEq(meth.balanceOf(h2), 4e18);
        assertEq(musd.balanceOf(h1), 1_800e18);
        assertEq(musd.balanceOf(h2), 1_200e18);
        assertFalse(_active(key), "retired on the reactive side");
        assertFalse(vault.order(id).active);
        vm.warp(block.timestamp + 10 days);
        _cron();
        assertEq(sys.count(), cbs + 3, "never again");
    }

    function test_pendingTimeoutRetry() public {
        uint256 id = _setOrder(vault, owner, DEADMAN, abi.encode(_one(makeAddr("heir")), _bps1(), uint32(1 hours), uint32(1 hours)));
        bytes32 key = _key(address(vault), id);
        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 1 hours);
        // tick: ARM proposed, but the callback is lost
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = bytes32(rc.cronTopic());
        _react(_log(block.chainid, EventConfig.CRON_SOURCE, uint256(topics[0]), 0, 0, 0, "", 1));
        assertEq(sys.count(), cbs + 1);
        assertTrue(_pending(key));
        delivered = sys.count(); // drop it
        uint256 t0 = block.timestamp;

        vm.warp(t0 + rc.PENDING_TIMEOUT() - 1);
        _cron();
        assertEq(sys.count(), cbs + 1, "in flight: no duplicate proposal");

        vm.warp(t0 + rc.PENDING_TIMEOUT());
        _cron();
        assertEq(sys.count(), cbs + 2, "retried after the timeout");
        assertFalse(_pending(key));
        assertEq(_armedAt(key), block.timestamp, "the retry landed");
    }

    function _one(address a) internal pure returns (address[] memory r) {
        r = new address[](1);
        r[0] = a;
    }

    function _bps1() internal pure returns (uint16[] memory r) {
        r = new uint16[](1);
        r[0] = 10_000;
    }

    // ================================================================== BREAKER

    function test_breakerFreezesAndOnlyGuardianUnfreezes() public {
        musd.mint(address(vault), 5_000e18);
        uint256 id = _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 hours), uint256(1_000e18), guardian));
        assertEq(vault.guardian(), guardian);
        uint256 cbs = sys.count();

        vm.startPrank(owner);
        vault.withdraw(musd, 600e18, owner);
        vm.stopPrank();
        _sync();
        assertEq(sys.count(), cbs, "under the limit");

        vm.warp(block.timestamp + 10 minutes);
        vm.prank(owner);
        vault.withdraw(musd, 500e18, owner);
        _sync();
        assertEq(sys.count(), cbs + 1, "freeze proposed");
        assertTrue(vault.frozen());
        assertTrue(_frozenMirror(address(vault)));

        vm.prank(owner);
        vm.expectRevert(PronoiaVault.Frozen.selector);
        vault.withdraw(musd, 1e18, owner);

        vm.prank(owner);
        vm.expectRevert(bytes("vault: guardian"));
        vault.unfreeze(id);
        vm.prank(stranger);
        vm.expectRevert(bytes("vault: guardian"));
        vault.unfreeze(id);

        vm.prank(guardian);
        vault.unfreeze(id);
        _sync();
        assertFalse(vault.frozen());
        assertFalse(_frozenMirror(address(vault)), "mirror follows the guardian");

        // window (plus the one bucket the sum may over-count) passed: no trip
        vm.warp(block.timestamp + 1 hours + 1 hours / 16 + 1);
        vm.prank(owner);
        vault.withdraw(musd, 900e18, owner);
        _sync();
        assertEq(sys.count(), cbs + 1);
        assertEq(musd.balanceOf(owner), 2_000e18);
    }

    /// @notice A stolen owner key cannot flush a large withdrawal out of the breaker's sum with a
    ///         string of dust withdrawals (the old 16-entry ring allowed exactly that).
    function test_breakerNotFlushedByDustWithdrawals() public {
        musd.mint(address(vault), 5_000e18);
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 hours), uint256(1_000e18), guardian));
        uint256 cbs = sys.count();
        vm.startPrank(owner);
        vault.withdraw(musd, 999e18, owner);
        for (uint256 i; i < 20; ++i) vault.withdraw(musd, 0, owner);
        vm.stopPrank();
        _sync();
        assertEq(sys.count(), cbs, "still under the limit");
        vm.warp(block.timestamp + 5 minutes);
        vm.prank(owner);
        vault.withdraw(musd, 999e18, owner);
        _sync();
        assertEq(sys.count(), cbs + 1, "freeze proposed");
        assertTrue(vault.frozen(), "and accepted by the vault");
        assertEq(vault.breakerOutflow(), 1_998e18);
    }

    function test_breakerWindowSlidesOut() public {
        musd.mint(address(vault), 5_000e18);
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 hours), uint256(1_000e18), guardian));
        vm.prank(owner);
        vault.withdraw(musd, 900e18, owner);
        // one window plus one bucket later the old withdrawal no longer counts
        vm.warp(block.timestamp + 1 hours + 1 hours / 16 + 1);
        assertEq(vault.breakerOutflow(), 0);
        vm.prank(owner);
        vault.withdraw(musd, 900e18, owner);
        _sync();
        assertFalse(vault.frozen());
    }

    function test_breakerOtherTokenIgnored() public {
        meth.mint(address(vault), 100e18);
        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 hours), uint256(1e18), guardian));
        uint256 cbs = sys.count();
        vm.prank(owner);
        vault.withdraw(meth, 50e18, owner);
        _sync();
        assertEq(sys.count(), cbs);
        assertFalse(vault.frozen());
    }

    // ================================================================== permissions (I2)

    function test_vaultPermissions() public {
        musd.mint(address(vault), 1_000e18);
        address a = makeAddr("listed");
        uint256 splitId = _setOrder(vault, owner, SPLIT, abi.encode(address(musd), _one(a), _bps1()));

        // only the hub runs orders
        vm.prank(stranger);
        vm.expectRevert(PronoiaVault.NotHub.selector);
        vault.runOrder(splitId, A_SPLIT, 1, bytes32(uint256(1)));
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.NotHub.selector);
        vault.runOrder(splitId, A_SPLIT, 1, bytes32(uint256(1)));

        // only the owner withdraws, sets or cancels orders
        vm.startPrank(stranger);
        vm.expectRevert(PronoiaVault.NotOwner.selector);
        vault.withdraw(musd, 1, stranger);
        vm.expectRevert(PronoiaVault.NotOwner.selector);
        vault.setOrder(SPLIT, abi.encode(address(musd), _one(stranger), _bps1()));
        vm.expectRevert(PronoiaVault.NotOwner.selector);
        vault.cancelOrder(splitId);
        vm.expectRevert(PronoiaVault.NotOwner.selector);
        vault.ping();
        vm.expectRevert(bytes("vault: init"));
        vault.initialize(stranger, pool);
        vm.stopPrank();

        // hub.run: only the proxy, only for our reactive contract
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), address(proxy)));
        hub.run(address(rc), address(vault), splitId, A_SPLIT, 1, 0);
        bytes memory p = abi.encodeWithSelector(VaultHub.run.selector, address(0), address(vault), splitId, A_SPLIT, 1e18, 0);
        (bool ok,) = proxy.deliver(makeAddr("evilRc"), address(hub), 400_000, p);
        assertFalse(ok, "wrong reactive contract rejected");
        // vault-relay entry points are vault-only
        vm.expectRevert(bytes("hub: vault"));
        hub.onExecuted(splitId, A_UNFREEZE);

        // an authentic callback cannot pick recipients or exceed the balance
        _forge(address(vault), splitId, A_SPLIT, type(uint128).max, keccak256("forged"));
        assertEq(musd.balanceOf(a), 1_000e18, "only the listed recipient, capped at balance");
        assertEq(musd.balanceOf(stranger), 0);
        // wrong action for the order kind, unknown order, unknown vault
        (, bytes memory reason) = _skippedReason(_forge(address(vault), splitId, A_SUCCESSION, 0, 0));
        assertEq(bytes4(reason), PronoiaVault.BadOrder.selector);
        (, reason) = _skippedReason(_forge(address(vault), 99, A_DCA, 0, 0));
        assertEq(bytes4(reason), PronoiaVault.BadOrder.selector);
        (, reason) = _skippedReason(_forge(stranger, splitId, A_SPLIT, 0, 0));
        assertEq(reason, bytes("hub: unknown vault"));
        // a cancelled order cannot be run
        vm.prank(owner);
        vault.cancelOrder(splitId);
        _sync();
        assertFalse(_active(_key(address(vault), splitId)));
        (, reason) = _skippedReason(_forge(address(vault), splitId, A_SPLIT, 1, keccak256("x")));
        assertEq(bytes4(reason), PronoiaVault.BadOrder.selector);
    }

    function test_onlySystemReactsAndOnlyOwnerAdmins() public {
        IReactive.LogRecord memory r = _log(block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON10, 0, 0, 0, "", 1);
        vm.expectRevert(abi.encodeWithSelector(AbstractPayer.NotAuthorized.selector, address(this), SYSTEM_ADDR));
        rc.react(r);
        vm.startPrank(stranger);
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        rc.setCron(0);
        vm.expectRevert(PronoiaReactive.NotOwner.selector);
        rc.addHub(1, address(1), address(2), address(3));
        vm.stopPrank();
    }

    // ================================================================== subscriptions

    function test_runtimeTransferSubscriptionOnVaultCreated() public {
        assertTrue(sys.isSubscribed(address(rc), block.chainid, address(hub), IGNORE, IGNORE, IGNORE, IGNORE));
        assertTrue(
            sys.isSubscribed(
                address(rc), block.chainid, address(musd), EventConfig.TRANSFER, IGNORE, uint256(uint160(address(vault))), IGNORE
            ),
            "transfers into the vault"
        );
        uint256 subs = rc.subscriptionCount();
        assertEq(subs, 3, "hub + cron + vault");

        vm.prank(stranger);
        PronoiaVault v2 = hub.createVault();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.recordLogs();
        _relayMatching(logs);
        assertEq(rc.subscriptionCount(), subs + 1);
        assertTrue(
            sys.isSubscribed(
                address(rc), block.chainid, address(musd), EventConfig.TRANSFER, IGNORE, uint256(uint160(address(v2))), IGNORE
            )
        );
        // duplicate delivery of VaultCreated does not subscribe twice
        _relayMatching(logs);
        assertEq(rc.subscriptionCount(), subs + 1);
        // transfers into other addresses are filtered by the subscription
        bytes32[] memory t = new bytes32[](3);
        t[0] = bytes32(EventConfig.TRANSFER);
        t[1] = bytes32(uint256(uint160(address(this))));
        t[2] = bytes32(uint256(uint160(stranger)));
        assertFalse(_matches(block.chainid, address(musd), t));
    }

    function test_setCronSwitchesAndStops() public {
        assertTrue(sys.isSubscribed(address(rc), block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON10, IGNORE, IGNORE, IGNORE));
        uint256 active = sys.activeSubs();
        uint256 subs = rc.subscriptionCount();

        rc.setCron(EventConfig.CRON100);
        assertFalse(sys.isSubscribed(address(rc), block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON10, IGNORE, IGNORE, IGNORE));
        assertTrue(sys.isSubscribed(address(rc), block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON100, IGNORE, IGNORE, IGNORE));
        assertEq(sys.activeSubs(), active);
        assertEq(rc.subscriptionCount(), subs);
        assertEq(rc.cronTopic(), EventConfig.CRON100);

        // an old-cadence tick is ignored even if delivered
        uint256 ticks = rc.ticks();
        _react(_log(block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON10, 0, 0, 0, "", 1));
        assertEq(rc.ticks(), ticks);
        _cron();
        assertEq(rc.ticks(), ticks + 1);

        rc.setCron(0);
        assertFalse(sys.isSubscribed(address(rc), block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON100, IGNORE, IGNORE, IGNORE));
        assertEq(sys.activeSubs(), active - 1, "cron billing stopped");
        assertEq(rc.subscriptionCount(), subs - 1);
        _cron();
        assertEq(rc.ticks(), ticks + 1, "no ticks while stopped");

        // pause/resume keeps the registry consistent with setCron
        rc.setCron(EventConfig.CRON1000);
        rc.pause();
        assertEq(sys.activeSubs(), 0);
        rc.setCron(EventConfig.CRON10); // while paused: registry only
        assertEq(sys.activeSubs(), 0);
        rc.resume();
        assertEq(sys.activeSubs(), active);
        assertTrue(sys.isSubscribed(address(rc), block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON10, IGNORE, IGNORE, IGNORE));
        assertFalse(sys.isSubscribed(address(rc), block.chainid, EventConfig.CRON_SOURCE, EventConfig.CRON1000, IGNORE, IGNORE, IGNORE));
    }

    // ================================================================== BREAKER hardening (stolen owner key)

    function _breaker(uint32 window, uint256 limit) internal returns (uint256 id) {
        id = _setOrder(vault, owner, BREAKER, abi.encode(address(musd), window, limit, guardian));
    }

    function test_breakerOnlyGuardianCancelsAndNoSecondBreaker() public {
        uint256 id = _breaker(1 hours, 1_000e18);
        assertEq(vault.breakerId(), id);

        vm.prank(owner);
        vm.expectRevert(PronoiaVault.NotGuardian.selector);
        vault.cancelOrder(id);
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.BreakerActive.selector);
        vault.setOrder(BREAKER, abi.encode(address(musd), uint32(1), uint256(type(uint128).max), stranger));
        vm.prank(stranger);
        vm.expectRevert(PronoiaVault.NotGuardian.selector);
        vault.cancelOrder(id);

        // the guardian retires it; the mirror follows; then a new breaker can be set
        vm.prank(guardian);
        vault.cancelOrder(id);
        _sync();
        assertEq(vault.breakerId(), 0);
        assertFalse(_active(_key(address(vault), id)));
        musd.mint(address(vault), 5_000e18);
        uint256 cbs = sys.count();
        vm.prank(owner);
        vault.withdraw(musd, 2_000e18, owner);
        _sync();
        assertEq(sys.count(), cbs, "a cancelled breaker never trips");
        address g2 = makeAddr("guardian2");
        uint256 id2 = _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 hours), uint256(100e18), g2));
        assertEq(vault.breakerId(), id2);
        assertEq(vault.guardian(), g2);
    }

    /// @notice A stolen owner key setting DEADMAN{heirs:[thief], silence:0, grace:0} would drain the
    ///         vault without a single `withdraw`, so the breaker would never see an outflow. Orders
    ///         set under a breaker wait one window, which gives the guardian time to freeze.
    function test_thiefDeadmanWaitsReviewWindowAndGuardianFreezes() public {
        musd.mint(address(vault), 5_000e18);
        meth.mint(address(vault), 2e18);
        _breaker(1 hours, 1_000e18);
        address thief = makeAddr("thief");
        uint256 id = _setOrder(vault, owner, DEADMAN, abi.encode(_one(thief), _bps1(), uint32(0), uint32(0)));
        bytes32 key = _key(address(vault), id);
        assertEq(vault.order(id).notBefore, block.timestamp + 1 hours);
        assertEq(_notBefore(key), block.timestamp + 1 hours, "mirror knows the review window");

        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 1);
        _cron();
        vm.warp(block.timestamp + 30 minutes);
        _cron();
        assertEq(sys.count(), cbs, "nothing proposed inside the review window");
        (, bytes memory reason) = _skippedReason(_forge(address(vault), id, A_ARM, 0, 0));
        assertEq(bytes4(reason), PronoiaVault.NotDue.selector, "vault enforces it too");

        // the guardian sees the OrderSet and freezes on sight
        vm.prank(stranger);
        vm.expectRevert(PronoiaVault.NotGuardian.selector);
        vault.guardianFreeze();
        vm.prank(guardian);
        vault.guardianFreeze();
        _sync();
        assertTrue(vault.frozen());
        assertTrue(_frozenMirror(address(vault)), "mirror frozen via OrderExecuted(FREEZE)");
        vm.prank(guardian);
        vm.expectRevert(PronoiaVault.Frozen.selector);
        vault.guardianFreeze();

        // frozen: no new orders, no payouts
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.Frozen.selector);
        vault.setOrder(DEADMAN, abi.encode(_one(thief), _bps1(), uint32(0), uint32(0)));
        vm.warp(block.timestamp + 1 hours);
        _cron(); // ARM is harmless and allowed
        assertGt(vault.order(id).armedAt, 0);
        vm.warp(block.timestamp + 1);
        uint256 cbs2 = sys.count();
        _cron();
        _cron();
        assertEq(sys.count(), cbs2, "no succession proposed while frozen");
        (, reason) = _skippedReason(_forge(address(vault), id, A_SUCCESSION, 0, 0));
        assertEq(bytes4(reason), PronoiaVault.Frozen.selector);
        assertEq(musd.balanceOf(address(vault)), 5_000e18, "nothing left the vault");
        assertEq(meth.balanceOf(address(vault)), 2e18);
        assertEq(musd.balanceOf(thief), 0);
    }

    function test_ordersBeforeBreakerHaveNoReviewWindow() public {
        musd.mint(address(vault), 10_000e18);
        uint256 dca = _setOrder(vault, owner, DCA, _dcaParams(false, 100e18, 3600));
        _breaker(1 hours, 1_000_000e18);
        assertEq(vault.order(dca).notBefore, 0);
        assertEq(_notBefore(_key(address(vault), dca)), 0);
        uint256 cbs = sys.count();
        _cron();
        assertEq(sys.count(), cbs + 1, "pre-existing DCA runs at once");
        assertEq(musd.balanceOf(address(vault)), 9_900e18);
    }

    function test_frozenVaultDoesNotSplitOrDca() public {
        musd.mint(address(vault), 10_000e18);
        address a = makeAddr("rent");
        uint256 splitId = _setOrder(vault, owner, SPLIT, abi.encode(address(musd), _one(a), _bps1()));
        _setOrder(vault, owner, DCA, _dcaParams(false, 100e18, 60));
        _breaker(1 hours, 1_000e18);
        vm.prank(owner);
        vault.withdraw(musd, 1_001e18, owner);
        _sync();
        assertTrue(vault.frozen());
        uint256 cbs = sys.count();
        uint256 bal = musd.balanceOf(address(vault));

        address employer = makeAddr("employer");
        musd.mint(employer, 500e18);
        vm.prank(employer);
        musd.transfer(address(vault), 500e18);
        _sync();
        vm.warp(block.timestamp + 120);
        _cron();
        assertEq(sys.count(), cbs, "frozen mirror: no SPLIT, no DCA");
        assertEq(musd.balanceOf(address(vault)), bal + 500e18);
        (, bytes memory reason) = _skippedReason(_forge(address(vault), splitId, A_SPLIT, 500e18, keccak256("p")));
        assertEq(bytes4(reason), PronoiaVault.Frozen.selector);
        assertEq(musd.balanceOf(a), 0);

        uint256 br = vault.breakerId();
        vm.prank(guardian);
        vault.unfreeze(br);
        _sync();
        vm.warp(block.timestamp + 60);
        _cron();
        assertEq(sys.count(), cbs + 1, "DCA resumes after the guardian unfreezes");
    }

    /// @notice A lost FREEZE callback must not leave the breaker `pending` forever.
    function test_lostFreezeCallbackRetriedOnNextOutflow() public {
        musd.mint(address(vault), 10_000e18);
        uint256 id = _breaker(1 hours, 1_000e18);
        bytes32 key = _key(address(vault), id);
        uint256 cbs = sys.count();
        vm.prank(owner);
        vault.withdraw(musd, 1_100e18, owner);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.recordLogs();
        _relayMatching(logs);
        assertEq(sys.count(), cbs + 1);
        delivered = sys.count(); // the FREEZE callback is lost
        assertTrue(_pending(key));

        vm.warp(block.timestamp + 5 minutes);
        vm.prank(owner);
        vault.withdraw(musd, 1e18, owner);
        _sync();
        assertEq(sys.count(), cbs + 1, "in flight: no duplicate");
        assertFalse(vault.frozen());

        vm.warp(block.timestamp + rc.PENDING_TIMEOUT());
        vm.prank(owner);
        vault.withdraw(musd, 1e18, owner);
        _sync();
        assertEq(sys.count(), cbs + 2, "stale pending: proposed again");
        assertTrue(vault.frozen());
        assertTrue(_frozenMirror(address(vault)));
    }

    // ================================================================== SPLIT edge cases

    /// @notice An mUSD paycheck must not trigger a SPLIT order on mETH (with the mUSD amount).
    function test_splitOnOtherTokenIgnoresStablePaychecks() public {
        meth.mint(address(vault), 100e18);
        address a = makeAddr("ethBucket");
        uint256 id = _setOrder(vault, owner, SPLIT, abi.encode(address(meth), _one(a), _bps1()));
        (,,,,,,,,,,,, address tok,,,,,,) = rc.orderMirror(_key(address(vault), id));
        assertEq(tok, address(meth), "split token mirrored");
        uint256 cbs = sys.count();
        address employer = makeAddr("employer");
        musd.mint(employer, 50e18);
        vm.prank(employer);
        musd.transfer(address(vault), 50e18);
        _sync();
        assertEq(sys.count(), cbs);
        assertEq(meth.balanceOf(a), 0);
        assertEq(meth.balanceOf(address(vault)), 100e18);
    }

    function test_splitPerVaultIsolationAndLatestOrderWins() public {
        address a = makeAddr("a");
        address b = makeAddr("b");
        _setOrder(vault, owner, SPLIT, abi.encode(address(musd), _one(a), _bps1()));
        vm.prank(stranger);
        PronoiaVault v2 = hub.createVault();
        _sync();
        uint16[] memory half = new uint16[](1);
        half[0] = 5_000;
        uint256 id2 = _setOrder(v2, stranger, SPLIT, abi.encode(address(musd), _one(b), half));

        address employer = makeAddr("employer");
        musd.mint(employer, 300e18);
        vm.startPrank(employer);
        musd.transfer(address(vault), 100e18);
        musd.transfer(address(v2), 200e18);
        vm.stopPrank();
        _sync();
        assertEq(musd.balanceOf(a), 100e18);
        assertEq(musd.balanceOf(b), 100e18);
        assertEq(musd.balanceOf(address(v2)), 100e18);

        // v2 replaces its split; only the newest one fires
        address c = makeAddr("c");
        _setOrder(v2, stranger, SPLIT, abi.encode(address(musd), _one(c), _bps1()));
        musd.mint(employer, 10e18);
        vm.prank(employer);
        musd.transfer(address(v2), 10e18);
        _sync();
        assertEq(musd.balanceOf(c), 10e18);
        assertEq(musd.balanceOf(b), 100e18);
        // cancelling the active split stops it
        vm.prank(stranger);
        v2.cancelOrder(id2 + 1);
        _sync();
        uint256 cbs = sys.count();
        musd.mint(employer, 10e18);
        vm.prank(employer);
        musd.transfer(address(v2), 10e18);
        _sync();
        assertEq(sys.count(), cbs, "cancelled split does not fire");
    }

    function test_splitRoundingLosesNoWei() public {
        address[] memory to = new address[](3);
        (to[0], to[1], to[2]) = (makeAddr("x"), makeAddr("y"), makeAddr("z"));
        uint16[] memory bps = new uint16[](3);
        (bps[0], bps[1], bps[2]) = (3333, 3333, 3334);
        _setOrder(vault, owner, SPLIT, abi.encode(address(musd), to, bps));
        address employer = makeAddr("employer");
        musd.mint(employer, 7);
        vm.prank(employer);
        musd.transfer(address(vault), 7);
        _sync();
        assertEq(musd.balanceOf(to[0]) + musd.balanceOf(to[1]) + musd.balanceOf(to[2]) + musd.balanceOf(address(vault)), 7);
        assertEq(musd.balanceOf(to[2]), 2); // 7 * 3334 / 10000
    }

    // ================================================================== DCA edge cases

    function test_dcaSkipBacksOffInsteadOfRetryingEveryTick() public {
        // no balance: the swap reverts, the hub emits OrderSkipped
        uint256 id = _setOrder(vault, owner, DCA, _dcaParams(false, 100e18, 60));
        bytes32 key = _key(address(vault), id);
        uint256 cbs = sys.count();
        vm.recordLogs();
        _cron();
        assertEq(sys.count(), cbs + 1);
        assertTrue(_pending(key), "skip -> backoff");
        assertEq(_pendingAt(key), block.timestamp);

        vm.warp(block.timestamp + 60);
        _cron();
        vm.warp(block.timestamp + 120);
        _cron();
        assertEq(sys.count(), cbs + 1, "no retry inside the backoff");

        musd.mint(address(vault), 1_000e18);
        vm.warp(block.timestamp + rc.PENDING_TIMEOUT());
        _cron();
        assertEq(sys.count(), cbs + 2, "retried after the backoff");
        assertEq(musd.balanceOf(address(vault)), 900e18);
        assertFalse(_pending(key));
    }

    function test_dcaSlippageGuardSkipsAndKeepsFunds() public {
        musd.mint(address(vault), 500_000_000e18);
        // a tranche this large moves the single-range pool far beyond 1% slippage
        _setOrder(vault, owner, DCA, abi.encode(false, uint256(500_000_000e18), uint32(3600), uint16(100)));
        uint256 cbs = sys.count();
        vm.recordLogs();
        bytes32[] memory topics = new bytes32[](1);
        topics[0] = bytes32(rc.cronTopic());
        _react(_log(block.chainid, EventConfig.CRON_SOURCE, uint256(topics[0]), 0, 0, 0, "", 1));
        assertEq(sys.count(), cbs + 1);
        MockSystem.Cb memory c = sys.cb(cbs);
        vm.recordLogs();
        proxy.deliver(c.requester, c.recipient, c.gasLimit, c.payload);
        (bool skipped,) = _skippedReason(vm.getRecordedLogs());
        vm.recordLogs();
        delivered = sys.count();
        assertTrue(skipped, "slippage guard");
        assertEq(musd.balanceOf(address(vault)), 500_000_000e18, "funds untouched");
        assertEq(meth.balanceOf(address(vault)), 0);
    }

    function test_cancelledDcaStopsAndDuplicateOrderSetIgnored() public {
        musd.mint(address(vault), 10_000e18);
        vm.prank(owner);
        uint256 id = vault.setOrder(DCA, _dcaParams(false, 100e18, 60));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        vm.recordLogs();
        _relayMatching(logs);
        _relayMatching(logs); // the network may redeliver
        assertEq(rc.timedCount(), 1, "duplicate OrderSet ignored");
        _cron();
        assertEq(musd.balanceOf(address(vault)), 9_900e18);
        vm.prank(owner);
        vault.cancelOrder(id);
        _sync();
        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 1 days);
        _cron();
        assertEq(sys.count(), cbs, "cancelled DCA is not proposed");
        vm.prank(owner);
        vm.expectRevert(PronoiaVault.BadOrder.selector);
        vault.cancelOrder(id);
    }

    // ================================================================== DEADMAN edge cases

    function test_deadmanAnyOwnerActionResetsSilence() public {
        musd.mint(address(vault), 1_000e18);
        uint256 id = _setOrder(vault, owner, DEADMAN, abi.encode(_one(makeAddr("heir")), _bps1(), uint32(1 days), uint32(1 hours)));
        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 20 hours);
        vm.prank(owner);
        vault.withdraw(musd, 1e18, owner); // a withdrawal is proof of life
        _sync();
        vm.warp(block.timestamp + 20 hours);
        _cron();
        assertEq(sys.count(), cbs, "silence restarted at the withdrawal");
        assertEq(vault.order(id).armedAt, 0);
        vm.warp(block.timestamp + 4 hours);
        _cron();
        assertEq(sys.count(), cbs + 1, "armed after a full silence");
    }

    function test_pingDisarmsEveryDeadman() public {
        address heir = makeAddr("heir");
        uint256 a = _setOrder(vault, owner, DEADMAN, abi.encode(_one(heir), _bps1(), uint32(1 days), uint32(1 hours)));
        uint256 b = _setOrder(vault, owner, DEADMAN, abi.encode(_one(heir), _bps1(), uint32(1 days), uint32(1 hours)));
        vm.warp(block.timestamp + 1 days);
        _cron();
        assertGt(vault.order(a).armedAt, 0);
        assertGt(vault.order(b).armedAt, 0);
        vm.prank(owner);
        vault.ping();
        _sync();
        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 2 hours); // past the grace, before a new silence
        _cron();
        _cron();
        assertEq(sys.count(), cbs, "neither the old nor the latest DEADMAN proposes a void succession");
    }

        function test_deadmanSuccessionWaitsWhileFrozenThenPays() public {
        musd.mint(address(vault), 3_000e18);
        address heir = makeAddr("heir");
        uint256 dm = _setOrder(vault, owner, DEADMAN, abi.encode(_one(heir), _bps1(), uint32(1 hours), uint32(1 hours)));
        uint256 br = _breaker(10 minutes, 100e18);
        vm.warp(block.timestamp + 1 hours);
        _cron();
        assertGt(vault.order(dm).armedAt, 0, "armed");
        vm.prank(guardian);
        vault.guardianFreeze();
        _sync();
        uint256 cbs = sys.count();
        vm.warp(block.timestamp + 2 hours);
        _cron();
        assertEq(sys.count(), cbs, "frozen: succession held");
        vm.prank(guardian);
        vault.unfreeze(br);
        _sync();
        _cron();
        assertEq(sys.count(), cbs + 1);
        assertEq(musd.balanceOf(heir), 3_000e18);
    }

    // ================================================================== validation + lifecycle

    function test_setOrderValidation() public {
        address[] memory five = new address[](5);
        uint16[] memory fiveBps = new uint16[](5);
        for (uint256 i; i < 5; ++i) {
            five[i] = address(uint160(0x5000 + i));
            fiveBps[i] = 100;
        }
        uint16[] memory over = new uint16[](1);
        over[0] = 10_001;
        uint16[] memory two = new uint16[](2);
        vm.startPrank(owner);
        vm.expectRevert(bytes("vault: shares"));
        vault.setOrder(SPLIT, abi.encode(address(musd), five, fiveBps));
        vm.expectRevert(bytes("vault: shares"));
        vault.setOrder(SPLIT, abi.encode(address(musd), _one(stranger), two));
        vm.expectRevert(bytes("vault: bps"));
        vault.setOrder(SPLIT, abi.encode(address(musd), _one(stranger), over));
        vm.expectRevert(bytes("vault: token"));
        vault.setOrder(SPLIT, abi.encode(stranger, _one(stranger), _bps1()));
        vm.expectRevert(bytes("vault: shares"));
        vault.setOrder(DEADMAN, abi.encode(new address[](0), new uint16[](0), uint32(1), uint32(1)));
        vm.expectRevert(bytes("vault: dca"));
        vault.setOrder(DCA, abi.encode(false, uint256(0), uint32(60), uint16(100)));
        vm.expectRevert(bytes("vault: dca"));
        vault.setOrder(DCA, abi.encode(false, uint256(1), uint32(0), uint16(100)));
        vm.expectRevert(bytes("vault: dca"));
        vault.setOrder(DCA, abi.encode(false, uint256(1), uint32(60), uint16(5001)));
        vm.expectRevert(bytes("vault: breaker"));
        vault.setOrder(BREAKER, abi.encode(address(musd), uint32(60), uint256(1), owner));
        vm.expectRevert(bytes("vault: breaker"));
        vault.setOrder(BREAKER, abi.encode(address(musd), uint32(60), uint256(1), address(0)));
        vm.expectRevert(bytes("vault: breaker"));
        vault.setOrder(BREAKER, abi.encode(address(musd), uint32(0), uint256(1), guardian));
        vm.expectRevert(bytes("vault: breaker"));
        vault.setOrder(BREAKER, abi.encode(stranger, uint32(60), uint256(1), guardian));
        vm.expectRevert(bytes("vault: breaker"));
        vault.setOrder(BREAKER, abi.encode(address(musd), uint32(60), uint256(0), guardian));
        vm.expectRevert(PronoiaVault.BadOrder.selector);
        vault.setOrder(99, "");
        vm.stopPrank();
        assertEq(vault.orderCount(), 0);
    }

    function test_hubBookkeepingAndOwnerPing() public {
        assertEq(hub.vaultCount(), 1);
        assertTrue(hub.isVault(address(vault)));
        assertEq(hub.vaultOf(owner), address(vault));
        assertEq(vault.owner(), owner);
        assertEq(address(vault.hub()), address(hub));
        assertEq(address(vault.token0()), address(pool.token0()));
        (uint32 h, uint64 lp,,,,,,,) = rc.vaultMirror(_vk(address(vault)));
        assertEq(h, 1);
        assertEq(lp, block.timestamp);
        vm.warp(block.timestamp + 123);
        vm.prank(owner);
        vault.ping();
        _sync();
        (, lp,,,,,,,) = rc.vaultMirror(_vk(address(vault)));
        assertEq(lp, block.timestamp, "Ping mirrored");
        assertEq(vault.lastPing(), block.timestamp);
        // logs from an unknown emitter that look like hub logs are ignored
        _react(_log(block.chainid, stranger, EventConfig.ORDER_SET, uint256(uint160(address(vault))), 9, 0, abi.encode(uint8(0), abi.encode(false, uint256(1), uint32(1), uint16(1))), 3));
        assertEq(rc.timedCount(), 0);
    }

    function test_pauseStopsAndResumeRestores() public {
        musd.mint(address(vault), 1_000e18);
        _setOrder(vault, owner, DCA, _dcaParams(false, 100e18, 60));
        rc.pause();
        assertTrue(rc.paused());
        assertEq(sys.activeSubs(), 0);
        uint256 cbs = sys.count();
        uint256 ticks = rc.ticks();
        _cron();
        assertEq(rc.ticks(), ticks, "no ticks while paused");
        assertEq(sys.count(), cbs);
        vm.expectRevert(PronoiaReactive.AlreadyPaused.selector);
        rc.pause();
        rc.resume();
        assertEq(sys.activeSubs(), rc.subscriptionCount());
        _cron();
        assertEq(sys.count(), cbs + 1);
        vm.expectRevert(PronoiaReactive.NotPaused.selector);
        rc.resume();
    }

    function test_addHubDuplicateRejected() public {
        vm.expectRevert(bytes("orders: dup"));
        rc.addHub(block.chainid, address(hub), address(musd), address(pool));
        assertEq(rc.hubCount(), 1);
    }

    // ================================================================== callback gas

    /// @notice Every hub.run callback, in its worst realistic shape and with cold storage, fits the
    ///         gas limit the RC requests minus what the proxy withholds (80k extra + 50k charge).
    function test_callbackGasFitsLimits() public {
        // worst shapes: 4 fresh SPLIT recipients, 4 fresh heirs x (2 tokens + ETH), a full outflow ring
        musd.mint(address(vault), 100_000e18);
        meth.mint(address(vault), 100e18);
        vm.deal(address(vault), 1 ether);
        address[] memory to = new address[](4);
        uint16[] memory bps = new uint16[](4);
        for (uint256 i; i < 4; ++i) {
            to[i] = address(uint160(0xC0FFEE00 + i));
            bps[i] = 2500;
        }
        _setOrder(vault, owner, SPLIT, abi.encode(address(musd), to, bps));
        _setOrder(vault, owner, DCA, _dcaParams(false, 1_000e18, 3600));

        address emp = makeAddr("employer");
        musd.mint(emp, 4_000e18);
        vm.prank(emp);
        musd.transfer(address(vault), 4_000e18);
        _sync();
        assertEq(musd.balanceOf(to[3]), 1_000e18, "split landed");

        _cron(); // DCA
        assertGt(meth.balanceOf(address(vault)), 100e18, "DCA landed");

        _setOrder(vault, owner, BREAKER, abi.encode(address(musd), uint32(1 days), uint256(1_000e18), guardian));
        for (uint256 i; i < 15; ++i) {
            vm.prank(owner);
            vault.withdraw(musd, 60e18, owner);
        }
        _sync();
        assertFalse(vault.frozen());
        vm.prank(owner);
        vault.withdraw(musd, 200e18, owner); // 16th entry trips it
        _sync();
        assertTrue(vault.frozen(), "freeze landed");
        uint256 br = vault.breakerId();
        vm.prank(guardian);
        vault.unfreeze(br);
        _sync();

        (uint256 dmId, address[] memory heirs) = _deadman(4);
        vm.warp(block.timestamp + 1 days);
        _cron(); // ARM
        assertEq(vault.order(dmId).armedAt, block.timestamp, "arm landed");
        vm.warp(block.timestamp + 1 days);
        _cron(); // SUCCESSION
        assertFalse(vault.order(dmId).active, "succession landed");
        assertGt(meth.balanceOf(heirs[3]), 0);
        assertGt(musd.balanceOf(heirs[3]), 0);
        assertEq(heirs[3].balance, 0.25 ether);

        emit log_named_uint("hub.run DCA gas", cbGas[A_DCA]);
        emit log_named_uint("hub.run SPLIT(4) gas", cbGas[A_SPLIT]);
        emit log_named_uint("hub.run ARM gas", cbGas[A_ARM]);
        emit log_named_uint("hub.run SUCCESSION(4 heirs x 3 assets) gas", cbGas[A_SUCCESSION]);
        emit log_named_uint("hub.run FREEZE(ring 16) gas", cbGas[A_FREEZE]);
        emit log_named_uint("react() max gas in this flow", reactGasMax);
        assertLt(cbGas[A_DCA], rc.GAS_DCA() - 130_000);
        assertLt(cbGas[A_SPLIT], rc.GAS_SPLIT() - 130_000);
        assertLt(cbGas[A_ARM], rc.GAS_ARM_FREEZE() - 130_000);
        assertLt(cbGas[A_SUCCESSION], rc.GAS_SUCCESSION() - 130_000);
        assertLt(cbGas[A_FREEZE], rc.GAS_ARM_FREEZE() - 130_000);
        assertLt(reactGasMax, 900_000);
    }
}
