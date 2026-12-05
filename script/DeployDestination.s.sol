// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaPool } from "../src/mocks/PronoiaPool.sol";
import { LatencyLedger } from "../src/reflex/LatencyLedger.sol";
import { MockLender } from "../src/reflex/MockLender.sol";
import { ReflexExecutor } from "../src/reflex/ReflexExecutor.sol";
import { VaultHub } from "../src/orders/VaultHub.sol";
import { RegimeOracle } from "../src/nous/RegimeOracle.sol";
import { NousFeePolicy, IFeePolicy } from "../src/nous/NousFeePolicy.sol";

/// @notice Step 2 (each destination: Unichain Sepolia, Base Sepolia): tokens, pool, Reflex
///         executor + ledger + lender, Orders hub, Nous RegimeOracle + fee policy. Callback
///         contracts are bound to the reactive contracts from config/deployments/5318007.json
///         and funded in their constructors. The pool starts with its static 0.30% fee; the
///         dynamic fee is switched on separately (`enableDynamicFee`) so the replay demo, which
///         depends on the static fee, can run first.
///         forge script script/DeployDestination.s.sol --sig "run(uint256)" 10000000000000000 \
///           --rpc-url unichain_sepolia --account pronoia --broadcast
contract DeployDestination is Base {
    uint256 internal constant START_PRICE = 3000e18;
    /// @dev ~5,000 mETH of virtual depth at 3000: L = x * sqrt(P)
    uint128 internal constant START_L = 273_861_278_752_583_056_931_000;

    function run(uint256 fundCallbacks) external {
        uint256 cid = block.chainid;
        address reflexRc = _addr(LASNA, "reflex");
        address ordersRc = _addr(LASNA, "orders");
        IPayable proxy = IPayable(payable(_proxy(cid)));

        vm.startBroadcast();
        MockToken meth = new MockToken("Pronoia Mock ETH", "mETH");
        MockToken musd = new MockToken("Pronoia Mock USD", "mUSD");
        PronoiaPool pool = new PronoiaPool(meth, musd, 3000, START_PRICE, START_L);
        meth.mint(msg.sender, 2_000_000e18);
        musd.mint(msg.sender, 10_000_000_000e18);
        meth.approve(address(pool), type(uint256).max);
        musd.approve(address(pool), type(uint256).max);
        pool.fund(1_000_000e18, 3_000_000_000e18);

        LatencyLedger ledger = new LatencyLedger(pool);
        MockLender lender = new MockLender(meth, musd, pool);
        ReflexExecutor executor = new ReflexExecutor{ value: fundCallbacks }(proxy, reflexRc, pool, ledger, lender);
        ledger.setExecutor(address(executor));
        VaultHub hub = new VaultHub{ value: fundCallbacks }(proxy, ordersRc, pool);
        RegimeOracle oracle = new RegimeOracle{ value: fundCallbacks }(proxy, reflexRc);
        // calm 0.05%, volatile 0.30%, toxic 1.00%; 0.30% before the first regime, and once a
        // VOLATILE/TOXIC regime has had no newer change for an hour
        NousFeePolicy policy = new NousFeePolicy(oracle, 500, 3000, 10_000, 3000, 3600);
        vm.stopBroadcast();

        string memory o = "dst";
        vm.serializeUint(o, "startBlock", block.number);
        vm.serializeAddress(o, "mETH", address(meth));
        vm.serializeAddress(o, "mUSD", address(musd));
        vm.serializeAddress(o, "pool", address(pool));
        vm.serializeBytes32(o, "poolId", pool.poolId());
        vm.serializeAddress(o, "ledger", address(ledger));
        vm.serializeAddress(o, "lender", address(lender));
        vm.serializeAddress(o, "executor", address(executor));
        vm.serializeAddress(o, "proxy", address(proxy));
        vm.serializeAddress(o, "oracle", address(oracle));
        vm.serializeAddress(o, "feePolicy", address(policy));
        string memory json = vm.serializeAddress(o, "hub", address(hub));
        vm.writeJson(json, _deploymentsPath(cid));
        _log("pool", address(pool));
        _log("executor", address(executor));
        _log("hub", address(hub));
        _log("oracle", address(oracle));
    }

    /// @notice Point the pool at NousFeePolicy (pass `false` to go back to the static fee).
    function enableDynamicFee(bool on) external {
        PronoiaPool pool = PronoiaPool(_addr(block.chainid, "pool"));
        vm.startBroadcast();
        pool.setFeePolicy(IFeePolicy(on ? _addr(block.chainid, "feePolicy") : address(0)));
        vm.stopBroadcast();
    }
}
