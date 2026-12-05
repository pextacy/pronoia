// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { console2 } from "forge-std/Script.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";

/// @notice Nous demo: replays a window of *real* Uniswap v3 mainnet flow (config/replay.json,
///         built by tools/replay/make_replay.py) through our pool: same active liquidity, same
///         trade sizes, so the same tick path. Nous classifies every swap inside react().
///   trail():          arm a TRAIL stop, distance 10 ticks, tightened to 20% (2 ticks) in TOXIC.
///   run(from, to):    replay steps [from, to). Stopping inside the TOXIC window holds the regime
///                     (no new swaps), which is how the DCA deferral is shown.
///   forge script script/Replay.s.sol --sig "run(uint256,uint256)" 0 52 --rpc-url unichain_sepolia --account pronoia --broadcast --slow
contract Replay is Base {
    function trail() external {
        uint256 c = block.chainid;
        ReflexExecutor ex = ReflexExecutor(payable(_addr(c, "executor")));
        MockToken meth = MockToken(_addr(c, "mETH"));
        vm.startBroadcast();
        meth.mint(msg.sender, 10e18);
        meth.approve(address(ex), type(uint256).max);
        uint256 id = ex.openTrigger(ex.TRAIL(), 0, 10, 20, 1e18, 300);
        vm.stopBroadcast();
        console2.log("trail trigger", id);
    }

    function run(uint256 from, uint256 to) external {
        uint256 c = block.chainid;
        PronoiaPool pool = PronoiaPool(_addr(c, "pool"));
        MockToken meth = MockToken(_addr(c, "mETH"));
        MockToken musd = MockToken(_addr(c, "mUSD"));
        // the real tick path is reproduced only with the static 0.30% fee
        require(address(pool.feePolicy()) == address(0), "replay: turn the dynamic fee off first (demo.sh fee <chain> off)");
        string memory json = vm.readFile(string.concat(vm.projectRoot(), "/config/replay.json"));
        vm.startBroadcast();
        meth.mint(msg.sender, 10_000e18);
        musd.mint(msg.sender, 100_000_000e18);
        meth.approve(address(pool), type(uint256).max);
        musd.approve(address(pool), type(uint256).max);
        for (uint256 i = from; i < to; ++i) {
            string memory k = string.concat(".steps[", vm.toString(i), "]");
            uint256 L = vm.parseUint(vm.parseJsonString(json, string.concat(k, ".L")));
            bool zfo = vm.parseJsonBool(json, string.concat(k, ".zeroForOne"));
            uint256 amountIn = vm.parseUint(vm.parseJsonString(json, string.concat(k, ".amountIn")));
            if (L != 0) pool.setLiquidity(uint128(L));
            pool.swap(zfo, amountIn, 0, msg.sender);
        }
        vm.stopBroadcast();
        console2.log("replayed steps", from, to);
        console2.log("tick now");
        console2.logInt(pool.tick());
    }
}
