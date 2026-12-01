// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Grace period interest delay resale test
 * @author USD.AI Foundation
 *
 * @notice StakedUSDai sells its tranche after a late payment inside the grace period interest delay. The resale
 *         ignores the delay, so the buyer pays the seller interest from the first deadline. The StakedUSDai accrual
 *         clock starts at the late payment, so the sale books one extra day of interest on the sold share.
 */
contract GracePeriodDelayResellTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Time from the first deadline to the late payment */
    uint64 internal constant LATE_PAYMENT_DELAY = 1 days;

    /* Rounding tolerance for the one day estimate of a NAV gain */
    uint256 internal constant ESTIMATE_TOLERANCE = 10;

    /* USDai staked so the share prices have shares to divide by */
    uint256 internal constant STAKE = 1_000_000 ether;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        /* Deploy the stack and the models */
        super.setUp();

        /* Fund the staker */
        deal(address(usdai), users.normalUser1, STAKE);

        /* Approve StakedUSDai */
        vm.prank(users.normalUser1);
        IERC20(address(usdai)).approve(address(stakedUsdai), STAKE);

        /* Stake */
        vm.prank(users.normalUser1);
        stakedUsdai.deposit(STAKE, users.normalUser1);
    }

    /*------------------------------------------------------------------------*/
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice StakedUSDai state before a resale
     * @param before StakedUSDai accounting
     * @param pending Pending balance of the old loan entry
     * @param lastRepayment Accrual clock of the old loan entry
     */
    struct SaleState {
        Accounting before;
        uint256 pending;
        uint64 lastRepayment;
    }

    /*------------------------------------------------------------------------*/
    /* Test: resale after a late payment inside the delay */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A partial sale at the same rates books the extra day of sold share interest as a NAV gain
     */
    function test__Resell_PartialSameRatesAfterLatePayment() public {
        /* Originate and pay the first window late */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoan();

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Read the state before the sale */
        SaleState memory state = _preResale(terms);

        /* Sell 95% at the same rates */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _resellTranche(terms, 0, SOLD_AMOUNT, false);

        /* Check the hook and read the sold par */
        (uint256 principal,) = _assertResale(state, terms, newTerms);

        /* Read the NAV gain */
        uint256 gain = _accounting().nav - state.before.nav;

        /* Gain is one day of sold share interest, from the first deadline to the late payment */
        assertApproxEqAbs(
            gain, _net(RATE * principal * LATE_PAYMENT_DELAY / FIXED_POINT_SCALE), ESTIMATE_TOLERANCE, "one day gain"
        );

        /* Gain at the pinned fork block */
        assertEq(gain, 10_308_443_556_779_280_000_000, "exact gain");
    }

    /**
     * @notice A partial sale at new rates books the extra day of buyer rate interest as a NAV gain
     */
    function test__Resell_PartialNewRatesAfterLatePayment() public {
        /* Originate and pay the first window late */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoan();

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Read the state before the sale */
        SaleState memory state = _preResale(terms);

        /* Sell 95% at a lower buyer rate and a higher seller rate */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _resellTranche(terms, 0, SOLD_AMOUNT, true);

        /* Check the hook */
        _assertResale(state, terms, newTerms);

        /* Kept share accrues at the new seller rate */
        assertGt(newTerms.trancheSpecs[0].rate, RATE, "seller rate");
    }

    /**
     * @notice A full sale closes the entry and books the extra day of interest as a NAV gain
     */
    function test__Resell_FullAfterLatePayment() public {
        /* Originate and pay the first window late */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoan();

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Read the state before the sale */
        SaleState memory state = _preResale(terms);

        /* Build the full resale terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(terms, 0);

        /* Sell the whole tranche */
        _resell(terms, newTerms, 0);

        /* Check the hook and read the sold par */
        (uint256 principal,) = _assertResale(state, terms, newTerms);

        /* Gain is one day of interest on the whole balance */
        assertApproxEqAbs(
            _accounting().nav - state.before.nav,
            _net(RATE * principal * LATE_PAYMENT_DELAY / FIXED_POINT_SCALE),
            ESTIMATE_TOLERANCE,
            "one day gain"
        );

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: resale of an unpaid window at the deadline */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A sale of an unpaid window at its deadline pays the whole window interest of the sold share
     */
    function test__Resell_UnpaidWindowAtDeadline() public {
        /* Originate with the delay */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move to the first deadline */
        vm.warp(_deadline(terms, 0));

        /* Read the state before the sale */
        SaleState memory state = _preResale(terms);

        /* Sell 95% at the same rates */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _resellTranche(terms, 0, SOLD_AMOUNT, false);

        /* Check the hook */
        _assertResale(state, terms, newTerms);
    }

    /**
     * @notice A sale of an unpaid window one second after its deadline reverts inside the delay
     */
    function test__Resell_RevertWhen_UnpaidWindowAfterDeadline() public {
        /* Originate with the delay */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move one second past the first deadline */
        vm.warp(_deadline(terms, 0) + 1);

        /* Build the resale terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(terms, 0, RATE, RATE, SOLD_AMOUNT);

        /* Read the router balance */
        uint256 balance = _routerBalance(terms);

        /* Read the state before the sale */
        Accounting memory before = _accounting();

        /* Expect the overdue revert */
        vm.expectRevert(abi.encodeWithSelector(ILoanRouterV2.InvalidLoanTerms.selector, "Current Window Overdue"));

        /* Try to sell */
        ILoanRouterV2(address(loanRouter)).resell(terms, newTerms, balance, 0);

        /* StakedUSDai does not change */
        _assertHook(before, _accounting(), 0, 0, 0, before.accrued, before.poolRate);
    }

    /*------------------------------------------------------------------------*/
    /* Test: payments after a resale inside the delay */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A standalone prepayment after the sale, in the amendable period after the next window payment, pays the
     * kept share prepayment to StakedUSDai
     */
    function test__Resell_ThenStandalonePrepayment() public {
        /* Sell 95% once the delay is over */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoanSold();

        /* Pay the second window at its deadline, so the window is repaid */
        _payWindow(terms, _deadline(terms, 1));

        /* Move inside the amendable period after that deadline */
        vm.warp(_deadline(terms, 1) + 1 days);

        /* Prepay 10% of the principal */
        _prepay(terms, PRINCIPAL / 10);
    }

    /**
     * @notice A payoff after the sale, in the amendable period after the next window payment, pays no window interest.
     * The
     * buyer gets back only its share of the balance
     */
    function test__Resell_ThenPayoffWhileAmendable() public {
        /* Sell 95% once the delay is over */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoanSold();

        /* Pay the second window at its deadline, so the window is repaid */
        _payWindow(terms, _deadline(terms, 1));

        /* Move inside the amendable period after that deadline */
        vm.warp(_deadline(terms, 1) + 1 days);

        /* Read the deposits and the buyer balance before the payoff */
        (uint256 depositsBefore,) = stakedUsdai.balances();
        uint256 buyerBefore = IERC20(address(usdai)).balanceOf(buyer);

        /* Read the balance before the payoff */
        uint256 balance = _routerBalance(terms);

        /* Pay off the whole balance */
        uint256 keptPrepayment = _prepay(terms, balance);

        /* Deposits rise by the kept share of the payoff only */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertEq(depositsAfter, depositsBefore + keptPrepayment, "deposits");

        /* Buyer gets back its share of the balance and no interest */
        assertEq(IERC20(address(usdai)).balanceOf(buyer), buyerBefore + (balance - keptPrepayment), "buyer balance");

        /* Loan entry is gone */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "entry not cleared");

        /* No pending balance, accrued interest or accrual rate is left */
        _assertNoLoanState();
    }

    /**
     * @notice A window payment at the next deadline books the extra day of kept share interest as a NAV gain
     */
    function test__Resell_ThenWindowPaymentAtDeadline() public {
        /* Sell 95% at the end of the delay */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoanSold();

        /* Read the kept accrual rate */
        uint256 keptRate = _loanAccrualRate(_loanHash(terms));

        /* Pay the second window at its deadline */
        (, uint256 navBefore, uint256 navAfter) = _payWindow(terms, _deadline(terms, 1));

        /* Gain is one day of kept share interest, from the first deadline to the late payment */
        assertApproxEqAbs(
            navAfter - navBefore,
            _net(keptRate * LATE_PAYMENT_DELAY / FIXED_POINT_SCALE),
            ESTIMATE_TOLERANCE,
            "one day gain"
        );
    }

    /*------------------------------------------------------------------------*/
    /* Test: resale and refinance inside the delay */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A resale and then a cash-in refinance inside the delay keep the accounting exact
     */
    function test__Resell_ThenRefinanceInsideDelay() public {
        _resellAndRefinanceInsideDelay(true);
    }

    /**
     * @notice A cash-in refinance and then a resale inside the delay keep the accounting exact
     */
    function test__Resell_RefinanceThenResellInsideDelay() public {
        _resellAndRefinanceInsideDelay(false);
    }

    /*------------------------------------------------------------------------*/
    /* Test: resale by the other lender inside the delay */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A resale by the other lender inside the delay moves the StakedUSDai entry and keeps NAV
     */
    function test__Resell_ByOtherLenderMovesEntry() public {
        /* Originate and pay the first window late */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoan();

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Sell part of the tranche to the first buyer, who becomes the other lender */
        terms = _resellAndAssert(terms, OTHER_PRINCIPAL);

        /* Set up a second buyer */
        _setBuyer("secondBuyer");

        /* Move one day later, with the next window still due */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1 days);

        /* Hash the old terms */
        bytes32 oldHash = _loanHash(terms);

        /* Read the entry accrual rate */
        uint256 accrualRate = _loanAccrualRate(oldHash);

        /* Read the entry pending balance */
        uint256 pending = _loanPendingBalance(oldHash);

        /* Read the entry accrual clock */
        uint64 lastRepayment = _loanLastRepayment(oldHash);

        /* Read the state before the sale */
        Accounting memory before = _accounting();

        /* Other lender sells half of its tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _resellTranche(terms, 1, OTHER_PRINCIPAL / 2, false);

        /* StakedUSDai cash, balances and NAV do not change */
        _assertHook(before, _accounting(), 0, 0, 0, before.accrued, before.poolRate);

        /* StakedUSDai entry moves unchanged */
        _assertEntry(_loanHash(newTerms), accrualRate, pending, lastRepayment);

        /* Old entry is cleared */
        assertEq(_loanLastRepayment(oldHash), 0, "old entry not cleared");
    }

    /*------------------------------------------------------------------------*/
    /* Test: resale that changes the delay */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A resale that adds the delay removes the grace interest from the next late payment
     */
    function test__Resell_AddsInterestDelay() public {
        /* Originate with no delay */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, 0);

        /* Pay the first window at its deadline */
        _payWindow(terms, _deadline(terms, 0));

        /* Move to the middle of the second window */
        vm.warp(_deadline(terms, 0) + 10 days);

        /* Sell with the delay */
        terms = _resellWithDelay(terms, INTEREST_DELAY);

        /* Pay the second window one day late and check that it has no grace interest */
        _payLateWindowAndCheckInterest(terms, 0);
    }

    /**
     * @notice A resale that removes the delay adds grace interest to the next late payment
     */
    function test__Resell_RemovesInterestDelay() public {
        /* Originate and pay the first window late */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoan();

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Sell with no delay */
        terms = _resellWithDelay(terms, 0);

        /* Pay the second window one day late and check its grace interest */
        _payLateWindowAndCheckInterest(terms, LATE_PAYMENT_DELAY);
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Originate a loan with the delay and pay the first window one day late
     * @return terms Loan terms
     */
    function _lateLoan() internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Originate with the delay */
        (terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Pay the first window one day late, inside the delay */
        _repayQuoteAt(terms, _deadline(terms, 0) + LATE_PAYMENT_DELAY);
    }

    /**
     * @notice Originate, pay the first window late and sell 95% once the delay is over
     * @return terms Resale loan terms
     */
    function _lateLoanSold() internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Originate and pay the first window late */
        terms = _lateLoan();

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Sell 95% at the same rates */
        terms = _resellAndAssert(terms, SOLD_AMOUNT);
    }

    /**
     * @notice Resell part of tranche 0 at the same rates and check the hook
     * @param terms Loan terms
     * @param soldAmount Amount sold to the buyer
     * @return newTerms Resale loan terms
     */
    function _resellAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 soldAmount
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Read the state before the sale */
        SaleState memory state = _preResale(terms);

        /* Sell at the same rates */
        newTerms = _resellTranche(terms, 0, soldAmount, false);

        /* Check the hook */
        _assertResale(state, terms, newTerms);
    }

    /**
     * @notice Sell 95% of tranche 0 with new interest rate model options and check the hook
     * @param terms Loan terms
     * @param interestDelay Grace period interest delay of the new terms
     * @return newTerms Resale loan terms
     */
    function _resellWithDelay(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 interestDelay
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Read the state before the sale */
        SaleState memory state = _preResale(terms);

        /* Build the resale terms at the same rates */
        newTerms = _buildResaleTerms(terms, 0, RATE, RATE, SOLD_AMOUNT);

        /* Set the new delay */
        newTerms.interestRateSpec.options = _rateModelOptions(interestDelay);

        /* Sell */
        _resell(terms, newTerms, 0);

        /* Check the hook */
        _assertResale(state, terms, newTerms);
    }

    /**
     * @notice Pay the second window one day late and check the quoted interest
     * @param terms Loan terms
     * @param graceSeconds Seconds of grace interest that the payment must include
     */
    function _payLateWindowAndCheckInterest(ILoanRouterV2.LoanTermsV2 memory terms, uint256 graceSeconds) internal {
        /* Read the window start */
        uint64 windowStart = _deadline(terms, 0);

        /* Read the window deadline */
        uint64 deadline = _deadline(terms, 1);

        /* Read the balance */
        uint256 balance = _routerBalance(terms);

        /* Pay the window one day late */
        (uint256 interestPayment,,) = _payWindow(terms, deadline + LATE_PAYMENT_DELAY);

        /* Interest is the window interest and the grace interest */
        assertEq(
            interestPayment,
            Math.mulDiv(balance * RATE, deadline - windowStart, FIXED_POINT_SCALE, Math.Rounding.Ceil)
                + Math.mulDiv(balance * GRACE_PERIOD_RATE, graceSeconds, FIXED_POINT_SCALE, Math.Rounding.Ceil),
            "interest"
        );
    }

    /**
     * @notice Resell and refinance in either order around a window payment. A refinance needs a repaid window inside
     * the delay, and a resale needs a due window after it
     * @param resellFirst True to resell before the refinance
     */
    function _resellAndRefinanceInsideDelay(
        bool resellFirst
    ) internal {
        /* Originate and pay the first window late */
        ILoanRouterV2.LoanTermsV2 memory terms = _lateLoan();

        if (resellFirst) {
            /* Resell once the delay is over and the next window is due */
            vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);
            terms = _resellAndAssert(terms, PRINCIPAL * 4 / 10);

            /* Pay the second window at its deadline */
            _payWindow(terms, _deadline(terms, 1));

            /* Refinance inside the delay after that deadline, while the window is repaid */
            vm.warp(_deadline(terms, 1) + INTEREST_DELAY - 1 days);
            terms = _refinanceAndAssert(terms);

            /* Pay the third window at its deadline */
            _payWindow(terms, _deadline(terms, 2));
        } else {
            /* Refinance inside the delay, while the late paid window is repaid */
            vm.warp(_deadline(terms, 0) + INTEREST_DELAY - 1 days);
            terms = _refinanceAndAssert(terms);

            /* Resell once the delay is over and the next window is due */
            vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);
            terms = _resellAndAssert(terms, PRINCIPAL * 4 / 10);

            /* Pay the second window at its deadline */
            _payWindow(terms, _deadline(terms, 1));
        }
    }

    /**
     * @notice Refinance tranche 0 to 80% with a borrower cash-in and check the hook
     * @param terms Loan terms
     * @return newTerms Refinance loan terms
     */
    function _refinanceAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Hash the old terms */
        bytes32 oldHash = _loanHash(terms);

        /* Read the old entry pending balance */
        uint256 pending = _loanPendingBalance(oldHash);

        /* Read the old tranche amount */
        uint256 oldAmount = terms.trancheSpecs[0].amount;

        /* Compute the cash-in the way the router does */
        uint256 cashIn =
            Math.mulDiv(oldAmount - oldAmount * 8 / 10, _routerBalance(terms), _principal(terms), Math.Rounding.Ceil);

        /* Read the state before the refinance */
        Accounting memory before = _accounting();

        /* Refinance */
        newTerms = _refinance(terms, oldAmount * 8 / 10);

        /* Compute the new accrual rate */
        uint256 newRate = newTerms.trancheSpecs[0].rate * (pending - cashIn);

        /* Cash-in is booked and the accrual since the last hook is written off */
        _assertHook(before, _accounting(), cashIn, 0, cashIn, 0, newRate);

        /* New entry restarts its accrual clock */
        _assertEntry(_loanHash(newTerms), newRate, pending - cashIn, uint64(vm.getBlockTimestamp()));

        /* Old entry is cleared */
        assertEq(_loanLastRepayment(oldHash), 0, "old entry not cleared");
    }

    /**
     * @notice Read the StakedUSDai state before a resale and check the accrued interest of the only loan
     * @param terms Old loan terms
     * @return state StakedUSDai state before the resale
     */
    function _preResale(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (SaleState memory state) {
        /* Hash the old terms */
        bytes32 loanHash = _loanHash(terms);

        /* Read the old entry pending balance */
        state.pending = _loanPendingBalance(loanHash);

        /* Read the old entry accrual clock */
        state.lastRepayment = _loanLastRepayment(loanHash);

        /* Read the accounting */
        state.before = _accounting();

        /* Accrued interest is the only loan accrual since its clock */
        assertEq(
            state.before.accrued,
            _loanAccrualRate(loanHash) * (vm.getBlockTimestamp() - state.lastRepayment) / FIXED_POINT_SCALE,
            "accrued before"
        );
    }

    /**
     * @notice Check the StakedUSDai resale hook against the values the router computes
     * @param state StakedUSDai state before the resale
     * @param oldTerms Old loan terms
     * @param newTerms Resale loan terms
     * @return principal Par paid to StakedUSDai
     * @return interest Interest paid to StakedUSDai
     */
    function _assertResale(
        SaleState memory state,
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms
    ) internal returns (uint256 principal, uint256 interest) {
        /* Hash the new terms */
        bytes32 newHash = _loanHash(newTerms);

        /* Read the new loan state, which keeps the old balance and schedule */
        (, uint16 repaymentCount, uint64 originationTimestamp, uint256 balance) = loanRouter.loanState(newHash);

        /* A full sale keeps the tranche count */
        bool fullSale = newTerms.trancheSpecs.length == oldTerms.trancheSpecs.length;

        /* Find the buyer slot */
        uint256 buyerIndex = fullSale ? 0 : newTerms.trancheSpecs.length - 1;

        /* Compute the par of the sold share, rounded up */
        principal =
            Math.mulDiv(newTerms.trancheSpecs[buyerIndex].amount, balance, _principal(newTerms), Math.Rounding.Ceil);

        /* Compute the prorated window interest of the sold share */
        interest = _sellerInterest(newTerms, buyerIndex, repaymentCount, originationTimestamp, balance);

        /* Compute the sold pending balance */
        uint256 soldPending = fullSale ? state.pending : Math.min(state.pending, principal);

        /* Compute the kept pending balance */
        uint256 keptPending = state.pending - soldPending;

        /* Compute the kept accrual rate */
        uint256 keptRate = fullSale ? 0 : newTerms.trancheSpecs[0].rate * keptPending;

        /* Check the accounting, with the kept accrual added back from the old clock */
        _assertHook(
            state.before,
            _accounting(),
            principal,
            interest,
            soldPending,
            keptRate * (vm.getBlockTimestamp() - state.lastRepayment) / FIXED_POINT_SCALE,
            keptRate
        );

        /* Kept share keeps the old accrual clock, or a full sale leaves no entry */
        _assertEntry(newHash, keptRate, keptPending, fullSale ? 0 : state.lastRepayment);

        /* Old entry is cleared */
        assertEq(_loanLastRepayment(_loanHash(oldTerms)), 0, "old entry not cleared");
    }

    /**
     * @notice Compute the interest the buyer pays the seller the way the router does
     * @param terms Resale loan terms
     * @param buyerIndex Index of the buyer tranche
     * @param repaymentCount Repayment count of the loan
     * @param originationTimestamp Origination timestamp of the loan
     * @param balance Loan balance
     * @return Interest owed to the seller
     */
    function _sellerInterest(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 buyerIndex,
        uint16 repaymentCount,
        uint64 originationTimestamp,
        uint256 balance
    ) internal view returns (uint256) {
        /* Read the schedule */
        uint64[] memory deadlines = loanRouter.deadlines(terms);

        /* No interest is due when the last deadline has not passed, with no delay */
        if (repaymentCount > 0 && deadlines[repaymentCount - 1] >= vm.getBlockTimestamp()) return 0;

        /* Find the current window start */
        uint256 windowStart = repaymentCount == 0 ? originationTimestamp : deadlines[repaymentCount - 1];

        /* Compute the current window length */
        uint256 windowLength = deadlines[repaymentCount] - windowStart;

        /* Compute the window interest at the blended rate, rounded up */
        uint256 windowInterest =
            Math.mulDiv(balance * _blendedRate(terms), windowLength, FIXED_POINT_SCALE, Math.Rounding.Ceil);

        /* Compute the buyer share of the window interest */
        uint256 buyerInterest = _trancheSplit(terms, windowInterest, true, buyerIndex);

        return Math.mulDiv(buyerInterest, vm.getBlockTimestamp() - windowStart, windowLength, Math.Rounding.Ceil);
    }

    /**
     * @notice Split an amount across the tranches the way the interest rate model does, with the dust to tranche 0
     * @param terms Loan terms
     * @param total Amount to split
     * @param byRate True to weight by rate and amount, false to weight by amount
     * @param index Tranche index
     * @return share Share of the tranche
     */
    function _trancheSplit(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 total,
        bool byRate,
        uint256 index
    ) internal pure returns (uint256 share) {
        /* Sum the tranche weights */
        uint256 totalWeight;

        /* Add each tranche weight */
        for (uint256 i; i < terms.trancheSpecs.length; i++) {
            totalWeight +=
                byRate ? terms.trancheSpecs[i].rate * terms.trancheSpecs[i].amount : terms.trancheSpecs[i].amount;
        }

        /* Track the dust */
        uint256 remaining = total;

        /* Split the amount */
        for (uint256 i; i < terms.trancheSpecs.length; i++) {
            /* Compute the tranche part, rounded down */
            uint256 part = Math.mulDiv(
                total,
                byRate ? terms.trancheSpecs[i].rate * terms.trancheSpecs[i].amount : terms.trancheSpecs[i].amount,
                totalWeight
            );

            /* Keep the part of the requested tranche */
            if (i == index) share = part;

            /* Reduce the dust */
            remaining -= part;
        }

        /* Tranche 0 takes the dust */
        if (index == 0) share += remaining;
    }

    /**
     * @notice Pay the current window at a timestamp and check the StakedUSDai hook for tranche 0
     * @param terms Loan terms
     * @param timestamp Payment timestamp
     * @return interestPayment Quoted window interest
     * @return navBefore NAV before the payment
     * @return navAfter NAV after the payment
     */
    function _payWindow(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 timestamp
    ) internal returns (uint256 interestPayment, uint256 navBefore, uint256 navAfter) {
        /* Move to the payment timestamp */
        vm.warp(timestamp);

        /* Declare the quoted principal and fee */
        uint256 principalPayment;
        uint256 feePayment;

        /* Quote the payment */
        (principalPayment, interestPayment, feePayment) = loanRouter.quote(terms);

        /* Pay and check the hook with the tranche 0 shares */
        (navBefore, navAfter) = _repayAndAssert(
            terms,
            principalPayment + interestPayment + feePayment,
            _trancheSplit(terms, principalPayment, false, 0),
            _trancheSplit(terms, interestPayment, true, 0)
        );
    }

    /**
     * @notice Make a standalone prepayment and check the StakedUSDai hook for tranche 0
     * @param terms Loan terms
     * @param amount Prepayment amount
     * @return keptPrepayment Prepayment paid to tranche 0
     */
    function _prepay(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 amount
    ) internal returns (uint256 keptPrepayment) {
        /* Quote the payment */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Quote is zero in a repaid window */
        assertEq(principalPayment + interestPayment + feePayment, 0, "quote");

        /* Cap the prepayment at the balance */
        uint256 prepayment = Math.min(amount, _routerBalance(terms));

        /* Compute the tranche 0 share, which the last tranche does not take */
        keptPrepayment = Math.mulDiv(prepayment, terms.trancheSpecs[0].amount, _principal(terms));

        /* Prepay and check the hook */
        _repayAndAssert(terms, amount, keptPrepayment, 0);
    }

    /**
     * @notice Repay as the borrower and check the StakedUSDai hook for tranche 0
     * @param terms Loan terms
     * @param amount Amount offered to the router
     * @param principalCash Principal and prepayment paid to tranche 0
     * @param interest Interest paid to tranche 0
     * @return navBefore NAV before the payment
     * @return navAfter NAV after the payment
     */
    function _repayAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 amount,
        uint256 principalCash,
        uint256 interest
    ) internal returns (uint256 navBefore, uint256 navAfter) {
        /* Hash the terms */
        bytes32 loanHash = _loanHash(terms);

        /* Read the entry pending balance */
        uint256 pending = _loanPendingBalance(loanHash);

        /* Read the state before the payment */
        Accounting memory before = _accounting();

        /* Repay */
        _repay(terms, amount);

        /* Check for a payoff */
        bool closed = _routerBalance(terms) == 0;

        /* Payoff removes the whole pending balance */
        uint256 pendingDrop = closed ? pending : Math.min(pending, principalCash);

        /* Compute the new accrual rate */
        uint256 newRate = closed ? 0 : terms.trancheSpecs[0].rate * (pending - pendingDrop);

        /* Read the state after the payment */
        Accounting memory afterPayment = _accounting();

        /* Cash is booked and the accrual since the last hook is replaced */
        _assertHook(before, afterPayment, principalCash, interest, pendingDrop, 0, newRate);

        /* Entry restarts its accrual clock, or a payoff leaves no entry */
        _assertEntry(loanHash, newRate, pending - pendingDrop, closed ? 0 : uint64(vm.getBlockTimestamp()));

        /* Return the NAV before */
        navBefore = before.nav;

        /* Return the NAV after */
        navAfter = afterPayment.nav;
    }

    /**
     * @notice Check every StakedUSDai value after one hook at the same timestamp
     * @param before Accounting before the hook
     * @param afterHook Accounting after the hook
     * @param principalCash Principal paid to StakedUSDai
     * @param interest Interest paid to StakedUSDai
     * @param pendingDrop Drop of the pending balance
     * @param accruedAfter Expected accrued interest after the hook
     * @param poolRateAfter Expected pool accrual rate after the hook
     */
    function _assertHook(
        Accounting memory before,
        Accounting memory afterHook,
        uint256 principalCash,
        uint256 interest,
        uint256 pendingDrop,
        uint256 accruedAfter,
        uint256 poolRateAfter
    ) internal view {
        /* Compute the admin fee */
        uint256 adminFee = _adminFee(interest);

        /* Compute the booked cash */
        uint256 cash = principalCash + interest - adminFee;

        /* Deposits book the cash */
        assertEq(afterHook.deposits, before.deposits + cash, "deposits");

        /* Token balance moves by the booked cash */
        assertEq(afterHook.tokens, before.tokens + cash, "tokens");

        /* Admin fee recipient gets the fee on the interest */
        assertEq(afterHook.adminFees, before.adminFees + adminFee, "admin fees");

        /* Pending balance drops */
        assertEq(afterHook.pending, before.pending - pendingDrop, "pending");

        /* Accrued interest */
        assertEq(afterHook.accrued, accruedAfter, "accrued");

        /* Pool accrual rate */
        assertEq(afterHook.poolRate, poolRateAfter, "pool rate");

        /* Deposit timelock balance does not move */
        assertEq(afterHook.timelock, before.timelock, "timelock");

        /* Compute NAV from the cash, the pending drop and the net accrued interest */
        uint256 nav = before.nav + cash + _net(accruedAfter) - _net(before.accrued) - pendingDrop;

        /* NAV */
        assertEq(afterHook.nav, nav, "nav");

        /* Read the share count, which the hook does not change */
        uint256 shares = stakedUsdai.totalShares();

        /* Shares exist, so the share prices follow the values */
        assertGt(shares, 0, "no shares");

        /* Deposit share price follows NAV */
        assertEq(afterHook.depositSharePrice, nav * FIXED_POINT_SCALE / shares, "deposit share price");

        /* Conservative value is NAV without the net accrued interest */
        uint256 conservative = before.nav - _net(before.accrued);

        /* Redemption share price before follows the conservative value */
        assertEq(before.redemptionSharePrice, conservative * FIXED_POINT_SCALE / shares, "redemption price before");

        /* Redemption share price moves only by cash and pending balance */
        assertEq(
            afterHook.redemptionSharePrice,
            (conservative + cash - pendingDrop) * FIXED_POINT_SCALE / shares,
            "redemption share price"
        );
    }

    /**
     * @notice Check a StakedUSDai loan entry
     * @param loanHash Loan terms hash
     * @param accrualRate Expected accrual rate
     * @param pending Expected pending balance
     * @param lastRepayment Expected accrual clock
     */
    function _assertEntry(bytes32 loanHash, uint256 accrualRate, uint256 pending, uint64 lastRepayment) internal view {
        /* Accrual rate */
        assertEq(_loanAccrualRate(loanHash), accrualRate, "entry accrual rate");

        /* Pending balance */
        assertEq(_loanPendingBalance(loanHash), pending, "entry pending");

        /* Accrual clock */
        assertEq(_loanLastRepayment(loanHash), lastRepayment, "entry clock");
    }

    /**
     * @notice Compute an amount less the admin fee
     * @param amount Amount
     * @return Amount less the admin fee
     */
    function _net(
        uint256 amount
    ) internal pure returns (uint256) {
        return amount - _adminFee(amount);
    }

    /**
     * @notice Replace the buyer with a new funded depositor
     * @param name Label of the new buyer
     */
    function _setBuyer(
        string memory name
    ) internal {
        /* Create the buyer */
        buyer = makeAddr(name);

        /* Let the buyer deposit into the deposit timelock */
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), buyer);

        /* Fund the buyer */
        deal(address(usdai), buyer, PRINCIPAL * 2);

        /* Approve the deposit timelock */
        vm.prank(buyer);
        IERC20(address(usdai)).approve(address(depositTimelock), type(uint256).max);
    }
}
