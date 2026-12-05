// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, Vm } from "forge-std/Test.sol";
import { IReactive } from "@reactive/src/interfaces/IReactive.sol";
import { ISystemContract } from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Stand-in for Reactive Network's system contract at 0x8888...: records subscriptions
///         and callback requests so tests can assert on them and deliver them.
contract MockSystem {
    struct Cb {
        address requester;
        uint256 chainId;
        address recipient;
        uint64 gasLimit;
        bytes payload;
    }

    mapping(bytes32 => uint256) public subs; // keccak(sender, criteria) => count
    uint256 public activeSubs;
    Cb[] internal _cbs;

    function subscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        subs[keccak256(abi.encode(msg.sender, c, a, t0, t1, t2, t3))] += 1;
        activeSubs += 1;
    }

    function unsubscribe(uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3) external {
        bytes32 k = keccak256(abi.encode(msg.sender, c, a, t0, t1, t2, t3));
        require(subs[k] > 0, "no such sub");
        subs[k] -= 1;
        activeSubs -= 1;
    }

    /// @dev Storing payloads costs far more than the real system contract (which only emits
    ///      CallbackRequest); that cost is tallied in transient storage so gas tests can subtract it.
    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 memory cfg) external {
        uint256 g = gasleft();
        _cbs.push(Cb(msg.sender, cfg.chainId, cfg.recipient, cfg.gasLimit, cfg.payload));
        uint256 used = g - gasleft();
        assembly {
            tstore(0x6d6f636b, add(tload(0x6d6f636b), used))
        }
    }

    function mockGas() external view returns (uint256 v) {
        assembly {
            v := tload(0x6d6f636b)
        }
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function depositTo(address) external payable { }

    receive() external payable { }

    function count() external view returns (uint256) {
        return _cbs.length;
    }

    function cb(uint256 i) external view returns (Cb memory) {
        return _cbs[i];
    }

    function isSubscribed(address rc, uint256 c, address a, uint256 t0, uint256 t1, uint256 t2, uint256 t3)
        external
        view
        returns (bool)
    {
        return subs[keccak256(abi.encode(rc, c, a, t0, t1, t2, t3))] > 0;
    }
}

/// @notice Stand-in for a destination-chain callback proxy: overwrites the payload's first
///         argument with the requesting reactive contract's address, then calls the recipient.
contract MockProxy {
    event CallbackFailure(address recipient, bytes reason);

    function deliver(address rc, address recipient, uint64 gasLimit, bytes memory payload)
        external
        returns (bool ok, uint256 gasUsed)
    {
        assembly {
            // payload layout: [len][selector(4)][arg0(32)]...; arg0 starts at +36
            mstore(add(payload, 36), rc)
        }
        uint256 g = gasleft();
        // the real proxy withholds _extraGas (80k) + _maxChargeGas (50k) from the limit
        uint256 forward = gasLimit > 130_000 ? gasLimit - 130_000 : 0;
        bytes memory ret;
        (ok, ret) = recipient.call{ gas: forward }(payload);
        gasUsed = g - gasleft();
        if (!ok) emit CallbackFailure(recipient, ret);
    }

    function debt(address) external pure returns (uint256) {
        return 0;
    }

    function depositTo(address) external payable { }

    receive() external payable { }
}

/// @notice Base test with the system contract etched at its real address.
abstract contract ReactiveHarness is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    MockSystem internal sys;
    MockProxy internal proxy;
    uint256 internal delivered; // callbacks already delivered by deliverAll()
    uint256 internal fakeTx = 0x1000;

    function _setUpReactive() internal {
        MockSystem impl = new MockSystem();
        vm.etch(SYSTEM_ADDR, address(impl).code);
        sys = MockSystem(payable(SYSTEM_ADDR));
        proxy = new MockProxy();
    }

    function _log(
        uint256 chainId,
        address emitter,
        uint256 t0,
        uint256 t1,
        uint256 t2,
        uint256 t3,
        bytes memory data,
        uint256 opCode
    ) internal returns (IReactive.LogRecord memory r) {
        r = IReactive.LogRecord({
            chainId: chainId,
            contractAddress: emitter,
            topic0: t0,
            topic1: t1,
            topic2: t2,
            topic3: t3,
            data: data,
            blockNumber: block.number,
            opCode: opCode,
            blockHash: uint256(blockhash(block.number - 1)),
            txHash: ++fakeTx,
            logIndex: 0
        });
    }

    /// @notice Relays every log `emitter` produced in `logs` to `rc` (as the system contract).
    function _relay(address rc, Vm.Log[] memory logs, address emitter) internal returns (uint256 gasMax) {
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].emitter != emitter) continue;
            Vm.Log memory l = logs[i];
            uint256 n = l.topics.length;
            IReactive.LogRecord memory r = _log(
                block.chainid,
                l.emitter,
                n > 0 ? uint256(l.topics[0]) : 0,
                n > 1 ? uint256(l.topics[1]) : 0,
                n > 2 ? uint256(l.topics[2]) : 0,
                n > 3 ? uint256(l.topics[3]) : 0,
                l.data,
                n
            );
            uint256 m0 = sys.mockGas();
            uint256 g = gasleft();
            vm.prank(SYSTEM_ADDR);
            IReactive(payable(rc)).react(r);
            uint256 used = g - gasleft() - (sys.mockGas() - m0); // minus the mock's own storage writes
            if (used > gasMax) gasMax = used;
        }
    }

    /// @notice Delivers every not-yet-delivered callback through the mock proxy.
    function _deliverAll() internal returns (uint256 n, uint256 gasMax) {
        uint256 total = sys.count();
        for (; delivered < total; ++delivered) {
            MockSystem.Cb memory c = sys.cb(delivered);
            (bool ok, uint256 used) = proxy.deliver(c.requester, c.recipient, c.gasLimit, c.payload);
            require(ok, "callback failed");
            if (used > gasMax) gasMax = used;
            ++n;
        }
    }
}
