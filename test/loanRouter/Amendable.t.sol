// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {IInterestRateModelV3} from "@usdai-loan-router-contracts/interfaces/IInterestRateModelV3.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";
import {ILoanRouterV2Hooks} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2Hooks.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title StakedUSDai after an on-time payment, inside the amendable period that follows the deadline
 */
contract AmendableTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Prepayment amount */
    uint256 internal constant PREPAYMENT = 1_000_000 ether;

    /* Time after the deadline of a payment inside the amendable period */
    uint64 internal constant AMENDABLE_TIME = 1 days;

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Originate a loan with a grace period delay and pay window 0 at its deadline
     * @return terms Loan terms
     * @return loanHash Loan terms hash
     * @return deadline Deadline of window 0
     */
    function _originateAndPayOnTime()
        internal
        returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash, uint64 deadline)
    {
        /* Originate the loan */
        (terms, loanHash) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the deadline of window 0 */
        deadline = _deadline(terms, 0);

        /* Pay window 0 at its deadline */
        _repayQuoteAt(terms, deadline);
    }

    /**
     * @notice Compute an amount net of the admin fee
     * @param amount Amount
     * @return Net amount
     */
    function _net(
        uint256 amount
    ) internal pure returns (uint256) {
        return amount - _adminFee(amount);
    }

    /**
     * @notice Assert the repayment status that the rate model reports at a timestamp
     * @param terms Loan terms
     * @param timestamp Timestamp
     * @param expected Expected status
     * @param label Assertion label
     */
    function _assertStatus(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 timestamp,
        IInterestRateModelV3.RepaymentStatus expected,
        string memory label
    ) internal view {
        /* Read the loan state */
        ILoanRouterV2.LoanState memory state;
        (state.status, state.repaymentCount, state.originationTimestamp, state.balance) =
            loanRouter.loanState(_loanHash(terms));

        /* Compare the status */
        assertEq(
            uint8(IInterestRateModelV3(terms.interestRateSpec.model).repaymentStatus(terms, state, timestamp)),
            uint8(expected),
            label
        );
    }

    /*------------------------------------------------------------------------*/
    /* Test: status */
    /*------------------------------------------------------------------------*/

    function test__Amendable_Status() public {
        /* Originate and pay window 0 on time */
        (ILoanRouterV2.LoanTermsV2 memory terms,, uint64 deadline) = _originateAndPayOnTime();

        /* Repaid at the paid deadline */
        _assertStatus(terms, deadline, IInterestRateModelV3.RepaymentStatus.Repaid, "at deadline");

        /* Amendable from one second after the deadline to the end of the grace period delay */
        _assertStatus(terms, deadline + 1, IInterestRateModelV3.RepaymentStatus.Amendable, "after deadline");
        _assertStatus(
            terms,
            deadline + INTEREST_DELAY,
            IInterestRateModelV3.RepaymentStatus.Amendable,
            "at grace period delay end"
        );

        /* Next window is due after the grace period delay */
        _assertStatus(
            terms,
            deadline + INTEREST_DELAY + 1,
            IInterestRateModelV3.RepaymentStatus.Due,
            "after grace period delay end"
        );
    }

    /*------------------------------------------------------------------------*/
    /* Test: quote */
    /*------------------------------------------------------------------------*/

    function test__Amendable_QuoteZeroUntilGracePeriodDelayEnd() public {
        /* Originate and pay window 0 on time */
        (ILoanRouterV2.LoanTermsV2 memory terms,, uint64 deadline) = _originateAndPayOnTime();

        /* Nothing is due at the end of the amendable period */
        vm.warp(deadline + INTEREST_DELAY);
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);
        assertEq(principalPayment + interestPayment + feePayment, 0, "quote at grace period delay end");

        /* Next window is due one second later */
        vm.warp(deadline + INTEREST_DELAY + 1);
        (principalPayment, interestPayment,) = loanRouter.quote(terms);
        assertGt(principalPayment, 0, "principal due");
        assertGt(interestPayment, 0, "interest due");
    }

    /*------------------------------------------------------------------------*/
    /* Test: prepayment */
    /*------------------------------------------------------------------------*/

    function test__Amendable_PrepaymentAfterOnTimePayment() public {
        /* Originate and pay window 0 on time */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash, uint64 deadline) = _originateAndPayOnTime();

        /* Move inside the amendable period */
        vm.warp(deadline + AMENDABLE_TIME);

        /* Router quotes nothing */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);
        assertEq(principalPayment + interestPayment + feePayment, 0, "quote");

        /* Read the state before the prepayment */
        (, uint16 repaymentCount,,) = loanRouter.loanState(loanHash);
        uint256 pending = _loanPendingBalance(loanHash);
        uint256 routerBalance = _routerBalance(terms);
        Accounting memory before = _accounting();

        /* Prepay */
        assertEq(_repay(terms, PREPAYMENT), PREPAYMENT, "prepayment pulled");

        /* Read the state after the prepayment */
        Accounting memory afterPrepayment = _accounting();
        (, uint16 newRepaymentCount,,) = loanRouter.loanState(loanHash);

        /* Router takes the whole amount as principal and keeps the window */
        assertEq(newRepaymentCount, repaymentCount, "repayment count");
        assertEq(_routerBalance(terms), routerBalance - PREPAYMENT, "router balance");

        /* Deposits rise and the pending balance falls by the prepayment */
        assertEq(afterPrepayment.deposits, before.deposits + PREPAYMENT, "deposits");
        assertEq(afterPrepayment.pending, before.pending - PREPAYMENT, "pending");

        /* NAV loses the interest accrued since the on-time payment, which no payment covers */
        assertEq(before.accrued, RATE * pending * AMENDABLE_TIME / FIXED_POINT_SCALE, "accrued");
        assertEq(before.nav - afterPrepayment.nav, _net(before.accrued), "nav drop");
    }

    function test__Amendable_PayoffAfterOnTimePayment() public {
        /* Originate and pay window 0 on time */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash, uint64 deadline) = _originateAndPayOnTime();

        /* Move inside the amendable period */
        vm.warp(deadline + AMENDABLE_TIME);

        /* Read the state before the payoff */
        uint256 balance = _routerBalance(terms);
        Accounting memory before = _accounting();

        /* Pay off the full balance */
        assertEq(_repay(terms, balance), balance, "payoff pulled");

        /* Router closes the loan */
        (ILoanRouterV2.LoanStatus status,,,) = loanRouter.loanState(loanHash);
        assertEq(uint8(status), uint8(ILoanRouterV2.LoanStatus.Repaid), "status");

        /* StakedUSDai has no loan state left */
        _assertNoLoanState();

        /* Deposits rise by the balance, and NAV loses the interest accrued since the on-time payment */
        Accounting memory afterPayoff = _accounting();
        assertEq(afterPayoff.deposits, before.deposits + balance, "deposits");
        assertEq(before.nav - afterPayoff.nav, _net(before.accrued), "nav drop");
    }

    /*------------------------------------------------------------------------*/
    /* Test: hook rate */
    /*------------------------------------------------------------------------*/

    function test__Amendable_RepaymentHookReceivesTrancheRate() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move to the deadline of window 0 and quote */
        vm.warp(_deadline(terms, 0));
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);
        uint256 balance = _routerBalance(terms);

        /* Expect the repayment hook with the rate of the next window */
        vm.expectCall(
            address(stakedUsdai),
            abi.encodeCall(
                ILoanRouterV2Hooks.onLoanRepayment,
                (terms, loanHash, 0, balance - principalPayment, principalPayment, interestPayment, 0, RATE)
            )
        );

        /* Repay */
        _repay(terms, principalPayment + interestPayment + feePayment);
    }
}
