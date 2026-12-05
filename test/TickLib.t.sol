// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Test } from "forge-std/Test.sol";
import { TickLib } from "../src/core/TickLib.sol";

contract TickLibHarness {
    function price(int24 t) external pure returns (uint256) {
        return TickLib.priceX18AtTick(t);
    }
}

contract TickLibTest is Test {
    TickLibHarness h = new TickLibHarness();

    /// @notice The whole documented range works, including |tick| >= 2^19.
    function test_priceAtExtremeTicks() public view {
        assertGt(h.price(TickLib.MAX_TICK), 1e56);
        assertEq(h.price(TickLib.MIN_TICK), 0, "below 1e-18: rounds to zero");
        assertGt(h.price(600_000), h.price(524_288));
        assertEq(h.price(0), 1e18);
    }

    function test_priceTickRoundTrip(int24 t) public view {
        t = int24(bound(int256(t), -200_000, 200_000));
        int24 back = TickLib.tickAtPriceX18(h.price(t));
        assertApproxEqAbs(int256(back), int256(t), 1);
    }
}
