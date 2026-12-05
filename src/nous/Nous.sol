// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Weights } from "./Weights.sol";

/// @title Nous
/// @notice Fixed-point multilayer perceptron (8 -> 12 ReLU -> 3) evaluated inside `react()`.
///         Weights are int16 Q12, packed big-endian in `Weights.PACKED` in the order
///         W1[12][8] (row-major), b1[12], W2[3][12], b2[3]. Bit-exact with `ml/nous_int.py`:
///           h_i      = max(0, ((sum_j W1_ij * x_j) >> 12) + b1_i)
///           logit_k  = ((sum_i W2_ki * h_i) >> 12) + b2_k
///         `>>` on signed integers floors in both Solidity and Python.
library Nous {
    uint256 internal constant IN = 8;
    uint256 internal constant HID = 12;
    uint256 internal constant OUT = 3;

    /// @return cls argmax of the logits (ties -> lowest index): 0 CALM, 1 VOLATILE, 2 TOXIC
    function classify(int256[8] memory x) internal pure returns (uint8 cls, int256[3] memory logits) {
        bytes memory w = Weights.PACKED;
        int256[12] memory h;
        assembly ("memory-safe") {
            let p := add(w, 32) // cursor over packed int16s
            let xs := x
            // hidden layer
            for { let i := 0 } lt(i, 12) { i := add(i, 1) } {
                let acc := 0
                for { let j := 0 } lt(j, 8) { j := add(j, 1) } {
                    let wij := signextend(1, shr(240, mload(p)))
                    acc := add(acc, mul(wij, mload(add(xs, mul(j, 32)))))
                    p := add(p, 2)
                }
                mstore(add(h, mul(i, 32)), sar(12, acc))
            }
            // biases + ReLU
            for { let i := 0 } lt(i, 12) { i := add(i, 1) } {
                let b := signextend(1, shr(240, mload(p)))
                let v := add(mload(add(h, mul(i, 32))), b)
                if slt(v, 0) { v := 0 }
                mstore(add(h, mul(i, 32)), v)
                p := add(p, 2)
            }
            // output layer
            for { let k := 0 } lt(k, 3) { k := add(k, 1) } {
                let acc := 0
                for { let i := 0 } lt(i, 12) { i := add(i, 1) } {
                    let wki := signextend(1, shr(240, mload(p)))
                    acc := add(acc, mul(wki, mload(add(h, mul(i, 32)))))
                    p := add(p, 2)
                }
                mstore(add(logits, mul(k, 32)), sar(12, acc))
            }
            for { let k := 0 } lt(k, 3) { k := add(k, 1) } {
                let b := signextend(1, shr(240, mload(p)))
                let slot := add(logits, mul(k, 32))
                mstore(slot, add(mload(slot), b))
                p := add(p, 2)
            }
        }
        cls = 0;
        if (logits[1] > logits[0]) cls = 1;
        if (logits[2] > logits[cls]) cls = 2;
    }
}
