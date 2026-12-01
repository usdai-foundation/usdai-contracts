// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";
import {ILoanRouterV2Hooks} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2Hooks.sol";

import {IStakedUSDai} from "src/interfaces/IStakedUSDai.sol";
import {LoanRouterPositionManagerLogic} from "src/positionManagers/LoanRouterPositionManagerLogic.sol";

import {ResellBaseTest} from "./ResellBase.t.sol";

/**
 * @title Resell full test
 * @author USD.AI Foundation
 *
 * @notice StakedUSDai sells its whole tranche through LoanRouterV2.resell(). The buyer takes the sold slot with
 *         the same amount and rate. The resale hook books the proceeds as cash, removes the whole pending balance
 *         and accrual rate of the loan, and creates no entry for the new loan.
 */
contract ResellFullTest is ResellBaseTest {
    /*------------------------------------------------------------------------*/
    /* Test: seller */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A mid-window full sale closes the entry, books the proceeds as cash and does not move NAV
     */
    function test__FullResellMidWindowClosesEntryAndKeepsNav() public {
        /* Originate and move to the middle of the first window */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateLoan(PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);

        /* Read the state before the sale */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        (uint256 depositsBefore,) = stakedUsdai.balances();
        (uint256 pendingBefore,) = stakedUsdai.loanRouterBalances();
        uint256 accrualRateBefore = stakedUsdai.accrualRate();
        uint256 oldPendingBalance = _loanPendingBalance(oldHash);
        uint256 oldAccrualRate = _loanAccrualRate(oldHash);

        /* Resell the whole tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(oldTerms, 0);
        (uint256 principal, uint256 interest) = _resell(oldTerms, newTerms, 0);
        bytes32 newHash = _loanHash(newTerms);

        /* NAV does not move */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved");

        /* Proceeds are booked as cash, less the admin fee on interest */
        uint256 adminFee = interest * LOAN_ROUTER_ADMIN_FEE_RATE / 10_000;
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore + principal + interest - adminFee, "deposits");

        /* Pending balance drops by the whole old entry */
        (uint256 pendingAfter,) = stakedUsdai.loanRouterBalances();
        assertEq(pendingAfter, pendingBefore - oldPendingBalance, "pending");

        /* Accrual rate drops by the old entry rate */
        assertEq(stakedUsdai.accrualRate(), accrualRateBefore - oldAccrualRate, "accrual rate");

        /* Old entry is cleared and no new entry exists */
        assertEq(_loanLastRepayment(oldHash), 0, "old entry not cleared");
        assertEq(_loanLastRepayment(newHash), 0, "new entry exists");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice After a full sale, the next repayment does not book cash to StakedUSDai
     */
    function test__FullResellThenRepaymentDoesNotTouchStakedUsdai() public {
        /* Originate, move to the middle of the first window, and resell the whole tranche */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms,) = _originateLoan(PRINCIPAL, RATE);
        _warpMidWindow(oldTerms);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(oldTerms, 0);
        _resell(oldTerms, newTerms, 0);

        /* Repay the first window at its deadline */
        (uint256 depositsBefore,) = stakedUsdai.balances();
        _repayAtDeadline(newTerms);

        /* StakedUSDai deposits do not move */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore, "deposits");
    }

    /**
     * @notice A full sale sends the admin fee on the sold interest to the admin fee recipient
     */
    function test__FullResellPaysAdminFeeOnInterest() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms,) = _originateLoan(PRINCIPAL, RATE);

        /* Move to the middle of the first window */
        _warpMidWindow(oldTerms);

        /* Read the admin fee recipient balance before the sale */
        uint256 adminBalanceBefore = IERC20(address(usdai)).balanceOf(users.adminFeeRecipient);

        /* Resell the whole tranche */
        (, uint256 interest) = _fullResell(oldTerms, 0, false);

        /* Sale pays accrued interest */
        assertGt(interest, 0, "no interest");

        /* Admin fee recipient gets the admin fee on the interest */
        assertEq(
            IERC20(address(usdai)).balanceOf(users.adminFeeRecipient),
            adminBalanceBefore + interest * LOAN_ROUTER_ADMIN_FEE_RATE / 10_000,
            "admin fee"
        );
    }

    /**
     * @notice A full sale just past an early repaid deadline pays one second of interest, writes off the interest
     * booked from the early repayment to the deadline and closes the entry
     */
    function test__FullResellAfterEarlyRepaymentWritesOffEarlyInterest() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateLoan(PRINCIPAL, RATE);

        /* Repay the first window early */
        uint64 deadline = ILoanRouterV2(address(loanRouter)).deadlines(terms)[0];
        _repayWindow(terms, deadline - 1 hours, 0);

        /* Move one second past the paid deadline, the first time a sale can run */
        vm.warp(deadline + 1);

        /* Resell the whole tranche */
        (, uint256 interest) = _fullResell(terms, 0, true);

        /* Sale pays the interest of the one second in the new window */
        assertGt(interest, 0, "interest");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice A full sale in the middle of the second window keeps NAV and closes the entry
     */
    function test__FullResellInLaterWindowKeepsNav() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateLoan(PRINCIPAL, RATE);

        /* Repay the first window at its deadline */
        _repayAtDeadline(terms);

        /* Read the first two deadlines */
        uint64[] memory deadlines = ILoanRouterV2(address(loanRouter)).deadlines(terms);

        /* Move to the middle of the second window */
        vm.warp(deadlines[0] + (deadlines[1] - deadlines[0]) / 2);

        /* Resell the whole tranche */
        _fullResell(terms, 0, false);

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice A full sale of the second tranche keeps NAV and closes the entry
     */
    function test__FullResellOfSecondTrancheClosesEntry() public {
        /* Originate a two-tranche loan with StakedUSDai as tranche 1 */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) =
            _originateTwoTrancheLoan(makeAddr("otherLender"), OTHER_PRINCIPAL, PRINCIPAL, RATE);

        /* Move to the middle of the first window */
        _warpMidWindow(oldTerms);

        /* Resell the whole tranche 1 */
        (ILoanRouterV2.LoanTermsV2 memory newTerms,) = _fullResell(oldTerms, 1, false);

        /* Old entry is cleared */
        assertEq(_loanLastRepayment(oldHash), 0, "old entry not cleared");

        /* No new entry exists */
        assertEq(_loanLastRepayment(_loanHash(newTerms)), 0, "new entry exists");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice After a full sale, NAV does not accrue
     */
    function test__FullResellNoAccrualAfterSale() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateLoan(PRINCIPAL, RATE);

        /* Move to the middle of the first window */
        _warpMidWindow(terms);

        /* Resell the whole tranche */
        _fullResell(terms, 0, false);

        /* Read NAV after the sale */
        uint256 navAfterSale = IStakedUSDai(address(stakedUsdai)).nav();

        /* Move forward 30 days */
        skip(30 days);

        /* NAV does not move */
        assertEq(IStakedUSDai(address(stakedUsdai)).nav(), navAfterSale, "NAV accrued");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice A full sale after a late repayment in the grace period raises NAV by the interest between the first
     * deadline and the repayment
     */
    function test__FullResellAfterLateRepaymentMovesNavByTimingDifference() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateLoan(PRINCIPAL, RATE);

        /* Read the first two deadlines */
        uint64[] memory deadlines = ILoanRouterV2(address(loanRouter)).deadlines(terms);

        /* Repay the first window one day late, inside the grace period */
        _repayWindow(terms, deadlines[0] + 1 days, 0);

        /* Move to the middle of the second window */
        vm.warp(deadlines[0] + (deadlines[1] - deadlines[0]) / 2);

        /* Compute the expected NAV gain */
        uint256 gain = _lateRepaymentGain(loanHash, deadlines[0]);

        /* Read NAV before the sale */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();

        /* Resell the whole tranche */
        _resell(terms, _buildFullResaleTerms(terms, 0), 0);

        /* NAV rises by the interest StakedUSDai did not book */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore + gain, NAV_TOLERANCE, "NAV gain");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: full resale after other changes */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A partial sale and then a full sale in one window close the entry
     */
    function test__FullResellAfterPartialResellClosesEntry() public {
        _changeThenFullResell(false, PRINCIPAL * 4 / 10);
    }

    /**
     * @notice A cash-in refinance in a repaid window and then a full sale in the next window close the entry
     */
    function test__RefinanceThenFullResell() public {
        _changeThenFullResell(true, PRINCIPAL * 8 / 10);
    }

    /**
     * @notice A cash-out refinance in a repaid window and then a full sale in the next window close the entry
     */
    function test__RefinanceCashOutThenFullResell() public {
        _changeThenFullResell(true, PRINCIPAL * 12 / 10);
    }

    /**
     * @notice A refinance after a full sale does not book cash to StakedUSDai
     */
    function test__FullResellThenRefinanceDoesNotTouchStakedUsdai() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateLoan(PRINCIPAL, RATE);

        /* Resell the whole tranche before the window is repaid */
        _warpMidWindow(terms);
        (ILoanRouterV2.LoanTermsV2 memory newTerms,) = _fullResell(terms, 0, false);

        /* Borrower repays the window at its deadline, which a refinance needs */
        _repayAtDeadline(newTerms);

        /* Read deposits before the refinance */
        (uint256 depositsBefore,) = stakedUsdai.balances();

        /* Refinance with a borrower cash-in */
        _refinance(newTerms, PRINCIPAL * 8 / 10);

        /* StakedUSDai deposits do not move */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore, "deposits");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice Refinance tranche 0 in a repaid window or partly resell it mid-window, then resell it in full
     * @param isRefinance True to refinance, false to resell part of the tranche
     * @param amount New tranche amount on a refinance, or amount sold on a partial sale
     */
    function _changeThenFullResell(bool isRefinance, uint256 amount) internal {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateLoan(PRINCIPAL, RATE);

        /* Read the first deadline */
        uint64 deadline = ILoanRouterV2(address(loanRouter)).deadlines(terms)[0];

        /* Refinance in an early repaid window, or resell part of the tranche mid-window */
        if (isRefinance) {
            /* Repay the first window early, which a refinance needs */
            _repayWindow(terms, deadline - 1 hours, 0);

            /* Refinance in the repaid window */
            skip(10 minutes);
            terms = _refinance(terms, amount);
        } else {
            /* Resell part of the tranche mid-window */
            _warpMidWindow(terms);
            terms = _resellTranche(terms, 0, amount, false);
        }

        /* Loan entry agrees with the totals */
        _assertLoanState(terms, 0);

        /* Move one second past the paid deadline after a refinance, or forward in the same window after a sale */
        if (isRefinance) vm.warp(deadline + 1);
        else skip(10 minutes);

        /* Resell the whole tranche, which writes off the early interest after a refinance */
        _fullResell(terms, 0, isRefinance);

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: non-selling tranche */
    /*------------------------------------------------------------------------*/

    /**
     * @notice When another lender sells its whole tranche, StakedUSDai moves its entry to the new hash unchanged
     */
    function test__FullResellByOtherLenderMovesEntry() public {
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

        /* Other lender sells the whole tranche 0 */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(oldTerms, 0);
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
    /* Test: other loans */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A full sale of one loan leaves the entry of another loan and its share of the totals unchanged
     */
    function test__FullResellLeavesOtherLoanUnchanged() public {
        /* Originate loan A */
        (ILoanRouterV2.LoanTermsV2 memory termsA,) = _originateLoan(PRINCIPAL, RATE);

        /* Originate loan B with other collateral */
        (ILoanRouterV2.LoanTermsV2 memory termsB, bytes32 hashB) = _originateLoan(PRINCIPAL, RATE, collateralTokenIds2);

        /* Move to the middle of the first window */
        _warpMidWindow(termsA);

        /* Read the loan B entry */
        uint256 accrualRateB = _loanAccrualRate(hashB);

        /* Read the loan B pending balance */
        uint256 pendingB = _loanPendingBalance(hashB);

        /* Read the loan B accrual clock */
        uint64 lastRepaymentB = _loanLastRepayment(hashB);

        /* Resell the whole tranche of loan A, which also checks NAV */
        _fullResell(termsA, 0, false);

        /* Loan B accrual rate does not move */
        assertEq(_loanAccrualRate(hashB), accrualRateB, "loan B accrual rate");

        /* Loan B pending balance does not move */
        assertEq(_loanPendingBalance(hashB), pendingB, "loan B pending");

        /* Loan B accrual clock does not move */
        assertEq(_loanLastRepayment(hashB), lastRepaymentB, "loan B accrual clock");

        /* Read the totals */
        (uint256 totalPending, uint256 accrued) = stakedUsdai.loanRouterBalances();

        /* Total pending balance is the loan B pending balance */
        assertEq(totalPending, pendingB, "total pending");

        /* Total accrual rate is the loan B accrual rate */
        assertEq(stakedUsdai.accrualRate(), accrualRateB, "total accrual rate");

        /* Loan B interest stays booked */
        assertGt(accrued, 0, "no accrued interest");

        /* Repay the first window of loan B at its deadline */
        _repayAtDeadline(termsB);

        /* Loan B entry agrees with the totals */
        _assertLoanState(termsB, 0);

        /* Read the accrued interest after the repayment */
        (, accrued) = stakedUsdai.loanRouterBalances();

        /* No accrued interest is left */
        assertEq(accrued, 0, "accrued interest left");
    }

    /*------------------------------------------------------------------------*/
    /* Test: conversion from escrow */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A full sale in the block of an escrow origination pays par only, keeps NAV and leaves no state
     */
    function test__FullResellAtConversionFromEscrowPaysPar() public {
        /* Build single-tranche loan terms */
        ILoanRouterV2.LoanTermsV2 memory terms = _loanTerms(PRINCIPAL, RATE, collateralTokenIds);

        /* Keep the terms valid after the escrow period */
        terms.expiration = uint64(block.timestamp + 37 days);

        /* Hash the loan terms */
        bytes32 loanHash = _loanHash(terms);

        /* Give StakedUSDai idle USDai for the escrow deposit */
        _fundStrategyIdle(PRINCIPAL);

        /* Deposit the principal into the escrow timelock */
        vm.prank(users.manager);
        stakedUsdai.depositLoanEscrowTimelock(loanHash, PRINCIPAL, RATE_10_PCT);

        /* Let the escrow earn interest */
        skip(30 days);

        /* Borrower escrows the collateral into the collateral timelock */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Build the deposit info for the escrow timelock */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](1);
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.EscrowTimelock, data: ""});

        /* Originate as the originator */
        ILoanRouterV2(address(loanRouter)).originate(terms, depositInfos, new bytes[](0));

        /* Read NAV after the origination */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();

        /* Read deposits after the origination */
        (uint256 depositsBefore,) = stakedUsdai.balances();

        /* Resell the whole tranche in the same block */
        (uint256 principal, uint256 interest) = _resell(terms, _buildFullResaleTerms(terms, 0), 0);

        /* Sale pays no interest */
        assertEq(interest, 0, "interest");

        /* Par is the principal */
        assertEq(principal, PRINCIPAL, "par");

        /* Deposits rise by par */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore + principal, "deposits");

        /* NAV does not move */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved");

        /* No deposit timelock balance is left */
        assertEq(stakedUsdai.depositTimelockBalance(), 0, "deposit timelock balance");

        /* No escrow interest is left */
        assertEq(escrowTimelock.accrued(), 0, "escrow accrued");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: hook guards */
    /*------------------------------------------------------------------------*/

    /**
     * @notice The full sale hook reverts for a loan StakedUSDai does not track
     */
    function test__OnLoanResoldFullSaleRevertsForUntrackedLoan() public {
        /* Build terms with StakedUSDai as lender but no originated loan */
        ILoanRouterV2.LoanTermsV2 memory oldTerms = createLoanTerms(PRINCIPAL, collateralTokenIds, address(usdai));

        /* Build full resale terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(oldTerms, 0);

        /* Expect the hook to revert */
        vm.expectRevert(LoanRouterPositionManagerLogic.LoanNotFound.selector);

        /* Call the hook as the router */
        vm.prank(address(loanRouter));
        ILoanRouterV2Hooks(address(stakedUsdai)).onLoanResold(
            oldTerms, newTerms, _loanHash(oldTerms), _loanHash(newTerms), 0, 0, 0, 0
        );
    }

    /**
     * @notice The full sale hook reverts when the new hash is already tracked
     */
    function test__OnLoanResoldFullSaleRevertsForTrackedNewLoan() public {
        /* Originate a loan */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateLoan(PRINCIPAL, RATE);

        /* Build full resale terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(oldTerms, 0);

        /* Expect the hook to revert */
        vm.expectRevert(LoanRouterPositionManagerLogic.DuplicateOrigination.selector);

        /* Call the hook as the router with the old hash as the new hash */
        vm.prank(address(loanRouter));
        ILoanRouterV2Hooks(address(stakedUsdai)).onLoanResold(oldTerms, newTerms, oldHash, oldHash, 0, 0, 0, 0);
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Resell a whole tranche, then check the NAV change and that the proceeds are booked as cash
     * @param oldTerms Old loan terms
     * @param trancheIndex Index of the tranche sold
     * @param repaidEarly True if the last window was repaid early, so the sale writes off the interest booked from
     *        that repayment to the window deadline
     * @return newTerms Resale loan terms
     * @return interest Accrued interest paid to the seller
     */
    function _fullResell(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        uint8 trancheIndex,
        bool repaidEarly
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms, uint256 interest) {
        /* Read NAV before the sale */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();

        /* Read deposits before the sale */
        (uint256 depositsBefore,) = stakedUsdai.balances();

        /* Compute the expected NAV drop */
        uint256 drop = repaidEarly ? _writtenOffInterest(oldTerms) : 0;

        /* Build the full resale terms */
        newTerms = _buildFullResaleTerms(oldTerms, trancheIndex);

        /* Resell the whole tranche */
        uint256 principal;
        (principal, interest) = _resell(oldTerms, newTerms, trancheIndex);

        /* NAV drops by the written off early interest after an early repayment, or does not move */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore - drop, NAV_TOLERANCE, "NAV moved");

        /* Proceeds are booked as cash, less the admin fee on interest */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(
            depositsAfter,
            depositsBefore + principal + interest - interest * LOAN_ROUTER_ADMIN_FEE_RATE / 10_000,
            "deposits"
        );
    }

    /**
     * @notice Compute the interest StakedUSDai booked on a loan from its early repayment to the paid deadline, less
     * the admin fee
     * @param terms Loan terms
     * @return Interest net of the admin fee
     */
    function _writtenOffInterest(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256) {
        /* Read the paid deadline, which is the start of the current window */
        (, uint16 repaymentCount,,) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(terms));
        uint256 paidDeadline = ILoanRouterV2(address(loanRouter)).deadlines(terms)[repaymentCount - 1];

        /* Compute the interest from the last repayment to the paid deadline, in the 1e18 scale of the accrual rate */
        bytes32 loanHash = _loanHash(terms);
        uint256 accrued = _loanAccrualRate(loanHash) * (paidDeadline - _loanLastRepayment(loanHash)) / 1e18;

        return accrued - accrued * LOAN_ROUTER_ADMIN_FEE_RATE / 10_000;
    }

    /**
     * @notice Compute the interest the router pays from the window start that StakedUSDai did not book because its
     * clock starts at a later repayment, less the admin fee
     * @param loanHash Loan terms hash
     * @param windowStart Start of the current window
     * @return Interest net of the admin fee
     */
    function _lateRepaymentGain(bytes32 loanHash, uint256 windowStart) internal view returns (uint256) {
        /* Compute the interest from the window start to the last repayment, in the 1e18 scale of the accrual rate */
        uint256 gain = _loanAccrualRate(loanHash) * (_loanLastRepayment(loanHash) - windowStart) / 1e18;

        return gain - gain * LOAN_ROUTER_ADMIN_FEE_RATE / 10_000;
    }
}
