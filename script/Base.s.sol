// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Script, console2 } from "forge-std/Script.sol";

/// @notice Shared helpers: deployment book-keeping in config/deployments/<chainId>.json and
///         the non-secret constants from config/*.json. No .env files: everything is either a
///         committed JSON value or a script argument; keys come from the Foundry keystore.
abstract contract Base is Script {
    uint256 internal constant LASNA = 5318007;
    uint256 internal constant UNICHAIN_SEPOLIA = 1301;
    uint256 internal constant BASE_SEPOLIA = 84532;

    function _deploymentsPath(uint256 chainId) internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/config/deployments/", vm.toString(chainId), ".json");
    }

    function _addr(uint256 chainId, string memory key) internal view returns (address) {
        string memory json = vm.readFile(_deploymentsPath(chainId));
        return vm.parseJsonAddress(json, string.concat(".", key));
    }

    function _proxy(uint256 chainId) internal view returns (address) {
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/config/proxies.json"));
        return vm.parseJsonAddress(json, string.concat(".", vm.toString(chainId)));
    }

    function _blockTimeMs(uint256 chainId) internal pure returns (uint32) {
        if (chainId == UNICHAIN_SEPOLIA) return 1000;
        if (chainId == BASE_SEPOLIA) return 2000;
        revert("unknown chain");
    }

    function _log(string memory k, address a) internal pure {
        console2.log(k, a);
    }
}
