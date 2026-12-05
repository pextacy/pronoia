// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test, console2 } from "forge-std/Test.sol";
import { Features } from "../src/nous/Features.sol";
import { Nous } from "../src/nous/Nous.sol";
import { Weights } from "../src/nous/Weights.sol";

/// @notice Holds one Features.State and runs the exact on-chain pipeline: step -> classify -> vote.
contract NousHarness {
    // Keyed like ReflexReactive (a constant-slot State trips via_ir "stack too deep" in step).
    mapping(uint256 => Features.State) internal states;
    uint256 internal cur;

    function reset() external {
        cur++;
    }

    struct Swap {
        int256 tick;
        uint256 size;
        uint256 liq;
        uint256 blockNumber;
        uint256 blockTimeMs;
    }

    function step(Swap calldata w) external returns (int256[8] memory x, bool ok) {
        (x, ok) = Features.step(states[cur], w.tick, w.size, w.liq, w.blockNumber, w.blockTimeMs);
    }

    function classifyAndVote(int256[8] memory x) external returns (uint8 cls, int256[3] memory logits, uint8 regime) {
        (cls, logits) = Nous.classify(x);
        regime = Features.vote(states[cur], cls);
    }

    function currentRegime() external view returns (uint8) {
        return states[cur].regime;
    }

    /// @return gasUsed gas of Features.step alone (state already initialised by the caller)
    function stepGas(Swap calldata w) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        (, bool ok) = Features.step(states[cur], w.tick, w.size, w.liq, w.blockNumber, w.blockTimeMs);
        gasUsed = g - gasleft();
        require(ok, "not initialised");
    }

    function classifyGas(int256[8] memory x) external view returns (uint256 gasUsed, uint8 cls) {
        uint256 g = gasleft();
        (cls,) = Nous.classify(x);
        gasUsed = g - gasleft();
    }

    function classify(int256[8] memory x) external pure returns (uint8 cls, int256[3] memory logits) {
        return Nous.classify(x);
    }
}

/// @notice Invariant I5: Nous.sol + Features.sol are bit-exact with ml/nous_int.py (ml/golden.json).
contract NousParityTest is Test {
    string json;
    NousHarness h;

    function setUp() public {
        json = vm.readFile(string.concat(vm.projectRoot(), "/ml/golden.json"));
        h = new NousHarness();
    }

    function _idx(string memory base, uint256 i, string memory key) internal pure returns (string memory) {
        return string.concat(base, "[", vm.toString(i), "].", key);
    }

    function _count(string memory base) internal view returns (uint256 n) {
        while (vm.keyExistsJson(json, string.concat(base, "[", vm.toString(n), "]"))) n++;
    }

    function _x8(int256[] memory a) internal pure returns (int256[8] memory x) {
        assertEq(a.length, 8, "feature length");
        for (uint256 j; j < 8; j++) x[j] = a[j];
    }

    // (1) weights identity
    function test_WeightsHash() public view {
        bytes32 golden = vm.parseJsonBytes32(json, ".weights_hash");
        assertEq(Weights.HASH, golden, "Weights.HASH != golden");
        assertEq(keccak256(Weights.PACKED), Weights.HASH, "keccak(PACKED) != HASH");
        assertEq(Weights.PACKED.length, 294, "PACKED length");
        assertEq(Weights.HASH, 0xa7c474f0a390bd24d889e3d637ba977d7bddca2633722041a998ff376709a67d, "pinned hash");
    }

    // (2) every golden vector: logits and class exact
    function test_GoldenVectors() public view {
        uint256 n = _count(".vectors");
        assertGt(n, 50, "too few vectors");
        for (uint256 i; i < n; i++) {
            int256[8] memory x = _x8(vm.parseJsonIntArray(json, _idx(".vectors", i, "x")));
            int256[] memory want = vm.parseJsonIntArray(json, _idx(".vectors", i, "logits"));
            uint256 wantCls = vm.parseJsonUint(json, _idx(".vectors", i, "cls"));
            (uint8 cls, int256[3] memory logits) = Nous.classify(x);
            for (uint256 k; k < 3; k++) assertEq(logits[k], want[k], string.concat("vector logit ", vm.toString(i)));
            assertEq(uint256(cls), wantCls, string.concat("vector cls ", vm.toString(i)));
        }
        console2.log("golden vectors checked:", n);
    }

    // (3) raw swap trace through Features.step + Nous.classify + Features.vote
    function test_GoldenTrace() public {
        uint256 n = _count(".trace");
        assertGt(n, 60, "too few trace rows");
        uint256[3] memory seen;
        for (uint256 i; i < n; i++) {
            if (vm.parseJsonBool(json, _idx(".trace", i, "reset"))) h.reset();
            (int256[8] memory x, bool ok) = h.step(
                NousHarness.Swap({
                    tick: vm.parseJsonInt(json, _idx(".trace", i, "tick")),
                    size: vm.parseJsonUint(json, _idx(".trace", i, "size")),
                    liq: vm.parseJsonUint(json, _idx(".trace", i, "liq")),
                    blockNumber: vm.parseJsonUint(json, _idx(".trace", i, "block")),
                    blockTimeMs: vm.parseJsonUint(json, _idx(".trace", i, "blockTimeMs"))
                })
            );
            uint8 cls;
            int256[3] memory logits;
            uint8 regime;
            if (ok) (cls, logits, regime) = h.classifyAndVote(x);
            else regime = h.currentRegime();
            string memory tag = vm.toString(i);
            assertEq(ok, vm.parseJsonBool(json, _idx(".trace", i, "ok")), string.concat("ok ", tag));
            int256[] memory wx = vm.parseJsonIntArray(json, _idx(".trace", i, "x"));
            for (uint256 j; j < 8; j++) assertEq(x[j], wx[j], string.concat("feature ", tag));
            int256[] memory wl = vm.parseJsonIntArray(json, _idx(".trace", i, "logits"));
            for (uint256 k; k < 3; k++) assertEq(logits[k], wl[k], string.concat("logit ", tag));
            assertEq(uint256(cls), vm.parseJsonUint(json, _idx(".trace", i, "cls")), string.concat("cls ", tag));
            assertEq(uint256(regime), vm.parseJsonUint(json, _idx(".trace", i, "regime")), string.concat("regime ", tag));
            seen[regime]++;
        }
        // the trace must exercise every regime
        assertGt(seen[0], 0);
        assertGt(seen[1], 0);
        assertGt(seen[2], 0);
        console2.log("trace rows checked:", n);
    }

    // (4) gas
    function test_Gas() public {
        int256[8] memory x = _x8(vm.parseJsonIntArray(json, ".vectors[0].x"));
        (uint256 gClassify,) = h.classifyGas(x);
        console2.log("Nous.classify gas:", gClassify);
        assertLe(gClassify, 120_000, "Nous.classify over 120k target");

        h.step(NousHarness.Swap(-201899, 1e18, 3.8e18, 100, 12_000)); // init
        vm.cool(address(h));
        uint256 gStepCold = h.stepGas(NousHarness.Swap(-201890, 2e18, 3.9e18, 101, 12_000));
        uint256 gStepWarm = h.stepGas(NousHarness.Swap(-201895, 1e18, 3.9e18, 102, 12_000));
        console2.log("Features.step gas (cold slots):", gStepCold);
        console2.log("Features.step gas (warm slots):", gStepWarm);
        assertLe(gStepCold, 25_000, "Features.step (cold) over 25k");
        assertLt(gStepWarm, gStepCold);
    }
}
