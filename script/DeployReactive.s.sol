// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { ReflexReactive } from "../src/reflex/ReflexReactive.sol";
import { OrdersReactive } from "../src/orders/OrdersReactive.sol";

/// @notice Step 1 (Reactive Lasna): deploy both reactive contracts, funded in the constructor,
///         with a 2 lREACT low-balance warning (`FundingLow`). Testnet only: mainnet (1597) is
///         refused here on purpose.
///         forge script script/DeployReactive.s.sol --sig "run(uint256)" 20000000000000000000 \
///           --rpc-url lasna --account pronoia --broadcast
contract DeployReactive is Base {
    function run(uint256 fundEach) external {
        require(block.chainid == LASNA, "Lasna testnet only");
        vm.startBroadcast();
        ReflexReactive reflex = new ReflexReactive{ value: fundEach }();
        OrdersReactive orders = new OrdersReactive{ value: fundEach }(address(reflex));
        reflex.setFundingFloor(2 ether);
        orders.setFundingFloor(2 ether);
        vm.stopBroadcast();
        string memory o = "rn";
        vm.serializeUint(o, "startBlock", block.number);
        vm.serializeAddress(o, "deployer", msg.sender);
        vm.serializeAddress(o, "reflex", address(reflex));
        string memory json = vm.serializeAddress(o, "orders", address(orders));
        vm.writeJson(json, _deploymentsPath(block.chainid));
        _log("ReflexReactive", address(reflex));
        _log("OrdersReactive", address(orders));
    }
}
