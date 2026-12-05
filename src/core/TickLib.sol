// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title TickLib
/// @notice Price <-> tick helpers for Pronoia's pools. A tick is floor(log_1.0001(price)), the
///         same unit Uniswap uses, so a tick delta is a scaled log-return and the reactive side
///         never needs a `log()`. Binary-log method; it agrees with Uniswap's definition to within
///         one tick, and the pool and the executor share this code, so both sides see identical
///         ticks.
library TickLib {
    /// @dev log2(1.0001) in Q64.
    int256 internal constant LOG2_1_0001_Q64 = 2661169563307936;
    int24 internal constant MIN_TICK = -887272;
    int24 internal constant MAX_TICK = 887272;

    /// @notice Tick for a price given as token1-per-token0 with 18 decimals of precision.
    function tickAtPriceX18(uint256 priceX18) internal pure returns (int24) {
        // sqrtP_X96 = sqrt(price * 2^192 / 1e18) = sqrt(price * 2^96 / 1e18) * 2^48
        uint256 q = (priceX18 << 96) / 1e18;
        return tickAtSqrtPrice(uint160(sqrt(q) << 48));
    }

    /// @notice 1.0001^tick as an 18-decimal fixed-point price (token1 per token0).
    /// @dev Exponentiation by squaring in 1e18 fixed point; relative error ~1e-15 per step, far
    ///      below one tick (1e-4). Used for slippage bounds, never for trigger matching.
    function priceX18AtTick(int24 t) internal pure returns (uint256) {
        uint256 abs = t < 0 ? uint256(-int256(t)) : uint256(int256(t));
        require(abs <= uint256(int256(MAX_TICK)), "TickLib: tick");
        uint256 base = 1.0001e18;
        uint256 result = 1e18;
        while (true) {
            if (abs & 1 == 1) result = result * base / 1e18;
            abs >>= 1;
            if (abs == 0) break;
            // squared only while a higher bit remains: one extra squaring overflows for |t| >= 2^19
            base = base * base / 1e18;
        }
        return t < 0 ? 1e36 / result : result;
    }

    /// @notice floor(log_1.0001(price)) where price = (sqrtPriceX96 / 2^96)^2.
    function tickAtSqrtPrice(uint160 sqrtP) internal pure returns (int24) {
        require(sqrtP > 0, "TickLib: zero");
        int256 l2 = log2Q64(uint256(sqrtP)) - (int256(96) << 64); // log2(sqrtP / 2^96), Q64
        int256 num = l2 * 2; // log2(price), Q64
        int256 t = num / LOG2_1_0001_Q64;
        if (num < 0 && num % LOG2_1_0001_Q64 != 0) t -= 1; // floor
        if (t < MIN_TICK) t = MIN_TICK;
        if (t > MAX_TICK) t = MAX_TICK;
        return int24(t);
    }

    /// @notice log2(x) for an integer x >= 1, as a signed Q64 number (64 fractional bits).
    function log2Q64(uint256 x) internal pure returns (int256) {
        uint256 msb = mostSignificantBit(x);
        // Normalise x into [1, 2) as Q127 (top bit at position 127).
        uint256 r = msb >= 127 ? x >> (msb - 127) : x << (127 - msb);
        int256 result = int256(msb) << 64;
        unchecked {
            for (uint256 bit = 1 << 63; bit > 0; bit >>= 1) {
                r = (r * r) >> 127;
                if (r >= 1 << 128) {
                    r >>= 1;
                    result |= int256(bit);
                }
            }
        }
        return result;
    }

    function mostSignificantBit(uint256 x) internal pure returns (uint256 r) {
        require(x > 0, "TickLib: msb0");
        if (x >= 1 << 128) { x >>= 128; r += 128; }
        if (x >= 1 << 64) { x >>= 64; r += 64; }
        if (x >= 1 << 32) { x >>= 32; r += 32; }
        if (x >= 1 << 16) { x >>= 16; r += 16; }
        if (x >= 1 << 8) { x >>= 8; r += 8; }
        if (x >= 1 << 4) { x >>= 4; r += 4; }
        if (x >= 1 << 2) { x >>= 2; r += 2; }
        if (x >= 1 << 1) { r += 1; }
    }

    /// @notice Integer square root (floor), Babylonian method.
    function sqrt(uint256 x) internal pure returns (uint256 y) {
        if (x == 0) return 0;
        uint256 z = (x >> 1) + 1;
        y = x;
        while (z < y) {
            y = z;
            z = (x / z + z) >> 1;
        }
    }
}
