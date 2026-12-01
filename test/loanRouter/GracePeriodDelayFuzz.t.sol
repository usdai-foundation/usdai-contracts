// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Vm} from "forge-std/Vm.sol";

import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Grace period interest delay fuzz tests
 * @author USD.AI Foundation
 *
 * @notice Fuzz the StakedUSDai hook accounting over random delays, payment times, prepayment amounts and action
 *         orders on a real router loan with a grace period interest delay
 */
contract GracePeriodDelayFuzzTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Lowest fuzzed principal */
    uint256 internal constant MIN_PRINCIPAL = 1_000_000 ether;

    /* Highest fuzzed principal */
    uint256 internal constant MAX_PRINCIPAL = 100_000_000 ether;

    /* Lowest fuzzed rate (1% APR per second, 1e18 scaled) */
    uint256 internal constant MIN_RATE = RATE_10_PCT / 10;

    /* Highest fuzzed rate (30% APR per second, 1e18 scaled) */
    uint256 internal constant MAX_RATE = RATE_10_PCT * 3;

    /* Number of actions in a random sequence */
    uint256 internal constant ACTION_COUNT = 6;

    /* USDai staked in setup so that the share prices are not fixed */
    uint256 internal constant STAKE = 1_000_000 ether;

    /*------------------------------------------------------------------------*/
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Values of one LoanRepaid event
     * @param principal Scheduled principal paid
     * @param interest Interest paid
     * @param prepayment Prepayment paid
     * @param isRepaid True when the payment closes the loan
     */
    struct Repaid {
        uint256 principal;
        uint256 interest;
        uint256 prepayment;
        bool isRepaid;
    }

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Sum of the cash that the LoanRepaid events report */
    uint256 internal totalCash;

    /* Sum of the admin fees on the interest that the LoanRepaid events report */
    uint256 internal totalAdminFees;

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

        /* Stake so that the share prices have shares behind them */
        vm.prank(users.normalUser1);
        stakedUsdai.deposit(STAKE, users.normalUser1);
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Bound the fuzzed loan inputs
     * @param principal Fuzzed principal
     * @param rate Fuzzed rate
     * @param delay Fuzzed delay
     * @param minDelay Lowest delay
     * @return Bounded principal
     * @return Bounded rate
     * @return Bounded delay
     */
    function _boundLoan(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 minDelay
    ) internal pure returns (uint256, uint256, uint64) {
        return (
            bound(principal, MIN_PRINCIPAL, MAX_PRINCIPAL),
            bound(rate, MIN_RATE, MAX_RATE),
            uint64(bound(delay, minDelay, MAX_INTEREST_DELAY))
        );
    }

    /**
     * @notice Compute the window interest the way the interest rate model does
     * @param balance Loan balance
     * @param rate Tranche rate
     * @param duration Window duration
     * @return Window interest
     */
    function _windowInterest(uint256 balance, uint256 rate, uint256 duration) internal pure returns (uint256) {
        return Math.mulDiv(balance * rate, duration, FIXED_POINT_SCALE, Math.Rounding.Ceil);
    }

    /**
     * @notice Compute the grace period interest the way the interest rate model does
     * @param balance Loan balance
     * @param offset Time after the deadline
     * @param delay Grace period interest delay
     * @return Grace period interest, zero inside the delay
     */
    function _graceInterest(uint256 balance, uint256 offset, uint256 delay) internal pure returns (uint256) {
        /* No grace period interest inside the delay */
        if (offset <= delay) return 0;

        return Math.mulDiv(
            balance * GRACE_PERIOD_RATE,
            Math.min(offset, delay + GRACE_PERIOD_DURATION),
            FIXED_POINT_SCALE,
            Math.Rounding.Ceil
        );
    }

    /**
     * @notice Compute an amount less the admin fee
     * @param amount Amount
     * @return Amount less the admin fee
     */
    function _net(
        uint256 amount
    ) internal pure returns (int256) {
        return int256(amount - _adminFee(amount));
    }

    /**
     * @notice Compute the signed change between two values
     * @param before Value before
     * @param after_ Value after
     * @return Signed change
     */
    function _delta(uint256 before, uint256 after_) internal pure returns (int256) {
        return int256(after_) - int256(before);
    }

    /**
     * @notice Check that no hook failed in the recorded logs
     * @param logs Recorded logs
     */
    function _assertNoHookFailed(
        Vm.Log[] memory logs
    ) internal pure {
        for (uint256 i; i < logs.length; i++) {
            assertTrue(logs[i].topics[0] != keccak256("HookFailed(string)"), "hook failed");
        }
    }

    /**
     * @notice Repay an amount, read the LoanRepaid event and add it to the totals
     * @param terms Loan terms
     * @param amount Amount offered to the router
     * @return repaid LoanRepaid event values
     */
    function _pay(ILoanRouterV2.LoanTermsV2 memory terms, uint256 amount) internal returns (Repaid memory repaid) {
        /* Record the logs of the repayment */
        vm.recordLogs();

        /* Repay as the borrower */
        _repay(terms, amount);

        /* Read the recorded logs */
        Vm.Log[] memory logs = vm.getRecordedLogs();

        /* No hook failed */
        _assertNoHookFailed(logs);

        /* Decode the LoanRepaid event */
        for (uint256 i; i < logs.length; i++) {
            if (logs[i].topics[0] != ILoanRouterV2.LoanRepaid.selector) continue;

            (repaid.principal, repaid.interest, repaid.prepayment,, repaid.isRepaid) =
                abi.decode(logs[i].data, (uint256, uint256, uint256, uint256, bool));
        }

        /* Add the cash to the total */
        totalCash += repaid.principal + repaid.interest + repaid.prepayment;

        /* Add the admin fee to the total */
        totalAdminFees += _adminFee(repaid.interest);
    }

    /**
     * @notice Repay the quoted amount at the current time
     * @param terms Loan terms
     * @return LoanRepaid event values
     */
    function _payQuote(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (Repaid memory) {
        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        return _pay(terms, principalPayment + interestPayment + feePayment);
    }

    /**
     * @notice Check the loan entry against the router state and the totals
     * @param terms Loan terms
     * @param rate Tranche rate
     */
    function _assertLoanEntry(ILoanRouterV2.LoanTermsV2 memory terms, uint256 rate) internal view {
        /* Read the loan hash and the totals */
        bytes32 loanHash = _loanHash(terms);
        Accounting memory accounting = _accounting();

        /* Total pending balance is the loan pending balance */
        assertEq(accounting.pending, _loanPendingBalance(loanHash), "loan pending balance");

        /* Single tranche pending balance is the router balance */
        assertEq(accounting.pending, _routerBalance(terms), "router balance");

        /* Loan accrual rate is the rate on the pending balance */
        assertEq(_loanAccrualRate(loanHash), rate * accounting.pending, "loan accrual rate");

        /* Pool accrual rate is the loan accrual rate */
        assertEq(accounting.poolRate, rate * accounting.pending, "pool accrual rate");

        /* Accrued interest covers the time since the last hook */
        assertEq(
            accounting.accrued,
            accounting.poolRate * (vm.getBlockTimestamp() - _loanLastRepayment(loanHash)) / FIXED_POINT_SCALE,
            "accrued interest"
        );
    }

    /**
     * @notice Check the accounting after one repayment hook at the time of the before snapshot
     * @param terms Loan terms
     * @param rate Tranche rate
     * @param before Accounting before the repayment
     * @param repaid LoanRepaid event values
     */
    function _assertRepaymentHook(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 rate,
        Accounting memory before,
        Repaid memory repaid
    ) internal view {
        /* Read the accounting after the repayment */
        Accounting memory after_ = _accounting();

        /* Compute the cash and the admin fee */
        uint256 cash = repaid.principal + repaid.interest + repaid.prepayment;
        uint256 adminFee = _adminFee(repaid.interest);

        /* Deposits gain the cash less the admin fee */
        assertEq(after_.deposits, before.deposits + cash - adminFee, "deposits");

        /* Token balance gains the same amount */
        assertEq(after_.tokens, before.tokens + cash - adminFee, "tokens");

        /* Admin fee recipient gains the admin fee */
        assertEq(after_.adminFees, before.adminFees + adminFee, "admin fees");

        /* Pending balance drops by the principal and the prepayment */
        assertEq(after_.pending, before.pending - repaid.principal - repaid.prepayment, "pending");

        /* Deposit timelock balance does not change */
        assertEq(after_.timelock, before.timelock, "timelock");

        /* No accrued interest is left */
        assertEq(after_.accrued, 0, "accrued after");

        /* NAV changes by the net interest less the net accrued interest */
        assertEq(_delta(before.nav, after_.nav), _net(repaid.interest) - _net(before.accrued), "NAV change at the hook");

        /* Conservative share price does not drop */
        assertGe(after_.redemptionSharePrice, before.redemptionSharePrice, "redemption share price");

        /* Optimistic share price moves with the NAV */
        if (after_.nav >= before.nav) {
            assertGe(after_.depositSharePrice, before.depositSharePrice, "deposit share price up");
        } else {
            assertLe(after_.depositSharePrice, before.depositSharePrice, "deposit share price down");
        }

        /* Full payoff deletes the loan entry */
        if (repaid.isRepaid) {
            /* No loan state is left */
            _assertNoLoanState();

            /* Loan entry is deleted */
            assertEq(_loanLastRepayment(_loanHash(terms)), 0, "loan entry left");

            return;
        }

        /* Loan entry restarts at the payment time */
        assertEq(_loanLastRepayment(_loanHash(terms)), vm.getBlockTimestamp(), "last repayment");

        /* Loan entry agrees with the router and the totals */
        _assertLoanEntry(terms, rate);
    }

    /**
     * @notice Originate a delay loan and make a late payment inside the delay
     * @param principal Principal
     * @param rate Tranche rate
     * @param delay Grace period interest delay
     * @param offset Payment time after the first deadline
     * @return terms Loan terms
     */
    function _originateAndPayLate(
        uint256 principal,
        uint256 rate,
        uint64 delay,
        uint256 offset
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Originate the loan */
        (terms,) = _originateDelayLoan(principal, rate, delay);

        /* Move to the late payment time */
        vm.warp(_deadline(terms, 0) + offset);

        /* Pay the quoted amount */
        _payQuote(terms);
    }

    /**
     * @notice Refinance tranche 0 to a new amount and a new rate
     * @param oldTerms Old loan terms
     * @param newAmount New amount of tranche 0
     * @param newRate New rate of tranche 0
     * @return newTerms Refinance loan terms
     * @return cashOut Cash-out amount
     * @return cashIn Cash-in amount
     */
    function _refinanceAtRate(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        uint256 newAmount,
        uint256 newRate
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms, uint256 cashOut, uint256 cashIn) {
        /* Build the refinance terms */
        newTerms = _refinanceTerms(oldTerms);

        /* Set the new amount */
        newTerms.trancheSpecs[0].amount = newAmount;

        /* Set the new rate */
        newTerms.trancheSpecs[0].rate = newRate;

        /* Read the old balance and amount */
        uint256 balance = _routerBalance(oldTerms);
        uint256 oldAmount = oldTerms.trancheSpecs[0].amount;

        /* Compute the cash the way the router rounds it */
        if (newAmount > oldAmount) {
            /* Cash-out rounds down */
            cashOut = (newAmount - oldAmount) * balance / oldAmount;
        } else {
            /* Cash-in rounds up */
            cashIn = ((oldAmount - newAmount) * balance + oldAmount - 1) / oldAmount;
        }

        /* Fund the cash-out through the deposit timelock */
        if (cashOut != 0) {
            /* Give StakedUSDai idle USDai */
            _fundStrategyIdle(cashOut);

            /* Deposit it into the deposit timelock */
            vm.prank(users.manager);
            stakedUsdai.depositLoanDepositTimelock(_loanHash(newTerms), cashOut, newTerms.expiration);
        }

        /* Fund the borrower for the cash-in */
        deal(address(usdai), users.borrower, cashIn);

        /* Approve the router for the cash-in */
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), cashIn);

        /* Refinance */
        loanRouter.refinance(oldTerms, newTerms, balance);
    }

    /**
     * @notice Breach, liquidate and deposit the proceeds as the liquidator
     * @param terms Loan terms
     * @param proceeds Liquidation proceeds
     */
    function _liquidate(ILoanRouterV2.LoanTermsV2 memory terms, uint256 proceeds) internal {
        /* Read the loan hash */
        bytes32 loanHash = _loanHash(terms);

        /* Create the liquidator */
        address liquidator = makeAddr("liquidator");

        /* Grant the liquidator role */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("LIQUIDATOR_ROLE"), liquidator);

        /* Fund the liquidator with the proceeds */
        deal(address(usdai), liquidator, proceeds);

        /* Record the logs of the liquidation */
        vm.recordLogs();

        /* Act as the liquidator */
        vm.startPrank(liquidator);

        /* Mark the loan as breached */
        loanRouter.setLoanBreach(loanHash);

        /* Liquidate the loan */
        loanRouter.liquidate(terms);

        /* Approve the router for the proceeds */
        IERC20(address(usdai)).approve(address(loanRouter), proceeds);

        /* Deposit the proceeds */
        loanRouter.depositLiquidationProceeds(terms, proceeds);

        /* Stop acting as the liquidator */
        vm.stopPrank();

        /* No hook failed */
        _assertNoHookFailed(vm.getRecordedLogs());
    }

    /**
     * @notice Run one action of a random sequence
     * @param terms Loan terms
     * @param delay Grace period interest delay
     * @param action Action code
     * @param param Action parameter
     */
    function _runAction(ILoanRouterV2.LoanTermsV2 memory terms, uint64 delay, uint8 action, uint256 param) internal {
        /* Read the current deadline */
        (, uint16 repaymentCount,,) = loanRouter.loanState(_loanHash(terms));
        uint256 deadline = _deadline(terms, repaymentCount);

        if (action == 0) {
            /* Skip an on-time payment after the deadline */
            if (vm.getBlockTimestamp() > deadline) return;

            /* Move to the deadline */
            vm.warp(deadline);

            /* Pay the window on time */
            _payQuote(terms);
        } else if (action == 1) {
            /* Skip a payment inside the delay when the delay is over */
            if (delay == 0 || vm.getBlockTimestamp() > deadline + delay) return;

            /* Move to a random time inside the delay */
            vm.warp(Math.max(vm.getBlockTimestamp(), deadline + 1 + param % delay));

            /* Pay the window late inside the delay */
            _payQuote(terms);
        } else if (action == 2) {
            /* Move to a random time past the delay */
            vm.warp(Math.max(vm.getBlockTimestamp(), deadline + delay + 1 + param % 5 days));

            /* Pay the window late past the delay */
            _payQuote(terms);
        } else if (action == 3) {
            /* Quote the payment due */
            (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

            /* Skip a standalone prepayment when a window is due */
            if (principalPayment + interestPayment + feePayment != 0) return;

            /* Prepay up to a quarter of the balance to keep the loan open */
            _pay(terms, bound(param, 1, _routerBalance(terms) / 4));
        } else {
            /* Move forward a random time */
            vm.warp(vm.getBlockTimestamp() + bound(param, 1 hours, 5 days));
        }
    }

    /**
     * @notice Run a random action sequence and check the invariants after each action
     * @param terms Loan terms
     * @param rate Tranche rate
     * @param delay Grace period interest delay
     * @param actions Fuzzed action bytes
     * @param seed Fuzzed seed for the action parameters
     */
    function _runActions(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 rate,
        uint64 delay,
        uint8[ACTION_COUNT] memory actions,
        uint256 seed
    ) internal {
        for (uint256 i; i < ACTION_COUNT; i++) {
            /* Snapshot the accounting before the action */
            Accounting memory before = _accounting();

            /* Run the action picked by the fuzzed byte */
            _runAction(terms, delay, actions[i] % 5, uint256(keccak256(abi.encode(seed, i))));

            /* Read the accounting after the action */
            Accounting memory after_ = _accounting();

            /* Token balance changes by the deposits change */
            assertEq(_delta(before.tokens, after_.tokens), _delta(before.deposits, after_.deposits), "solvency");

            /* Loan entry agrees with the router and the totals */
            _assertLoanEntry(terms, rate);
        }
    }

    /**
     * @notice Pay off the loan at the current time or after the overdue windows
     * @param terms Loan terms
     * @param delay Grace period interest delay
     */
    function _payOff(ILoanRouterV2.LoanTermsV2 memory terms, uint64 delay) internal {
        while (true) {
            /* Read the repayment count and the balance */
            (, uint16 repaymentCount,, uint256 balance) = loanRouter.loanState(_loanHash(terms));

            /* Stop when the loan is repaid */
            if (balance == 0) return;

            /* Quote the payment due */
            (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);
            uint256 due = principalPayment + interestPayment + feePayment;

            if (due == 0) {
                /* Pay off with a standalone prepayment inside the delay */
                _pay(terms, balance);
            } else if (vm.getBlockTimestamp() > _deadline(terms, repaymentCount) + delay) {
                /* Pay only the overdue window */
                _pay(terms, due);
            } else {
                /* Pay the window and prepay the rest */
                _pay(terms, due + balance);
            }
        }
    }

    /*------------------------------------------------------------------------*/
    /* Test: one late repayment at a random time */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_LateRepayment(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 offset
    ) public {
        /* Bound the loan inputs */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 0);

        /* Bound the payment time after the deadline */
        offset = bound(offset, 0, interestDelay + GRACE_PERIOD_DURATION);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Read the origination time from the router */
        (,, uint64 origination,) = loanRouter.loanState(_loanHash(terms));

        /* Read the first deadline */
        uint256 deadline = _deadline(terms, 0);

        /* Move to the payment time */
        vm.warp(deadline + offset);

        /* Snapshot the accounting before the payment */
        Accounting memory before = _accounting();

        /* Accrued interest covers the time since origination */
        assertEq(
            before.accrued, rate * principal * (deadline + offset - origination) / FIXED_POINT_SCALE, "accrued before"
        );

        /* Pay the quoted amount */
        Repaid memory repaid = _payQuote(terms);

        /* Compute the grace period interest */
        uint256 graceInterest = _graceInterest(principal, offset, interestDelay);

        /* Interest is the window interest plus the grace period interest */
        assertEq(repaid.interest, _windowInterest(principal, rate, deadline - origination) + graceInterest, "interest");

        /* Grace period interest is present only past the delay */
        assertEq(graceInterest != 0, offset > interestDelay, "grace interest");

        /* Hook books the payment */
        _assertRepaymentHook(terms, rate, before, repaid);
    }

    /*------------------------------------------------------------------------*/
    /* Test: NAV direction at a payment inside the delay */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_NavDirection(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 offset,
        bool onTime
    ) public {
        /* Bound the loan inputs with a delay of at least one second */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 1);

        /* Pay at the deadline or late inside the delay */
        offset = onTime ? 0 : bound(offset, 1, interestDelay);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Move to the payment time */
        vm.warp(_deadline(terms, 0) + offset);

        /* Snapshot the NAV before the payment */
        uint256 navBefore = _accounting().nav;

        /* Pay the quoted amount */
        _payQuote(terms);

        /* Snapshot the NAV after the payment */
        uint256 navAfter = _accounting().nav;

        if (onTime) {
            /* On time payment moves the NAV by rounding only */
            assertApproxEqAbs(navAfter, navBefore, 2, "NAV moved on time");
        } else {
            /* NAV does not rise inside the delay */
            assertLe(navAfter, navBefore + 2, "NAV rose inside the delay");

            /* NAV drops by the net interest after the deadline, within rounding of both sides */
            assertApproxEqAbs(
                navBefore - navAfter, uint256(_net(rate * principal * offset / FIXED_POINT_SCALE)), 3, "NAV drop"
            );
        }
    }

    /*------------------------------------------------------------------------*/
    /* Test: two windows paid inside the delay */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_TwoWindows(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 offset0,
        uint256 offset1
    ) public {
        /* Bound the loan inputs */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 0);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Snapshot the deposits before both payments */
        uint256 depositsStart = _accounting().deposits;

        /* Move to a time inside the first delay */
        vm.warp(_deadline(terms, 0) + bound(offset0, 0, interestDelay));

        /* Snapshot the accounting before the first payment */
        Accounting memory before0 = _accounting();

        /* Pay the first window */
        Repaid memory repaid0 = _payQuote(terms);

        /* Snapshot the accounting after the first payment */
        Accounting memory after0 = _accounting();

        /* Move to a time inside the second delay */
        vm.warp(_deadline(terms, 1) + bound(offset1, 0, interestDelay));

        /* Snapshot the accounting before the second payment */
        Accounting memory before1 = _accounting();

        /* Pay the second window */
        Repaid memory repaid1 = _payQuote(terms);

        /* Snapshot the accounting after the second payment */
        Accounting memory after1 = _accounting();

        /* NAV changes sum to the net interest less the net accrued interest */
        assertEq(
            _delta(before0.nav, after0.nav) + _delta(before1.nav, after1.nav),
            _net(repaid0.interest) - _net(before0.accrued) + _net(repaid1.interest) - _net(before1.accrued),
            "NAV changes"
        );

        /* Deposits gain the cash less the admin fees */
        assertEq(after1.deposits - depositsStart, totalCash - totalAdminFees, "deposits");

        /* Token balance gains the same amount */
        assertEq(after1.tokens - before0.tokens, after1.deposits - depositsStart, "tokens");

        /* Hook books the second payment */
        _assertRepaymentHook(terms, rate, before1, repaid1);
    }

    /*------------------------------------------------------------------------*/
    /* Test: late payment with a prepayment inside the delay */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_LatePaymentWithPrepayment(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 offset,
        uint256 excess
    ) public {
        /* Bound the loan inputs with a delay of at least one second */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 1);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Move to a late time inside the delay */
        vm.warp(_deadline(terms, 0) + bound(offset, 1, interestDelay));

        /* Bound the excess to half of the balance */
        excess = bound(excess, 1, _routerBalance(terms) / 2);

        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Snapshot the accounting before the payment */
        Accounting memory before = _accounting();

        /* Pay the window and the excess */
        Repaid memory repaid = _pay(terms, principalPayment + interestPayment + feePayment + excess);

        /* Router books the excess as a prepayment */
        assertEq(repaid.prepayment, excess, "prepayment");

        /* Pending balance drops by the principal and the excess */
        assertEq(_accounting().pending, principal - principalPayment - excess, "pending");

        /* Hook books the payment and the new rates */
        _assertRepaymentHook(terms, rate, before, repaid);
    }

    /*------------------------------------------------------------------------*/
    /* Test: standalone prepayment inside the delay */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_StandalonePrepayment(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 offset,
        uint256 prepaymentTime,
        uint256 amount,
        bool payOff
    ) public {
        /* Bound the loan inputs with a delay of at least one second */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 1);

        /* Originate and pay the first window late inside the delay */
        ILoanRouterV2.LoanTermsV2 memory terms =
            _originateAndPayLate(principal, rate, interestDelay, bound(offset, 1, interestDelay));

        /* Move to a random time before the delay ends */
        vm.warp(bound(prepaymentTime, vm.getBlockTimestamp(), _deadline(terms, 0) + interestDelay));

        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* No window is due inside the delay after the payment */
        assertEq(principalPayment + interestPayment + feePayment, 0, "quote");

        /* Pick a full payoff or a random amount up to the balance */
        uint256 balance = _routerBalance(terms);
        amount = payOff ? balance : bound(amount, 1, balance);

        /* Snapshot the accounting before the prepayment */
        Accounting memory before = _accounting();

        /* Prepay */
        Repaid memory repaid = _pay(terms, amount);

        /* Standalone prepayment has no scheduled principal */
        assertEq(repaid.principal, 0, "principal");

        /* Standalone prepayment has no interest */
        assertEq(repaid.interest, 0, "interest");

        /* Router books the whole amount as a prepayment */
        assertEq(repaid.prepayment, amount, "prepayment");

        /* Only the full balance closes the loan */
        assertEq(repaid.isRepaid, amount == balance, "is repaid");

        /* Hook books the prepayment and keeps or deletes the entry */
        _assertRepaymentHook(terms, rate, before, repaid);
    }

    /*------------------------------------------------------------------------*/
    /* Test: refinance inside the delay */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_Refinance(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 offset,
        uint256 refinanceTime,
        uint256 newAmount,
        uint256 newRate
    ) public {
        /* Bound the loan inputs with a delay of at least one second */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 1);

        /* Bound the new amount and the new rate */
        newAmount = bound(newAmount, principal / 2, principal * 3 / 2);
        newRate = bound(newRate, MIN_RATE, MAX_RATE);

        /* Originate and pay the first window late inside the delay */
        ILoanRouterV2.LoanTermsV2 memory terms =
            _originateAndPayLate(principal, rate, interestDelay, bound(offset, 1, interestDelay));

        /* Move to a random time before the delay ends */
        vm.warp(bound(refinanceTime, vm.getBlockTimestamp(), _deadline(terms, 0) + interestDelay));

        /* Snapshot the accounting before the refinance */
        Accounting memory before = _accounting();

        /* Read the old router balance */
        uint256 oldBalance = _routerBalance(terms);

        /* Record the logs of the refinance */
        vm.recordLogs();

        /* Refinance with cash-in or cash-out */
        (ILoanRouterV2.LoanTermsV2 memory newTerms, uint256 cashOut, uint256 cashIn) =
            _refinanceAtRate(terms, newAmount, newRate);

        /* No hook failed */
        _assertNoHookFailed(vm.getRecordedLogs());

        /* Read the accounting after the refinance */
        Accounting memory after_ = _accounting();

        /* Hash the new loan terms */
        bytes32 newHash = _loanHash(newTerms);

        /* Compute the pending balance moved by the cash */
        uint256 pending = before.pending + cashOut - cashIn;

        /* Pending balance moves by the cash */
        assertEq(after_.pending, pending, "pending");

        /* Pool accrual rate is the new rate on the pending balance */
        assertEq(after_.poolRate, newRate * pending, "pool accrual rate");

        /* Old loan accrued interest is gone */
        assertEq(after_.accrued, 0, "accrued");

        /* Deposits gain the cash-in only */
        assertEq(after_.deposits, before.deposits + cashIn, "deposits");

        /* Deposit timelock balance returns to its value before */
        assertEq(after_.timelock, before.timelock, "timelock");

        /* Token balance changes by the deposits change */
        assertEq(after_.tokens - before.tokens, after_.deposits - before.deposits, "tokens");

        /* NAV drops by the net accrued interest, plus the cash-out that the test funds */
        assertEq(_delta(before.nav, after_.nav), int256(cashOut) - _net(before.accrued), "NAV change");

        /* Old loan entry is deleted */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "old loan entry");

        /* New loan entry holds the pending balance */
        assertEq(_loanPendingBalance(newHash), pending, "new loan pending balance");

        /* New loan entry accrues at the new rate */
        assertEq(_loanAccrualRate(newHash), newRate * pending, "new loan accrual rate");

        /* New loan entry starts its accrual now */
        assertEq(_loanLastRepayment(newHash), vm.getBlockTimestamp(), "new loan last repayment");

        /* Router rounds the new balance up, so it can be one unit above the pending balance */
        assertApproxEqAbs(_routerBalance(newTerms), pending, 1, "new router balance");

        /* Router carries the old balance at the new principal ratio */
        assertEq(_routerBalance(newTerms), Math.ceilDiv(oldBalance * newAmount, principal), "router balance ratio");
    }

    /*------------------------------------------------------------------------*/
    /* Test: liquidation at a random time */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_Liquidation(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint256 liquidationTime,
        uint256 proceeds
    ) public {
        /* Bound the loan inputs */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 0);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Read the origination time from the router */
        (,, uint64 origination,) = loanRouter.loanState(_loanHash(terms));

        /* Read the first deadline */
        uint256 deadline = _deadline(terms, 0);

        /* Bound the liquidation time */
        liquidationTime = bound(liquidationTime, deadline + 1, deadline + interestDelay + 60 days);

        /* Move to the liquidation time */
        vm.warp(liquidationTime);

        /* Compute the interest owed at the liquidation time */
        uint256 interestOwed = _windowInterest(principal, rate, deadline - origination)
            + _graceInterest(principal, liquidationTime - deadline, interestDelay);

        /* Bound the proceeds to twice the balance */
        proceeds = bound(proceeds, 0, 2 * principal);

        /* Snapshot the accounting before the liquidation */
        Accounting memory before = _accounting();

        /* Liquidate and deposit the proceeds */
        _liquidate(terms, proceeds);

        /* Proceeds pay the principal first */
        uint256 principalPaid = Math.min(proceeds, principal);

        /* Remaining proceeds pay the interest */
        uint256 interestPaid = Math.min(proceeds - principalPaid, interestOwed);

        /* Compute the admin fee on the interest */
        uint256 adminFee = _adminFee(interestPaid);

        /* Read the accounting after the liquidation */
        Accounting memory after_ = _accounting();

        /* Deposits gain the cash less the admin fee */
        assertEq(after_.deposits, before.deposits + principalPaid + interestPaid - adminFee, "deposits");

        /* Token balance gains the same amount */
        assertEq(after_.tokens - before.tokens, after_.deposits - before.deposits, "tokens");

        /* Admin fee recipient gains the admin fee */
        assertEq(after_.adminFees, before.adminFees + adminFee, "admin fees");

        /* No loan state is left */
        _assertNoLoanState();

        /* Loan entry is deleted */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "loan entry left");

        /* Loan entry has no pending balance */
        assertEq(_loanPendingBalance(_loanHash(terms)), 0, "loan pending balance left");
    }

    /*------------------------------------------------------------------------*/
    /* Test: random action sequence */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_ActionSequence(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint8[ACTION_COUNT] memory actions,
        uint256 seed
    ) public {
        /* Bound the loan inputs */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 0);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Run the actions and check the invariants after each one */
        _runActions(terms, rate, interestDelay, actions, seed);
    }

    /*------------------------------------------------------------------------*/
    /* Test: payoff after a random action sequence */
    /*------------------------------------------------------------------------*/

    /// forge-config: default.fuzz.runs = 48
    function testFuzz__GracePeriodDelay_PayoffAfterActionSequence(
        uint256 principal,
        uint256 rate,
        uint256 delay,
        uint8[ACTION_COUNT] memory actions,
        uint256 seed
    ) public {
        /* Bound the loan inputs */
        uint64 interestDelay;
        (principal, rate, interestDelay) = _boundLoan(principal, rate, delay, 0);

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(principal, rate, interestDelay);

        /* Snapshot the accounting after origination */
        Accounting memory start = _accounting();

        /* Run the actions and check the invariants after each one */
        _runActions(terms, rate, interestDelay, actions, seed);

        /* Pay off the loan */
        _payOff(terms, interestDelay);

        /* Read the accounting at the end */
        Accounting memory end = _accounting();

        /* No loan state is left */
        _assertNoLoanState();

        /* Loan entry is deleted */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "loan entry left");

        /* Deposits gain the cash less the admin fees */
        assertEq(end.deposits - start.deposits, totalCash - totalAdminFees, "deposits");

        /* Admin fee recipient gains the admin fees */
        assertEq(end.adminFees - start.adminFees, totalAdminFees, "admin fees");

        /* Token balance gains the same amount as the deposits */
        assertEq(end.tokens - start.tokens, end.deposits - start.deposits, "tokens");
    }
}
