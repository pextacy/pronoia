// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { IPoolEvents, IPoolFeeEvents } from "../core/Events.sol";
import { IFeePolicy } from "../nous/NousFeePolicy.sol";
import { TickLib } from "../core/TickLib.sol";
import { IERC20 } from "./MockToken.sol";

/// @title PronoiaPool
/// @notice Pronoia's testnet market on Unichain Sepolia and Base Sepolia. Public testnet
///         liquidity is not dependable, so we run our own pool. It uses Uniswap v3/v4
///         single-range math (virtual liquidity L, price as sqrtPriceX96) and emits the exact
///         Uniswap v4 PoolManager `Swap` layout, so the reactive side is written against the v4
///         shape. The owner acts as the market maker and may set the active liquidity L, which is
///         how the demo replays real mainnet flow (same L, same trade sizes -> same tick path).
///         Prices on testnet are scripted, not market prices.
/// @dev    token0 = volatile asset (mETH), token1 = stable (mUSD), both 18 decimals.
///         `swapTs[block]` stores the timestamp of each block that saw a swap, so LatencyLedger
///         can compute origin -> callback latency on-chain from timestamps alone.
///         A ring of tick observations (Uniswap v3 oracle style: time-weighted tick sum) gives a
///         TWAP that the executor uses to refuse fills on a manipulated spot price.
contract PronoiaPool is IPoolEvents, IPoolFeeEvents {
    uint256 internal constant Q96 = 1 << 96;
    /// @notice Number of observations kept; one is written per block that has a swap.
    uint16 public constant OBSERVATIONS = 64;

    /// @param ts time of the observation
    /// @param tick tick in force from `ts` until the next observation
    /// @param tickCumulative sum of tick * seconds up to `ts`
    struct Observation {
        uint32 ts;
        int24 tick;
        int56 tickCumulative;
    }

    IERC20 public immutable token0;
    IERC20 public immutable token1;
    uint24 public immutable fee; // base fee in pips, 3000 = 0.30%
    bytes32 public immutable poolId;
    address public immutable owner;

    uint160 public sqrtPriceX96;
    uint128 public liquidity;
    /// @notice Optional dynamic fee source (e.g. NousFeePolicy); address(0) = static `fee`.
    IFeePolicy public feePolicy;

    mapping(uint256 => uint64) public swapTs;

    Observation[64] internal _obs;
    /// @notice Index of the newest observation and how many slots are filled.
    uint16 public obsIndex;
    uint16 public obsCount;

    event LiquiditySet(uint128 liquidity);
    event Funded(address indexed from, uint256 amount0, uint256 amount1);

    constructor(IERC20 token0_, IERC20 token1_, uint24 fee_, uint256 initialPriceX18, uint128 liquidity_) {
        token0 = token0_;
        token1 = token1_;
        fee = fee_;
        owner = msg.sender;
        poolId = keccak256(abi.encode(block.chainid, address(this), token0_, token1_, fee_));
        sqrtPriceX96 = _sqrtFromPrice(initialPriceX18);
        liquidity = liquidity_;
        _obs[0] = Observation(uint32(block.timestamp), TickLib.tickAtSqrtPrice(sqrtPriceX96), 0);
        obsCount = 1;
    }

    // ---------------------------------------------------------------- views

    function priceX18() public view returns (uint256) {
        uint256 sp = sqrtPriceX96;
        return (sp * sp / Q96) * 1e18 / Q96;
    }

    function tick() public view returns (int24) {
        return TickLib.tickAtSqrtPrice(sqrtPriceX96);
    }

    function observation(uint256 i) external view returns (Observation memory) {
        return _obs[i % OBSERVATIONS];
    }

    /// @notice Time-weighted average tick over the last `window` seconds. If the ring does not
    ///         reach that far back, the average covers what it holds and `covered` says how much.
    /// @return twap average tick (rounded toward negative infinity)
    /// @return covered seconds actually averaged (0 = no history yet, twap is the spot tick)
    function twapTick(uint32 window) public view returns (int24 twap, uint32 covered) {
        uint32 nowTs = uint32(block.timestamp);
        int56 cumNow = _cumulativeAt(nowTs);
        uint16 oldest = obsCount < OBSERVATIONS ? 0 : (obsIndex + 1) % OBSERVATIONS;
        uint32 start = nowTs - window;
        if (window > nowTs || start < _obs[oldest].ts) start = _obs[oldest].ts;
        covered = nowTs - start;
        if (covered == 0) return (tick(), 0);
        int56 delta = cumNow - _cumulativeAt(start);
        int56 avg = delta / int56(uint56(covered));
        if (delta < 0 && delta % int56(uint56(covered)) != 0) avg -= 1;
        twap = int24(avg);
    }

    /// @notice |spot tick - TWAP tick| over `window` seconds.
    function twapDeviation(uint32 window) external view returns (uint24) {
        (int24 t,) = twapTick(window);
        int256 d = int256(tick()) - int256(t);
        return uint24(uint256(d < 0 ? -d : d));
    }

    /// @notice Fee applied to the next swap: the policy's answer, or `fee` when there is no
    ///         policy or it fails. Capped at 10%.
    function currentFee() public view returns (uint24) {
        IFeePolicy p = feePolicy;
        if (address(p) == address(0)) return fee;
        try p.feeFor(poolId) returns (uint24 f) {
            return f > 100_000 ? 100_000 : f;
        } catch {
            return fee;
        }
    }

    /// @return out amount of the other token received for `amountIn`
    function quote(bool zeroForOne, uint256 amountIn) public view returns (uint256 out) {
        (out,) = _step(zeroForOne, amountIn);
    }

    /// @notice Input (fee included) that moves the price to `targetPriceX18`.
    function inputForPrice(uint256 targetPriceX18) public view returns (bool zeroForOne, uint256 amountIn) {
        uint256 sp = sqrtPriceX96;
        uint256 st = _sqrtFromPrice(targetPriceX18);
        uint256 L = liquidity;
        uint256 net;
        if (st < sp) {
            zeroForOne = true;
            net = (L * (sp - st) / st) * Q96 / sp; // token0 in
        } else {
            net = L * (st - sp) / Q96; // token1 in
        }
        amountIn = net == 0 ? 0 : net * 1e6 / (1e6 - currentFee()) + 1;
    }

    // ---------------------------------------------------------------- mutations

    /// @notice Adds real token balances backing the virtual liquidity (anyone may top up).
    function fund(uint256 amount0, uint256 amount1) external {
        require(token0.transferFrom(msg.sender, address(this), amount0), "pool: t0");
        require(token1.transferFrom(msg.sender, address(this), amount1), "pool: t1");
        emit Funded(msg.sender, amount0, amount1);
    }

    /// @notice Market maker sets the active liquidity (re-ranging), e.g. to mirror a real pool.
    function setLiquidity(uint128 liquidity_) external {
        require(msg.sender == owner, "pool: owner");
        require(liquidity_ > 0, "pool: zero L");
        liquidity = liquidity_;
        emit LiquiditySet(liquidity_);
    }

    function setFeePolicy(IFeePolicy policy) external {
        require(msg.sender == owner, "pool: owner");
        feePolicy = policy;
        emit FeePolicySet(address(policy));
    }

    function swap(bool zeroForOne, uint256 amountIn, uint256 minOut, address to) public returns (uint256 out) {
        require(amountIn > 0, "pool: zero");
        uint160 next;
        (out, next) = _step(zeroForOne, amountIn);
        require(out >= minOut, "pool: slippage");
        sqrtPriceX96 = next;
        _observe(TickLib.tickAtSqrtPrice(next));
        if (zeroForOne) {
            require(token0.transferFrom(msg.sender, address(this), amountIn), "pool: in");
            require(token1.transfer(to, out), "pool: out");
        } else {
            require(token1.transferFrom(msg.sender, address(this), amountIn), "pool: in");
            require(token0.transfer(to, out), "pool: out");
        }
        if (swapTs[block.number] == 0) swapTs[block.number] = uint64(block.timestamp);
        // v4 convention: deltas from the swapper's side; negative = paid into the pool.
        (int128 a0, int128 a1) = zeroForOne
            ? (-int128(int256(amountIn)), int128(int256(out)))
            : (int128(int256(out)), -int128(int256(amountIn)));
        emit Swap(poolId, msg.sender, a0, a1, next, liquidity, TickLib.tickAtSqrtPrice(next), currentFee());
    }

    /// @notice Demo helper: swap exactly enough to move the price to `targetPriceX18`.
    function swapToPrice(uint256 targetPriceX18, address to) external returns (uint256 out) {
        (bool zeroForOne, uint256 amountIn) = inputForPrice(targetPriceX18);
        require(amountIn > 0, "pool: at price");
        return swap(zeroForOne, amountIn, 0, to);
    }

    // ---------------------------------------------------------------- oracle

    /// @dev Closes the current observation at this block's time and opens one with the new
    ///      tick. A second swap in the same second only updates the open tick.
    function _observe(int24 newTick) internal {
        uint16 i = obsIndex;
        Observation memory last = _obs[i];
        uint32 nowTs = uint32(block.timestamp);
        if (last.ts == nowTs) {
            _obs[i].tick = newTick;
            return;
        }
        int56 cum = last.tickCumulative + int56(last.tick) * int56(uint56(nowTs - last.ts));
        i = (i + 1) % OBSERVATIONS;
        _obs[i] = Observation(nowTs, newTick, cum);
        obsIndex = i;
        if (obsCount < OBSERVATIONS) obsCount += 1;
    }

    /// @dev Tick sum up to `t`, from the newest observation at or before `t`.
    function _cumulativeAt(uint32 t) internal view returns (int56) {
        uint16 n = obsCount;
        uint16 i = obsIndex;
        for (uint16 k; k < n; ++k) {
            Observation memory o = _obs[i];
            if (o.ts <= t) return o.tickCumulative + int56(o.tick) * int56(uint56(t - o.ts));
            i = i == 0 ? OBSERVATIONS - 1 : i - 1;
        }
        Observation memory first = _obs[i == OBSERVATIONS - 1 ? 0 : i + 1];
        return first.tickCumulative;
    }

    // ---------------------------------------------------------------- math

    /// @dev Single-range swap step (Uniswap v3 SqrtPriceMath, exact input, no tick crossing).
    function _step(bool zeroForOne, uint256 amountIn) internal view returns (uint256 out, uint160 next) {
        uint256 a = amountIn * (1e6 - currentFee()) / 1e6;
        uint256 sp = sqrtPriceX96;
        uint256 L = liquidity;
        uint256 n;
        if (zeroForOne) {
            // sqrtP' = L * sqrtP / (L + a * sqrtP / Q96); out1 = L * (sqrtP - sqrtP') / Q96
            n = L * sp / (L + a * sp / Q96);
            out = L * (sp - n) / Q96;
        } else {
            // sqrtP' = sqrtP + a * Q96 / L; out0 = L * Q96 * (sqrtP' - sqrtP) / (sqrtP * sqrtP')
            n = sp + a * Q96 / L;
            out = (L * (n - sp) / n) * Q96 / sp;
        }
        require(n > 0 && n < type(uint160).max, "pool: price");
        next = uint160(n);
    }

    function _sqrtFromPrice(uint256 p) internal pure returns (uint160) {
        return uint160(TickLib.sqrt((p << 96) / 1e18) << 48);
    }
}
