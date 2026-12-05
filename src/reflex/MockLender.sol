// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import { MockToken } from "../mocks/MockToken.sol";
import { PronoiaPool } from "../mocks/PronoiaPool.sol";
import { TickLib } from "../core/TickLib.sol";

/// @notice Implemented by a loan guardian that wants to hear about loan changes.
interface ILoanGuardian {
    function onLoanChanged(uint256 loanId) external;
}

/// @title MockLender
/// @notice Minimal over-collateralised loan book (mETH collateral, mUSD debt) priced off the
///         Pronoia pool. It exists so Reflex's HF_GUARD has a real position to protect; it is not a
///         production lending protocol (no interest, no liquidations of its own).
contract MockLender {
    struct Loan {
        address owner;
        address guardian; // contract allowed to deleverage (ReflexExecutor), set by the owner
        uint128 collateral; // mETH
        uint128 debt; // mUSD
    }

    uint256 public constant LT_BPS = 8000; // liquidation threshold 80%
    /// @notice Gas given to the guardian's `onLoanChanged`; a failing guardian never blocks the loan.
    uint256 public constant NOTIFY_GAS = 150_000;

    MockToken public immutable coll;
    MockToken public immutable debtToken;
    PronoiaPool public immutable pool;

    uint256 public loanCount;
    mapping(uint256 => Loan) public loans;

    event LoanOpened(uint256 indexed loanId, address indexed owner, uint256 collateral, uint256 debt);
    event GuardianSet(uint256 indexed loanId, address guardian);
    event Deleveraged(uint256 indexed loanId, uint256 collSold, uint256 repaid, uint256 healthBpsAfter);
    event Repaid(uint256 indexed loanId, uint256 amount);
    event CollateralWithdrawn(uint256 indexed loanId, uint256 amount);
    event CollateralAdded(uint256 indexed loanId, address indexed from, uint256 amount);
    event Borrowed(uint256 indexed loanId, uint256 amount);

    constructor(MockToken coll_, MockToken debt_, PronoiaPool pool_) {
        coll = coll_;
        debtToken = debt_;
        pool = pool_;
    }

    function open(uint128 collateral, uint128 borrow) external returns (uint256 id) {
        require(coll.transferFrom(msg.sender, address(this), collateral), "lender: coll");
        id = ++loanCount;
        loans[id] = Loan(msg.sender, address(0), collateral, borrow);
        require(healthBps(id) > 10_000, "lender: unhealthy");
        debtToken.mint(msg.sender, borrow); // mock: the lender mints the borrowed stablecoin
        emit LoanOpened(id, msg.sender, collateral, borrow);
    }

    function setGuardian(uint256 id, address guardian) external {
        require(loans[id].owner == msg.sender, "lender: owner");
        address prev = loans[id].guardian;
        loans[id].guardian = guardian;
        emit GuardianSet(id, guardian);
        _notify(prev, id); // the old guardian closes its guard
    }

    function repay(uint256 id, uint128 amount) external {
        Loan storage l = loans[id];
        if (amount > l.debt) amount = l.debt;
        require(debtToken.transferFrom(msg.sender, address(this), amount), "lender: repay");
        l.debt -= amount;
        emit Repaid(id, amount);
        _notify(l.guardian, id);
    }

    /// @notice Top up a loan's collateral; anyone may add to any loan (e.g. a helper rescuing it).
    function addCollateral(uint256 id, uint128 amount) external {
        Loan storage l = loans[id];
        require(l.owner != address(0), "lender: loan");
        require(coll.transferFrom(msg.sender, address(this), amount), "lender: coll");
        l.collateral += amount;
        emit CollateralAdded(id, msg.sender, amount);
        _notify(l.guardian, id);
    }

    /// @notice Borrow more against the same collateral; the loan must stay healthy.
    function borrowMore(uint256 id, uint128 amount) external {
        Loan storage l = loans[id];
        require(l.owner == msg.sender, "lender: owner");
        l.debt += amount;
        require(healthBps(id) > 10_000, "lender: unhealthy");
        debtToken.mint(msg.sender, amount);
        emit Borrowed(id, amount);
        _notify(l.guardian, id);
    }

    /// @notice Take collateral back; the loan must stay healthy (any amount once debt is 0).
    function withdrawCollateral(uint256 id, uint128 amount) external {
        Loan storage l = loans[id];
        require(l.owner == msg.sender, "lender: owner");
        l.collateral -= amount;
        require(healthBps(id) > 10_000, "lender: unhealthy");
        require(coll.transfer(msg.sender, amount), "lender: coll");
        emit CollateralWithdrawn(id, amount);
        _notify(l.guardian, id);
    }

    function _notify(address guardian, uint256 id) internal {
        if (guardian.code.length == 0) return;
        try ILoanGuardian(guardian).onLoanChanged{ gas: NOTIFY_GAS }(id) { } catch { }
    }

    /// @notice Health factor in bps (10_000 = 1.0) at the current pool price.
    function healthBps(uint256 id) public view returns (uint256) {
        Loan memory l = loans[id];
        if (l.debt == 0) return type(uint256).max;
        return uint256(l.collateral) * pool.priceX18() * LT_BPS / (uint256(l.debt) * 1e18);
    }

    /// @notice Pool tick at which the loan's health factor equals `hfBps`.
    function tickAtHealth(uint256 id, uint256 hfBps) external view returns (int24) {
        Loan memory l = loans[id];
        require(l.debt > 0, "lender: no debt");
        uint256 p = hfBps * uint256(l.debt) * 1e18 / (uint256(l.collateral) * LT_BPS);
        return TickLib.tickAtPriceX18(p);
    }

    /// @notice Sell `collAmount` of collateral on the pool and repay debt with the proceeds.
    ///         Only the guardian the owner chose may call it; surplus goes back to the owner.
    function deleverage(uint256 id, uint128 collAmount, uint256 minOut) external returns (uint256 repaid) {
        Loan storage l = loans[id];
        require(msg.sender == l.guardian && l.guardian != address(0), "lender: guardian");
        if (collAmount > l.collateral) collAmount = l.collateral;
        l.collateral -= collAmount;
        coll.approve(address(pool), collAmount);
        uint256 out = pool.swap(true, collAmount, minOut, address(this));
        repaid = out > l.debt ? l.debt : out;
        l.debt -= uint128(repaid);
        if (out > repaid) require(debtToken.transfer(l.owner, out - repaid), "lender: surplus");
        emit Deleveraged(id, collAmount, repaid, healthBps(id));
    }
}
