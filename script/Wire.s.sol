// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { ReflexReactive } from "../src/reflex/ReflexReactive.sol";
import { OrdersReactive } from "../src/orders/OrdersReactive.sol";

/// @notice Step 3 (Reactive Lasna): register each destination market / hub on the reactive
///         contracts (this creates the subscriptions), point each market's regime pushes at
///         that chain's RegimeOracle, and pick the cron cadence.
///         forge script script/Wire.s.sol --sig "run(uint256[],uint256)" "[1301,84532]" <cronTopic> \
///           --rpc-url lasna --account pronoia --broadcast
contract Wire is Base {
    function run(uint256[] calldata chains, uint256 cronTopic) external {
        ReflexReactive reflex = ReflexReactive(payable(_addr(LASNA, "reflex")));
        OrdersReactive orders = OrdersReactive(payable(_addr(LASNA, "orders")));
        vm.startBroadcast();
        for (uint256 i; i < chains.length; ++i) {
            uint256 c = chains[i];
            uint256 m = reflex.marketCount();
            reflex.addMarket(c, _addr(c, "pool"), _addr(c, "executor"), _blockTimeMs(c));
            reflex.setOracle(m, _addr(c, "oracle"));
            orders.addHub(c, _addr(c, "hub"), _addr(c, "mUSD"), _addr(c, "pool"));
        }
        if (cronTopic != 0) orders.setCron(cronTopic);
        vm.stopBroadcast();
    }

    /// @notice Switch the cron cadence later (Cron10 for the demo, Cron1000 for judging).
    function setCron(uint256 cronTopic) external {
        OrdersReactive orders = OrdersReactive(payable(_addr(LASNA, "orders")));
        vm.startBroadcast();
        orders.setCron(cronTopic);
        vm.stopBroadcast();
    }
}
