// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {IStakedUSDai} from "src/interfaces/IStakedUSDai.sol";

import {ResellBaseTest} from "./ResellBase.t.sol";

/**
 * @title Base test setup for the grace period interest delay
 * @author USD.AI Foundation
 */
abstract contract BaseGracePeriodDelayTest is ResellBaseTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Time after a repayment deadline with no grace period interest */
    uint64 internal constant INTEREST_DELAY = 3 days;

    /* Max grace period interest delay that the interest rate models accept */
    uint64 internal constant MAX_INTEREST_DELAY = 14 days;

    /*------------------------------------------------------------------------*/
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice StakedUSDai accounting at one point in time
     * @param nav Optimistic net asset value
     * @param depositSharePrice Optimistic share price
     * @param redemptionSharePrice Conservative share price
     * @param deposits Deposits balance
     * @param pending Pending loan balance
     * @param accrued Accrued loan interest before the admin fee
     * @param poolRate Pool accrual rate
     * @param timelock Deposit timelock balance
     * @param adminFees USDai balance of the admin fee recipient
     * @param tokens USDai balance of StakedUSDai
     */
    struct Accounting {
        uint256 nav;
        uint256 depositSharePrice;
        uint256 redemptionSharePrice;
        uint256 deposits;
        uint256 pending;
        uint256 accrued;
        uint256 poolRate;
        uint256 timelock;
        uint256 adminFees;
        uint256 tokens;
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Originate a USDai loan with a grace period interest delay and StakedUSDai as the lender
     * @param principal Principal amount in USDai
     * @param rate Tranche rate per second scaled by 1e18
     * @param interestDelay Grace period interest delay in seconds
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateDelayLoan(
        uint256 principal,
        uint256 rate,
        uint64 interestDelay
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Build the loan terms */
        terms = _loanTerms(principal, rate, collateralTokenIds);

        /* Set the grace period interest delay */
        terms.interestRateSpec.options = _rateModelOptions(interestDelay);

        /* Originate the loan */
        loanTermsHash = _originateTerms(terms);
    }

    /**
     * @notice Read the StakedUSDai accounting
     * @return accounting StakedUSDai accounting
     */
    function _accounting() internal view returns (Accounting memory accounting) {
        /* Read the optimistic net asset value */
        accounting.nav = IStakedUSDai(address(stakedUsdai)).nav();

        /* Read the optimistic share price */
        accounting.depositSharePrice = stakedUsdai.depositSharePrice();

        /* Read the conservative share price */
        accounting.redemptionSharePrice = stakedUsdai.redemptionSharePrice();

        /* Read the deposits balance */
        (accounting.deposits,) = stakedUsdai.balances();

        /* Read the pending loan balance and the accrued loan interest */
        (accounting.pending, accounting.accrued) = stakedUsdai.loanRouterBalances();

        /* Read the pool accrual rate */
        accounting.poolRate = stakedUsdai.accrualRate();

        /* Read the deposit timelock balance */
        accounting.timelock = stakedUsdai.depositTimelockBalance();

        /* Read the admin fee recipient balance */
        accounting.adminFees = IERC20(address(usdai)).balanceOf(users.adminFeeRecipient);

        /* Read the StakedUSDai token balance */
        accounting.tokens = IERC20(address(usdai)).balanceOf(address(stakedUsdai));
    }

    /**
     * @notice Compute the admin fee on an interest amount
     * @param interest Interest amount
     * @return Admin fee amount
     */
    function _adminFee(
        uint256 interest
    ) internal pure returns (uint256) {
        return interest * LOAN_ROUTER_ADMIN_FEE_RATE / BASIS_POINTS_SCALE;
    }

    /**
     * @notice Read one deadline of the loan schedule
     * @param terms Loan terms
     * @param index Window index
     * @return Deadline timestamp
     */
    function _deadline(ILoanRouterV2.LoanTermsV2 memory terms, uint256 index) internal view returns (uint64) {
        return loanRouter.deadlines(terms)[index];
    }

    /**
     * @notice Read the router balance of a loan
     * @param terms Loan terms
     * @return balance Scaled loan balance
     */
    function _routerBalance(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256 balance) {
        (,,, balance) = loanRouter.loanState(_loanHash(terms));
    }

    /**
     * @notice Repay a loan as the borrower with an exact amount
     * @param terms Loan terms
     * @param amount Amount offered to the router
     * @return repaid Amount that the router pulled
     */
    function _repay(ILoanRouterV2.LoanTermsV2 memory terms, uint256 amount) internal returns (uint256 repaid) {
        /* Fund the borrower */
        deal(address(usdai), users.borrower, amount);

        /* Approve the router */
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), amount);

        /* Repay as the borrower */
        vm.prank(users.borrower);
        repaid = loanRouter.repay(terms, amount);
    }

    /**
     * @notice Warp to a timestamp and repay the quoted amount
     * @param terms Loan terms
     * @param timestamp Repayment timestamp
     * @return principalPayment Quoted principal
     * @return interestPayment Quoted interest
     */
    function _repayQuoteAt(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 timestamp
    ) internal returns (uint256 principalPayment, uint256 interestPayment) {
        /* Move to the repayment timestamp */
        vm.warp(timestamp);

        /* Quote the payment due */
        uint256 feePayment;
        (principalPayment, interestPayment, feePayment) = loanRouter.quote(terms);

        /* Repay the quoted amount */
        _repay(terms, principalPayment + interestPayment + feePayment);
    }
}
