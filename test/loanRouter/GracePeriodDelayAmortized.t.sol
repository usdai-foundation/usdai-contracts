// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {Vm} from "forge-std/Vm.sol";

import {IFeeModel} from "@usdai-loan-router-contracts/interfaces/IFeeModel.sol";
import {IInterestRateModelV3} from "@usdai-loan-router-contracts/interfaces/IInterestRateModelV3.sol";
import {IInterestRateModelV2} from "@usdai-loan-router-contracts/interfaces/IInterestRateModelV2.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Grace period interest delay with the amortized interest rate model
 * @author USD.AI Foundation
 *
 * @notice Runs the StakedUSDai hooks on loans that use the real AmortizedInterestRateModel with a grace period
 *         interest delay, and pins the NAV and accounting after each hook with exact values
 */
contract GracePeriodDelayAmortizedTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* USDai that a user stakes so the share count is not zero */
    uint256 internal constant STAKE = 1_000_000 ether;

    /* Excess amount that a late repayment prepays */
    uint256 internal constant EXCESS = 10_000_000 ether;

    /* Standalone prepayment amount */
    uint256 internal constant PREPAYMENT = 5_000_000 ether;

    /* New tranche amount of the cash-in refinance */
    uint256 internal constant CASH_IN_AMOUNT = 40_000_000 ether;

    /* New tranche rate of the reprice refinance (9.6% APR per second, 1e18 scaled) */
    uint256 internal constant NEW_RATE = RATE * 12 / 10;

    /* Liquidation proceeds above the amount owed */
    uint256 internal constant SURPLUS = 1_000_000 ether;

    /* Repayment fee rate per window (0.1%, 1e18 scaled) */
    uint256 internal constant REPAYMENT_FEE_RATE = 1e15;

    /* Reference window duration of the prorated ratio fee model */
    uint256 internal constant REFERENCE_WINDOW_DURATION = 2_628_000;

    /* Time after each deadline when the late loan pays */
    uint64 internal constant LATENESS = 2 days;

    /* Number of late windows in the long schedule test */
    uint256 internal constant WINDOW_COUNT = 12;

    /*------------------------------------------------------------------------*/
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice StakedUSDai loan entry
     * @param accrualRate Loan accrual rate
     * @param pendingBalance Loan pending balance
     * @param lastRepayment Last repayment timestamp
     * @param liquidationTimestamp Liquidation timestamp
     */
    struct LoanEntry {
        uint256 accrualRate;
        uint256 pendingBalance;
        uint64 lastRepayment;
        uint64 liquidationTimestamp;
    }

    /**
     * @notice Amounts that the router gave to the repayment hook
     * @param principal Principal amount
     * @param interest Interest amount
     * @param prepayment Prepayment amount
     */
    struct Payment {
        uint256 principal;
        uint256 interest;
        uint256 prepayment;
    }

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Simple interest rate model that the base setup deploys */
    address internal simpleRateModel;

    /* Liquidator with the router liquidator role */
    address internal liquidator;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        /* Deploy the full local stack and the base models */
        super.setUp();

        /* Keep the simple interest rate model for the twin test */
        simpleRateModel = rateModel;

        /* Deploy the amortized interest rate model for the base helpers */
        rateModel = _deployLinkedArtifact("externalOut/AmortizedInterestRateModel.sol/AmortizedInterestRateModel.json");

        /* Create the liquidator */
        liquidator = makeAddr("liquidator");

        /* Grant the liquidator role to the liquidator */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("LIQUIDATOR_ROLE"), liquidator);

        /* Fund a staker so the share prices use the net asset value */
        deal(address(usdai), users.normalUser1, STAKE);

        /* Approve StakedUSDai */
        vm.prank(users.normalUser1);
        IERC20(address(usdai)).approve(address(stakedUsdai), STAKE);

        /* Stake */
        vm.prank(users.normalUser1);
        stakedUsdai.deposit(STAKE, users.normalUser1);

        /* Share count is not zero */
        assertGt(stakedUsdai.totalShares(), 0, "total shares");
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Deploy a loan router artifact that links ScheduleLogic
     * @param path Artifact path
     * @return Deployed contract address
     */
    function _deployLinkedArtifact(
        string memory path
    ) internal returns (address) {
        /* Deploy ScheduleLogic for the artifact to link */
        address scheduleLogicLib = _deployFromHex(
            vm.parseJsonString(vm.readFile("externalOut/ScheduleLogic.sol/ScheduleLogic.json"), ".bytecode.object"), ""
        );

        /* Read the artifact */
        string memory json = vm.readFile(path);

        /* Read the bytecode */
        bytes memory code = bytes(vm.parseJsonString(json, ".bytecode.object"));

        /* Link ScheduleLogic */
        _linkLibrary(code, json, "src/ScheduleLogic.sol", "ScheduleLogic", scheduleLogicLib);

        /* Deploy the linked bytecode */
        return _deployFromHex(string(code), "");
    }

    /**
     * @notice Compute the amount left after the admin fee
     * @param amount Amount
     * @return Amount less the admin fee
     */
    function _net(
        uint256 amount
    ) internal pure returns (uint256) {
        return amount - _adminFee(amount);
    }

    /**
     * @notice Copy an accounting snapshot
     * @param accounting Accounting snapshot
     * @return Independent copy
     */
    function _copy(
        Accounting memory accounting
    ) internal pure returns (Accounting memory) {
        return abi.decode(abi.encode(accounting), (Accounting));
    }

    /**
     * @notice Read the router loan state
     * @param terms Loan terms
     * @return state Loan state
     */
    function _state(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (ILoanRouterV2.LoanState memory state) {
        /* Read the loan state fields */
        (state.status, state.repaymentCount, state.originationTimestamp, state.balance) =
            loanRouter.loanState(_loanHash(terms));
    }

    /**
     * @notice Read the StakedUSDai loan entry
     * @param loanTermsHash Loan terms hash
     * @return entry Loan entry
     */
    function _loanEntry(
        bytes32 loanTermsHash
    ) internal view returns (LoanEntry memory entry) {
        /* Read the slot with both timestamps */
        uint256 timestamps = uint256(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanTermsHash) + 2)));

        /* Read the accrual rate */
        entry.accrualRate = _loanAccrualRate(loanTermsHash);

        /* Read the pending balance */
        entry.pendingBalance = _loanPendingBalance(loanTermsHash);

        /* Read the last repayment timestamp */
        entry.lastRepayment = _loanLastRepayment(loanTermsHash);

        /* Read the liquidation timestamp from the upper half */
        entry.liquidationTimestamp = uint64(timestamps >> 64);
    }

    /**
     * @notice Check every field of the StakedUSDai loan entry
     * @param loanTermsHash Loan terms hash
     * @param expected Expected loan entry
     */
    function _assertLoanEntry(bytes32 loanTermsHash, LoanEntry memory expected) internal view {
        /* Read the loan entry */
        LoanEntry memory actual = _loanEntry(loanTermsHash);

        /* Check the accrual rate */
        assertEq(actual.accrualRate, expected.accrualRate, "loan accrual rate");

        /* Check the pending balance */
        assertEq(actual.pendingBalance, expected.pendingBalance, "loan pending balance");

        /* Check the last repayment timestamp */
        assertEq(actual.lastRepayment, expected.lastRepayment, "loan last repayment");

        /* Check the liquidation timestamp */
        assertEq(actual.liquidationTimestamp, expected.liquidationTimestamp, "loan liquidation timestamp");
    }

    /**
     * @notice Check the StakedUSDai accounting against expected values at the current timestamp
     * @param before Accounting before the hook at the same timestamp
     * @param expected Expected accounting after the hook
     */
    function _assertAccounting(Accounting memory before, Accounting memory expected) internal view {
        /* Read the accounting after the hook */
        Accounting memory actual = _accounting();

        /* Read the share count */
        uint256 shares = stakedUsdai.totalShares();

        /* Read the accrued escrow interest */
        uint256 escrowAccrued = escrowTimelock.accrued();

        /* Check the optimistic net asset value */
        assertEq(actual.nav, expected.nav, "nav");

        /* Check the optimistic share price */
        assertEq(actual.depositSharePrice, expected.nav * FIXED_POINT_SCALE / shares, "deposit share price");

        /* Check the conservative share price without the accrued interest */
        assertEq(
            actual.redemptionSharePrice,
            (expected.nav - _net(expected.accrued) - _net(escrowAccrued)) * FIXED_POINT_SCALE / shares,
            "redemption share price"
        );

        /* Conservative share price moves only with cash, so it does not drop */
        assertGe(actual.redemptionSharePrice, before.redemptionSharePrice, "redemption share price drop");

        /* Check the deposits balance */
        assertEq(actual.deposits, expected.deposits, "deposits");

        /* Check the pending loan balance */
        assertEq(actual.pending, expected.pending, "pending");

        /* Check the accrued loan interest */
        assertEq(actual.accrued, expected.accrued, "accrued");

        /* Check the pool accrual rate */
        assertEq(actual.poolRate, expected.poolRate, "pool accrual rate");

        /* Check the deposit timelock balance */
        assertEq(actual.timelock, expected.timelock, "deposit timelock");

        /* Check the admin fee recipient balance */
        assertEq(actual.adminFees, expected.adminFees, "admin fees");

        /* Check the StakedUSDai token balance */
        assertEq(actual.tokens, expected.tokens, "tokens");

        /* Token balance changes by exactly the cash that the deposits balance booked */
        assertEq(actual.tokens - before.tokens, actual.deposits - before.deposits, "solvency");
    }

    /**
     * @notice Read the repayment hook amounts from the router logs
     * @param logs Recorded logs
     * @return payment Hook amounts
     */
    function _lenderRepaid(
        Vm.Log[] memory logs
    ) internal view returns (Payment memory payment) {
        /* Find the lender repaid event of the router */
        for (uint256 i; i < logs.length; i++) {
            /* Skip other events */
            if (
                logs[i].emitter != address(loanRouter) || logs[i].topics.length == 0
                    || logs[i].topics[0] != ILoanRouterV2.LenderRepaid.selector
            ) continue;

            /* Decode the principal, interest and prepayment */
            (payment.principal, payment.interest, payment.prepayment) =
                abi.decode(logs[i].data, (uint256, uint256, uint256));

            return payment;
        }

        revert("no lender repaid event");
    }

    /**
     * @notice Read the resale hook amounts from the router logs
     * @param logs Recorded logs
     * @return principal Par paid to the seller
     * @return interest Accrued interest paid to the seller
     */
    function _loanResold(
        Vm.Log[] memory logs
    ) internal view returns (uint256 principal, uint256 interest) {
        /* Find the loan resold event of the router */
        for (uint256 i; i < logs.length; i++) {
            /* Skip other events */
            if (
                logs[i].emitter != address(loanRouter) || logs[i].topics.length == 0
                    || logs[i].topics[0] != ILoanRouterV2.LoanResold.selector
            ) continue;

            /* Decode the principal and interest */
            (,, principal, interest,) = abi.decode(logs[i].data, (bytes, uint8, uint256, uint256, uint256));

            return (principal, interest);
        }

        revert("no loan resold event");
    }

    /**
     * @notice Compute the current window interest the way the amortized model does
     * @param terms Loan terms
     * @return Window interest
     */
    function _windowInterest(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256) {
        /* Read the loan state */
        ILoanRouterV2.LoanState memory state = _state(terms);

        /* Read the deadline schedule */
        uint64[] memory schedule = loanRouter.deadlines(terms);

        /* Find the window start */
        uint256 windowStart =
            state.repaymentCount == 0 ? state.originationTimestamp : schedule[state.repaymentCount - 1];

        return Math.mulDiv(
            state.balance * terms.trancheSpecs[0].rate,
            schedule[state.repaymentCount] - windowStart,
            FIXED_POINT_SCALE,
            Math.Rounding.Ceil
        );
    }

    /**
     * @notice Compute the grace period interest the way the amortized model does
     * @param terms Loan terms
     * @param elapsed Grace period interest seconds
     * @return Grace period interest
     */
    function _graceInterest(ILoanRouterV2.LoanTermsV2 memory terms, uint256 elapsed) internal view returns (uint256) {
        return Math.mulDiv(_routerBalance(terms) * GRACE_PERIOD_RATE, elapsed, FIXED_POINT_SCALE, Math.Rounding.Ceil);
    }

    /**
     * @notice Compute the level payment that amortizes a balance over the remaining windows
     * @param terms Loan terms
     * @param state Loan state
     * @param rate Per-second rate on the balance, 1e18 scaled
     * @return Level payment per window
     */
    function _levelPayment(
        ILoanRouterV2.LoanTermsV2 memory terms,
        ILoanRouterV2.LoanState memory state,
        uint256 rate
    ) internal view returns (uint256) {
        /* Read the deadline schedule */
        uint64[] memory schedule = loanRouter.deadlines(terms);

        /* Sum of the growth products of the remaining windows */
        uint256 discountSum;

        /* Growth product of the windows so far */
        uint256 runningProduct = FIXED_POINT_SCALE;

        /* Walk from the last window back to the current window */
        for (uint256 index = schedule.length; index > state.repaymentCount; index--) {
            /* Find the window start */
            uint256 windowStart = index == 1 ? state.originationTimestamp : schedule[index - 2];

            /* Add the growth product */
            discountSum += runningProduct;

            /* Grow the product by this window */
            runningProduct = Math.mulDiv(
                runningProduct, FIXED_POINT_SCALE + rate * (schedule[index - 1] - windowStart), FIXED_POINT_SCALE
            );
        }

        return Math.mulDiv(state.balance, runningProduct, discountSum);
    }

    /**
     * @notice Repay an amount and check every accounting value that the repayment hook changes
     * @param terms Loan terms
     * @param amount Amount offered to the router
     * @return payment Hook amounts
     */
    function _repayAndCheck(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 amount
    ) internal returns (Payment memory payment) {
        /* Hash the loan terms */
        bytes32 loanTermsHash = _loanHash(terms);

        /* Snapshot the accounting before the hook */
        Accounting memory before = _accounting();

        /* Read the loan entry before the hook */
        LoanEntry memory entry = _loanEntry(loanTermsHash);

        /* Accrued interest is the loan accrual since its last hook */
        assertEq(
            before.accrued,
            entry.accrualRate * (vm.getBlockTimestamp() - entry.lastRepayment) / FIXED_POINT_SCALE,
            "accrued before"
        );

        /* Record the router events */
        vm.recordLogs();

        /* Repay */
        _repay(terms, amount);

        /* Read the hook amounts */
        payment = _lenderRepaid(vm.getRecordedLogs());

        /* Check the accounting after the hook */
        _assertRepayment(before, entry, terms, payment);
    }

    /**
     * @notice Check the accounting after a repayment hook
     * @param before Accounting before the hook
     * @param entry Loan entry before the hook
     * @param terms Loan terms
     * @param payment Hook amounts
     */
    function _assertRepayment(
        Accounting memory before,
        LoanEntry memory entry,
        ILoanRouterV2.LoanTermsV2 memory terms,
        Payment memory payment
    ) internal view {
        /* Read the router balance after the repayment */
        uint256 loanBalance = _routerBalance(terms);

        /* Sum the principal that the hook receives */
        uint256 paid = payment.principal + payment.prepayment;

        /* Compute the pending balance reduction */
        uint256 reduction = loanBalance == 0 ? entry.pendingBalance : Math.min(entry.pendingBalance, paid);

        /* Compute the new pending balance */
        uint256 newPending = entry.pendingBalance - reduction;

        /* Compute the new loan accrual rate */
        uint256 newLoanRate = terms.trancheSpecs[0].rate * newPending;

        /* Compute the admin fee */
        uint256 fee = _adminFee(payment.interest);

        /* Compute the cash that the deposits balance books */
        uint256 booked = paid + payment.interest - fee;

        /* Build the expected accounting */
        Accounting memory expected = _copy(before);
        expected.deposits += booked;
        expected.pending -= reduction;
        expected.accrued = 0;
        expected.poolRate = before.poolRate - entry.accrualRate + newLoanRate;
        expected.adminFees += fee;
        expected.tokens += booked;
        expected.nav = before.nav - _net(before.accrued) + booked - reduction;

        /* Check the accounting */
        _assertAccounting(before, expected);

        /* Check the loan entry, deleted when the loan is repaid */
        _assertLoanEntry(
            _loanHash(terms),
            loanBalance == 0
                ? LoanEntry(0, 0, 0, 0)
                : LoanEntry(newLoanRate, newPending, uint64(vm.getBlockTimestamp()), 0)
        );
    }

    /**
     * @notice Repay the quoted amount and check the hook amounts against the quote
     * @param terms Loan terms
     * @return payment Hook amounts
     */
    function _repayQuoted(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (Payment memory payment) {
        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Repay the quoted amount */
        payment = _repayAndCheck(terms, principalPayment + interestPayment + feePayment);

        /* Hook principal is the quoted principal */
        assertEq(payment.principal, principalPayment, "hook principal");

        /* Hook interest is the quoted interest */
        assertEq(payment.interest, interestPayment, "hook interest");

        /* Hook has no prepayment */
        assertEq(payment.prepayment, 0, "hook prepayment");
    }

    /**
     * @notice Originate a delay loan and repay window 0 late inside the delay
     * @param lateness Time after the deadline
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateAndRepayLate(
        uint64 lateness
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Originate the loan */
        (terms, loanTermsHash) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the window interest */
        uint256 windowInterest = _windowInterest(terms);

        /* Move to the late repayment time */
        vm.warp(_deadline(terms, 0) + lateness);

        /* Read the net asset value before the hook */
        uint256 navBefore = _accounting().nav;

        /* Repay the quoted amount */
        Payment memory payment = _repayQuoted(terms);

        /* Interest has no grace period interest */
        assertEq(payment.interest, windowInterest, "no grace interest");

        /* Net asset value drops by the accrual after the deadline */
        assertLt(_accounting().nav, navBefore, "nav drop");
    }

    /**
     * @notice Liquidate a loan and check that only the pool accrual rate changes
     * @param terms Loan terms
     * @return entry Loan entry after the liquidation
     */
    function _liquidateAndCheck(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (LoanEntry memory entry) {
        /* Hash the loan terms */
        bytes32 loanTermsHash = _loanHash(terms);

        /* Snapshot the accounting before the hook */
        Accounting memory before = _accounting();

        /* Read the loan entry before the hook */
        entry = _loanEntry(loanTermsHash);

        /* Liquidate */
        vm.prank(liquidator);
        loanRouter.liquidate(terms);

        /* Build the expected accounting with the loan removed from the pool rate */
        Accounting memory expected = _copy(before);
        expected.poolRate = before.poolRate - entry.accrualRate;

        /* Check the accounting */
        _assertAccounting(before, expected);

        /* Record the liquidation timestamp */
        entry.liquidationTimestamp = uint64(vm.getBlockTimestamp());

        /* Check the loan entry */
        _assertLoanEntry(loanTermsHash, entry);
    }

    /**
     * @notice Deposit liquidation proceeds and check every accounting value that the hook changes
     * @param terms Loan terms
     * @param entry Loan entry after the liquidation
     * @param expectedInterest Interest owed to the lender
     */
    function _depositProceedsAndCheck(
        ILoanRouterV2.LoanTermsV2 memory terms,
        LoanEntry memory entry,
        uint256 expectedInterest
    ) internal {
        /* Read the router balance */
        uint256 balance = _routerBalance(terms);

        /* Read the interest owed from the model */
        (, uint256 interestDue,,) =
            IInterestRateModelV2(rateModel).repayment(terms, _state(terms), uint64(vm.getBlockTimestamp()));

        /* Model interest is the expected interest */
        assertEq(interestDue, expectedInterest, "liquidation interest");

        /* Snapshot the accounting before the hook */
        Accounting memory before = _accounting();

        /* Accrued interest stopped at the liquidation */
        assertEq(
            before.accrued,
            entry.accrualRate * (entry.liquidationTimestamp - entry.lastRepayment) / FIXED_POINT_SCALE,
            "frozen accrual"
        );

        /* Compute the proceeds */
        uint256 proceeds = balance + interestDue + SURPLUS;

        /* Fund the liquidator */
        deal(address(usdai), liquidator, proceeds);

        /* Approve the router */
        vm.prank(liquidator);
        IERC20(address(usdai)).approve(address(loanRouter), proceeds);

        /* Deposit the proceeds */
        vm.prank(liquidator);
        loanRouter.depositLiquidationProceeds(terms, proceeds);

        /* Compute the admin fee */
        uint256 fee = _adminFee(interestDue);

        /* Compute the cash that the deposits balance books */
        uint256 booked = balance + interestDue - fee;

        /* Build the expected accounting */
        Accounting memory expected = _copy(before);
        expected.deposits += booked;
        expected.pending -= entry.pendingBalance;
        expected.accrued = 0;
        expected.adminFees += fee;
        expected.tokens += booked;
        expected.nav = before.nav - _net(before.accrued) - entry.pendingBalance + booked;

        /* Check the accounting */
        _assertAccounting(before, expected);

        /* Check the loan entry is deleted */
        _assertLoanEntry(_loanHash(terms), LoanEntry(0, 0, 0, 0));
    }

    /**
     * @notice Repay the first windows each a fixed time late and check the totals
     * @param model Interest rate model
     * @return totalInterest Total interest StakedUSDai received
     */
    function _repayLateWindows(
        address model
    ) internal returns (uint256 totalInterest) {
        /* Use the interest rate model */
        rateModel = model;

        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Snapshot the accounting at the start */
        Accounting memory start = _accounting();

        /* Total cash from the events */
        uint256 totalCash;

        /* Total admin fees */
        uint256 totalFees;

        /* Repay each window late */
        for (uint256 index; index < WINDOW_COUNT; index++) {
            /* Move past the deadline */
            vm.warp(_deadline(terms, index) + LATENESS);

            /* Repay the quoted amount */
            Payment memory payment = _repayQuoted(terms);

            /* Add the cash */
            totalCash += payment.principal + payment.interest + payment.prepayment;

            /* Add the interest */
            totalInterest += payment.interest;

            /* Add the admin fee */
            totalFees += _adminFee(payment.interest);

            /* Loan pending balance is the router balance */
            assertEq(_loanPendingBalance(loanTermsHash), _routerBalance(terms), "pending balance");
        }

        /* Snapshot the accounting at the end */
        Accounting memory end = _accounting();

        /* Deposits gain is the cash less the admin fees */
        assertEq(end.deposits - start.deposits, totalCash - totalFees, "deposits gain");

        /* Token gain is the cash less the admin fees */
        assertEq(end.tokens - start.tokens, totalCash - totalFees, "token gain");

        /* Admin fee recipient gain is the admin fees */
        assertEq(end.adminFees - start.adminFees, totalFees, "admin fee gain");
    }

    /*------------------------------------------------------------------------*/
    /* Test: model reports the delay */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_ModelReportsDelay() public view {
        /* Build delay loan terms */
        ILoanRouterV2.LoanTermsV2 memory terms = _loanTerms(PRINCIPAL, RATE, collateralTokenIds);
        terms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Model is the amortized model */
        assertEq(IInterestRateModelV2(rateModel).INTEREST_RATE_MODEL_NAME(), "AmortizedInterestRateModel", "name");

        /* Model reports the V3 interface, which carries the grace period delay through the repayment status */
        assertTrue(IERC165(rateModel).supportsInterface(type(IInterestRateModelV3).interfaceId), "V3 interface");
    }

    /*------------------------------------------------------------------------*/
    /* Test: on-time repayment */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_RepayOnTime() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the window interest */
        uint256 windowInterest = _windowInterest(terms);

        /* Move to the deadline */
        vm.warp(_deadline(terms, 0));

        /* Read the net asset value before the hook */
        uint256 navBefore = _accounting().nav;

        /* Repay the quoted amount */
        Payment memory payment = _repayQuoted(terms);

        /* Stub window pays interest only */
        assertEq(payment.principal, 0, "stub principal");

        /* Interest is the window interest */
        assertEq(payment.interest, windowInterest, "window interest");

        /* Interest rounds up and accrual rounds down, so the net asset value moves by at most 1 wei */
        assertApproxEqAbs(_accounting().nav, navBefore, 1, "nav");
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment inside the delay */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_RepayOneDayLate() public {
        /* Repay one day late */
        _originateAndRepayLate(1 days);
    }

    function test__AmortizedDelay_RepayAtDelayEnd() public {
        /* Repay at the last second of the delay */
        _originateAndRepayLate(INTEREST_DELAY);
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment past the delay */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_RepayPastDelay() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the window interest and the grace interest from the deadline */
        uint256 expectedInterest = _windowInterest(terms) + _graceInterest(terms, INTEREST_DELAY + 1);

        /* Move one second past the delay */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Repay the quoted amount */
        Payment memory payment = _repayQuoted(terms);

        /* Interest has the grace interest from the deadline */
        assertEq(payment.interest, expectedInterest, "grace interest");
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment with an excess prepayment */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_RepayLateWithPrepayment() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Move one day past the deadline */
        vm.warp(_deadline(terms, 0) + 1 days);

        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Repay the quote and the excess */
        Payment memory payment = _repayAndCheck(terms, principalPayment + interestPayment + feePayment + EXCESS);

        /* Hook has the quoted interest */
        assertEq(payment.interest, interestPayment, "window 0 interest");

        /* Hook has the excess as prepayment */
        assertEq(payment.prepayment, EXCESS, "prepayment");

        /* Router balance drops by the principal and the prepayment */
        assertEq(_routerBalance(terms), PRINCIPAL - principalPayment - EXCESS, "router balance");

        /* Move to the window 1 deadline */
        vm.warp(_deadline(terms, 1));

        /* Read the loan state */
        ILoanRouterV2.LoanState memory state = _state(terms);

        /* Compute the level payment on the reduced balance */
        uint256 levelPayment = _levelPayment(terms, state, RATE);

        /* Compute the window 1 interest */
        uint256 windowInterest = _windowInterest(terms);

        /* Quote window 1 */
        (principalPayment, interestPayment,) = loanRouter.quote(terms);

        /* Quote interest is the window interest on the reduced balance */
        assertEq(interestPayment, windowInterest, "window 1 interest");

        /* Quote principal is the level payment less the interest */
        assertEq(principalPayment, levelPayment - windowInterest, "window 1 principal");

        /* Level payment without the prepayment is larger */
        state.balance = PRINCIPAL;
        assertGt(_levelPayment(terms, state, RATE), levelPayment, "re-amortized");

        /* Read the net asset value before the hook */
        uint256 navBefore = _accounting().nav;

        /* Repay window 1 */
        payment = _repayQuoted(terms);

        /* Net asset value rises by the interest from the window 0 deadline to the late payment */
        assertGt(_accounting().nav, navBefore, "nav rise");
    }

    /*------------------------------------------------------------------------*/
    /* Test: standalone prepayment and payoff inside the delay */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_PrepayAndPayOffInsideDelay() public {
        /* Originate the loan and repay window 0 late */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateAndRepayLate(1 days);

        /* Move to two days past the deadline */
        vm.warp(_deadline(terms, 0) + 2 days);

        /* Quote the payment due */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Window is repaid, so no payment is due */
        assertEq(principalPayment + interestPayment + feePayment, 0, "quote");

        /* Read the router balance */
        uint256 balance = _routerBalance(terms);

        /* Prepay */
        Payment memory payment = _repayAndCheck(terms, PREPAYMENT);

        /* Hook has no principal */
        assertEq(payment.principal, 0, "prepayment principal");

        /* Hook has no interest */
        assertEq(payment.interest, 0, "prepayment interest");

        /* Hook has the prepayment */
        assertEq(payment.prepayment, PREPAYMENT, "prepayment");

        /* Router balance drops by the prepayment */
        assertEq(_routerBalance(terms), balance - PREPAYMENT, "router balance");

        /* Read the remaining balance */
        balance = _routerBalance(terms);

        /* Pay off the loan */
        payment = _repayAndCheck(terms, balance);

        /* Hook has the remaining balance as prepayment */
        assertEq(payment.prepayment, balance, "payoff");

        /* Router balance is zero */
        assertEq(_routerBalance(terms), 0, "router balance after payoff");

        /* StakedUSDai has no loan state left */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: refinance inside the delay */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Check the accounting after a refinance hook
     * @param before Accounting before the hook
     * @param entry Loan entry before the hook
     * @param oldLoanTermsHash Old loan terms hash
     * @param newTerms New loan terms
     * @param cashIn Cash-in to StakedUSDai
     */
    function _assertRefinance(
        Accounting memory before,
        LoanEntry memory entry,
        bytes32 oldLoanTermsHash,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint256 cashIn
    ) internal view {
        /* Compute the new pending balance */
        uint256 newPending = entry.pendingBalance - cashIn;

        /* Compute the new loan accrual rate */
        uint256 newLoanRate = newTerms.trancheSpecs[0].rate * newPending;

        /* Build the expected accounting */
        Accounting memory expected = _copy(before);
        expected.deposits += cashIn;
        expected.pending -= cashIn;
        expected.accrued = 0;
        expected.poolRate = before.poolRate - entry.accrualRate + newLoanRate;
        expected.tokens += cashIn;
        expected.nav = before.nav - _net(before.accrued);

        /* Check the accounting */
        _assertAccounting(before, expected);

        /* Check the old loan entry is deleted */
        _assertLoanEntry(oldLoanTermsHash, LoanEntry(0, 0, 0, 0));

        /* Check the new loan entry */
        _assertLoanEntry(_loanHash(newTerms), LoanEntry(newLoanRate, newPending, uint64(vm.getBlockTimestamp()), 0));
    }

    function test__AmortizedDelay_RefinanceRepriceInsideDelay() public {
        /* Originate the loan and repay window 0 late */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) = _originateAndRepayLate(1 days);

        /* Move to two days past the deadline */
        vm.warp(_deadline(terms, 0) + 2 days);

        /* Build the reprice terms */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(terms);
        newTerms.trancheSpecs[0].rate = NEW_RATE;

        /* Read the router balance */
        uint256 balance = _routerBalance(terms);

        /* Snapshot the accounting before the hook */
        Accounting memory before = _accounting();

        /* Read the loan entry before the hook */
        LoanEntry memory entry = _loanEntry(loanTermsHash);

        /* Refinance */
        loanRouter.refinance(terms, newTerms, balance);

        /* Check the accounting */
        _assertRefinance(before, entry, loanTermsHash, newTerms, 0);
    }

    function test__AmortizedDelay_RefinanceCashInInsideDelay() public {
        /* Originate the loan and repay window 0 late */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) = _originateAndRepayLate(1 days);

        /* Move to two days past the deadline */
        vm.warp(_deadline(terms, 0) + 2 days);

        /* Compute the cash-in the way the router rounds it */
        uint256 cashIn = Math.mulDiv(PRINCIPAL - CASH_IN_AMOUNT, _routerBalance(terms), PRINCIPAL, Math.Rounding.Ceil);

        /* Snapshot the accounting before the hook */
        Accounting memory before = _accounting();

        /* Read the loan entry before the hook */
        LoanEntry memory entry = _loanEntry(loanTermsHash);

        /* Refinance with cash-in */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinance(terms, CASH_IN_AMOUNT);

        /* Check the accounting */
        _assertRefinance(before, entry, loanTermsHash, newTerms, cashIn);
    }

    /*------------------------------------------------------------------------*/
    /* Test: partial resale inside the delay */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_ResellInsideDelay() public {
        /* Originate the loan and repay window 0 late */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) = _originateAndRepayLate(1 days);

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Read the router balance */
        uint256 balance = _routerBalance(terms);

        /* Snapshot the accounting before the hook */
        Accounting memory before = _accounting();

        /* Read the loan entry before the hook */
        LoanEntry memory entry = _loanEntry(loanTermsHash);

        /* Record the router events */
        vm.recordLogs();

        /* Resell part of the tranche with new rates */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _resellTranche(terms, 0, SOLD_AMOUNT, true);

        /* Read the seller amounts */
        (uint256 principal, uint256 interest) = _loanResold(vm.getRecordedLogs());

        /* Par is the sold share of the balance, rounded up */
        assertEq(principal, Math.mulDiv(SOLD_AMOUNT, balance, PRINCIPAL, Math.Rounding.Ceil), "resale principal");

        /* Read the buyer window interest from the model */
        (,,, uint256[] memory trancheInterests) =
            IInterestRateModelV2(rateModel).repayment(newTerms, _state(newTerms), uint64(vm.getBlockTimestamp()));

        /* Read the window bounds */
        uint256 windowStart = _deadline(terms, 0);
        uint256 windowEnd = _deadline(terms, 1);

        /* Interest is the buyer window interest prorated from the window 0 deadline */
        assertEq(
            interest,
            Math.mulDiv(
                trancheInterests[1], vm.getBlockTimestamp() - windowStart, windowEnd - windowStart, Math.Rounding.Ceil
            ),
            "resale interest"
        );

        /* Compute the sold pending balance */
        uint256 sold = Math.min(entry.pendingBalance, principal);

        /* Compute the new pending balance */
        uint256 newPending = entry.pendingBalance - sold;

        /* Compute the new loan accrual rate at the seller rate */
        uint256 newLoanRate = newTerms.trancheSpecs[0].rate * newPending;

        /* Compute the admin fee */
        uint256 fee = _adminFee(interest);

        /* Compute the cash that the deposits balance books */
        uint256 booked = principal + interest - fee;

        /* Compute the new loan accrual since the last repayment */
        uint256 accruedAfter = newLoanRate * (vm.getBlockTimestamp() - entry.lastRepayment) / FIXED_POINT_SCALE;

        /* Build the expected accounting */
        Accounting memory expected = _copy(before);
        expected.deposits += booked;
        expected.pending -= sold;
        expected.accrued = accruedAfter;
        expected.poolRate = before.poolRate - entry.accrualRate + newLoanRate;
        expected.adminFees += fee;
        expected.tokens += booked;
        expected.nav = before.nav - _net(before.accrued) + _net(accruedAfter) + booked - sold;

        /* Check the accounting */
        _assertAccounting(before, expected);

        /* Check the old loan entry is deleted */
        _assertLoanEntry(loanTermsHash, LoanEntry(0, 0, 0, 0));

        /* Check the new loan entry keeps the accrual clock */
        _assertLoanEntry(_loanHash(newTerms), LoanEntry(newLoanRate, newPending, entry.lastRepayment, 0));
    }

    /*------------------------------------------------------------------------*/
    /* Test: liquidation */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_BreachAndLiquidateInsideDelay() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the window interest */
        uint256 windowInterest = _windowInterest(terms);

        /* Move one day past the deadline */
        vm.warp(_deadline(terms, 0) + 1 days);

        /* Breach the loan */
        vm.prank(liquidator);
        loanRouter.setLoanBreach(loanTermsHash);

        /* Liquidate inside the delay */
        LoanEntry memory entry = _liquidateAndCheck(terms);

        /* Move to two days past the deadline */
        vm.warp(_deadline(terms, 0) + 2 days);

        /* Deposit the proceeds, which carry no grace interest */
        _depositProceedsAndCheck(terms, entry, windowInterest);
    }

    function test__AmortizedDelay_LiquidateAfterGracePeriod() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Compute the window interest and the full grace interest */
        uint256 expectedInterest =
            _windowInterest(terms) + _graceInterest(terms, INTEREST_DELAY + GRACE_PERIOD_DURATION);

        /* Compute the grace period end */
        uint64 gracePeriodEnd = _deadline(terms, 0) + INTEREST_DELAY + GRACE_PERIOD_DURATION;

        /* Model reports the grace period until its end, which includes the delay, and a default after it */
        assertEq(
            uint8(IInterestRateModelV3(rateModel).repaymentStatus(terms, _state(terms), gracePeriodEnd)),
            uint8(IInterestRateModelV3.RepaymentStatus.Grace),
            "status at grace period end"
        );
        assertEq(
            uint8(IInterestRateModelV3(rateModel).repaymentStatus(terms, _state(terms), gracePeriodEnd + 1)),
            uint8(IInterestRateModelV3.RepaymentStatus.Default),
            "status after grace period end"
        );

        /* Move to the grace period end */
        vm.warp(gracePeriodEnd);

        /* Liquidation at the grace period end reverts */
        vm.expectRevert(ILoanRouterV2.InvalidLoanState.selector);
        vm.prank(liquidator);
        loanRouter.liquidate(terms);

        /* Move one second past the grace period end */
        vm.warp(gracePeriodEnd + 1);

        /* Liquidate */
        LoanEntry memory entry = _liquidateAndCheck(terms);

        /* Deposit the proceeds with the capped grace interest */
        _depositProceedsAndCheck(terms, entry, expectedInterest);
    }

    /*------------------------------------------------------------------------*/
    /* Test: twelve late windows */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_TwelveLateWindows() public {
        /* Repay twelve windows late on the amortized model */
        uint256 totalInterest = _repayLateWindows(rateModel);

        /* Log the total interest for the model comparison */
        emit log_named_uint("amortized total interest", totalInterest);
    }

    function test__AmortizedDelay_TwelveLateWindowsSimpleTwin() public {
        /* Repay twelve windows late on the simple model */
        uint256 totalInterest = _repayLateWindows(simpleRateModel);

        /* Log the total interest for the model comparison */
        emit log_named_uint("simple total interest", totalInterest);
    }

    /*------------------------------------------------------------------------*/
    /* Test: late repayment with a prorated repayment fee */
    /*------------------------------------------------------------------------*/

    function test__AmortizedDelay_RepayLateWithRepaymentFee() public {
        /* Deploy the prorated ratio fee model */
        address proratedFeeModel =
            _deployLinkedArtifact("externalOut/ProratedRatioFeeModel.sol/ProratedRatioFeeModel.json");

        /* Build delay loan terms */
        ILoanRouterV2.LoanTermsV2 memory terms = _loanTerms(PRINCIPAL, RATE, collateralTokenIds);
        terms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Add a repayment fee to the fee recipient */
        ILoanRouterV2.FeeSpec[] memory feeSpecs = new ILoanRouterV2.FeeSpec[](2);
        feeSpecs[0] = terms.feeSpecs[0];
        feeSpecs[1] = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Repayment,
            recipient: users.feeRecipient,
            model: proratedFeeModel,
            options: abi.encode(REPAYMENT_FEE_RATE)
        });
        terms.feeSpecs = feeSpecs;

        /* Originate the loan */
        _originateTerms(terms);

        /* Repay the stub window on time */
        vm.warp(_deadline(terms, 0));
        _repayQuoted(terms);

        /* Move one day past the window 1 deadline */
        vm.warp(_deadline(terms, 1) + 1 days);

        /* Read the loan state */
        ILoanRouterV2.LoanState memory state = _state(terms);

        /* Read the payment due from the model */
        (uint256 modelPrincipal, uint256 modelInterest,,) =
            IInterestRateModelV2(rateModel).repayment(terms, state, uint64(vm.getBlockTimestamp()));

        /* Read the repayment fee from the fee model */
        uint256 repaymentFee = IFeeModel(proratedFeeModel).fee(terms, state, feeSpecs[1].options, PRINCIPAL);

        /* Compute the window duration */
        uint256 windowDuration = _deadline(terms, 1) - _deadline(terms, 0);

        /* Fee is the window rate on the balance prorated to the reference window */
        assertEq(
            repaymentFee,
            Math.mulDiv(
                state.balance,
                REPAYMENT_FEE_RATE * windowDuration,
                FIXED_POINT_SCALE * REFERENCE_WINDOW_DURATION,
                Math.Rounding.Ceil
            ),
            "repayment fee"
        );

        /* Compute the fee as a per-second rate on the balance */
        uint256 feeRate = Math.mulDiv(repaymentFee, FIXED_POINT_SCALE, state.balance * windowDuration);

        /* Model interest is the window interest with no grace interest */
        assertEq(modelInterest, _windowInterest(terms), "model interest");

        /* Level payment holds the interest, the fee and the principal */
        assertEq(
            modelPrincipal,
            _levelPayment(terms, state, RATE + feeRate) - modelInterest - repaymentFee,
            "model principal"
        );

        /* Read the fee recipient balance */
        uint256 feeRecipientBefore = IERC20(address(usdai)).balanceOf(users.feeRecipient);

        /* Repay the quoted amount */
        Payment memory payment = _repayQuoted(terms);

        /* Hook principal is the model principal */
        assertEq(payment.principal, modelPrincipal, "hook principal");

        /* Hook interest is the model interest */
        assertEq(payment.interest, modelInterest, "hook interest");

        /* Fee recipient receives the repayment fee */
        assertEq(
            IERC20(address(usdai)).balanceOf(users.feeRecipient) - feeRecipientBefore, repaymentFee, "fee received"
        );
    }
}
