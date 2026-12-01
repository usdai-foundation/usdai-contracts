// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Liquidation hooks with the grace period interest delay
 * @author USD.AI Foundation
 *
 * @notice Liquidates StakedUSDai loans that have a grace period interest delay and pins the
 *         StakedUSDai accounting after onLoanLiquidated and onLoanCollateralLiquidated
 */
contract GracePeriodDelayLiquidationTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Proceeds above the claim that go to the fee recipient */
    uint256 internal constant SURPLUS = 1_000 ether;

    /* Standalone prepayment amount */
    uint256 internal constant PREPAYMENT = 10_000_000 ether;

    /* Staker deposit into StakedUSDai */
    uint256 internal constant STAKE = 1_000_000 ether;

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Holder of the router liquidator role */
    address internal liquidator;

    /* Other lender of the two tranche loan */
    address internal otherLender;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        /* Deploy the stack and the models */
        super.setUp();

        /* Create the liquidator */
        liquidator = makeAddr("routerLiquidator");

        /* Grant the liquidator role on the router */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("LIQUIDATOR_ROLE"), liquidator);

        /* Create the other lender */
        otherLender = makeAddr("otherLender");

        /* Fund a staker */
        deal(address(usdai), users.normalUser1, STAKE);

        /* Approve StakedUSDai */
        vm.prank(users.normalUser1);
        IERC20(address(usdai)).approve(address(stakedUsdai), STAKE);

        /* Stake so the share prices have shares to divide by */
        vm.prank(users.normalUser1);
        stakedUsdai.deposit(STAKE, users.normalUser1);
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Compute grace period interest the way the rate model does
     * @param balance Scaled loan balance
     * @param duration Seconds of grace period interest
     * @return Grace period interest
     */
    function _graceInterest(uint256 balance, uint256 duration) internal pure returns (uint256) {
        return Math.mulDiv(balance * GRACE_PERIOD_RATE, duration, FIXED_POINT_SCALE, Math.Rounding.Ceil);
    }

    /**
     * @notice Compute the liquidation claim interest the way the rate model does
     * @param terms Loan terms
     * @param timestamp Time of the proceeds deposit
     * @return windowInterest Interest of the current window
     * @return graceInterest Grace period interest
     */
    function _claim(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 timestamp
    ) internal view returns (uint256 windowInterest, uint256 graceInterest) {
        /* Read the router loan state */
        (, uint16 repaymentCount, uint64 origination, uint256 balance) = loanRouter.loanState(_loanHash(terms));

        /* Read the current window bounds */
        uint64[] memory deadlines = loanRouter.deadlines(terms);
        uint64 deadline = deadlines[repaymentCount];
        uint64 previous = repaymentCount == 0 ? origination : deadlines[repaymentCount - 1];

        /* Compute the window interest at the blended rate */
        windowInterest =
            Math.mulDiv(balance * _blendedRate(terms), deadline - previous, FIXED_POINT_SCALE, Math.Rounding.Ceil);

        /* Read the interest delay from the options */
        (,,, uint64 interestDelay,) =
            abi.decode(terms.interestRateSpec.options, (uint8, bool, uint64, uint64, uint256));

        /* Add grace interest from the deadline after the delay */
        if (timestamp > deadline + interestDelay) {
            graceInterest =
                _graceInterest(balance, Math.min(timestamp - deadline, interestDelay + GRACE_PERIOD_DURATION));
        }
    }

    /**
     * @notice Read the liquidation timestamp of the loan entry
     * @param loanHash Loan terms hash
     * @return Liquidation timestamp
     */
    function _loanLiquidationTimestamp(
        bytes32 loanHash
    ) internal view returns (uint64) {
        return uint64(uint256(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash) + 2))) >> 64);
    }

    /**
     * @notice Check both share prices against the net asset value
     * @param accounting StakedUSDai accounting
     */
    function _assertSharePrices(
        Accounting memory accounting
    ) internal view {
        /* Read the share count */
        uint256 shares = stakedUsdai.totalShares();

        /* Deposit share price uses the optimistic value */
        assertEq(accounting.depositSharePrice, accounting.nav * FIXED_POINT_SCALE / shares, "deposit share price");

        /* Redemption share price leaves out the net accrued interest */
        assertEq(
            accounting.redemptionSharePrice,
            (accounting.nav - (accounting.accrued - _adminFee(accounting.accrued))) * FIXED_POINT_SCALE / shares,
            "redemption share price"
        );
    }

    /**
     * @notice Check that only the accrual rate changed between two snapshots
     * @param before Accounting before
     * @param afterHook Accounting after
     */
    function _assertOnlyRateChanged(Accounting memory before, Accounting memory afterHook) internal pure {
        /* Net asset value does not move */
        assertEq(afterHook.nav, before.nav, "nav");

        /* Deposit share price does not move */
        assertEq(afterHook.depositSharePrice, before.depositSharePrice, "deposit share price");

        /* Redemption share price does not move */
        assertEq(afterHook.redemptionSharePrice, before.redemptionSharePrice, "redemption share price");

        /* Deposits balance does not move */
        assertEq(afterHook.deposits, before.deposits, "deposits");

        /* Pending balance does not move */
        assertEq(afterHook.pending, before.pending, "pending");

        /* Accrued interest does not move */
        assertEq(afterHook.accrued, before.accrued, "accrued");

        /* Deposit timelock balance does not move */
        assertEq(afterHook.timelock, before.timelock, "timelock");

        /* Admin fee recipient balance does not move */
        assertEq(afterHook.adminFees, before.adminFees, "admin fees");

        /* StakedUSDai token balance does not move */
        assertEq(afterHook.tokens, before.tokens, "tokens");
    }

    /**
     * @notice Liquidate the loan at a timestamp and check onLoanLiquidated
     * @param terms Loan terms
     * @param timestamp Liquidation timestamp
     * @param breach True to mark the loan breached first
     */
    function _liquidateAt(ILoanRouterV2.LoanTermsV2 memory terms, uint64 timestamp, bool breach) internal {
        /* Move to the liquidation timestamp */
        vm.warp(timestamp);

        /* Hash the loan terms */
        bytes32 loanHash = _loanHash(terms);

        /* Mark the loan breached */
        if (breach) {
            vm.prank(liquidator);
            loanRouter.setLoanBreach(loanHash);
        }

        /* Read the loan entry */
        uint256 loanRate = _loanAccrualRate(loanHash);
        uint256 loanPending = _loanPendingBalance(loanHash);
        uint64 lastRepayment = _loanLastRepayment(loanHash);

        /* Snapshot before the hook */
        Accounting memory before = _accounting();

        /* Liquidate */
        vm.prank(liquidator);
        loanRouter.liquidate(terms);

        /* Snapshot after the hook at the same timestamp */
        Accounting memory afterHook = _accounting();

        /* Only loan accrued interest since its last hook */
        assertEq(before.accrued, loanRate * (timestamp - lastRepayment) / FIXED_POINT_SCALE, "accrued before");

        /* Pool accrual rate drops by the loan rate */
        assertEq(afterHook.poolRate, before.poolRate - loanRate, "pool rate");

        /* Every other value is the same */
        _assertOnlyRateChanged(before, afterHook);

        /* Share prices agree with the net asset value */
        _assertSharePrices(before);
        _assertSharePrices(afterHook);

        /* Loan entry accrual rate does not move */
        assertEq(_loanAccrualRate(loanHash), loanRate, "loan rate");

        /* Loan entry pending balance does not move */
        assertEq(_loanPendingBalance(loanHash), loanPending, "loan pending");

        /* Loan entry last repayment does not move */
        assertEq(_loanLastRepayment(loanHash), lastRepayment, "loan last repayment");

        /* Loan entry records the liquidation time */
        assertEq(_loanLiquidationTimestamp(loanHash), timestamp, "loan liquidation timestamp");
    }

    /**
     * @notice Deposit proceeds at a timestamp and check onLoanCollateralLiquidated
     * @param terms Loan terms
     * @param timestamp Deposit timestamp
     * @param proceeds Liquidation proceeds
     * @param principal Principal that StakedUSDai receives
     * @param interest Interest that StakedUSDai receives
     * @param surplus Surplus that the fee recipient receives
     */
    function _depositProceedsAt(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 timestamp,
        uint256 proceeds,
        uint256 principal,
        uint256 interest,
        uint256 surplus
    ) internal {
        /* Move to the deposit timestamp */
        vm.warp(timestamp);

        /* Read the loan entry */
        bytes32 loanHash = _loanHash(terms);
        uint256 loanPending = _loanPendingBalance(loanHash);
        uint256 accrualRemoved = _loanAccrualRate(loanHash)
            * (_loanLiquidationTimestamp(loanHash) - _loanLastRepayment(loanHash)) / FIXED_POINT_SCALE;

        /* Fund the liquidator */
        deal(address(usdai), liquidator, proceeds);

        /* Approve the router */
        vm.prank(liquidator);
        IERC20(address(usdai)).approve(address(loanRouter), proceeds);

        /* Read the fee recipient balance */
        uint256 feeRecipientBefore = IERC20(address(usdai)).balanceOf(users.feeRecipient);

        /* Snapshot before the hook */
        Accounting memory before = _accounting();

        /* Deposit the proceeds */
        vm.prank(liquidator);
        loanRouter.depositLiquidationProceeds(terms, proceeds);

        /* Snapshot after the hook at the same timestamp */
        Accounting memory afterHook = _accounting();

        /* Compute the cash that the deposits balance books */
        uint256 cash = principal + interest - _adminFee(interest);

        /* Accrued interest before is the frozen loan accrual */
        assertEq(before.accrued, accrualRemoved, "accrued before");

        /* Deposits balance books the cash */
        assertEq(afterHook.deposits, before.deposits + cash, "deposits");

        /* Token balance changes by the booked cash */
        assertEq(afterHook.tokens, before.tokens + cash, "tokens");

        /* Pending balance drops by the loan pending balance */
        assertEq(afterHook.pending, before.pending - loanPending, "pending");

        /* No accrued interest is left */
        assertEq(afterHook.accrued, 0, "accrued");

        /* Pool accrual rate does not move */
        assertEq(afterHook.poolRate, before.poolRate, "pool rate");

        /* Deposit timelock balance does not move */
        assertEq(afterHook.timelock, before.timelock, "timelock");

        /* Admin fee recipient gets the fee on the interest */
        assertEq(afterHook.adminFees, before.adminFees + _adminFee(interest), "admin fees");

        /* Net asset value moves by cash less the pending balance and net accrual */
        assertEq(afterHook.nav, before.nav + cash - loanPending - (accrualRemoved - _adminFee(accrualRemoved)), "nav");

        /* Share prices agree with the net asset value */
        _assertSharePrices(before);
        _assertSharePrices(afterHook);

        /* Fee recipient gets the surplus */
        assertEq(IERC20(address(usdai)).balanceOf(users.feeRecipient) - feeRecipientBefore, surplus, "surplus");

        /* Loan entry is gone */
        assertEq(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash))), bytes32(0), "loan rate");
        assertEq(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash) + 1)), bytes32(0), "loan pending");
        assertEq(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash) + 2)), bytes32(0), "loan timestamps");

        /* No loan state is left */
        _assertNoLoanState();

        /* Optimistic and conservative values agree */
        assertEq(afterHook.depositSharePrice, afterHook.redemptionSharePrice, "conservative value");
    }

    /**
     * @notice Deposit proceeds that cover the full claim plus a surplus on a single tranche loan
     * @param terms Loan terms
     * @param timestamp Deposit timestamp
     * @return windowInterest Interest of the current window in the claim
     * @return graceInterest Grace period interest in the claim
     */
    function _depositFullClaimAt(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 timestamp
    ) internal returns (uint256 windowInterest, uint256 graceInterest) {
        /* Compute the claim interest */
        (windowInterest, graceInterest) = _claim(terms, timestamp);

        /* Read the loan balance */
        uint256 balance = _routerBalance(terms);

        /* Deposit the claim plus the surplus */
        _depositProceedsAt(
            terms,
            timestamp,
            balance + windowInterest + graceInterest + SURPLUS,
            balance,
            windowInterest + graceInterest,
            SURPLUS
        );
    }

    /**
     * @notice Breach and liquidate a new delay loan one day after the first deadline
     * @return terms Loan terms
     * @return deadline First deadline
     */
    function _breachedDelayLoan() internal returns (ILoanRouterV2.LoanTermsV2 memory terms, uint64 deadline) {
        /* Originate the loan */
        (terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the first deadline */
        deadline = _deadline(terms, 0);

        /* Breach and liquidate inside the delay */
        _liquidateAt(terms, deadline + 1 days, true);
    }

    /**
     * @notice Originate a loan, liquidate it by time at an offset from the deadline and deposit the full claim
     * @param interestDelay Grace period interest delay
     * @param offset Seconds after the first deadline
     * @return interest Interest that StakedUSDai receives
     */
    function _timeLiquidationInterest(uint64 interestDelay, uint64 offset) internal returns (uint256 interest) {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, interestDelay);

        /* Compute the liquidation time */
        uint64 timestamp = _deadline(terms, 0) + offset;

        /* Liquidate by time */
        _liquidateAt(terms, timestamp, false);

        /* Deposit the full claim */
        (uint256 windowInterest, uint256 graceInterest) = _depositFullClaimAt(terms, timestamp);

        /* Sum the interest */
        interest = windowInterest + graceInterest;
    }

    /**
     * @notice Originate a two tranche delay loan with the other lender first and StakedUSDai second
     * @return terms Loan terms
     */
    function _originateDelayTwoTrancheLoan() internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Build delay loan terms for the total principal */
        terms = _loanTerms(OTHER_PRINCIPAL + PRINCIPAL, RATE, collateralTokenIds);
        terms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Split the principal into two tranches with StakedUSDai second */
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](2);
        trancheSpecs[0] = ILoanRouterV2.TrancheSpec({lender: otherLender, amount: OTHER_PRINCIPAL, rate: RATE});
        trancheSpecs[1] = ILoanRouterV2.TrancheSpec({lender: address(stakedUsdai), amount: PRINCIPAL, rate: RATE});
        terms.trancheSpecs = trancheSpecs;

        /* Hash the loan terms */
        bytes32 loanHash = _loanHash(terms);

        /* Borrower escrows the collateral */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Let the other lender deposit into the deposit timelock */
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), otherLender);

        /* Other lender deposits its principal */
        deal(address(usdai), otherLender, OTHER_PRINCIPAL);
        _timelockDeposit(otherLender, loanHash, OTHER_PRINCIPAL, terms.expiration);

        /* StakedUSDai deposits its principal */
        deal(address(usdai), address(stakedUsdai), IERC20(address(usdai)).balanceOf(address(stakedUsdai)) + PRINCIPAL);
        _timelockDeposit(address(stakedUsdai), loanHash, PRINCIPAL, terms.expiration);

        /* Build the deposit info for both tranches */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](2);
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});
        depositInfos[1] = depositInfos[0];

        /* Originate as the originator */
        loanRouter.originate(terms, depositInfos, new bytes[](0));
    }

    /**
     * @notice Deposit a lender principal into the deposit timelock
     * @param lender Lender
     * @param loanHash Loan terms hash
     * @param amount Principal amount
     * @param expiration Deposit expiration
     */
    function _timelockDeposit(address lender, bytes32 loanHash, uint256 amount, uint64 expiration) internal {
        /* Approve and deposit as the lender */
        vm.startPrank(lender);
        IERC20(address(usdai)).approve(address(depositTimelock), amount);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanHash, address(usdai), amount, expiration
        );
        vm.stopPrank();
    }

    /*------------------------------------------------------------------------*/
    /* Test: breach and liquidation inside the delay */
    /*------------------------------------------------------------------------*/

    function test__Liquidation_BreachInsideDelay_StopsAccrual() public {
        /* Breach and liquidate one day after the deadline */
        (, uint64 deadline) = _breachedDelayLoan();

        /* Snapshot after the liquidation */
        Accounting memory liquidated = _accounting();

        /* Move one more day inside the delay */
        vm.warp(deadline + 2 days);

        /* Snapshot later */
        Accounting memory later = _accounting();

        /* Accrued interest is not zero */
        assertGt(liquidated.accrued, 0, "accrued");

        /* Accrued interest stops growing */
        assertEq(later.accrued, liquidated.accrued, "accrued later");

        /* Pool accrual rate is zero */
        assertEq(later.poolRate, 0, "pool rate");
    }

    function test__Liquidation_ProceedsInsideDelay_NoGraceInterest() public {
        /* Breach and liquidate one day after the deadline */
        (ILoanRouterV2.LoanTermsV2 memory terms, uint64 deadline) = _breachedDelayLoan();

        /* Deposit the full claim inside the delay */
        (uint256 windowInterest, uint256 graceInterest) = _depositFullClaimAt(terms, deadline + 2 days);

        /* Claim holds the window interest */
        assertGt(windowInterest, 0, "window interest");

        /* Claim holds no grace interest */
        assertEq(graceInterest, 0, "grace interest");
    }

    function test__Liquidation_ProceedsAfterDelay_RetroactiveGraceInterest() public {
        /* Breach and liquidate one day after the deadline */
        (ILoanRouterV2.LoanTermsV2 memory terms, uint64 deadline) = _breachedDelayLoan();

        /* Read the loan balance */
        uint256 balance = _routerBalance(terms);

        /* Claim at the end of the delay holds no grace interest */
        (, uint256 graceAtDelayEnd) = _claim(terms, deadline + INTEREST_DELAY);
        assertEq(graceAtDelayEnd, 0, "grace at delay end");

        /* Deposit the full claim one second past the delay */
        (, uint256 graceInterest) = _depositFullClaimAt(terms, deadline + INTEREST_DELAY + 1);

        /* Claim holds grace interest from the deadline */
        assertEq(graceInterest, _graceInterest(balance, INTEREST_DELAY + 1), "grace interest");
    }

    /*------------------------------------------------------------------------*/
    /* Test: time liquidation after the grace period */
    /*------------------------------------------------------------------------*/

    function test__Liquidation_TimeLiquidation_GraceInterestCapped() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the grace period end */
        uint64 gracePeriodEnd = _deadline(terms, 0) + INTEREST_DELAY + GRACE_PERIOD_DURATION;

        /* Move to the grace period end */
        vm.warp(gracePeriodEnd);

        /* Liquidation at the grace period end reverts */
        vm.prank(liquidator);
        vm.expectRevert(ILoanRouterV2.InvalidLoanState.selector);
        loanRouter.liquidate(terms);

        /* Liquidate one second later */
        _liquidateAt(terms, gracePeriodEnd + 1, false);

        /* Read the loan balance */
        uint256 balance = _routerBalance(terms);

        /* Deposit the full claim ten days later */
        (, uint256 graceInterest) = _depositFullClaimAt(terms, gracePeriodEnd + 10 days);

        /* Grace interest stops at the delay plus the duration */
        assertEq(graceInterest, _graceInterest(balance, INTEREST_DELAY + GRACE_PERIOD_DURATION), "grace interest");
    }

    /*------------------------------------------------------------------------*/
    /* Test: proceeds below the claim */
    /*------------------------------------------------------------------------*/

    function test__Liquidation_ProceedsBelowClaim_PrincipalOnly() public {
        /* Breach and liquidate one day after the deadline */
        (ILoanRouterV2.LoanTermsV2 memory terms, uint64 deadline) = _breachedDelayLoan();

        /* Compute proceeds of 60% of the balance */
        uint256 proceeds = _routerBalance(terms) * 60 / 100;

        /* Proceeds go to principal first with no interest */
        _depositProceedsAt(terms, deadline + 2 days, proceeds, proceeds, 0, 0);
    }

    function test__Liquidation_ZeroProceeds() public {
        /* Breach and liquidate one day after the deadline */
        (ILoanRouterV2.LoanTermsV2 memory terms, uint64 deadline) = _breachedDelayLoan();

        /* Deposit zero proceeds */
        _depositProceedsAt(terms, deadline + 2 days, 0, 0, 0, 0);
    }

    /*------------------------------------------------------------------------*/
    /* Test: earlier payments inside the delay */
    /*------------------------------------------------------------------------*/

    function test__Liquidation_LatePaymentInsideDelay_ThenDefault() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Pay window 0 late inside the delay */
        uint64 paymentTime = _deadline(terms, 0) + 1 days;
        _repayQuoteAt(terms, paymentTime);

        /* Loan entry restarts at the late payment */
        assertEq(_loanLastRepayment(loanHash), paymentTime, "last repayment");

        /* Loan entry tracks the router balance */
        assertEq(_loanPendingBalance(loanHash), _routerBalance(terms), "pending");

        /* Compute the window 1 grace period end */
        uint64 gracePeriodEnd = _deadline(terms, 1) + INTEREST_DELAY + GRACE_PERIOD_DURATION;

        /* Liquidate by time */
        _liquidateAt(terms, gracePeriodEnd + 1, false);

        /* Read the loan balance */
        uint256 balance = _routerBalance(terms);

        /* Deposit the full claim */
        (, uint256 graceInterest) = _depositFullClaimAt(terms, gracePeriodEnd + 1);

        /* Grace interest stops at the delay plus the duration */
        assertEq(graceInterest, _graceInterest(balance, INTEREST_DELAY + GRACE_PERIOD_DURATION), "grace interest");
    }

    function test__Liquidation_PrepaymentInsideDelay_ReducedClaim() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Pay window 0 at its deadline */
        uint64 deadline = _deadline(terms, 0);
        _repayQuoteAt(terms, deadline);

        /* Read the balance after the window payment */
        uint256 balanceBefore = _routerBalance(terms);

        /* Prepay inside the delay */
        vm.warp(deadline + 1 days);
        _repay(terms, PREPAYMENT);

        /* Router balance drops by the prepayment */
        assertEq(_routerBalance(terms), balanceBefore - PREPAYMENT, "router balance");

        /* Loan entry tracks the reduced balance */
        assertEq(_loanPendingBalance(loanHash), _routerBalance(terms), "pending");

        /* Breach and liquidate inside the delay */
        _liquidateAt(terms, deadline + 2 days, true);

        /* Deposit the full claim on the reduced balance */
        (uint256 windowInterest, uint256 graceInterest) = _depositFullClaimAt(terms, deadline + 2 days);

        /* Claim holds the full window 1 interest on the reduced balance */
        assertEq(
            windowInterest,
            Math.mulDiv(
                (balanceBefore - PREPAYMENT) * RATE,
                _deadline(terms, 1) - deadline,
                FIXED_POINT_SCALE,
                Math.Rounding.Ceil
            ),
            "window interest"
        );

        /* Claim holds no grace interest */
        assertEq(graceInterest, 0, "grace interest");
    }

    /*------------------------------------------------------------------------*/
    /* Test: two tranches */
    /*------------------------------------------------------------------------*/

    function test__Liquidation_TwoTranches_ProceedsAboveClaim() public {
        /* Originate the two tranche loan */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateDelayTwoTrancheLoan();

        /* Compute the grace period end */
        uint64 gracePeriodEnd = _deadline(terms, 0) + INTEREST_DELAY + GRACE_PERIOD_DURATION;

        /* Liquidate by time */
        _liquidateAt(terms, gracePeriodEnd + 1, false);

        /* Compute the claim */
        uint256 balance = _routerBalance(terms);
        (uint256 windowInterest, uint256 graceInterest) = _claim(terms, gracePeriodEnd + 1);
        uint256 interest = windowInterest + graceInterest;

        /* Compute the StakedUSDai principal as the last tranche remainder */
        uint256 principal = balance - Math.mulDiv(balance, OTHER_PRINCIPAL, OTHER_PRINCIPAL + PRINCIPAL);

        /* Compute the StakedUSDai interest share by weighted rate */
        uint256 trancheInterest = Math.mulDiv(interest, RATE * PRINCIPAL, RATE * (OTHER_PRINCIPAL + PRINCIPAL));

        /* Read the other lender balance */
        uint256 otherBefore = IERC20(address(usdai)).balanceOf(otherLender);

        /* Deposit the claim plus the surplus */
        _depositProceedsAt(terms, gracePeriodEnd + 1, balance + interest + SURPLUS, principal, trancheInterest, SURPLUS);

        /* Other lender gets the rest of the claim */
        assertEq(
            IERC20(address(usdai)).balanceOf(otherLender) - otherBefore,
            balance - principal + interest - trancheInterest,
            "other lender"
        );
    }

    function test__Liquidation_TwoTranches_ProceedsBelowClaim() public {
        /* Originate the two tranche loan */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateDelayTwoTrancheLoan();

        /* Breach and liquidate inside the delay */
        uint64 deadline = _deadline(terms, 0);
        _liquidateAt(terms, deadline + 1 days, true);

        /* Compute proceeds of 60% of the balance */
        uint256 balance = _routerBalance(terms);
        uint256 proceeds = balance * 60 / 100;

        /* Compute the other lender share of the proceeds */
        uint256 otherShare =
            Math.mulDiv(Math.mulDiv(balance, OTHER_PRINCIPAL, OTHER_PRINCIPAL + PRINCIPAL), proceeds, balance);

        /* Read the other lender balance */
        uint256 otherBefore = IERC20(address(usdai)).balanceOf(otherLender);

        /* StakedUSDai gets the rest of the proceeds as principal */
        _depositProceedsAt(terms, deadline + 2 days, proceeds, proceeds - otherShare, 0, 0);

        /* Other lender gets its pro rata share */
        assertEq(IERC20(address(usdai)).balanceOf(otherLender) - otherBefore, otherShare, "other lender");
    }

    /*------------------------------------------------------------------------*/
    /* Test: compare with no delay */
    /*------------------------------------------------------------------------*/

    function test__Liquidation_CompareNoDelay_ExtraGraceInterest() public {
        /* Save the state before any loan */
        uint256 snapshot = vm.snapshotState();

        /* Liquidate past the delay plus the duration */
        uint64 offset = INTEREST_DELAY + GRACE_PERIOD_DURATION + 1;

        /* Run the default with no delay */
        uint256 noDelayInterest = _timeLiquidationInterest(0, offset);

        /* Restore the state */
        vm.revertToState(snapshot);

        /* Run the same default with the delay */
        uint256 delayInterest = _timeLiquidationInterest(INTEREST_DELAY, offset);

        /* Delay loan gets grace interest for the delay on top */
        assertEq(
            delayInterest - noDelayInterest,
            _graceInterest(PRINCIPAL, INTEREST_DELAY + GRACE_PERIOD_DURATION)
                - _graceInterest(PRINCIPAL, GRACE_PERIOD_DURATION),
            "extra interest"
        );
    }
}
