// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IFeePolicyEvents, Regime } from "../core/Events.sol";
import { RegimeOracle } from "./RegimeOracle.sol";

/// @notice What PronoiaPool asks for its swap fee when a policy is set.
interface IFeePolicy {
    function feeFor(bytes32 poolId) external view returns (uint24);
}

/// @title NousFeePolicy
/// @notice Regime-dependent swap fee, in the spirit of a Uniswap v4 dynamic-fee hook: calm
///         markets pay a low fee, volatile ones more, and TOXIC flow (informed, one-sided) pays
///         enough to compensate liquidity providers. The regime comes from RegimeOracle, which
///         only hears about *changes*, so a long calm stretch is normal and keeps `calmFee`.
///         `staleFee` applies when the pool has no regime yet, and caps how long an elevated
///         regime (VOLATILE or TOXIC) is charged without a newer change: if the reactive side
///         stopped pushing, a high fee cannot stay stuck.
contract NousFeePolicy is IFeePolicy, IFeePolicyEvents {
    /// @notice 10% in pips; no schedule entry may exceed it.
    uint24 public constant MAX_FEE = 100_000;

    address public admin;
    RegimeOracle public oracle;
    uint24 public calmFee;
    uint24 public volatileFee;
    uint24 public toxicFee;
    uint24 public staleFee;
    /// @notice Seconds a VOLATILE/TOXIC regime is charged after its change (0 = no limit).
    uint32 public maxStale;

    /// @notice Per-pool schedule that replaces the default one for that pool.
    struct Override {
        bool set;
        uint24 calm;
        uint24 vol;
        uint24 toxic;
    }

    mapping(bytes32 => Override) public overrideOf;

    event PoolFeeOverride(bytes32 indexed poolId, bool set, uint24 calm, uint24 vol, uint24 toxic);

    error NotAdmin();
    error FeeTooHigh();

    constructor(RegimeOracle oracle_, uint24 calm, uint24 vol, uint24 toxic, uint24 stale, uint32 maxStale_) {
        admin = msg.sender;
        oracle = oracle_;
        emit PolicyOracleSet(address(oracle_));
        _setSchedule(calm, vol, toxic, stale, maxStale_);
    }

    function setSchedule(uint24 calm, uint24 vol, uint24 toxic, uint24 stale, uint32 maxStale_) external {
        if (msg.sender != admin) revert NotAdmin();
        _setSchedule(calm, vol, toxic, stale, maxStale_);
    }

    function setOracle(RegimeOracle oracle_) external {
        if (msg.sender != admin) revert NotAdmin();
        oracle = oracle_;
        emit PolicyOracleSet(address(oracle_));
    }

    /// @notice Give one pool its own calm/volatile/toxic fees (`set` = false restores the
    ///         default schedule). The stale fee and `maxStale` stay shared.
    function setPoolOverride(bytes32 poolId, bool set, uint24 calm, uint24 vol, uint24 toxic) external {
        if (msg.sender != admin) revert NotAdmin();
        if (calm > MAX_FEE || vol > MAX_FEE || toxic > MAX_FEE) revert FeeTooHigh();
        overrideOf[poolId] = set ? Override(true, calm, vol, toxic) : Override(false, 0, 0, 0);
        emit PoolFeeOverride(poolId, set, calm, vol, toxic);
    }

    /// @inheritdoc IFeePolicy
    function feeFor(bytes32 poolId) external view returns (uint24) {
        RegimeOracle.Entry memory e = oracle.entryOf(poolId);
        if (!e.known) return staleFee;
        Override memory o = overrideOf[poolId];
        if (e.regime == Regime.CALM) return o.set ? o.calm : calmFee;
        if (maxStale != 0 && block.timestamp - e.updatedAt > maxStale) return staleFee;
        if (e.regime == Regime.TOXIC) return o.set ? o.toxic : toxicFee;
        return o.set ? o.vol : volatileFee;
    }

    /// @notice The whole default schedule in one call.
    function schedule() external view returns (uint24 calm, uint24 vol, uint24 toxic, uint24 stale, uint32 maxStale_) {
        return (calmFee, volatileFee, toxicFee, staleFee, maxStale);
    }

    function _setSchedule(uint24 calm, uint24 vol, uint24 toxic, uint24 stale, uint32 maxStale_) internal {
        if (calm > MAX_FEE || vol > MAX_FEE || toxic > MAX_FEE || stale > MAX_FEE) revert FeeTooHigh();
        (calmFee, volatileFee, toxicFee, staleFee, maxStale) = (calm, vol, toxic, stale, maxStale_);
        emit FeeScheduleSet(calm, vol, toxic, stale, maxStale_);
    }
}
