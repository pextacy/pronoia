// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { AlertBook } from "../src/alerts/AlertBook.sol";
import { AlertsReactive } from "../src/alerts/AlertsReactive.sol";

/// @notice Alerts, deployed after the core contracts. Addresses go to
///         config/deployments/alerts-<chainId>.json so the core deployment files stay untouched.
///         1. Lasna: AlertsReactive, funded in the constructor (testnet only).
///            forge script script/DeployAlerts.s.sol --sig "deployReactive(uint256)" 5000000000000000000 \
///              --rpc-url lasna --account pronoia --broadcast
///         2. Each destination: AlertBook on the chain's PronoiaPool, bound to AlertsReactive.
///            forge script script/DeployAlerts.s.sol --sig "deployBook(uint256)" 10000000000000000 \
///              --rpc-url unichain_sepolia --account pronoia --broadcast
///         3. Lasna: register both books (pool and RegimeOracle from the core deployment files).
///            forge script script/DeployAlerts.s.sol --sig "wire()" --rpc-url lasna --account pronoia --broadcast
contract DeployAlerts is Base {
    function deployReactive(uint256 fund) external {
        require(block.chainid == LASNA, "Lasna testnet only");
        vm.startBroadcast();
        AlertsReactive rc = new AlertsReactive{ value: fund }();
        rc.setFundingFloor(1 ether);
        vm.stopBroadcast();
        string memory o = "alertsRn";
        vm.serializeUint(o, "startBlock", block.number);
        string memory json = vm.serializeAddress(o, "alerts", address(rc));
        vm.writeJson(json, _alertsPath(block.chainid));
        _log("AlertsReactive", address(rc));
    }

    function deployBook(uint256 fundCallbacks) external {
        uint256 cid = block.chainid;
        require(cid == UNICHAIN_SEPOLIA || cid == BASE_SEPOLIA, "destination testnets only");
        address rc = _alertsAddr(LASNA, "alerts");
        IPayable proxy = IPayable(payable(_proxy(cid)));
        PronoiaPool pool = PronoiaPool(_addr(cid, "pool"));
        vm.startBroadcast();
        AlertBook book = new AlertBook{ value: fundCallbacks }(proxy, rc, pool);
        vm.stopBroadcast();
        string memory o = "alertsDst";
        vm.serializeUint(o, "startBlock", block.number);
        string memory json = vm.serializeAddress(o, "book", address(book));
        vm.writeJson(json, _alertsPath(cid));
        _log("AlertBook", address(book));
    }

    function wire() external {
        require(block.chainid == LASNA, "Lasna testnet only");
        AlertsReactive rc = AlertsReactive(payable(_alertsAddr(LASNA, "alerts")));
        uint256[2] memory chains = [UNICHAIN_SEPOLIA, BASE_SEPOLIA];
        vm.startBroadcast();
        for (uint256 i; i < chains.length; ++i) {
            uint256 cid = chains[i];
            rc.addBook(cid, _alertsAddr(cid, "book"), _addr(cid, "pool"), _addr(cid, "oracle"));
        }
        vm.stopBroadcast();
    }

    function _alertsPath(uint256 chainId) internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/config/deployments/alerts-", vm.toString(chainId), ".json");
    }

    function _alertsAddr(uint256 chainId, string memory key) internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile(_alertsPath(chainId)), string.concat(".", key));
    }
}
