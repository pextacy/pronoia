// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";

interface IDeposit {
    function depositTo(address) external payable;
    function debt(address) external view returns (uint256);
}

/// @notice Top-ups. On Reactive: system-contract reserves for both RCs. On a destination: the
///         callback proxy's reserves for the executor, the hub and the regime oracle.
///         depositTo settles debt first.
///         forge script script/Fund.s.sol --sig "reactive(uint256)" 5000000000000000000 --rpc-url lasna ...
///         forge script script/Fund.s.sol --sig "destination(uint256)" 5000000000000000 --rpc-url base_sepolia ...
contract Fund is Base {
    address internal constant SYSTEM = 0x8888888888888888888888888888888888888888;

    function reactive(uint256 each) external {
        address[2] memory rcs = [_addr(LASNA, "reflex"), _addr(LASNA, "orders")];
        vm.startBroadcast();
        for (uint256 i; i < 2; ++i) IDeposit(SYSTEM).depositTo{ value: each }(rcs[i]);
        vm.stopBroadcast();
    }

    function destination(uint256 each) external {
        uint256 c = block.chainid;
        IDeposit proxy = IDeposit(_proxy(c));
        address[3] memory cbs = [_addr(c, "executor"), _addr(c, "hub"), _addr(c, "oracle")];
        vm.startBroadcast();
        for (uint256 i; i < 3; ++i) proxy.depositTo{ value: each }(cbs[i]);
        vm.stopBroadcast();
    }
}
