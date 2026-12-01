// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Vm} from "forge-std/Vm.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title StakedUSDai repayment hook inside and around the grace period interest delay
 * @author USD.AI Foundation
 */
contract GracePeriodDelayRepaymentTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Late time of a payment inside the delay in the long run */
    uint64 internal constant LATE_TIME = 2 days;

    /* Excess amount that the borrower prepays */
    uint256 internal constant EXCESS = 1_000_000 ether;

    /* Number of windows in the long run */
    uint256 internal constant LONG_RUN_WINDOWS = 12;

    /* USDai amount staked so the share prices have shares */
    uint256 internal constant STAKE = 1_000_000 ether;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public virtual override {
        /* Deploy the stack and the models */
        super.setUp();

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
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Values of one repayment as the hook and the router report them
     * @param principal Principal that the hook received
     * @param interest Interest that the hook received
     * @param prepayment Prepayment that the hook received
     * @param adminFee Admin fee on the hook interest
     * @param routerPrincipal Principal in the router event
     * @param routerInterest Interest in the router event
     * @param routerPrepayment Prepayment in the router event
     * @param accountingBefore StakedUSDai accounting before the repayment
     * @param accountingAfter StakedUSDai accounting after the repayment
     */
    struct Repayment {
        uint256 principal;
        uint256 interest;
        uint256 prepayment;
        uint256 adminFee;
        uint256 routerPrincipal;
        uint256 routerInterest;
        uint256 routerPrepayment;
        Accounting accountingBefore;
        Accounting accountingAfter;
    }

    /**
     * @notice Loan entry of StakedUSDai before a repayment
     * @param accrualRate Loan accrual rate
     * @param pendingBalance Loan pending balance
     * @param lastRepaymentTimestamp Last repayment timestamp
     */
    struct LoanEntry {
        uint256 accrualRate;
        uint256 pendingBalance;
        uint64 lastRepaymentTimestamp;
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Repay an amount and assert every StakedUSDai value against the hook inputs. StakedUSDai must hold
     *         only this loan
     * @param terms Loan terms
     * @param trancheIndex Index of the StakedUSDai tranche
     * @param amount Amount offered to the router
     * @return repayment Repayment values
     */
    function _repayAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint8 trancheIndex,
        uint256 amount
    ) internal returns (Repayment memory repayment) {
        /* Read the loan hash */
        bytes32 loanHash = _loanHash(terms);

        /* Read the loan entry before the repayment */
        LoanEntry memory entry = LoanEntry({
            accrualRate: _loanAccrualRate(loanHash),
            pendingBalance: _loanPendingBalance(loanHash),
            lastRepaymentTimestamp: _loanLastRepayment(loanHash)
        });

        /* Read the accounting before the repayment */
        repayment.accountingBefore = _accounting();

        /* Read the share count and the escrow accrued interest */
        uint256 shares = stakedUsdai.totalShares();
        uint256 escrowAccrued = escrowTimelock.accrued();

        /* Accrued interest is the loan accrual since the last hook */
        assertEq(
            repayment.accountingBefore.accrued,
            entry.accrualRate * (vm.getBlockTimestamp() - entry.lastRepaymentTimestamp) / FIXED_POINT_SCALE,
            "accrued before"
        );

        /* Record the router events */
        vm.recordLogs();

        /* Repay as the borrower */
        _repay(terms, amount);

        /* Read the hook inputs and the router values */
        _readRepaymentEvents(repayment, loanHash, trancheIndex);

        /* Read the accounting after the repayment */
        repayment.accountingAfter = _accounting();

        /* Compute the admin fee and the cash that the hook books */
        repayment.adminFee = _adminFee(repayment.interest);
        uint256 cash = repayment.principal + repayment.prepayment + repayment.interest - repayment.adminFee;

        /* Compute the pending balance reduction the way the hook does */
        uint256 loanBalance = _routerBalance(terms);
        uint256 reduction = loanBalance == 0
            ? entry.pendingBalance
            : Math.min(entry.pendingBalance, repayment.principal + repayment.prepayment);

        /* Compute the new loan accrual rate */
        uint256 newAccrualRate = terms.trancheSpecs[trancheIndex].rate * (entry.pendingBalance - reduction);

        /* Assert the cash, fee and pending balance values */
        _assertCash(repayment, cash, reduction);

        /* Assert the accrual values */
        _assertAccrual(repayment, entry, newAccrualRate);

        /* Assert the loan entry */
        _assertLoanEntry(loanHash, loanBalance, newAccrualRate, entry.pendingBalance - reduction);

        /* Assert the net asset value and the share prices */
        _assertValue(repayment, cash, reduction, shares, escrowAccrued);
    }

    /**
     * @notice Assert the deposits, token, fee and pending balance changes
     * @param repayment Repayment values
     * @param cash Cash that the hook books
     * @param reduction Pending balance reduction
     */
    function _assertCash(Repayment memory repayment, uint256 cash, uint256 reduction) internal pure {
        /* Read the snapshots */
        Accounting memory accountingBefore = repayment.accountingBefore;
        Accounting memory accountingAfter = repayment.accountingAfter;

        /* Deposits book the cash */
        assertEq(accountingAfter.deposits, accountingBefore.deposits + cash, "deposits");

        /* Token balance changes by the booked cash */
        assertEq(accountingAfter.tokens, accountingBefore.tokens + cash, "tokens");

        /* Admin fee recipient gets the fee on the interest */
        assertEq(accountingAfter.adminFees, accountingBefore.adminFees + repayment.adminFee, "admin fees");

        /* Pending balance drops by the reduction */
        assertEq(accountingAfter.pending, accountingBefore.pending - reduction, "pending");

        /* Deposit timelock balance does not change */
        assertEq(accountingAfter.timelock, accountingBefore.timelock, "timelock");
    }

    /**
     * @notice Assert the accrued interest and the pool accrual rate
     * @param repayment Repayment values
     * @param entry Loan entry before the repayment
     * @param newAccrualRate New loan accrual rate
     */
    function _assertAccrual(Repayment memory repayment, LoanEntry memory entry, uint256 newAccrualRate) internal pure {
        /* Hook removes all accrued interest of the only loan */
        assertEq(repayment.accountingAfter.accrued, 0, "accrued after");

        /* Pool accrual rate swaps the old loan rate for the new one */
        assertEq(
            repayment.accountingAfter.poolRate,
            repayment.accountingBefore.poolRate + newAccrualRate - entry.accrualRate,
            "pool rate change"
        );

        /* Pool accrual rate is the only loan rate */
        assertEq(repayment.accountingAfter.poolRate, newAccrualRate, "pool rate");
    }

    /**
     * @notice Assert the loan entry after a repayment
     * @param loanHash Loan terms hash
     * @param loanBalance Router loan balance after the repayment
     * @param newAccrualRate New loan accrual rate
     * @param newPendingBalance New loan pending balance
     */
    function _assertLoanEntry(
        bytes32 loanHash,
        uint256 loanBalance,
        uint256 newAccrualRate,
        uint256 newPendingBalance
    ) internal view {
        /* Closed loan has no entry */
        bool closed = loanBalance == 0;

        /* Loan accrual rate is the tranche rate on the new pending balance */
        assertEq(_loanAccrualRate(loanHash), closed ? 0 : newAccrualRate, "loan accrual rate");

        /* Loan pending balance drops by the reduction */
        assertEq(_loanPendingBalance(loanHash), closed ? 0 : newPendingBalance, "loan pending balance");

        /* Loan accrual restarts now */
        assertEq(_loanLastRepayment(loanHash), closed ? 0 : vm.getBlockTimestamp(), "loan last repayment");
    }

    /**
     * @notice Assert the net asset value and both share prices
     * @param repayment Repayment values
     * @param cash Cash that the hook books
     * @param reduction Pending balance reduction
     * @param shares Share count before the repayment
     * @param escrowAccrued Escrow accrued interest
     */
    function _assertValue(
        Repayment memory repayment,
        uint256 cash,
        uint256 reduction,
        uint256 shares,
        uint256 escrowAccrued
    ) internal view {
        /* Read the snapshots */
        Accounting memory accountingBefore = repayment.accountingBefore;
        Accounting memory accountingAfter = repayment.accountingAfter;

        /* Share count does not change */
        assertEq(stakedUsdai.totalShares(), shares, "shares");

        /* NAV gains the cash and loses the reduction and the net accrued interest */
        assertEq(
            accountingAfter.nav + reduction + accountingBefore.accrued - _adminFee(accountingBefore.accrued),
            accountingBefore.nav + cash,
            "nav"
        );

        /* Deposit share price uses the optimistic value */
        assertEq(accountingBefore.depositSharePrice, accountingBefore.nav * FIXED_POINT_SCALE / shares, "price before");
        assertEq(accountingAfter.depositSharePrice, accountingAfter.nav * FIXED_POINT_SCALE / shares, "price after");

        /* Compute the conservative values */
        uint256 conservativeBefore = _conservative(accountingBefore, escrowAccrued);
        uint256 conservativeAfter = _conservative(accountingAfter, escrowAccrued);

        /* Conservative value changes only by cash */
        assertEq(conservativeAfter + reduction, conservativeBefore + cash, "conservative value");

        /* Redemption share price uses the conservative value */
        assertEq(
            accountingBefore.redemptionSharePrice,
            conservativeBefore * FIXED_POINT_SCALE / shares,
            "redemption price before"
        );
        assertEq(
            accountingAfter.redemptionSharePrice,
            conservativeAfter * FIXED_POINT_SCALE / shares,
            "redemption price after"
        );
    }

    /**
     * @notice Compute the conservative value from the optimistic value
     * @param accounting StakedUSDai accounting
     * @param escrowAccrued Escrow accrued interest
     * @return Conservative value
     */
    function _conservative(Accounting memory accounting, uint256 escrowAccrued) internal pure returns (uint256) {
        return accounting.nav - (accounting.accrued - _adminFee(accounting.accrued))
            - (escrowAccrued - _adminFee(escrowAccrued));
    }

    /**
     * @notice Read the hook inputs and the router values from the recorded events
     * @param repayment Repayment values to fill
     * @param loanHash Loan terms hash
     * @param trancheIndex Index of the StakedUSDai tranche
     */
    function _readRepaymentEvents(Repayment memory repayment, bytes32 loanHash, uint8 trancheIndex) internal {
        /* Read the recorded events */
        Vm.Log[] memory logs = vm.getRecordedLogs();

        /* Track the events found */
        bool lenderRepaidFound;
        bool loanRepaidFound;

        /* Scan the router events */
        for (uint256 i; i < logs.length; i++) {
            /* No hook failed */
            assertTrue(logs[i].topics[0] != keccak256("HookFailed(string)"), "hook failed");

            /* Skip events from other contracts */
            if (logs[i].emitter != address(loanRouter)) continue;

            /* Read the StakedUSDai tranche values */
            if (
                logs[i].topics[0] == ILoanRouterV2.LenderRepaid.selector && logs[i].topics[1] == loanHash
                    && uint256(logs[i].topics[3]) == trancheIndex
            ) {
                (repayment.principal, repayment.interest, repayment.prepayment) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256));
                lenderRepaidFound = true;
            }

            /* Read the router values */
            if (logs[i].topics[0] == ILoanRouterV2.LoanRepaid.selector && logs[i].topics[1] == loanHash) {
                (repayment.routerPrincipal, repayment.routerInterest, repayment.routerPrepayment,,) =
                    abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, bool));
                loanRepaidFound = true;
            }
        }

        /* Both events exist */
        assertTrue(lenderRepaidFound, "lender repaid event");
        assertTrue(loanRepaidFound, "loan repaid event");
    }

    /**
     * @notice Warp to a timestamp and repay the quoted amount with assertions
     * @param terms Loan terms
     * @param trancheIndex Index of the StakedUSDai tranche
     * @param timestamp Repayment timestamp
     * @return repayment Repayment values
     */
    function _repayQuoteAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint8 trancheIndex,
        uint256 timestamp
    ) internal returns (Repayment memory repayment) {
        /* Move to the repayment timestamp */
        vm.warp(timestamp);

        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Repay the quoted amount */
        repayment = _repayAndAssert(terms, trancheIndex, principalPayment + interestPayment + feePayment);

        /* Router event matches the quote */
        assertEq(repayment.routerPrincipal, principalPayment, "router principal");
        assertEq(repayment.routerInterest, interestPayment, "router interest");
    }

    /**
     * @notice Compute the interest due now with the same rounding as the rate model
     * @param terms Loan terms
     * @param timestamp Repayment timestamp
     * @return windowInterest Interest for the current window
     * @return graceInterest Grace period interest
     */
    function _expectedInterest(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 timestamp
    ) internal view returns (uint256 windowInterest, uint256 graceInterest) {
        /* Read the router loan state */
        (, uint16 repaymentCount, uint64 originationTimestamp, uint256 balance) = loanRouter.loanState(_loanHash(terms));

        /* Read the current deadline and the window start */
        uint64 deadline = _deadline(terms, repaymentCount);
        uint64 windowStart = repaymentCount == 0 ? originationTimestamp : _deadline(terms, repaymentCount - 1);

        /* Compute the window interest at the blended rate, rounded up */
        windowInterest =
            Math.mulDiv(balance * _blendedRate(terms), deadline - windowStart, FIXED_POINT_SCALE, Math.Rounding.Ceil);

        /* No grace interest inside the delay */
        if (timestamp <= deadline + INTEREST_DELAY) return (windowInterest, 0);

        /* Compute grace interest from the deadline with the cap */
        graceInterest = Math.mulDiv(
            balance * GRACE_PERIOD_RATE,
            Math.min(timestamp - deadline, INTEREST_DELAY + GRACE_PERIOD_DURATION),
            FIXED_POINT_SCALE,
            Math.Rounding.Ceil
        );
    }

    /**
     * @notice Originate a delay loan and repay window 0 late by an offset after the deadline
     * @param offset Time after the first deadline
     * @return repayment Repayment values
     * @return windowInterest Expected window interest
     * @return graceInterest Expected grace period interest
     */
    function _lateRepayment(
        uint64 offset
    ) internal returns (Repayment memory repayment, uint256 windowInterest, uint256 graceInterest) {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the repayment timestamp */
        uint256 timestamp = _deadline(terms, 0) + offset;

        /* Compute the expected interest */
        (windowInterest, graceInterest) = _expectedInterest(terms, timestamp);

        /* Repay the quoted amount */
        repayment = _repayQuoteAndAssert(terms, 0, timestamp);

        /* Hook interest is the window interest plus the grace interest */
        assertEq(repayment.interest, windowInterest + graceInterest, "interest");
    }

    /**
     * @notice Assert a late repayment inside the delay with no grace interest
     * @param offset Time after the first deadline
     */
    function _assertLateInsideDelay(
        uint64 offset
    ) internal {
        /* Repay late */
        (Repayment memory repayment,, uint256 graceInterest) = _lateRepayment(offset);

        /* No grace interest inside the delay */
        assertEq(graceInterest, 0, "grace interest");

        /* NAV drops by the net accrued interest less the net window interest */
        uint256 accrued = repayment.accountingBefore.accrued;
        uint256 navDrop = repayment.accountingBefore.nav - repayment.accountingAfter.nav;
        assertEq(navDrop, _net(accrued) - _net(repayment.interest), "nav drop");

        /* NAV drop is the net late interest with no rounding difference */
        assertEq(navDrop, _net(RATE * PRINCIPAL * offset / FIXED_POINT_SCALE), "late interest");
    }

    /**
     * @notice Compute an amount less the admin fee
     * @param amount Amount
     * @return Net amount
     */
    function _net(
        uint256 amount
    ) internal pure returns (uint256) {
        return amount - _adminFee(amount);
    }

    /**
     * @notice Compute the NAV change of a repayment
     * @param repayment Repayment values
     * @return NAV change
     */
    function _navChange(
        Repayment memory repayment
    ) internal pure returns (int256) {
        return int256(repayment.accountingAfter.nav) - int256(repayment.accountingBefore.nav);
    }

    /**
     * @notice Pay window 0 and window 1 and return the totals at the hooks
     * @param terms Loan terms
     * @param firstTimestamp Timestamp of the window 0 payment
     * @return navChange Sum of the NAV changes at the hooks
     * @return depositsGain Total deposits gain
     * @return adminFees Total admin fees
     * @return secondRepayment Window 1 repayment values
     */
    function _payTwoWindows(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 firstTimestamp
    ) internal returns (int256 navChange, uint256 depositsGain, uint256 adminFees, Repayment memory secondRepayment) {
        /* Pay window 0 */
        Repayment memory firstRepayment = _repayQuoteAndAssert(terms, 0, firstTimestamp);

        /* Pay window 1 at its deadline */
        secondRepayment = _repayQuoteAndAssert(terms, 0, _deadline(terms, 1));

        /* Sum the NAV changes */
        navChange = _navChange(firstRepayment) + _navChange(secondRepayment);

        /* Sum the deposits gains */
        depositsGain = secondRepayment.accountingAfter.deposits - firstRepayment.accountingBefore.deposits;

        /* Sum the admin fees */
        adminFees = secondRepayment.accountingAfter.adminFees - firstRepayment.accountingBefore.adminFees;
    }

    /**
     * @notice Originate a two-tranche USDai loan with the delay and StakedUSDai as the second tranche lender
     * @param otherLender First tranche lender
     * @param otherRate First tranche rate
     * @return terms Loan terms
     */
    function _originateTwoTrancheDelayLoan(
        address otherLender,
        uint256 otherRate
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Build standard terms with the total principal */
        terms = createLoanTerms(OTHER_PRINCIPAL + PRINCIPAL, collateralTokenIds, address(usdai));

        /* Split the principal into two tranches with StakedUSDai second */
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](2);
        trancheSpecs[0] = ILoanRouterV2.TrancheSpec({lender: otherLender, amount: OTHER_PRINCIPAL, rate: otherRate});
        trancheSpecs[1] = ILoanRouterV2.TrancheSpec({lender: address(stakedUsdai), amount: PRINCIPAL, rate: RATE});
        terms.trancheSpecs = trancheSpecs;

        /* Point the fee and rate specs at real models with the delay */
        terms.feeSpecs[0].model = feeModel;
        terms.interestRateSpec.model = rateModel;
        terms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Hash the loan terms */
        bytes32 loanTermsHash = _loanHash(terms);

        /* Borrower escrows the collateral into the collateral timelock */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Let the other lender deposit into the deposit timelock */
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), otherLender);

        /* Fund the other lender and deposit into the deposit timelock */
        deal(address(usdai), otherLender, OTHER_PRINCIPAL);
        vm.startPrank(otherLender);
        IERC20(address(usdai)).approve(address(depositTimelock), OTHER_PRINCIPAL);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), OTHER_PRINCIPAL, terms.expiration
        );
        vm.stopPrank();

        /* Fund StakedUSDai and deposit into the deposit timelock */
        deal(address(usdai), address(stakedUsdai), IERC20(address(usdai)).balanceOf(address(stakedUsdai)) + PRINCIPAL);
        vm.startPrank(address(stakedUsdai));
        IERC20(address(usdai)).approve(address(depositTimelock), PRINCIPAL);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), PRINCIPAL, terms.expiration
        );
        vm.stopPrank();

        /* Build the deposit info for both tranches */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](2);
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});
        depositInfos[1] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});

        /* Originate the loan on-chain */
        loanRouter.originate(terms, depositInfos, new bytes[](0));
    }

    /*------------------------------------------------------------------------*/
    /* Test: repayment at the deadline */
    /*------------------------------------------------------------------------*/

    function test__Repayment_AtDeadline() public {
        /* Repay at the deadline */
        (Repayment memory repayment,, uint256 graceInterest) = _lateRepayment(0);

        /* No grace interest at the deadline */
        assertEq(graceInterest, 0, "grace interest");

        /* NAV rises by the ceil and floor difference only */
        assertEq(
            repayment.accountingAfter.nav - repayment.accountingBefore.nav,
            _net(repayment.interest) - _net(repayment.accountingBefore.accrued),
            "nav change"
        );
        assertLe(repayment.accountingAfter.nav - repayment.accountingBefore.nav, 1, "rounding");
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment inside the delay */
    /*------------------------------------------------------------------------*/

    function test__Repayment_LateOneSecond() public {
        _assertLateInsideDelay(1);
    }

    function test__Repayment_LateOneDay() public {
        _assertLateInsideDelay(1 days);
    }

    function test__Repayment_LateAtDelayEnd() public {
        _assertLateInsideDelay(INTEREST_DELAY);
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment past the delay */
    /*------------------------------------------------------------------------*/

    function test__Repayment_OneSecondPastDelay() public {
        /* Repay one second past the delay */
        (Repayment memory repayment, uint256 windowInterest, uint256 graceInterest) = _lateRepayment(INTEREST_DELAY + 1);

        /* Grace interest covers the delay plus one second on the full balance */
        assertEq(
            graceInterest,
            Math.mulDiv(PRINCIPAL * GRACE_PERIOD_RATE, INTEREST_DELAY + 1, FIXED_POINT_SCALE, Math.Rounding.Ceil),
            "grace interest"
        );

        /* NAV changes by the net interest with grace less the net accrued interest */
        assertEq(
            repayment.accountingAfter.nav + _net(repayment.accountingBefore.accrued),
            repayment.accountingBefore.nav + _net(windowInterest + graceInterest),
            "nav change"
        );
    }

    function test__Repayment_AtGraceCap() public {
        _assertAtGraceCap(INTEREST_DELAY + GRACE_PERIOD_DURATION);
    }

    function test__Repayment_PastGraceCap() public {
        _assertAtGraceCap(INTEREST_DELAY + GRACE_PERIOD_DURATION + 1);
    }

    /**
     * @notice Assert a late repayment with the grace interest at its cap
     * @param offset Time after the first deadline
     */
    function _assertAtGraceCap(
        uint64 offset
    ) internal {
        /* Repay late */
        (Repayment memory repayment, uint256 windowInterest, uint256 graceInterest) = _lateRepayment(offset);

        /* Grace interest stops at the delay plus the duration */
        assertEq(
            graceInterest,
            Math.mulDiv(
                PRINCIPAL * GRACE_PERIOD_RATE,
                INTEREST_DELAY + GRACE_PERIOD_DURATION,
                FIXED_POINT_SCALE,
                Math.Rounding.Ceil
            ),
            "grace interest"
        );

        /* NAV changes by the net interest with grace less the net accrued interest */
        assertEq(
            repayment.accountingAfter.nav + _net(repayment.accountingBefore.accrued),
            repayment.accountingBefore.nav + _net(windowInterest + graceInterest),
            "nav change"
        );
    }

    /*------------------------------------------------------------------------*/
    /* Test: next window after a late payment */
    /*------------------------------------------------------------------------*/

    function test__Repayment_NextWindowAfterLatePayment() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Save the state after origination */
        uint256 snapshot = vm.snapshotState();

        /* Pay both windows on time */
        (int256 onTimeNavChange, uint256 onTimeDeposits, uint256 onTimeFees,) =
            _payTwoWindows(terms, _deadline(terms, 0));

        /* Go back to the state after origination */
        vm.revertToState(snapshot);

        /* Pay window 0 late and window 1 on time */
        (int256 lateNavChange, uint256 lateDeposits, uint256 lateFees, Repayment memory secondRepayment) =
            _payTwoWindows(terms, _deadline(terms, 0) + LATE_TIME);

        /* NAV rises at window 1 by the net interest less the net accrued interest */
        uint256 navRise = secondRepayment.accountingAfter.nav - secondRepayment.accountingBefore.nav;
        assertEq(navRise, _net(secondRepayment.interest) - _net(secondRepayment.accountingBefore.accrued), "nav rise");

        /* NAV rise is the net interest for the late time on the window 1 balance */
        assertEq(
            navRise,
            _net(RATE * secondRepayment.accountingBefore.pending * LATE_TIME / FIXED_POINT_SCALE),
            "late interest"
        );

        /* Deposits and fees are the same as on time */
        assertEq(lateDeposits, onTimeDeposits, "deposits");
        assertEq(lateFees, onTimeFees, "admin fees");

        /* Sum of NAV changes is the same as on time */
        assertEq(lateNavChange, onTimeNavChange, "nav change sum");
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment with an excess inside the delay */
    /*------------------------------------------------------------------------*/

    function test__Repayment_LateWithExcess() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move inside the delay */
        vm.warp(_deadline(terms, 0) + 1 days);

        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Repay the quote plus the excess */
        Repayment memory repayment = _repayAndAssert(terms, 0, principalPayment + interestPayment + feePayment + EXCESS);

        /* Hook gets the excess as a prepayment */
        assertEq(repayment.prepayment, EXCESS, "prepayment");
        assertEq(repayment.principal, principalPayment, "principal");

        /* Pending balance drops by the principal and the prepayment */
        uint256 newPending = PRINCIPAL - principalPayment - EXCESS;
        assertEq(repayment.accountingAfter.pending, newPending, "pending");

        /* Router balance drops the same way */
        assertEq(_routerBalance(terms), newPending, "router balance");

        /* New loan accrual rate is the rate on the new pending balance */
        assertEq(_loanAccrualRate(loanHash), RATE * newPending, "loan accrual rate");
    }

    /*------------------------------------------------------------------------*/
    /* Test: standalone prepayment inside the delay */
    /*------------------------------------------------------------------------*/

    function test__Repayment_StandalonePrepayment() public {
        /* Originate the loan and pay window 0 late */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);
        _repayQuoteAndAssert(terms, 0, _deadline(terms, 0) + 1 days);

        /* Move later inside the delay */
        vm.warp(_deadline(terms, 0) + LATE_TIME);

        /* Router quotes nothing */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);
        assertEq(principalPayment + interestPayment + feePayment, 0, "quote");

        /* Read the repayment count */
        (, uint16 repaymentCount,,) = loanRouter.loanState(loanHash);

        /* Read the loan pending balance */
        uint256 pending = _loanPendingBalance(loanHash);

        /* Prepay */
        Repayment memory repayment = _repayAndAssert(terms, 0, EXCESS);

        /* Hook gets only the prepayment */
        assertEq(repayment.principal, 0, "principal");
        assertEq(repayment.interest, 0, "interest");
        assertEq(repayment.prepayment, EXCESS, "prepayment");

        /* Deposits rise by the prepayment only */
        assertEq(repayment.accountingAfter.deposits, repayment.accountingBefore.deposits + EXCESS, "deposits");

        /* No admin fee */
        assertEq(repayment.accountingAfter.adminFees, repayment.accountingBefore.adminFees, "admin fees");

        /* NAV loses the accrued interest since the late payment */
        assertEq(
            repayment.accountingBefore.accrued, RATE * pending * (LATE_TIME - 1 days) / FIXED_POINT_SCALE, "accrued"
        );
        assertEq(
            repayment.accountingBefore.nav - repayment.accountingAfter.nav,
            _net(repayment.accountingBefore.accrued),
            "nav drop"
        );

        /* Repayment count does not change */
        (, uint16 newRepaymentCount,,) = loanRouter.loanState(loanHash);
        assertEq(newRepaymentCount, repaymentCount, "repayment count");
    }

    function test__Repayment_StandalonePrepaymentCloses() public {
        /* Originate the loan and pay window 0 late */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);
        _repayQuoteAndAssert(terms, 0, _deadline(terms, 0) + 1 days);

        /* Move later inside the delay */
        vm.warp(_deadline(terms, 0) + LATE_TIME);

        /* Read the router balance */
        uint256 balance = _routerBalance(terms);

        /* Prepay the full balance */
        Repayment memory repayment = _repayAndAssert(terms, 0, balance);

        /* Hook gets the full balance as a prepayment */
        assertEq(repayment.prepayment, balance, "prepayment");
        assertEq(repayment.interest, 0, "interest");

        /* Router closes the loan */
        (ILoanRouterV2.LoanStatus status,,,) = loanRouter.loanState(loanHash);
        assertEq(uint8(status), uint8(ILoanRouterV2.LoanStatus.Repaid), "status");
        assertEq(_routerBalance(terms), 0, "router balance");

        /* StakedUSDai has no loan state left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: full payoff with the late window */
    /*------------------------------------------------------------------------*/

    function test__Repayment_LateFullPayoff() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move inside the delay */
        vm.warp(_deadline(terms, 0) + 1 days);

        /* Quote the payment due and read the balance */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);
        uint256 balance = _routerBalance(terms);

        /* Pay the window and the rest of the balance */
        Repayment memory repayment = _repayAndAssert(terms, 0, balance + interestPayment + feePayment);

        /* Hook gets the window principal and the rest as a prepayment */
        assertEq(repayment.principal, principalPayment, "principal");
        assertEq(repayment.prepayment, balance - principalPayment, "prepayment");

        /* Hook interest has no grace interest */
        assertEq(repayment.interest, interestPayment, "interest");

        /* Router closes the loan */
        (ILoanRouterV2.LoanStatus status,,,) = loanRouter.loanState(loanHash);
        assertEq(uint8(status), uint8(ILoanRouterV2.LoanStatus.Repaid), "status");

        /* StakedUSDai has no loan state left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: every window paid late inside the delay */
    /*------------------------------------------------------------------------*/

    function test__Repayment_LongRunLate() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the accounting before the first payment */
        Accounting memory accountingStart = _accounting();

        /* Track the cash and fee totals from the router events */
        uint256 totalCash;
        uint256 totalFees;

        /* Pay every window late inside the delay */
        for (uint256 i; i < LONG_RUN_WINDOWS; i++) {
            /* Compute the expected interest */
            uint256 timestamp = _deadline(terms, i) + LATE_TIME;
            (uint256 windowInterest, uint256 graceInterest) = _expectedInterest(terms, timestamp);

            /* Pay the window */
            Repayment memory repayment = _repayQuoteAndAssert(terms, 0, timestamp);

            /* No grace interest inside the delay */
            assertEq(graceInterest, 0, "grace interest");
            assertEq(repayment.routerInterest, windowInterest, "interest");

            /* Loan entry agrees with the router */
            _assertLoanState(terms, 0);

            /* No accrued interest is left */
            assertEq(repayment.accountingAfter.accrued, 0, "accrued");

            /* Add the router values to the totals */
            totalCash += repayment.routerPrincipal + repayment.routerInterest - _adminFee(repayment.routerInterest);
            totalFees += _adminFee(repayment.routerInterest);
        }

        /* Read the accounting after the last payment */
        Accounting memory accountingEnd = _accounting();

        /* Deposits gain the principal and the net interest */
        assertEq(accountingEnd.deposits - accountingStart.deposits, totalCash, "deposits gain");

        /* Admin fee recipient gets the fee on every interest payment */
        assertEq(accountingEnd.adminFees - accountingStart.adminFees, totalFees, "admin fees");
    }

    /*------------------------------------------------------------------------*/
    /* Test: share prices at a late repayment */
    /*------------------------------------------------------------------------*/

    function test__Repayment_LateSharePrices() public {
        /* Repay late inside the delay */
        (Repayment memory repayment,,) = _lateRepayment(1 days);

        /* Read the share count */
        uint256 shares = stakedUsdai.totalShares();

        /* Read the snapshots */
        Accounting memory accountingBefore = repayment.accountingBefore;
        Accounting memory accountingAfter = repayment.accountingAfter;

        /* Deposit share price drops by the NAV drop over the shares, floor of each price */
        assertApproxEqAbs(
            accountingBefore.depositSharePrice - accountingAfter.depositSharePrice,
            (accountingBefore.nav - accountingAfter.nav) * FIXED_POINT_SCALE / shares,
            1,
            "deposit price drop"
        );

        /* Redemption share price rises by the net interest over the shares, floor of each price */
        assertApproxEqAbs(
            accountingAfter.redemptionSharePrice - accountingBefore.redemptionSharePrice,
            _net(repayment.interest) * FIXED_POINT_SCALE / shares,
            1,
            "redemption price rise"
        );
    }

    /*------------------------------------------------------------------------*/
    /* Test: second lender with the delay */
    /*------------------------------------------------------------------------*/

    function test__Repayment_TwoTrancheLate() public {
        /* Originate a two-tranche loan with a different rate for the other lender */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateTwoTrancheDelayLoan(makeAddr("otherLender"), RATE_10_PCT);

        /* Repay window 0 inside the delay */
        Repayment memory repayment = _repayQuoteAndAssert(terms, 1, _deadline(terms, 0) + 1 days);

        /* Compute the total weighted rate */
        uint256 totalWeightedRate = RATE_10_PCT * OTHER_PRINCIPAL + RATE * PRINCIPAL;

        /* Hook interest is the StakedUSDai share by weighted rate */
        assertEq(
            repayment.interest,
            Math.mulDiv(repayment.routerInterest, RATE * PRINCIPAL, totalWeightedRate),
            "tranche interest"
        );

        /* Hook principal is the StakedUSDai share by amount */
        assertEq(
            repayment.principal,
            Math.mulDiv(repayment.routerPrincipal, PRINCIPAL, OTHER_PRINCIPAL + PRINCIPAL),
            "tranche principal"
        );

        /* Accrued interest uses only the StakedUSDai tranche */
        assertEq(
            repayment.accountingBefore.accrued,
            RATE * PRINCIPAL * (vm.getBlockTimestamp() - _loanOrigination(terms)) / FIXED_POINT_SCALE,
            "accrued"
        );

        /* NAV drops by the net late interest on the StakedUSDai tranche */
        assertEq(
            repayment.accountingBefore.nav - repayment.accountingAfter.nav,
            _net(RATE * PRINCIPAL * 1 days / FIXED_POINT_SCALE),
            "late interest"
        );

        /* Loan entry agrees with the router */
        _assertLoanState(terms, 1);
    }

    /**
     * @notice Read the origination timestamp of a loan
     * @param terms Loan terms
     * @return originationTimestamp Origination timestamp
     */
    function _loanOrigination(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint64 originationTimestamp) {
        (,, originationTimestamp,) = loanRouter.loanState(_loanHash(terms));
    }
}
