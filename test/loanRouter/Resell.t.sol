// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";
import {ILoanRouterV2Hooks} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2Hooks.sol";

import {IStakedUSDai} from "src/interfaces/IStakedUSDai.sol";
import {LoanRouterPositionManagerLogic} from "src/positionManagers/LoanRouterPositionManagerLogic.sol";

import {ResellBaseTest} from "./ResellBase.t.sol";

/**
 * @title Resell test
 * @author USD.AI Foundation
 *
 * @notice StakedUSDai sells part of its tranche through LoanRouterV2.resell(). The resale hook books the sold
 *         share as cash and keeps accruing the kept share from the last repayment. The tests sell in the first
 *         window, where the accrual clock and the router window both start at origination, so NAV does not move.
 */
contract ResellTest is ResellBaseTest {
    /*------------------------------------------------------------------------*/
    /* Test: seller */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A mid-window sale books the sold share as cash and does not move NAV
     */
    function test__ResellMidWindowKeepsNav() public {
        /* Originate and move to the middle of the first window */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateLoan(PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);

        /* Read the state before the sale */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        (uint256 depositsBefore,) = stakedUsdai.balances();
        (uint256 pendingBefore,) = stakedUsdai.loanRouterBalances();
        uint64 lastRepaymentBefore = _loanLastRepayment(oldHash);

        /* Resell 95% at the same rate */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE, RATE, SOLD_AMOUNT);
        (uint256 principal, uint256 interest) = _resell(oldTerms, newTerms, 0);
        bytes32 newHash = _loanHash(newTerms);

        /* NAV does not move */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved");

        /* Sold share is booked as cash, less the admin fee on interest */
        uint256 adminFee = interest * LOAN_ROUTER_ADMIN_FEE_RATE / 10_000;
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore + principal + interest - adminFee, "deposits");

        /* Pending balance drops by the sold share */
        (uint256 pendingAfter,) = stakedUsdai.loanRouterBalances();
        assertEq(pendingAfter, pendingBefore - principal, "pending");

        /* Kept share moves to the new hash with the old accrual clock */
        assertEq(_loanPendingBalance(newHash), PRINCIPAL - principal, "kept pending");
        assertEq(_loanAccrualRate(newHash), RATE * (PRINCIPAL - principal), "kept accrual rate");
        assertEq(_loanLastRepayment(newHash), lastRepaymentBefore, "accrual clock reset");
        assertEq(_loanLastRepayment(oldHash), 0, "old entry not cleared");
    }

    /**
     * @notice After a mid-window sale, the next repayment replaces the kept share estimate without moving NAV
     */
    function test__ResellThenRepaymentKeepsNav() public {
        /* Originate, move to the middle of the first window, and resell */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms,) = _originateLoan(PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE, RATE, SOLD_AMOUNT);
        _resell(oldTerms, newTerms, 0);

        /* Repay the first window at its deadline */
        _repayAtDeadline(newTerms);
    }

    /**
     * @notice A sale at new tranche rates keeps NAV at the sale and at the next repayment
     */
    function test__ResellAtNewRatesKeepsNav() public {
        /* Originate and move to the middle of the first window */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms,) = _originateLoan(PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);

        /* Buyer takes a lower rate and StakedUSDai keeps a higher rate at the same blended rate */
        uint256 buyerRate = RATE * 9 / 10;
        uint256 keptAmount = PRINCIPAL - SOLD_AMOUNT;
        uint256 sellerRate = (RATE * PRINCIPAL - buyerRate * SOLD_AMOUNT + keptAmount - 1) / keptAmount;

        /* Resell */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, sellerRate, buyerRate, SOLD_AMOUNT);
        _resell(oldTerms, newTerms, 0);

        /* NAV does not move at the sale */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved at sale");

        /* Kept share accrues at the new seller rate */
        bytes32 newHash = _loanHash(newTerms);
        assertEq(_loanAccrualRate(newHash), sellerRate * _loanPendingBalance(newHash), "kept accrual rate");

        /* NAV does not move at the next repayment */
        _repayAtDeadline(newTerms);
    }

    /**
     * @notice A dust sale that rounds the kept accrual rate above the old rate does not break the next repayment
     */
    function test__ResellDustAtHigherKeptRateThenRepayment() public {
        /* Originate and move to the middle of the first window */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateLoan(PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);

        /* Sell dust at the old rate and round the kept rate up, which passes the blended rate check */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE + 1, RATE, 1e14);
        uint256 oldAccrualRate = _loanAccrualRate(oldHash);
        _resell(oldTerms, newTerms, 0);

        /* Kept accrual rate is above the old accrual rate */
        assertGt(_loanAccrualRate(_loanHash(newTerms)), oldAccrualRate, "kept accrual rate not above old");

        /* Repay the first window at its deadline */
        (uint256 depositsBefore,) = stakedUsdai.balances();
        _repayAtDeadline(newTerms);

        /* Repayment hook books the cash */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertGt(depositsAfter, depositsBefore, "repayment hook failed");
    }

    /*------------------------------------------------------------------------*/
    /* Test: refinance and resale around a repayment */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A cash-in refinance in a repaid window and then a resale in the next window keep the accounting exact
     */
    function test__RefinanceThenResell() public {
        _refinanceAndResell(true, false, false);
    }

    /**
     * @notice A resale and then a cash-in refinance after the window repayment keep the accounting exact
     */
    function test__ResellThenRefinance() public {
        _refinanceAndResell(false, false, false);
    }

    /**
     * @notice A cash-out refinance in a repaid window and then a resale in the next window keep the accounting exact
     */
    function test__RefinanceCashOutThenResell() public {
        _refinanceAndResell(true, true, false);
    }

    /**
     * @notice A resale and then a cash-out refinance after the window repayment keep the accounting exact
     */
    function test__ResellThenRefinanceCashOut() public {
        _refinanceAndResell(false, true, false);
    }

    /**
     * @notice A refinance in a repaid window and then a resale at new rates in the next window keep the accounting
     * exact
     */
    function test__RefinanceThenResellAtNewRates() public {
        _refinanceAndResell(true, false, true);
    }

    /**
     * @notice A resale at new rates and then a refinance after the window repayment keep the accounting exact
     */
    function test__ResellAtNewRatesThenRefinance() public {
        _refinanceAndResell(false, false, true);
    }

    /**
     * @notice A resale and then a refinance that removes the tranche after the window repayment clear the accounting
     */
    function test__ResellThenRefinanceRemovedTranche() public {
        /* Originate a two-tranche loan with StakedUSDai as tranche 1 */
        (ILoanRouterV2.LoanTermsV2 memory terms,) =
            _originateTwoTrancheLoan(makeAddr("otherLender"), OTHER_PRINCIPAL, PRINCIPAL, RATE);

        /* Resell part of tranche 1 at new rates before the window is repaid */
        _warpMidWindow(terms);
        terms = _resellTranche(terms, 1, 20_000_000 ether, true);
        _assertLoanState(terms, 1);

        /* Repay the first window early, which a refinance needs */
        _repayWindow(terms, ILoanRouterV2(address(loanRouter)).deadlines(terms)[0] - 1 hours, 1);

        /* Build refinance terms that keep only the other lender */
        skip(10 minutes);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(terms);
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](1);
        trancheSpecs[0] = terms.trancheSpecs[0];
        newTerms.trancheSpecs = trancheSpecs;

        /* Compute the cash-in for the two removed tranches the way the router does */
        (,,, uint256 balance) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(terms));
        uint256 oldPrincipal = _principal(terms);
        uint256 cashIn = (terms.trancheSpecs[1].amount * balance + oldPrincipal - 1) / oldPrincipal
            + (terms.trancheSpecs[2].amount * balance + oldPrincipal - 1) / oldPrincipal;

        /* Fund the borrower for the cash-in */
        deal(address(usdai), users.borrower, cashIn);
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), cashIn);

        /* Refinance */
        ILoanRouterV2(address(loanRouter)).refinance(terms, newTerms, balance);

        /* Old entry is cleared and no new entry exists */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "old entry not cleared");
        assertEq(_loanLastRepayment(_loanHash(newTerms)), 0, "new entry exists");

        /* No pending balance, accrued interest or accrual rate is left */
        (uint256 totalPending, uint256 accrued) = stakedUsdai.loanRouterBalances();
        assertEq(totalPending, 0, "total pending");
        assertEq(accrued, 0, "accrued interest left");
        assertEq(stakedUsdai.accrualRate(), 0, "total accrual rate");
    }

    /**
     * @notice Refinance and resell around one window repayment, then do both in the opposite order around the next
     * @param refinanceFirst True to refinance before the resale around the first repayment
     * @param cashOut True to grow the tranche in each refinance, false to shrink it
     * @param newRates True to change the seller and buyer rates in each resale
     */
    function _refinanceAndResell(bool refinanceFirst, bool cashOut, bool newRates) internal {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateLoan(PRINCIPAL, RATE);

        /* Do both operations around the first repayment */
        terms = refinanceFirst
            ? _refinanceThenResell(terms, cashOut, newRates)
            : _resellThenRefinance(terms, cashOut, newRates);

        /* Do both operations in the opposite order around the second repayment */
        terms = refinanceFirst
            ? _resellThenRefinance(terms, cashOut, newRates)
            : _refinanceThenResell(terms, cashOut, newRates);

        /* Repay the third window at its deadline */
        _repayWindow(terms, ILoanRouterV2(address(loanRouter)).deadlines(terms)[2], 0);
    }

    /**
     * @notice Repay the current window early and refinance, then resell one second past the paid deadline
     * @param oldTerms Old loan terms
     * @param cashOut True to grow the tranche in the refinance, false to shrink it
     * @param newRates True to change the seller and buyer rates in the resale
     * @return newTerms New loan terms
     */
    function _refinanceThenResell(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        bool cashOut,
        bool newRates
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Repay the current window early, which a refinance needs */
        uint64 deadline = _nextDeadline(oldTerms);
        _repayWindow(oldTerms, deadline - 1 hours, 0);

        /* Refinance in the repaid window */
        skip(10 minutes);
        newTerms = _refinanceOrResell(oldTerms, true, cashOut, newRates);

        /* Resell one second past the paid deadline, the first time a sale can run */
        vm.warp(deadline + 1);
        newTerms = _refinanceOrResell(newTerms, false, cashOut, newRates);
    }

    /**
     * @notice Resell before the current window is repaid, then repay it early and refinance
     * @param oldTerms Old loan terms
     * @param cashOut True to grow the tranche in the refinance, false to shrink it
     * @param newRates True to change the seller and buyer rates in the resale
     * @return newTerms New loan terms
     */
    function _resellThenRefinance(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        bool cashOut,
        bool newRates
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Resell before the window is repaid */
        skip(10 minutes);
        newTerms = _refinanceOrResell(oldTerms, false, cashOut, newRates);

        /* Repay the current window early, which a refinance needs */
        _repayWindow(newTerms, _nextDeadline(newTerms) - 1 hours, 0);

        /* Refinance in the repaid window */
        skip(10 minutes);
        newTerms = _refinanceOrResell(newTerms, true, cashOut, newRates);
    }

    /**
     * @notice Refinance tranche 0 by 20% or resell 40% of it, then check the loan entry
     * @param oldTerms Old loan terms
     * @param isRefinance True to refinance, false to resell
     * @param cashOut True to grow the tranche in a refinance, false to shrink it
     * @param newRates True to change the seller and buyer rates in a resale
     * @return newTerms New loan terms
     */
    function _refinanceOrResell(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        bool isRefinance,
        bool cashOut,
        bool newRates
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Read the tranche amount */
        uint256 amount = oldTerms.trancheSpecs[0].amount;

        /* Refinance or resell */
        if (isRefinance) {
            newTerms = _refinance(oldTerms, cashOut ? amount * 12 / 10 : amount * 8 / 10);
        } else {
            newTerms = _resellTranche(oldTerms, 0, amount * 4 / 10, newRates);
        }

        /* Loan entry agrees with the totals */
        _assertLoanState(newTerms, 0);
    }

    /*------------------------------------------------------------------------*/
    /* Test: non-selling tranche */
    /*------------------------------------------------------------------------*/

    /**
     * @notice When another lender sells, StakedUSDai moves its entry to the new hash unchanged
     */
    function test__ResellByOtherLenderMovesEntry() public {
        /* Originate a two-tranche loan with StakedUSDai as tranche 1 */
        address otherLender = makeAddr("otherLender");
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) =
            _originateTwoTrancheLoan(otherLender, OTHER_PRINCIPAL, PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);

        /* Read the StakedUSDai entry and NAV before the sale */
        uint256 accrualRateBefore = _loanAccrualRate(oldHash);
        uint256 pendingBefore = _loanPendingBalance(oldHash);
        uint64 lastRepaymentBefore = _loanLastRepayment(oldHash);
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        (uint256 depositsBefore,) = stakedUsdai.balances();

        /* Other lender sells part of tranche 0 */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE, RATE, OTHER_PRINCIPAL / 2);
        _resell(oldTerms, newTerms, 0);
        bytes32 newHash = _loanHash(newTerms);

        /* StakedUSDai entry moves unchanged and its cash and NAV do not move */
        assertEq(_loanAccrualRate(newHash), accrualRateBefore, "accrual rate");
        assertEq(_loanPendingBalance(newHash), pendingBefore, "pending");
        assertEq(_loanLastRepayment(newHash), lastRepaymentBefore, "accrual clock");
        assertEq(_loanLastRepayment(oldHash), 0, "old entry not cleared");
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore, "deposits");
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved");
    }

    /*------------------------------------------------------------------------*/
    /* Test: hook guards */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Only the loan router can call the resale hook
     */
    function test__OnLoanResoldRevertsForNonRouter() public {
        /* Originate and build resale terms */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateLoan(PRINCIPAL, RATE);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE, RATE, SOLD_AMOUNT);

        /* Call the hook directly */
        vm.expectRevert(LoanRouterPositionManagerLogic.InvalidCaller.selector);
        ILoanRouterV2Hooks(address(stakedUsdai)).onLoanResold(
            oldTerms, newTerms, oldHash, _loanHash(newTerms), 0, 1, 1, 0
        );
    }

    /**
     * @notice The resale hook reverts for a loan StakedUSDai does not track
     */
    function test__OnLoanResoldRevertsForUntrackedLoan() public {
        /* Build terms with StakedUSDai as lender but no originated loan */
        ILoanRouterV2.LoanTermsV2 memory oldTerms = createLoanTerms(PRINCIPAL, collateralTokenIds, address(usdai));
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE_10_PCT, RATE_10_PCT, 1 ether);

        /* Call the hook as the router */
        vm.expectRevert(LoanRouterPositionManagerLogic.LoanNotFound.selector);
        vm.prank(address(loanRouter));
        ILoanRouterV2Hooks(address(stakedUsdai)).onLoanResold(
            oldTerms, newTerms, _loanHash(oldTerms), _loanHash(newTerms), 0, 0, 0, 0
        );
    }

    /**
     * @notice The resale hook reverts when the new hash is already tracked
     */
    function test__OnLoanResoldRevertsForTrackedNewLoan() public {
        /* Originate a loan and use its hash as both the old and new hash */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateLoan(PRINCIPAL, RATE);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(oldTerms, 0, RATE, RATE, SOLD_AMOUNT);

        /* Call the hook as the router */
        vm.expectRevert(LoanRouterPositionManagerLogic.DuplicateOrigination.selector);
        vm.prank(address(loanRouter));
        ILoanRouterV2Hooks(address(stakedUsdai)).onLoanResold(oldTerms, newTerms, oldHash, oldHash, 0, 0, 0, 0);
    }
}
