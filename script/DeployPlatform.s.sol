// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { PronoiaRegistry } from "../src/registry/PronoiaRegistry.sol";
import { PronoiaLens } from "../src/core/PronoiaLens.sol";
import { ModelCard } from "../src/nous/ModelCard.sol";

/// @notice Last step, on each chain (Lasna, Unichain Sepolia, Base Sepolia), after the module
///         deployments: deploys PronoiaRegistry, PronoiaLens and the Nous ModelCard, then
///         registers every address found in config/deployments/{<cid>,sentinel-<cid>,alerts-<cid>}.json.
///         Writes config/deployments/platform-<cid>.json.
///         forge script script/DeployPlatform.s.sol --rpc-url lasna --account pronoia --broadcast
contract DeployPlatform is Base {
    struct Item {
        string file;
        string key;
        bytes32 name;
        uint8 module;
    }

    function run() external {
        uint256 cid = block.chainid;
        require(cid == LASNA || cid == UNICHAIN_SEPOLIA || cid == BASE_SEPOLIA, "platform: chain");
        ModelCard.Metrics memory m = _metrics();
        string memory metricsJson = vm.readFile(string.concat(vm.projectRoot(), "/ml/metrics.json"));

        vm.startBroadcast();
        PronoiaRegistry reg = new PronoiaRegistry();
        PronoiaLens lens = new PronoiaLens();
        ModelCard card = new ModelCard(
            m,
            "Uniswap v3 USDC/WETH 0.05% (Ethereum mainnet), 96,071 swaps",
            vm.parseJsonString(metricsJson, ".label_rules.TOXIC")
        );
        reg.register("PronoiaRegistry", address(reg), reg.CORE(), uint64(block.number), 0, address(0), "this registry");
        reg.register("PronoiaLens", address(lens), reg.CORE(), uint64(block.number), 0, address(0), "batch reads");
        reg.register("ModelCard", address(card), reg.NOUS(), uint64(block.number), 0, address(0), "Nous metadata");
        Item[] memory items = _items(cid);
        for (uint256 i; i < items.length; ++i) {
            address a = _tryAddr(items[i].file, items[i].key);
            if (a == address(0) || reg.indexOfAddress(a) != 0) continue;
            reg.register(items[i].name, a, items[i].module, 0, cid == LASNA ? 0 : uint32(LASNA), address(0), items[i].key);
        }
        vm.stopBroadcast();

        string memory o = "platform";
        vm.serializeAddress(o, "registry", address(reg));
        vm.serializeAddress(o, "lens", address(lens));
        string memory json = vm.serializeAddress(o, "modelCard", address(card));
        vm.writeJson(json, string.concat(vm.projectRoot(), "/config/deployments/platform-", vm.toString(cid), ".json"));
        _log("registry", address(reg));
        _log("lens", address(lens));
        _log("modelCard", address(card));
    }

    function _items(uint256 cid) internal view returns (Item[] memory it) {
        string memory core = string.concat(vm.projectRoot(), "/config/deployments/", vm.toString(cid), ".json");
        string memory sen = string.concat(vm.projectRoot(), "/config/deployments/sentinel-", vm.toString(cid), ".json");
        string memory alr = string.concat(vm.projectRoot(), "/config/deployments/alerts-", vm.toString(cid), ".json");
        if (cid == LASNA) {
            it = new Item[](4);
            it[0] = Item(core, "reflex", "ReflexReactive", 1);
            it[1] = Item(core, "orders", "OrdersReactive", 3);
            it[2] = Item(sen, "sentinel", "SentinelReactive", 4);
            it[3] = Item(alr, "alerts", "AlertsReactive", 5);
            return it;
        }
        it = new Item[](13);
        it[0] = Item(core, "pool", "PronoiaPool", 6);
        it[1] = Item(core, "mETH", "MockETH", 6);
        it[2] = Item(core, "mUSD", "MockUSD", 6);
        it[3] = Item(core, "ledger", "LatencyLedger", 1);
        it[4] = Item(core, "lender", "MockLender", 6);
        it[5] = Item(core, "executor", "ReflexExecutor", 1);
        it[6] = Item(core, "hub", "VaultHub", 3);
        it[7] = Item(core, "oracle", "RegimeOracle", 2);
        it[8] = Item(core, "feePolicy", "NousFeePolicy", 2);
        it[9] = Item(sen, "threatFeed", "ThreatFeed", 4);
        it[10] = Item(sen, "guardedAllowance", "GuardedAllowance", 4);
        it[11] = Item(alr, "book", "AlertBook", 5);
        it[12] = Item(core, "proxy", "CallbackProxy", 0);
    }

    function _tryAddr(string memory file, string memory key) internal view returns (address) {
        try vm.readFile(file) returns (string memory json) {
            string memory k = string.concat(".", key);
            if (!vm.keyExistsJson(json, k)) return address(0);
            return vm.parseJsonAddress(json, k);
        } catch {
            return address(0);
        }
    }

    /// @dev ml/metrics.json -> basis points.
    function _metrics() internal view returns (ModelCard.Metrics memory m) {
        string memory j = vm.readFile(string.concat(vm.projectRoot(), "/ml/metrics.json"));
        m.samples = uint32(vm.parseJsonUint(j, ".samples"));
        m.testAccuracyBps = _bps(vm.parseJsonString(j, ".int_test_accuracy"));
        m.balancedAccuracyBps = _bps(vm.parseJsonString(j, ".int_test_balanced_accuracy"));
        m.macroF1Bps = _bps(vm.parseJsonString(j, ".int_test_macro_f1"));
        m.majorityBaselineBps = _bps(vm.parseJsonString(j, ".majority_class_baseline"));
        m.intFloatAgreementBps = _bps(vm.parseJsonString(j, ".int_vs_float_agreement"));
        for (uint256 r; r < 3; ++r) {
            uint256[] memory row = vm.parseJsonUintArray(j, string.concat(".confusion_test_int[", vm.toString(r), "]"));
            for (uint256 c; c < 3; ++c) m.confusion[r * 3 + c] = uint32(row[c]);
        }
    }

    /// @dev "0.7712382009994447" -> 7712. JSON floats are read back as strings.
    function _bps(string memory dec) internal pure returns (uint16) {
        bytes memory b = bytes(dec);
        uint256 v;
        uint256 digits;
        bool frac;
        for (uint256 i; i < b.length && digits < 4; ++i) {
            if (b[i] == ".") {
                frac = true;
                continue;
            }
            if (!frac) continue;
            v = v * 10 + (uint8(b[i]) - 48);
            ++digits;
        }
        while (digits < 4) {
            v *= 10;
            ++digits;
        }
        return uint16(v);
    }
}
