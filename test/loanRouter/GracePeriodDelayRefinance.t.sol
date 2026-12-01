// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {IDepositTimelockHooks} from "@usdai-loan-router-contracts/interfaces/IDepositTimelockHooks.sol";
import {IInterestRateModelV2} from "@usdai-loan-router-contracts/interfaces/IInterestRateModelV2.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";
import {ILoanRouterV2Hooks} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2Hooks.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Refinance inside the grace period interest delay
 * @author USD.AI Foundation
 *
 * @notice Pays window 0 late inside the delay, refinances at the end of the delay, and pins the StakedUSDai
 *         accounting after the onLoanRefinanced, onDepositWithdrawn and onLoanFeePaid hooks and after the next
 *         window payment
 */
contract GracePeriodDelayRefinanceTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* New rate after a reprice (12% APR per second, 1e18 scaled) */
    uint256 internal constant NEW_RATE = RATE_10_PCT * 12 / 10;

    /* Time from the deadline to the late window 0 payment */
    uint64 internal constant LATE_PAYMENT = 1 days;

    /* Refinance fee paid to StakedUSDai */
    uint256 internal constant REFINANCE_FEE = 25_000 ether;

    /* Deposit timelock amount above the cash-out draw */
    uint256 internal constant EXCESS_DEPOSIT = 1_000_000 ether;

    /* USDai staked before each test */
    uint256 internal constant STAKE_AMOUNT = 1_000_000 ether;

    /* Standalone prepayment amount */
    uint256 internal constant PREPAYMENT = 5_000_000 ether;

    /*------------------------------------------------------------------------*/
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Expected StakedUSDai accounting after a hook
     * @param navDelta Change of the optimistic net asset value
     * @param depositsIn Cash booked into the deposits balance
     * @param pending Pending loan balance after the hook
     * @param poolRate Pool accrual rate after the hook
     * @param timelock Deposit timelock balance after the hook
     * @param adminFeesIn Admin fee paid to the admin fee recipient
     */
    struct Expected {
        int256 navDelta;
        uint256 depositsIn;
        uint256 pending;
        uint256 poolRate;
        uint256 timelock;
        uint256 adminFeesIn;
    }

    /**
     * @notice Result of a refinance for StakedUSDai
     * @param cashOut Cash-out drawn for the StakedUSDai tranche
     * @param cashIn Cash-in repaid to the StakedUSDai tranche
     * @param oldPending Old loan entry pending balance
     * @param oldLoanRate Old loan entry accrual rate
     * @param fee Refinance fee paid to StakedUSDai
     * @param navDelta Change of the optimistic net asset value
     */
    struct RefinanceResult {
        uint256 cashOut;
        uint256 cashIn;
        uint256 oldPending;
        uint256 oldLoanRate;
        uint256 fee;
        int256 navDelta;
    }

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        /* Deploy the stack and the models */
        super.setUp();

        /* Fund a staker with USDai */
        deal(address(usdai), users.normalUser1, STAKE_AMOUNT);

        /* Approve StakedUSDai */
        vm.prank(users.normalUser1);
        IERC20(address(usdai)).approve(address(stakedUsdai), STAKE_AMOUNT);

        /* Stake so the share prices use a real share count */
        vm.prank(users.normalUser1);
        stakedUsdai.deposit(STAKE_AMOUNT, users.normalUser1);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Reprice inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_Reprice() public {
        /* Originate and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateAndPayLate();

        /* Build the reprice terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Set the new rate */
        newTerms.trancheSpecs[0].rate = NEW_RATE;

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, 0);

        /* No cash moves */
        assertEq(result.cashOut + result.cashIn, 0, "cash moved");

        /* NAV loses the net old rate interest since the late payment */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)), "nav loss");

        /* Next window payment gives the NAV back */
        _assertNextWindowGain(newTerms, 0);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Cash-in inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_CashIn() public {
        /* Originate and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateAndPayLate();

        /* Build terms with a smaller tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Shrink the tranche by 20% */
        newTerms.trancheSpecs[0].amount = PRINCIPAL * 8 / 10;

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, 0);

        /* Cash-in rounds up on the old balance share */
        assertEq(
            result.cashIn, Math.mulDiv(PRINCIPAL * 2 / 10, pending, PRINCIPAL, Math.Rounding.Ceil), "cash-in amount"
        );

        /* NAV loses the net old rate interest since the late payment */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)), "nav loss");

        /* Next window payment gives the NAV back */
        _assertNextWindowGain(newTerms, 0);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Cash-out inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_CashOutExactDeposit() public {
        /* Refinance with a deposit that matches the cash-out */
        _cashOutCase(0);
    }

    function test__RefinanceInDelay_CashOutExcessDeposit() public {
        /* Refinance with a deposit above the cash-out */
        _cashOutCase(EXCESS_DEPOSIT);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Removed tranche inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_RemovedTranche() public {
        /* Originate a two-tranche loan and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateTwoTrancheAndPayLate();

        /* Read the old router balance */
        uint256 balance = _routerBalance(oldTerms);

        /* Build terms that keep only the other tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Drop the StakedUSDai tranche */
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](1);

        /* Keep the other lender tranche */
        trancheSpecs[0] = newTerms.trancheSpecs[0];

        /* Store the single tranche */
        newTerms.trancheSpecs = trancheSpecs;

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 1, 0);

        /* StakedUSDai gets its share of the balance, rounded up */
        assertEq(
            result.cashIn,
            Math.mulDiv(PRINCIPAL, balance, PRINCIPAL + OTHER_PRINCIPAL, Math.Rounding.Ceil),
            "removed tranche cash-in"
        );

        /* NAV loses the net interest since the late payment and gains the cash-in dust */
        assertEq(
            result.navDelta,
            int256(result.cashIn) - int256(pending) - int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)),
            "nav loss"
        );

        /* Next window payment does not touch StakedUSDai */
        _assertUntouchedAtNextWindow(newTerms);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Kept tranche with the other tranche changed */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_OtherTrancheChanged() public {
        /* Originate a two-tranche loan and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateTwoTrancheAndPayLate();

        /* Build terms that shrink only the other tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Halve the other tranche */
        newTerms.trancheSpecs[0].amount = OTHER_PRINCIPAL / 2;

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 1, 0);

        /* StakedUSDai tranche has no cash move */
        assertEq(result.cashOut + result.cashIn, 0, "cash moved");

        /* NAV moves only by the accrual reset */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)), "nav loss");

        /* Next window payment gives the NAV back */
        _assertNextWindowGain(newTerms, 1);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Refinance fee paid to StakedUSDai inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_RefinanceFee() public {
        /* Originate and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateAndPayLate();

        /* Build the reprice terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Set the new rate */
        newTerms.trancheSpecs[0].rate = NEW_RATE;

        /* Charge a refinance fee to StakedUSDai */
        newTerms.feeSpecs[0].options = abi.encode(REFINANCE_FEE);

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, 0);

        /* NAV gains the whole fee with no admin fee and loses the accrual */
        assertEq(
            result.navDelta,
            int256(REFINANCE_FEE) - int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)),
            "nav change"
        );

        /* Next window payment gives the NAV back */
        _assertNextWindowGain(newTerms, 0);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Refinance outside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_RevertWhen_DelayEnded() public {
        /* Originate and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms,) = _originateAndPayLate();

        /* Move one second past the delay */
        vm.warp(_deadline(oldTerms, 0) + INTEREST_DELAY + 1);

        /* Refinance reverts and leaves StakedUSDai unchanged */
        _assertRefinanceReverts(oldTerms);
    }

    function test__RefinanceInDelay_RevertWhen_WindowUnpaid() public {
        /* Originate with the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move inside the delay with window 0 unpaid */
        vm.warp(_deadline(oldTerms, 0) + LATE_PAYMENT);

        /* Refinance reverts and leaves StakedUSDai unchanged */
        _assertRefinanceReverts(oldTerms);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Refinance that changes the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_AddDelay() public {
        /* Originate with no delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) = _originateDelayLoan(PRINCIPAL, RATE, 0);

        /* Read the first deadline */
        uint64 deadline0 = _deadline(oldTerms, 0);

        /* Pay window 0 one day early */
        _repayQuoteAt(oldTerms, deadline0 - 1 days);

        /* Read the pending balance after the payment */
        uint256 pending = _loanPendingBalance(oldHash);

        /* Move one hour before the deadline */
        vm.warp(deadline0 - 1 hours);

        /* Build terms that add the delay */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Set the new delay */
        newTerms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, 0);

        /* NAV loses the net interest since the early payment */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 23 hours / FIXED_POINT_SCALE)), "nav loss");

        /* Next late payment inside the new delay has no grace interest */
        _assertLatePayment(newTerms, false);
    }

    function test__RefinanceInDelay_RemoveDelay() public {
        /* Originate and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateAndPayLate();

        /* Build terms that remove the delay */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Set no delay */
        newTerms.interestRateSpec.options = _rateModelOptions(0);

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, 0);

        /* NAV loses the net interest since the late payment */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)), "nav loss");

        /* Next late payment with no delay has grace interest */
        _assertLatePayment(newTerms, true);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Refinance then standalone prepayment inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceInDelay_ThenPrepayment() public {
        /* Originate with the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, bytes32 oldHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the first deadline */
        uint64 deadline0 = _deadline(oldTerms, 0);

        /* Pay window 0 late inside the delay */
        _repayQuoteAt(oldTerms, deadline0 + LATE_PAYMENT);

        /* Read the pending balance after the payment */
        uint256 pending = _loanPendingBalance(oldHash);

        /* Move to two days after the deadline */
        vm.warp(deadline0 + 2 days);

        /* Build the reprice terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Set the new rate */
        newTerms.trancheSpecs[0].rate = NEW_RATE;

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, 0);

        /* NAV loses the net old rate interest for one day */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 1 days / FIXED_POINT_SCALE)), "refinance nav loss");

        /* Move to the end of the delay */
        vm.warp(deadline0 + INTEREST_DELAY);

        /* Prepay and check every hook value */
        int256 navDelta = _prepayAndAssert(newTerms);

        /* NAV loses the net new rate interest since the refinance */
        assertEq(navDelta, -int256(_net(NEW_RATE * pending * 1 days / FIXED_POINT_SCALE)), "prepayment nav loss");
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Refinance a single-tranche loan into a larger tranche with a staged deposit
     * @param excess Deposit amount above the cash-out
     */
    function _cashOutCase(
        uint256 excess
    ) internal {
        /* Originate and pay window 0 late inside the delay */
        (ILoanRouterV2.LoanTermsV2 memory oldTerms, uint256 pending) = _originateAndPayLate();

        /* Build terms with a larger tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Grow the tranche by 30% */
        newTerms.trancheSpecs[0].amount = PRINCIPAL * 13 / 10;

        /* Cash-out rounds down on the old balance share */
        uint256 cashOut = Math.mulDiv(PRINCIPAL * 3 / 10, pending, PRINCIPAL);

        /* Refinance and check every hook value */
        RefinanceResult memory result = _refinanceAndAssert(oldTerms, newTerms, 0, cashOut + excess);

        /* Cash-out matches the router formula */
        assertEq(result.cashOut, cashOut, "cash-out amount");

        /* Borrower receives the cash-out on top of its funding */
        assertEq(IERC20(address(usdai)).balanceOf(users.borrower), _borrowerFunding() + cashOut, "borrower cash-out");

        /* NAV loses the net old rate interest since the late payment */
        assertEq(result.navDelta, -int256(_net(RATE * pending * 2 days / FIXED_POINT_SCALE)), "nav loss");

        /* Next window payment gives the NAV back */
        _assertNextWindowGain(newTerms, 0);
    }

    /**
     * @notice Originate a single-tranche loan with the delay and pay window 0 late inside the delay
     * @return terms Loan terms
     * @return pending StakedUSDai pending balance after the payment
     */
    function _originateAndPayLate() internal returns (ILoanRouterV2.LoanTermsV2 memory terms, uint256 pending) {
        /* Originate with the delay */
        bytes32 loanHash;
        (terms, loanHash) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Pay late and move to the end of the delay */
        pending = _payLateAndWait(terms, loanHash);
    }

    /**
     * @notice Originate a two-tranche loan with the delay and pay window 0 late inside the delay
     * @return terms Loan terms
     * @return pending StakedUSDai pending balance after the payment
     */
    function _originateTwoTrancheAndPayLate()
        internal
        returns (ILoanRouterV2.LoanTermsV2 memory terms, uint256 pending)
    {
        /* Originate the two-tranche loan with the delay */
        bytes32 loanHash;
        (terms, loanHash) = _originateTwoTrancheDelayLoan(makeAddr("otherLender"));

        /* Pay late and move to the end of the delay */
        pending = _payLateAndWait(terms, loanHash);
    }

    /**
     * @notice Pay window 0 one day late and move to the end of the delay
     * @param terms Loan terms
     * @param loanHash Loan terms hash
     * @return pending StakedUSDai pending balance after the payment
     */
    function _payLateAndWait(
        ILoanRouterV2.LoanTermsV2 memory terms,
        bytes32 loanHash
    ) internal returns (uint256 pending) {
        /* Read the first deadline */
        uint64 deadline0 = _deadline(terms, 0);

        /* Pay window 0 late inside the delay */
        _repayQuoteAt(terms, deadline0 + LATE_PAYMENT);

        /* Read the pending balance after the payment */
        pending = _loanPendingBalance(loanHash);

        /* Move to the last second of the delay */
        vm.warp(deadline0 + INTEREST_DELAY);
    }

    /**
     * @notice Originate a two-tranche USDai loan with the delay and StakedUSDai as the second tranche lender
     * @param otherLender First tranche lender
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateTwoTrancheDelayLoan(
        address otherLender
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Build terms with real models and the total principal */
        terms = _loanTerms(OTHER_PRINCIPAL + PRINCIPAL, RATE, collateralTokenIds);

        /* Split the principal into two tranches with StakedUSDai second */
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](2);

        /* Set the other lender tranche */
        trancheSpecs[0] = ILoanRouterV2.TrancheSpec({lender: otherLender, amount: OTHER_PRINCIPAL, rate: RATE});

        /* Set the StakedUSDai tranche */
        trancheSpecs[1] = ILoanRouterV2.TrancheSpec({lender: address(stakedUsdai), amount: PRINCIPAL, rate: RATE});

        /* Store the tranches */
        terms.trancheSpecs = trancheSpecs;

        /* Set the delay before the hash */
        terms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Hash the loan terms */
        loanTermsHash = _loanHash(terms);

        /* Borrower escrows the collateral into the collateral timelock */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Let the other lender deposit into the deposit timelock */
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), otherLender);

        /* Deposit the other lender principal */
        _depositPrincipal(otherLender, OTHER_PRINCIPAL, loanTermsHash, terms.expiration, 0);

        /* Deposit the StakedUSDai principal */
        _depositPrincipal(
            address(stakedUsdai),
            PRINCIPAL,
            loanTermsHash,
            terms.expiration,
            IERC20(address(usdai)).balanceOf(address(stakedUsdai))
        );

        /* Build the deposit info for both tranches */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](2);

        /* Other lender deposit info */
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});

        /* StakedUSDai deposit info */
        depositInfos[1] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});

        /* Grant the originator role to the admin */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("ORIGINATOR_ROLE"), users.admin);

        /* Originate the loan on-chain */
        vm.prank(users.admin);
        loanRouter.originate(terms, depositInfos, new bytes[](0));
    }

    /**
     * @notice Fund a lender and deposit its principal into the deposit timelock
     * @param lender Lender address
     * @param principal Principal amount
     * @param loanTermsHash Loan terms hash
     * @param expiration Deposit expiration
     * @param balance Lender USDai balance to keep
     */
    function _depositPrincipal(
        address lender,
        uint256 principal,
        bytes32 loanTermsHash,
        uint64 expiration,
        uint256 balance
    ) internal {
        /* Fund the lender on top of the kept balance */
        deal(address(usdai), lender, balance + principal);

        /* Approve the deposit timelock */
        vm.prank(lender);
        IERC20(address(usdai)).approve(address(depositTimelock), principal);

        /* Deposit the principal */
        vm.prank(lender);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), principal, expiration
        );
    }

    /**
     * @notice Refinance at the current time and check every StakedUSDai value and hook argument
     * @param oldTerms Old loan terms
     * @param newTerms New loan terms
     * @param trancheIndex Index of the StakedUSDai tranche in the old loan terms
     * @param depositAmount StakedUSDai deposit timelock amount for a cash-out, or zero
     * @return result Refinance result
     */
    function _refinanceAndAssert(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint8 trancheIndex,
        uint256 depositAmount
    ) internal returns (RefinanceResult memory result) {
        /* Read the old router balance */
        uint256 balance = _routerBalance(oldTerms);

        /* Compute the StakedUSDai cash moves the way the router does */
        (result.cashOut, result.cashIn) = _cashMoves(oldTerms, newTerms, trancheIndex, balance);

        /* Read the refinance fee to StakedUSDai */
        result.fee = abi.decode(newTerms.feeSpecs[0].options, (uint256));

        /* Stage the cash-out deposit */
        if (depositAmount != 0) _depositCashOut(_loanHash(newTerms), depositAmount, newTerms.expiration);

        /* Fund the borrower for any cash-in and fee */
        _fundBorrower();

        /* Read the old loan entry pending balance */
        result.oldPending = _loanPendingBalance(_loanHash(oldTerms));

        /* Read the old loan accrual rate */
        result.oldLoanRate = _loanAccrualRate(_loanHash(oldTerms));

        /* Snapshot before the refinance */
        Accounting memory beforeState = _accounting();

        /* Accrued interest is the old loan accrual since its last hook */
        _assertAccruedSince(_loanHash(oldTerms), beforeState.accrued);

        /* Expect every StakedUSDai hook with its exact arguments */
        _expectRefinanceHooks(oldTerms, newTerms, trancheIndex, depositAmount, result);

        /* Refinance */
        ILoanRouterV2(address(loanRouter)).refinance(oldTerms, newTerms, balance);

        /* Check every StakedUSDai value after the refinance */
        _assertRefinanced(oldTerms, newTerms, trancheIndex, depositAmount, beforeState, result);
    }

    /**
     * @notice Check that the accrued interest is the loan accrual since its last hook
     * @param loanHash Loan terms hash
     * @param accrued Accrued loan interest
     */
    function _assertAccruedSince(bytes32 loanHash, uint256 accrued) internal view {
        /* Compare with the loan accrual rate over the time since the last hook */
        assertEq(
            accrued,
            _loanAccrualRate(loanHash) * (vm.getBlockTimestamp() - _loanLastRepayment(loanHash)) / FIXED_POINT_SCALE,
            "accrued before"
        );
    }

    /**
     * @notice Expect the refinance, deposit timelock and fee hooks on StakedUSDai
     * @param oldTerms Old loan terms
     * @param newTerms New loan terms
     * @param trancheIndex Index of the StakedUSDai tranche in the old loan terms
     * @param depositAmount StakedUSDai deposit timelock amount for a cash-out, or zero
     * @param result Refinance result with the cash moves and the fee
     */
    function _expectRefinanceHooks(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint8 trancheIndex,
        uint256 depositAmount,
        RefinanceResult memory result
    ) internal {
        /* Hash the new loan terms */
        bytes32 newHash = _loanHash(newTerms);

        /* Expect the refinance hook with the router cash moves */
        vm.expectCall(
            address(stakedUsdai),
            abi.encodeCall(
                ILoanRouterV2Hooks.onLoanRefinanced,
                (
                    oldTerms,
                    newTerms,
                    _loanHash(oldTerms),
                    newHash,
                    trancheIndex,
                    result.cashOut,
                    result.cashIn,
                    trancheIndex < newTerms.trancheSpecs.length ? newTerms.trancheSpecs[trancheIndex].rate : 0
                )
            )
        );

        /* Expect the deposit timelock hook with the refund */
        if (depositAmount != 0) {
            vm.expectCall(
                address(stakedUsdai),
                abi.encodeCall(
                    IDepositTimelockHooks.onDepositWithdrawn,
                    (
                        address(loanRouter),
                        newHash,
                        address(usdai),
                        depositAmount,
                        result.cashOut,
                        depositAmount - result.cashOut
                    )
                )
            );
        }

        /* Expect the fee hook with the whole fee */
        if (result.fee != 0) {
            vm.expectCall(
                address(stakedUsdai),
                abi.encodeCall(ILoanRouterV2Hooks.onLoanFeePaid, (newTerms, newHash, 0, result.fee))
            );
        }
    }

    /**
     * @notice Check every StakedUSDai value and loan entry after a refinance
     * @param oldTerms Old loan terms
     * @param newTerms New loan terms
     * @param trancheIndex Index of the StakedUSDai tranche in the old loan terms
     * @param depositAmount StakedUSDai deposit timelock amount for a cash-out, or zero
     * @param beforeState Accounting before the refinance
     * @param result Refinance result, which gets the NAV change
     */
    function _assertRefinanced(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint8 trancheIndex,
        uint256 depositAmount,
        Accounting memory beforeState,
        RefinanceResult memory result
    ) internal {
        /* Check if the new terms remove the StakedUSDai tranche */
        bool isRemoved = trancheIndex >= newTerms.trancheSpecs.length;

        /* Compute the new pending balance of the loan entry */
        uint256 newPending = isRemoved ? 0 : result.oldPending + result.cashOut - result.cashIn;

        /* Compute the new loan accrual rate */
        uint256 newLoanRate = isRemoved ? 0 : newTerms.trancheSpecs[trancheIndex].rate * newPending;

        /* NAV gains the fee and loses the net accrual */
        result.navDelta = int256(result.fee) - int256(_net(beforeState.accrued));

        /* A removed tranche also swaps its pending balance for the cash-in */
        if (isRemoved) result.navDelta += int256(result.cashIn) - int256(result.oldPending);

        /* Build the expected values */
        Expected memory expected = Expected({
            navDelta: result.navDelta,
            depositsIn: result.cashIn + (depositAmount == 0 ? 0 : depositAmount - result.cashOut) + result.fee,
            pending: beforeState.pending - result.oldPending + newPending,
            poolRate: beforeState.poolRate - result.oldLoanRate + newLoanRate,
            timelock: beforeState.timelock - depositAmount,
            adminFeesIn: 0
        });

        /* Check every StakedUSDai value */
        _assertAccounting(beforeState, _accounting(), expected);

        /* Old loan entry is deleted */
        _assertLoanEntry(_loanHash(oldTerms), 0, 0, 0);

        /* New loan entry starts now, or does not exist for a removed tranche */
        _assertLoanEntry(_loanHash(newTerms), newLoanRate, newPending, isRemoved ? 0 : uint64(vm.getBlockTimestamp()));
    }

    /**
     * @notice Compute the StakedUSDai tranche cash moves the way the router does
     * @param oldTerms Old loan terms
     * @param newTerms New loan terms
     * @param trancheIndex Index of the StakedUSDai tranche
     * @param balance Old router balance
     * @return cashOut Cash-out rounded down
     * @return cashIn Cash-in rounded up
     */
    function _cashMoves(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint8 trancheIndex,
        uint256 balance
    ) internal pure returns (uint256 cashOut, uint256 cashIn) {
        /* Read the old tranche amount */
        uint256 oldAmount = oldTerms.trancheSpecs[trancheIndex].amount;

        /* Read the new tranche amount, zero for a removed tranche */
        uint256 newAmount =
            trancheIndex >= newTerms.trancheSpecs.length ? 0 : newTerms.trancheSpecs[trancheIndex].amount;

        /* Cash-out rounds down */
        if (newAmount > oldAmount) cashOut = Math.mulDiv(newAmount - oldAmount, balance, _principal(oldTerms));

        /* Cash-in rounds up */
        if (newAmount < oldAmount) {
            cashIn = Math.mulDiv(oldAmount - newAmount, balance, _principal(oldTerms), Math.Rounding.Ceil);
        }
    }

    /**
     * @notice Give StakedUSDai idle USDai and deposit it into the deposit timelock under the new hash
     * @param newHash New loan terms hash
     * @param amount Deposit amount
     * @param expiration Deposit expiration
     */
    function _depositCashOut(bytes32 newHash, uint256 amount, uint64 expiration) internal {
        /* Give StakedUSDai idle USDai */
        _fundStrategyIdle(amount);

        /* Deposit it into the deposit timelock */
        vm.prank(users.manager);
        stakedUsdai.depositLoanDepositTimelock(newHash, amount, expiration);
    }

    /**
     * @notice Fund the borrower and approve the router for any refinance payment
     */
    function _fundBorrower() internal {
        /* Fund the borrower */
        deal(address(usdai), users.borrower, _borrowerFunding());

        /* Approve the router */
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), type(uint256).max);
    }

    /**
     * @notice Borrower balance that covers any refinance payment
     * @return Borrower funding amount
     */
    function _borrowerFunding() internal pure returns (uint256) {
        return PRINCIPAL * 2;
    }

    /**
     * @notice Check that a refinance with the reprice terms reverts and leaves StakedUSDai unchanged
     * @param oldTerms Old loan terms
     */
    function _assertRefinanceReverts(
        ILoanRouterV2.LoanTermsV2 memory oldTerms
    ) internal {
        /* Build the reprice terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(oldTerms);

        /* Set the new rate */
        newTerms.trancheSpecs[0].rate = NEW_RATE;

        /* Read the old router balance */
        uint256 balance = _routerBalance(oldTerms);

        /* Snapshot before the refinance */
        Accounting memory beforeState = _accounting();

        /* Expect the window status revert */
        vm.expectRevert(abi.encodeWithSelector(ILoanRouterV2.InvalidLoanTerms.selector, "Current Window Not Repaid"));

        /* Refinance */
        ILoanRouterV2(address(loanRouter)).refinance(oldTerms, newTerms, balance);

        /* StakedUSDai values do not change */
        assertEq(keccak256(abi.encode(_accounting())), keccak256(abi.encode(beforeState)), "accounting changed");
    }

    /**
     * @notice Pay the next window at its deadline and check the NAV gain from the late window
     * @param terms Loan terms
     * @param trancheIndex Index of the StakedUSDai tranche
     */
    function _assertNextWindowGain(ILoanRouterV2.LoanTermsV2 memory terms, uint8 trancheIndex) internal {
        /* Read the refinance timestamp */
        uint256 refinanceTimestamp = vm.getBlockTimestamp();

        /* Read the StakedUSDai pending balance */
        uint256 pending = _loanPendingBalance(_loanHash(terms));

        /* Pay window 1 at its deadline and check every hook value */
        (int256 navDelta,) = _repayAndAssert(terms, trancheIndex, _deadline(terms, 1));

        /* NAV rises at the payment */
        assertGt(navDelta, 0, "no gain");

        /* Gain is near the net new rate interest from the deadline to the refinance, with a few wei of rounding */
        assertApproxEqAbs(
            uint256(navDelta),
            _net(
                terms.trancheSpecs[trancheIndex].rate * pending * (refinanceTimestamp - _deadline(terms, 0))
                    / FIXED_POINT_SCALE
            ),
            10,
            "next window gain"
        );
    }

    /**
     * @notice Pay window 1 one day late and check its grace interest and hook values
     * @param terms Loan terms
     * @param hasGraceInterest True when the payment carries grace interest
     */
    function _assertLatePayment(ILoanRouterV2.LoanTermsV2 memory terms, bool hasGraceInterest) internal {
        /* Read the balance before the payment */
        uint256 balance = _routerBalance(terms);

        /* Compute the window interest */
        uint256 expectedInterest = Math.mulDiv(
            balance * RATE, _deadline(terms, 1) - _deadline(terms, 0), FIXED_POINT_SCALE, Math.Rounding.Ceil
        );

        /* Add one day of grace interest */
        if (hasGraceInterest) {
            expectedInterest +=
                Math.mulDiv(balance * GRACE_PERIOD_RATE, LATE_PAYMENT, FIXED_POINT_SCALE, Math.Rounding.Ceil);
        }

        /* Pay window 1 one day late and check every hook value */
        (, uint256 interest) = _repayAndAssert(terms, 0, _deadline(terms, 1) + LATE_PAYMENT);

        /* Interest follows the new options */
        assertEq(interest, expectedInterest, "late interest");
    }

    /**
     * @notice Repay the current window at a timestamp and check every StakedUSDai value
     * @param terms Loan terms
     * @param trancheIndex Index of the StakedUSDai tranche
     * @param timestamp Repayment timestamp
     * @return navDelta Change of the optimistic net asset value
     * @return interest StakedUSDai tranche interest
     */
    function _repayAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint8 trancheIndex,
        uint64 timestamp
    ) internal returns (int256 navDelta, uint256 interest) {
        /* Move to the repayment timestamp */
        vm.warp(timestamp);

        /* Hash the loan terms */
        bytes32 loanHash = _loanHash(terms);

        /* Read the tranche principal and interest from the rate model */
        uint256 principal;
        (principal, interest) = _trancheRepayment(terms, trancheIndex);

        /* Quote the payment */
        uint256 amount = _quoteTotal(terms);

        /* Read the loan entry */
        uint256 loanPending = _loanPendingBalance(loanHash);

        /* Read the loan accrual rate */
        uint256 loanRate = _loanAccrualRate(loanHash);

        /* Read the loan accrual start */
        uint64 lastRepayment = _loanLastRepayment(loanHash);

        /* Snapshot before the payment */
        Accounting memory beforeState = _accounting();

        /* Accrued interest is the loan accrual since its last hook */
        assertEq(beforeState.accrued, loanRate * (timestamp - lastRepayment) / FIXED_POINT_SCALE, "accrued before");

        /* Repay the quoted amount */
        _repay(terms, amount);

        /* Compute the new pending balance */
        uint256 newPending = loanPending - Math.min(loanPending, principal);

        /* Compute the new loan accrual rate */
        uint256 newLoanRate = terms.trancheSpecs[trancheIndex].rate * newPending;

        /* NAV gains the net interest and loses the net accrual */
        navDelta = int256(_net(interest)) - int256(_net(beforeState.accrued));

        /* Build the expected values */
        Expected memory expected = Expected({
            navDelta: navDelta,
            depositsIn: principal + interest - _adminFee(interest),
            pending: beforeState.pending - (loanPending - newPending),
            poolRate: beforeState.poolRate - loanRate + newLoanRate,
            timelock: beforeState.timelock,
            adminFeesIn: _adminFee(interest)
        });

        /* Check every StakedUSDai value */
        _assertAccounting(beforeState, _accounting(), expected);

        /* Loan entry restarts its accrual now */
        _assertLoanEntry(loanHash, newLoanRate, newPending, timestamp);
    }

    /**
     * @notice Make a standalone prepayment on a single-tranche loan and check every StakedUSDai value
     * @param terms Loan terms
     * @return Change of the optimistic net asset value
     */
    function _prepayAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (int256) {
        /* Hash the loan terms */
        bytes32 loanHash = _loanHash(terms);

        /* Window is repaid so nothing is due */
        assertEq(_quoteTotal(terms), 0, "payment due");

        /* Snapshot before the prepayment */
        Accounting memory beforeState = _accounting();

        /* Compute the new pending balance of the loan entry */
        uint256 newPending = _loanPendingBalance(loanHash) - PREPAYMENT;

        /* Build the expected values, where NAV loses the net accrual */
        Expected memory expected = Expected({
            navDelta: -int256(_net(beforeState.accrued)),
            depositsIn: PREPAYMENT,
            pending: beforeState.pending - PREPAYMENT,
            poolRate: beforeState.poolRate - _loanAccrualRate(loanHash) + terms.trancheSpecs[0].rate * newPending,
            timelock: beforeState.timelock,
            adminFeesIn: 0
        });

        /* Expect the repayment hook with only a prepayment */
        vm.expectCall(
            address(stakedUsdai),
            abi.encodeCall(
                ILoanRouterV2Hooks.onLoanRepayment,
                (terms, loanHash, 0, _routerBalance(terms) - PREPAYMENT, 0, 0, PREPAYMENT, terms.trancheSpecs[0].rate)
            )
        );

        /* Prepay */
        assertEq(_repay(terms, PREPAYMENT), PREPAYMENT, "prepayment pulled");

        /* Check every StakedUSDai value */
        _assertAccounting(beforeState, _accounting(), expected);

        /* Loan entry restarts its accrual now */
        _assertLoanEntry(loanHash, terms.trancheSpecs[0].rate * newPending, newPending, uint64(vm.getBlockTimestamp()));

        return expected.navDelta;
    }

    /**
     * @notice Pay window 1 of a loan without StakedUSDai and check that StakedUSDai does not change
     * @param terms Loan terms
     */
    function _assertUntouchedAtNextWindow(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal {
        /* Move to the window 1 deadline */
        vm.warp(_deadline(terms, 1));

        /* Quote the payment */
        uint256 amount = _quoteTotal(terms);

        /* Snapshot before the payment */
        Accounting memory beforeState = _accounting();

        /* Repay the quoted amount */
        _repay(terms, amount);

        /* StakedUSDai values do not change */
        assertEq(keccak256(abi.encode(_accounting())), keccak256(abi.encode(beforeState)), "accounting changed");
    }

    /**
     * @notice Read the current window principal and interest of one tranche from the rate model
     * @param terms Loan terms
     * @param trancheIndex Tranche index
     * @return principal Tranche principal
     * @return interest Tranche interest
     */
    function _trancheRepayment(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint8 trancheIndex
    ) internal view returns (uint256 principal, uint256 interest) {
        /* Read the router loan state */
        (ILoanRouterV2.LoanStatus status, uint16 repaymentCount, uint64 origination, uint256 balance) =
            loanRouter.loanState(_loanHash(terms));

        /* Read the tranche split from the rate model */
        (,, uint256[] memory principals, uint256[] memory interests) = IInterestRateModelV2(
            terms.interestRateSpec.model
        ).repayment(
            terms, ILoanRouterV2.LoanState(status, repaymentCount, origination, balance), uint64(vm.getBlockTimestamp())
        );

        /* Read the tranche principal */
        principal = principals[trancheIndex];

        /* Read the tranche interest */
        interest = interests[trancheIndex];
    }

    /**
     * @notice Check every StakedUSDai value after a hook against the expected values
     * @param beforeState Accounting before the hook
     * @param afterState Accounting after the hook
     * @param expected Expected values
     */
    function _assertAccounting(
        Accounting memory beforeState,
        Accounting memory afterState,
        Expected memory expected
    ) internal view {
        /* Deposits balance books the cash */
        assertEq(afterState.deposits, beforeState.deposits + expected.depositsIn, "deposits");

        /* Token balance changes by the booked cash */
        assertEq(afterState.tokens, beforeState.tokens + expected.depositsIn, "tokens");

        /* Pending balance */
        assertEq(afterState.pending, expected.pending, "pending");

        /* Only loan entry has no accrued interest left */
        assertEq(afterState.accrued, 0, "accrued after");

        /* Pool accrual rate */
        assertEq(afterState.poolRate, expected.poolRate, "pool rate");

        /* Deposit timelock balance */
        assertEq(afterState.timelock, expected.timelock, "timelock");

        /* Admin fee recipient balance */
        assertEq(afterState.adminFees, beforeState.adminFees + expected.adminFeesIn, "admin fees");

        /* Optimistic net asset value */
        assertEq(int256(afterState.nav), int256(beforeState.nav) + expected.navDelta, "nav");

        /* Read the share count */
        uint256 shares = stakedUsdai.totalShares();

        /* Share prices need a real share count */
        assertGt(shares, 0, "no shares");

        /* Optimistic share price follows the net asset value */
        assertEq(afterState.depositSharePrice, afterState.nav * FIXED_POINT_SCALE / shares, "deposit share price");

        /* Read the net accrued escrow interest */
        uint256 escrowInterest = _net(escrowTimelock.accrued());

        /* Compute the conservative value before the hook */
        uint256 conservativeBefore = beforeState.nav - _net(beforeState.accrued) - escrowInterest;

        /* Conservative share price before the hook */
        assertEq(
            beforeState.redemptionSharePrice,
            conservativeBefore * FIXED_POINT_SCALE / shares,
            "redemption share price before"
        );

        /* Conservative value changes only by cash */
        uint256 conservativeAfter = conservativeBefore + expected.depositsIn + expected.pending + expected.timelock
            - beforeState.pending - beforeState.timelock;

        /* Conservative share price after the hook */
        assertEq(
            afterState.redemptionSharePrice, conservativeAfter * FIXED_POINT_SCALE / shares, "redemption share price"
        );
    }

    /**
     * @notice Check a StakedUSDai loan entry
     * @param loanHash Loan terms hash
     * @param accrualRate Expected accrual rate
     * @param pendingBalance Expected pending balance
     * @param lastRepayment Expected last repayment timestamp
     */
    function _assertLoanEntry(
        bytes32 loanHash,
        uint256 accrualRate,
        uint256 pendingBalance,
        uint64 lastRepayment
    ) internal view {
        /* Accrual rate */
        assertEq(_loanAccrualRate(loanHash), accrualRate, "loan accrual rate");

        /* Pending balance */
        assertEq(_loanPendingBalance(loanHash), pendingBalance, "loan pending balance");

        /* Last repayment timestamp */
        assertEq(_loanLastRepayment(loanHash), lastRepayment, "loan last repayment");
    }

    /**
     * @notice Remove the admin fee from an interest amount
     * @param interest Interest amount
     * @return Interest less the admin fee
     */
    function _net(
        uint256 interest
    ) internal pure returns (uint256) {
        return interest - _adminFee(interest);
    }
}
