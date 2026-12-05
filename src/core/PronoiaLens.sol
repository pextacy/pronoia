// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { PronoiaReactive } from "./PronoiaReactive.sol";
import { PronoiaPool } from "../mocks/PronoiaPool.sol";
import { ReflexExecutor } from "../reflex/ReflexExecutor.sol";
import { LatencyLedger } from "../reflex/LatencyLedger.sol";
import { RegimeOracle } from "../nous/RegimeOracle.sol";

/// @title PronoiaLens
/// @notice Stateless batch reader. One `eth_call` returns what the dashboard would otherwise
///         fetch with a dozen calls per contract, which matters on public testnet RPCs with tight
///         rate limits. Holds no state and no funds; deploy one per chain (or none, and use
///         `eth_call` with state override).
contract PronoiaLens {
    struct PoolView {
        address pool;
        bytes32 poolId;
        int24 tick;
        uint256 priceX18;
        uint128 liquidity;
        uint24 fee;
        int24 twap60;
        uint24 deviation60;
        uint16 observations;
    }

    struct ExecutorView {
        address executor;
        uint256 triggerCount;
        bool openPaused;
        uint16 feeBps;
        uint16 maxActivePerOwner;
        uint32 twapWindow;
        uint256 gasFeeWei;
        uint256 escrow0;
        uint256 escrow1;
        uint256 balance;
        ReflexExecutor.Stats stats;
    }

    struct OracleView {
        bytes32 poolId;
        RegimeOracle.Entry entry;
        int256 confidence;
        uint64[3] timeIn;
        uint256 changes;
    }

    function pool(PronoiaPool p) public view returns (PoolView memory v) {
        v.pool = address(p);
        v.poolId = p.poolId();
        v.tick = p.tick();
        v.priceX18 = p.priceX18();
        v.liquidity = p.liquidity();
        v.fee = p.currentFee();
        (v.twap60,) = p.twapTick(60);
        v.deviation60 = p.twapDeviation(60);
        v.observations = p.obsCount();
    }

    function executor(ReflexExecutor ex) public view returns (ExecutorView memory v) {
        v.executor = address(ex);
        v.triggerCount = ex.triggerCount();
        v.openPaused = ex.openPaused();
        v.feeBps = ex.feeBps();
        v.maxActivePerOwner = ex.maxActivePerOwner();
        v.twapWindow = ex.twapWindow();
        v.gasFeeWei = ex.gasFeeWei();
        v.escrow0 = ex.escrowed(address(ex.token0()));
        v.escrow1 = ex.escrowed(address(ex.token1()));
        v.balance = address(ex).balance;
        (v.stats.opened, v.stats.fired, v.stats.cancelled, v.stats.skipped, v.stats.volumeIn) = ex.stats();
    }

    /// @notice Every active trigger of `owner` with its label and TWAP guard.
    function triggersOf(ReflexExecutor ex, address owner)
        external
        view
        returns (uint256[] memory ids, ReflexExecutor.Trigger[] memory ts, bytes32[] memory labels, uint24[] memory guards)
    {
        ids = ex.triggersOf(owner, 0, type(uint256).max);
        ts = ex.getTriggers(ids);
        labels = new bytes32[](ids.length);
        guards = new uint24[](ids.length);
        for (uint256 i; i < ids.length; ++i) {
            labels[i] = ex.labelOf(ids[i]);
            guards[i] = ex.twapGuard(ids[i]);
        }
    }

    function latency(LatencyLedger l) external view returns (LatencyLedger.Summary memory s, uint256[13] memory hist) {
        return (l.summary(), l.histogram());
    }

    function oracle(RegimeOracle o, bytes32[] calldata poolIds) external view returns (OracleView[] memory out) {
        out = new OracleView[](poolIds.length);
        for (uint256 i; i < poolIds.length; ++i) {
            bytes32 id = poolIds[i];
            out[i] = OracleView(id, o.entryOf(id), o.confidenceOf(id), o.timeInRegime(id), o.changeCount(id));
        }
    }

    /// @notice Health snapshot of several reactive contracts (call on Reactive Network).
    function reactives(PronoiaReactive[] calldata rcs) external view returns (PronoiaReactive.Status[] memory out) {
        out = new PronoiaReactive.Status[](rcs.length);
        for (uint256 i; i < rcs.length; ++i) out[i] = rcs[i].status();
    }

    /// @notice Destination-chain overview in one call.
    function destination(PronoiaPool p, ReflexExecutor ex)
        external
        view
        returns (PoolView memory pv, ExecutorView memory ev)
    {
        return (pool(p), executor(ex));
    }
}
