// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { AbstractCallback } from "@reactive/src/base/AbstractCallback.sol";
import { IPayable } from "@reactive/src/interfaces/IPayable.sol";
import { IVaultHubEvents, IVaultHubOrderEvents } from "../core/Events.sol";
import { PronoiaPool } from "../mocks/PronoiaPool.sol";
import { PronoiaVault } from "./PronoiaVault.sol";

/// @title VaultHub
/// @notice One per destination chain. Deploys PronoiaVault clones, re-emits every vault event
///         from a single address (so OrdersReactive needs one subscription per chain, not one per
///         vault), and is the single funded callback recipient for all vaults.
contract VaultHub is AbstractCallback, IVaultHubEvents, IVaultHubOrderEvents {
    PronoiaVault public immutable implementation;
    PronoiaPool public immutable pool;

    mapping(address => bool) public isVault;
    mapping(address => address) public vaultOf; // owner => latest vault
    address[] public vaults;
    /// @dev owner => every vault it created (vaultOf keeps only the latest)
    mapping(address => address[]) internal _vaultsOf;

    modifier onlyVault() {
        require(isVault[msg.sender], "hub: vault");
        _;
    }

    constructor(IPayable callbackProxy_, address reactive_, PronoiaPool pool_)
        payable
        AbstractCallback(callbackProxy_, reactive_)
    {
        implementation = new PronoiaVault();
        pool = pool_;
    }

    /// @notice Deploys a vault owned by the caller.
    function createVault() external returns (PronoiaVault v) {
        v = PronoiaVault(payable(_clone(address(implementation))));
        isVault[address(v)] = true;
        vaultOf[msg.sender] = address(v);
        vaults.push(address(v));
        _vaultsOf[msg.sender].push(address(v));
        emit VaultCreated(address(v), msg.sender);
        v.initialize(msg.sender, pool);
        emit Ping(address(v), block.timestamp);
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }

    /// @notice Every vault `owner` created here (ownership may since have moved by recovery).
    function vaultsOf(address owner) external view returns (address[] memory) {
        return _vaultsOf[owner];
    }

    /// @notice All vaults, paginated.
    function vaultsPage(uint256 offset, uint256 limit) external view returns (address[] memory out) {
        uint256 n = vaults.length;
        if (offset >= n) return out;
        if (limit > n - offset) limit = n - offset;
        out = new address[](limit);
        for (uint256 i; i < limit; ++i) out[i] = vaults[offset + i];
    }

    // ---------------------------------------------------------------- callback

    /// @notice Single callback entry for every standing-order action.
    /// @param rc injected by the network: the reactive contract that requested the callback.
    function run(address rc, address vault, uint256 orderId, uint8 action, uint256 amount, bytes32 ref)
        external
        onlyServiceProvider
        onlyCallbackSender(rc)
    {
        if (!isVault[vault]) {
            emit OrderSkipped(vault, orderId, action, "hub: unknown vault");
            return;
        }
        try PronoiaVault(payable(vault)).runOrder(orderId, action, amount, ref) { }
        catch (bytes memory reason) {
            emit OrderSkipped(vault, orderId, action, reason);
        }
    }

    function coverDebt() external {
        _coverDebt();
    }

    // ---------------------------------------------------------------- vault -> hub event relay

    function onOrderSet(uint256 orderId, uint8 kind, bytes calldata params) external onlyVault {
        emit OrderSet(msg.sender, orderId, kind, params);
    }

    function onOrderCancelled(uint256 orderId) external onlyVault {
        emit OrderCancelled(msg.sender, orderId);
    }

    function onPing() external onlyVault {
        emit Ping(msg.sender, block.timestamp);
    }

    function onOutflow(address token, uint256 amount) external onlyVault {
        emit Outflow(msg.sender, token, amount, block.timestamp);
    }

    function onExecuted(uint256 orderId, uint8 action) external onlyVault {
        emit OrderExecuted(msg.sender, orderId, action, block.timestamp);
    }

    function onInflow(address token, address from, uint256 amount) external onlyVault {
        emit Inflow(msg.sender, token, from, amount, block.timestamp);
    }

    function onHoldings(uint256 bal0, uint256 bal1) external onlyVault {
        emit Holdings(msg.sender, bal0, bal1, block.timestamp);
    }

    function onAllowlist(address to, bool allowed, uint256 effectiveAt) external onlyVault {
        emit AllowlistUpdated(msg.sender, to, allowed, effectiveAt);
    }

    function onAllowlistMode(bool enabled, uint256 effectiveAt) external onlyVault {
        emit AllowlistModeSet(msg.sender, enabled, effectiveAt);
    }

    function onCompleted(uint256 orderId, uint32 runs) external onlyVault {
        emit OrderCompleted(msg.sender, orderId, runs, block.timestamp);
    }

    function onPaused(uint256 orderId, bool paused) external onlyVault {
        emit OrderPaused(msg.sender, orderId, paused);
    }

    function onAmended(uint256 orderId, bytes calldata params) external onlyVault {
        emit OrderAmended(msg.sender, orderId, params);
    }

    function onRecoverySet(address recovery, uint32 delay) external onlyVault {
        emit RecoverySet(msg.sender, recovery, delay);
    }

    function onRecovered(address previous, address next) external onlyVault {
        emit OwnerRecovered(msg.sender, previous, next);
        vaultOf[next] = msg.sender;
    }

    // ---------------------------------------------------------------- EIP-1167

    function _clone(address impl) internal returns (address instance) {
        assembly ("memory-safe") {
            let ptr := mload(0x40)
            mstore(ptr, 0x3d602d80600a3d3981f3363d3d373d3d3d363d73000000000000000000000000)
            mstore(add(ptr, 0x14), shl(0x60, impl))
            mstore(add(ptr, 0x28), 0x5af43d82803e903d91602b57fd5bf30000000000000000000000000000000000)
            instance := create(0, ptr, 0x37)
        }
        require(instance != address(0), "hub: clone");
    }
}
