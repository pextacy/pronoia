// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { Base } from "./Base.s.sol";
import { console2 } from "forge-std/Script.sol";
import { MockToken } from "../src/mocks/MockToken.sol";
import { PronoiaVault } from "../src/orders/PronoiaVault.sol";
import { VaultHub } from "../src/orders/VaultHub.sol";

/// @notice Standing Orders demo on a destination chain.
///   setup(guardian, heir1, heir2, saver):
///     vault A: DCA (buy mETH with 100 mUSD every 120 s), SPLIT (paycheck: 50% saver, 20% heir1),
///              BREAKER (freeze if > 1,000 mUSD leaves within 1 h; only `guardian` can unfreeze)
///     vault B: DEADMAN (no owner activity for 180 s -> arm; 120 s grace -> 60/40 to heirs)
///   paycheck(vault, amount): mUSD minted straight into vault A, standing in for an employer
///              (the owner's own transfers are top-ups and are never split)
///   extras(payee): vault C with RECURRING (25 mUSD to `payee` every 300 s, 5 runs), REBALANCE
///              (50/50 mETH/mUSD, 5% band) and a DCA capped at 2,950 mUSD per mETH
///   spend(vault, amount, times): owner withdrawals (BREAKER fires once the window sum > limit)
///   ping(vault): owner proof-of-life (cancels an armed succession)
contract DemoOrders is Base {
    function setup(address guardian, address heir1, address heir2, address saver) external {
        uint256 c = block.chainid;
        VaultHub hub = VaultHub(payable(_addr(c, "hub")));
        MockToken meth = MockToken(_addr(c, "mETH"));
        MockToken musd = MockToken(_addr(c, "mUSD"));
        vm.startBroadcast();
        PronoiaVault a = hub.createVault();
        musd.mint(address(a), 5_000e18);
        a.setOrder(a.DCA(), abi.encode(false, uint256(100e18), uint32(120), uint16(300)));
        address[] memory to = new address[](2);
        uint16[] memory bps = new uint16[](2);
        (to[0], to[1], bps[0], bps[1]) = (saver, heir1, 5000, 2000);
        a.setOrder(a.SPLIT(), abi.encode(address(musd), to, bps));
        a.setOrder(a.BREAKER(), abi.encode(address(musd), uint32(3600), uint256(1_000e18), guardian));

        PronoiaVault b = hub.createVault();
        meth.mint(address(b), 2e18);
        musd.mint(address(b), 1_000e18);
        address[] memory heirs = new address[](2);
        uint16[] memory shares = new uint16[](2);
        (heirs[0], heirs[1], shares[0], shares[1]) = (heir1, heir2, 6000, 4000);
        b.setOrder(b.DEADMAN(), abi.encode(heirs, shares, uint32(180), uint32(120)));
        vm.stopBroadcast();
        console2.log("vault A (DCA/SPLIT/BREAKER)", address(a));
        console2.log("vault B (DEADMAN)", address(b));
    }

    function paycheck(address vault, uint256 amount) external {
        MockToken musd = MockToken(_addr(block.chainid, "mUSD"));
        vm.startBroadcast();
        musd.mint(vault, amount); // the token contract plays the employer: transfers from the owner are top-ups, not paychecks
        vm.stopBroadcast();
    }

    function spend(address vault, uint256 amount, uint256 times) external {
        MockToken musd = MockToken(_addr(block.chainid, "mUSD"));
        vm.startBroadcast();
        for (uint256 i; i < times; ++i) PronoiaVault(payable(vault)).withdraw(musd, amount, msg.sender);
        vm.stopBroadcast();
    }

    function ping(address vault) external {
        vm.startBroadcast();
        PronoiaVault(payable(vault)).ping();
        vm.stopBroadcast();
    }

    function extras(address payee) external {
        uint256 c = block.chainid;
        VaultHub hub = VaultHub(payable(_addr(c, "hub")));
        MockToken meth = MockToken(_addr(c, "mETH"));
        MockToken musd = MockToken(_addr(c, "mUSD"));
        vm.startBroadcast();
        PronoiaVault v = hub.createVault();
        meth.mint(msg.sender, 1e18);
        musd.mint(msg.sender, 5_000e18);
        meth.approve(address(v), 1e18);
        musd.approve(address(v), 5_000e18);
        v.deposit(meth, 1e18);
        v.deposit(musd, 5_000e18);
        v.setOrder(v.RECURRING(), abi.encode(address(musd), payee, uint256(25e18), uint32(300), uint32(5)));
        v.setOrder(v.REBALANCE(), abi.encode(uint16(5000), uint16(500), uint16(300), uint32(600)));
        v.setOrder(v.DCA_CAPPED(), abi.encode(false, uint256(100e18), uint32(120), uint16(300), uint256(2950e18)));
        vm.stopBroadcast();
        console2.log("vault C (RECURRING/REBALANCE/DCA_CAPPED)", address(v));
    }
}
