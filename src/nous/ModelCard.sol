// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Nous } from "./Nous.sol";
import { Weights } from "./Weights.sol";

/// @title ModelCard
/// @notice Public, read-only description of the Nous model that runs inside ReflexReactive, and
///         the same model as a view function on any chain. Anyone can check the pinned weights
///         hash, the architecture, the label rules and the offline test metrics (as measured,
///         including the weak ones), and run the exact integer network on their own inputs.
/// @dev    Metrics are written once by the deployer from `ml/metrics.json`; they are stored
///         as basis points (7712 = 77.12%). The weights are compiled in, not stored.
contract ModelCard {
    uint8 public constant INPUTS = 8;
    uint8 public constant HIDDEN = 12;
    uint8 public constant OUTPUTS = 3;
    /// @notice Fixed-point scale of weights and features: Q12 (x 4096).
    uint16 public constant SCALE = 4096;

    struct Metrics {
        uint32 samples; // labelled swaps in the dataset
        uint16 testAccuracyBps;
        uint16 balancedAccuracyBps;
        uint16 macroF1Bps;
        uint16 majorityBaselineBps; // accuracy of always answering the most common class
        uint16 intFloatAgreementBps; // integer model vs float model on the test split
        uint32[9] confusion; // test split, row = true class, column = predicted (CALM, VOLATILE, TOXIC)
    }

    address public immutable publisher;
    Metrics internal _metrics;
    /// @notice Where the training data came from, and how labels were made.
    string public dataSource;
    string public labelRules;

    event ModelPublished(bytes32 indexed weightsHash, uint16 macroF1Bps, string dataSource);

    constructor(Metrics memory m, string memory dataSource_, string memory labelRules_) {
        publisher = msg.sender;
        _metrics = m;
        dataSource = dataSource_;
        labelRules = labelRules_;
        emit ModelPublished(Weights.HASH, m.macroF1Bps, dataSource_);
    }

    // ---------------------------------------------------------------- identity

    /// @notice keccak256 of the packed weights, as pinned in `ml/WEIGHTS_HASH`.
    function weightsHash() external pure returns (bytes32) {
        return Weights.HASH;
    }

    /// @notice True if the compiled-in weights hash to the pinned value.
    function verify() external pure returns (bool) {
        return keccak256(Weights.PACKED) == Weights.HASH;
    }

    function parameterCount() external pure returns (uint256) {
        return uint256(INPUTS) * HIDDEN + HIDDEN + uint256(HIDDEN) * OUTPUTS + OUTPUTS;
    }

    function classNames() external pure returns (string[3] memory) {
        return ["CALM", "VOLATILE", "TOXIC"];
    }

    function featureNames() external pure returns (string[8] memory) {
        return [
            "return/100",
            "shock |r|/ema|r|",
            "size/emaSize",
            "minutes since last swap",
            "direction streak/4",
            "acceleration/100",
            "liquidity change",
            "volatility level ema|r|/10"
        ];
    }

    function metrics() external view returns (Metrics memory) {
        return _metrics;
    }

    /// @notice Recall per class from the confusion matrix, in basis points.
    function recallBps() external view returns (uint16[3] memory r) {
        uint32[9] memory c = _metrics.confusion;
        for (uint256 k; k < 3; ++k) {
            uint256 row = uint256(c[k * 3]) + c[k * 3 + 1] + c[k * 3 + 2];
            r[k] = row == 0 ? 0 : uint16(uint256(c[k * 3 + k]) * 10_000 / row);
        }
    }

    // ---------------------------------------------------------------- inference

    /// @notice Runs the on-chain network on one Q12 feature vector.
    /// @return cls argmax (0 CALM, 1 VOLATILE, 2 TOXIC)
    /// @return logits Q12 logits
    function classify(int256[8] calldata x) external pure returns (uint8 cls, int256[3] memory logits) {
        return Nous.classify(x);
    }

    /// @notice Same as `classify` for up to 32 vectors.
    function classifyBatch(int256[8][] calldata xs) external pure returns (uint8[] memory cls) {
        require(xs.length <= 32, "card: batch");
        cls = new uint8[](xs.length);
        for (uint256 i; i < xs.length; ++i) (cls[i],) = Nous.classify(xs[i]);
    }

    /// @notice Margin of the winning logit over the runner-up (Q12), a rough confidence.
    function margin(int256[8] calldata x) external pure returns (uint8 cls, int256 lead) {
        int256[3] memory l;
        (cls, l) = Nous.classify(x);
        int256 second = type(int256).min;
        for (uint256 k; k < 3; ++k) {
            if (k != cls && l[k] > second) second = l[k];
        }
        lead = l[cls] - second;
    }
}
