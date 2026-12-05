// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { PronoiaPool } from "../mocks/PronoiaPool.sol";

/// @title LatencyLedger
/// @notice On-chain record of Reflex's full-loop latency: origin swap -> Reactive Network
///         reactive tx -> callback on this chain. Origin and destination are the same chain, so
///         the origin block's timestamp is read from the pool (`swapTs`) and latency is computed
///         here with timestamps only (Base Sepolia rule: timestamps, not block counts).
///         Besides the raw list it keeps min/max/sum and a histogram of whole seconds, so p50/p95
///         can be read on-chain without an indexer.
contract LatencyLedger {
    /// @notice Histogram buckets: 0, 1, ..., 9 seconds each get their own bucket; 10-29 s,
    ///         30-59 s and 60 s or more share the last three.
    uint256 public constant BUCKETS = 13;

    struct Measurement {
        uint256 triggerId;
        bytes32 originTx;
        uint64 originBlock;
        uint64 originTs;
        uint64 cbBlock;
        uint64 cbTs;
    }

    PronoiaPool public immutable pool;
    address public executor;
    address private immutable deployer;

    Measurement[] public measurements;
    uint256 public sumLatency;
    uint256 public maxLatency;
    /// @notice Smallest latency seen (type(uint256).max until the first measurement).
    uint256 public minLatency = type(uint256).max;
    /// @notice Count per histogram bucket, see `BUCKETS`.
    uint256[13] internal _hist;
    /// @notice triggerId => index + 1 in `measurements` (0 = not measured).
    mapping(uint256 => uint256) public indexOfTrigger;

    /// @notice Summary for dashboards; percentiles are histogram upper bounds in seconds.
    struct Summary {
        uint256 count;
        uint256 minSec;
        uint256 maxSec;
        uint256 meanMilli; // mean latency in milliseconds (sum * 1000 / count)
        uint256 p50Sec;
        uint256 p95Sec;
    }

    event Measured(
        uint256 indexed triggerId,
        uint256 indexed originBlock,
        bytes32 originTx,
        uint256 originTs,
        uint256 cbTs,
        uint256 latencySec
    );

    constructor(PronoiaPool pool_) {
        pool = pool_;
        deployer = msg.sender;
    }

    /// @notice One-time wiring to the executor (deployed after the ledger).
    function setExecutor(address executor_) external {
        require(msg.sender == deployer && executor == address(0), "ledger: init");
        executor = executor_;
    }

    function record(uint256 triggerId, uint256 originBlock, uint256 originTx) external returns (uint256 latency) {
        require(msg.sender == executor, "ledger: executor");
        uint64 originTs = pool.swapTs(originBlock);
        latency = originTs == 0 || originTs > block.timestamp ? 0 : block.timestamp - originTs;
        measurements.push(
            Measurement(triggerId, bytes32(originTx), uint64(originBlock), originTs, uint64(block.number), uint64(block.timestamp))
        );
        sumLatency += latency;
        if (latency > maxLatency) maxLatency = latency;
        if (latency < minLatency) minLatency = latency;
        _hist[_bucket(latency)] += 1;
        indexOfTrigger[triggerId] = measurements.length;
        emit Measured(triggerId, originBlock, bytes32(originTx), originTs, block.timestamp, latency);
    }

    function count() external view returns (uint256) {
        return measurements.length;
    }

    /// @notice The measurement of `triggerId`; reverts if it has none.
    function measurementOf(uint256 triggerId) external view returns (Measurement memory) {
        uint256 i = indexOfTrigger[triggerId];
        require(i != 0, "ledger: none");
        return measurements[i - 1];
    }

    /// @notice The latest `n` measurements, newest first.
    function recent(uint256 n) external view returns (Measurement[] memory out) {
        uint256 len = measurements.length;
        if (n > len) n = len;
        out = new Measurement[](n);
        for (uint256 i; i < n; ++i) out[i] = measurements[len - 1 - i];
    }

    function histogram() external view returns (uint256[13] memory) {
        return _hist;
    }

    /// @notice Upper bound (seconds) of the bucket holding the `pct`-th percentile, e.g. 50 or 95.
    ///         Exact for latencies under 10 s; for the shared buckets it returns 29, 59 or the max.
    function percentile(uint256 pct) public view returns (uint256) {
        require(pct > 0 && pct <= 100, "ledger: pct");
        uint256 n = measurements.length;
        if (n == 0) return 0;
        uint256 rank = (n * pct + 99) / 100; // ceil
        uint256 seen;
        for (uint256 b; b < BUCKETS; ++b) {
            seen += _hist[b];
            if (seen >= rank) return b < 10 ? b : b == 10 ? 29 : b == 11 ? 59 : maxLatency;
        }
        return maxLatency;
    }

    function summary() external view returns (Summary memory s) {
        s.count = measurements.length;
        if (s.count == 0) return s;
        (s.minSec, s.maxSec) = (minLatency, maxLatency);
        s.meanMilli = sumLatency * 1000 / s.count;
        (s.p50Sec, s.p95Sec) = (percentile(50), percentile(95));
    }

    function _bucket(uint256 sec) internal pure returns (uint256) {
        if (sec < 10) return sec;
        if (sec < 30) return 10;
        if (sec < 60) return 11;
        return 12;
    }
}
