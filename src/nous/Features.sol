// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @title Features
/// @notice Turns a stream of pool swaps into Nous's 8 input features, all Q12 fixed point
///         (4096 = 1.0). Integer-only and bit-for-bit reproduced by `ml/nous_int.py`; any change
///         here must be mirrored there (the golden-vector test enforces it).
/// @dev    Ticks are log-prices, so a tick delta is a scaled log-return: no `log()` on-chain.
library Features {
    int256 internal constant ONE = 4096;

    /// @notice Per-pool rolling state. Fits in two storage slots.
    struct State {
        int32 lastTick;
        int32 lastR;
        int8 streak;
        bool init;
        uint8 regime;
        uint8 pending;
        uint8 votes;
        uint64 lastBlock;
        uint64 emaAbsR; // Q12 ticks
        uint128 emaSize; // raw token0 units
        uint128 lastLiq;
    }

    function _clamp(int256 x, int256 lo, int256 hi) private pure returns (int256) {
        return x < lo ? lo : (x > hi ? hi : x);
    }

    function _abs(int256 x) private pure returns (int256) {
        return x < 0 ? -x : x;
    }

    /// @notice Computes the feature vector for one swap and advances the state.
    /// @param size |amount0| of the swap (token0 units)
    /// @param blockTimeMs nominal block time of the origin chain (dt is block delta x this)
    /// @return x the 8 features; `ok` is false on the very first swap (no history yet)
    function step(
        State storage s,
        int256 tick,
        uint256 size,
        uint256 liq,
        uint256 blockNumber,
        uint256 blockTimeMs
    ) internal returns (int256[8] memory x, bool ok) {
        if (!s.init) {
            s.init = true;
            s.lastTick = int32(tick);
            s.lastBlock = uint64(blockNumber);
            s.emaAbsR = uint64(uint256(10 * ONE)); // prior: 10 ticks
            s.emaSize = uint128(size == 0 ? 1 : size);
            s.lastLiq = uint128(liq);
            return (x, false);
        }

        int256 r = _clamp(tick - int256(s.lastTick), -2000, 2000);
        int256 emaAbsR = int256(uint256(s.emaAbsR));
        int256 emaSize = int256(uint256(s.emaSize));
        uint256 dBlocks = blockNumber > s.lastBlock ? blockNumber - s.lastBlock : 0;
        int256 dt = int256(dBlocks * blockTimeMs / 1000);
        if (dt > 600) dt = 600;

        int256 streak = int256(s.streak);
        if (r > 0) streak = streak > 0 ? streak + 1 : int256(1);
        else if (r < 0) streak = streak < 0 ? streak - 1 : int256(-1);
        streak = _clamp(streak, -8, 8);

        int256 lastLiq = int256(uint256(s.lastLiq));
        int256 dL = lastLiq == 0 ? int256(0) : (int256(liq) - lastLiq) * ONE / lastLiq;

        x[0] = r * ONE / 100; // return, in units of 100 ticks (~1%)
        x[1] = _clamp(_abs(r) * ONE * ONE / (emaAbsR > ONE ? emaAbsR : ONE), 0, 16 * ONE); // shock vs recent vol
        x[2] = _clamp(int256(size) * ONE / (emaSize > 1 ? emaSize : int256(1)), 0, 16 * ONE); // size vs typical
        x[3] = dt * ONE / 60; // minutes since last swap
        x[4] = streak * ONE / 4;
        x[5] = _clamp(r - int256(s.lastR), -4000, 4000) * ONE / 100; // acceleration
        x[6] = _clamp(dL, -ONE, ONE); // relative liquidity change
        x[7] = _clamp(emaAbsR / 10, 0, 16 * ONE); // volatility level before this swap, units of 10 ticks

        // EMA updates, alpha = 1/16 (arithmetic shift == floor, same as Python >>).
        emaAbsR = emaAbsR + ((_abs(r) * ONE - emaAbsR) >> 4);
        emaSize = emaSize + ((int256(size) - emaSize) >> 4);
        s.emaAbsR = uint64(uint256(emaAbsR > 0 ? emaAbsR : int256(1)));
        s.emaSize = uint128(uint256(emaSize > 0 ? emaSize : int256(1)));
        s.lastTick = int32(tick);
        s.lastR = int32(r);
        s.streak = int8(streak);
        s.lastBlock = uint64(blockNumber);
        s.lastLiq = uint128(liq);
        return (x, true);
    }

    /// @notice Hysteresis: 2 consecutive votes to change regime, 3 to return to CALM.
    function vote(State storage s, uint8 raw) internal returns (uint8) {
        if (raw == s.regime) {
            s.votes = 0;
            return s.regime;
        }
        if (raw == s.pending) s.votes += 1;
        else {
            s.pending = raw;
            s.votes = 1;
        }
        uint8 need = raw == 0 ? 3 : 2;
        if (s.votes >= need) {
            s.regime = raw;
            s.votes = 0;
        }
        return s.regime;
    }
}
