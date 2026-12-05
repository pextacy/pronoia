// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { SentinelReactive } from "../src/sentinel/SentinelReactive.sol";
import { ThreatFeed } from "../src/sentinel/ThreatFeed.sol";
import { GuardedAllowance } from "../src/sentinel/GuardedAllowance.sol";

/// @notice Sentinel deployment, testnet only, in three steps. Addresses go to
///         config/deployments/sentinel-<chainId>.json, kept apart from the main <chainId>.json
///         so the main runbook is not affected. Nothing secret is written; the key comes from the
///         Foundry keystore at run time (--account).
///         1. Lasna:
///         forge script script/DeploySentinel.s.sol --sig "reactive(uint256)" 5000000000000000000 \
///           --rpc-url lasna --account pronoia --broadcast
///         2. Each destination (Unichain Sepolia, Base Sepolia); the deployer becomes feed curator:
///         forge script script/DeploySentinel.s.sol --sig "destination(uint256)" 10000000000000000 \
///           --rpc-url unichain_sepolia --account pronoia --broadcast
///         3. Lasna again, register every feed and guard:
///         forge script script/DeploySentinel.s.sol --sig "wire(uint256[])" "[1301,84532]" \
///           --rpc-url lasna --account pronoia --broadcast
contract DeploySentinel is Base {
    /// @notice Step 1: SentinelReactive on Lasna, funded with `fund` lREACT.
    function reactive(uint256 fund) external {
        require(block.chainid == LASNA, "Lasna testnet only");
        vm.startBroadcast();
        SentinelReactive sentinel = new SentinelReactive{ value: fund }();
        vm.stopBroadcast();
        string memory o = "sentinelRn";
        vm.serializeUint(o, "startBlock", block.number);
        string memory json = vm.serializeAddress(o, "sentinel", address(sentinel));
        vm.writeJson(json, _sentinelPath(block.chainid));
        _log("SentinelReactive", address(sentinel));
    }

    /// @notice Step 2: ThreatFeed and GuardedAllowance on this destination chain. The guard is
    ///         bound to the SentinelReactive from step 1 and funded with `fundCallbacks`.
    function destination(uint256 fundCallbacks) external {
        uint256 cid = block.chainid;
        require(cid == UNICHAIN_SEPOLIA || cid == BASE_SEPOLIA, "testnet destinations only");
        address sentinel = _sentinelAddr(LASNA, "sentinel");
        IPayable proxy = IPayable(payable(_proxy(cid)));
        vm.startBroadcast();
        ThreatFeed feed = new ThreatFeed();
        feed.setCurator(msg.sender, true);
        GuardedAllowance guard = new GuardedAllowance{ value: fundCallbacks }(proxy, sentinel);
        vm.stopBroadcast();
        string memory o = "sentinelDst";
        vm.serializeUint(o, "startBlock", block.number);
        vm.serializeAddress(o, "proxy", address(proxy));
        vm.serializeAddress(o, "threatFeed", address(feed));
        string memory json = vm.serializeAddress(o, "guardedAllowance", address(guard));
        vm.writeJson(json, _sentinelPath(cid));
        _log("ThreatFeed", address(feed));
        _log("GuardedAllowance", address(guard));
    }

    /// @notice Step 3: register the feed and guard of every chain in `chains` (creates the
    ///         subscriptions). Every guard then receives blocks caused by any feed.
    function wire(uint256[] calldata chains) external {
        require(block.chainid == LASNA, "Lasna testnet only");
        SentinelReactive sentinel = SentinelReactive(payable(_sentinelAddr(LASNA, "sentinel")));
        vm.startBroadcast();
        for (uint256 i; i < chains.length; ++i) {
            uint256 c = chains[i];
            sentinel.addFeed(c, _sentinelAddr(c, "threatFeed"));
            sentinel.addGuard(c, _sentinelAddr(c, "guardedAllowance"));
        }
        vm.stopBroadcast();
    }

    function _sentinelPath(uint256 chainId) internal view returns (string memory) {
        return string.concat(vm.projectRoot(), "/config/deployments/sentinel-", vm.toString(chainId), ".json");
    }

    function _sentinelAddr(uint256 chainId, string memory key) internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile(_sentinelPath(chainId)), string.concat(".", key));
    }
}
