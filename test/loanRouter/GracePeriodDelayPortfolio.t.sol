// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {IStakedUSDai} from "src/interfaces/IStakedUSDai.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Grace period interest delay tests with several positions at once
 * @author USD.AI Foundation
 */
contract GracePeriodDelayPortfolioTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Loan B principal */
    uint256 internal constant PRINCIPAL_B = 30_000_000 ether;

    /* Loan B rate */
    uint256 internal constant RATE_B = RATE_10_PCT;

    /* Loan B repayment day, one day after the loan A deadline */
    uint8 internal constant REPAYMENT_DAY_B = 2;

    /* Seed deposit that gives StakedUSDai a share supply */
    uint256 internal constant SEED_DEPOSIT = 1_000_000 ether;

    /* User deposit inside the delay */
    uint256 internal constant USER_DEPOSIT = 500_000 ether;

    /* Shares redeemed inside the delay */
    uint256 internal constant REDEEM_SHARES = 100_000 ether;

    /* Escrow context hashes */
    bytes32 internal constant ESCROW_HASH = keccak256("portfolio-escrow-old");
    bytes32 internal constant ESCROW_NEW_HASH = keccak256("portfolio-escrow-new");

    /* Escrow deposit, repaid and remaining amounts */
    uint256 internal constant ESCROW_AMOUNT = 100_000 ether;
    uint256 internal constant ESCROW_REPAID = 95_000 ether;
    uint256 internal constant ESCROW_REMAINING = 5000 ether;

    /* Deposit timelock context hash and amount */
    bytes32 internal constant CONTEXT_HASH = keccak256("portfolio-deposit-timelock");
    uint256 internal constant CONTEXT_AMOUNT = 200_000 ether;

    /* Loan B refinance cash-in */
    uint256 internal constant REFINANCE_CASH_IN = 5_000_000 ether;

    /* Loan B amount sold to the buyer */
    uint256 internal constant SOLD_B = 10_000_000 ether;

    /* Prepayment on top of a window payment */
    uint256 internal constant PREPAYMENT = 1_000_000 ether;

    /* Liquidation proceeds above the amount due */
    uint256 internal constant SURPLUS = 1000 ether;

    /* Number of windows in the interleaved sequence */
    uint256 internal constant WINDOW_COUNT = 6;

    /*------------------------------------------------------------------------*/
    /* Structures */
    /*------------------------------------------------------------------------*/

    /**
     * @notice StakedUSDai accounting and accrued escrow interest at one point in time
     * @param accounting StakedUSDai accounting
     * @param escrowAccrued Accrued escrow interest before the admin fee
     */
    struct Snapshot {
        Accounting accounting;
        uint256 escrowAccrued;
    }

    /**
     * @notice Expected change from one hook
     * @param deposits Change of the deposits balance
     * @param pending Change of the pending loan balance
     * @param timelock Change of the deposit timelock balance
     * @param accrued Accrued loan interest after the hook
     * @param poolRate Pool accrual rate after the hook
     * @param escrowAccrued Accrued escrow interest after the hook
     * @param adminFee Admin fee paid by the hook
     */
    struct Expected {
        int256 deposits;
        int256 pending;
        int256 timelock;
        uint256 accrued;
        uint256 poolRate;
        uint256 escrowAccrued;
        uint256 adminFee;
    }

    /**
     * @notice Loan entry in StakedUSDai
     * @param accrualRate Loan accrual rate
     * @param pending Loan pending balance
     * @param lastRepayment Last repayment timestamp
     */
    struct LoanEntry {
        uint256 accrualRate;
        uint256 pending;
        uint64 lastRepayment;
    }

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Liquidator of loan B */
    address internal liquidator;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        /* Deploy the stack and the resale setup */
        super.setUp();

        /* Create the liquidator */
        liquidator = makeAddr("liquidator");

        /* Grant the liquidator role on the router */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("LIQUIDATOR_ROLE"), liquidator);

        /* Fund the seed depositor */
        deal(address(usdai), users.normalUser2, SEED_DEPOSIT);

        /* Seed depositor gets the first shares */
        vm.prank(users.normalUser2);
        stakedUsdai.deposit(SEED_DEPOSIT, users.normalUser2);
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Originate loan B with a later repayment day and no delay
     * @return terms Loan B terms
     * @return loanTermsHash Loan B terms hash
     */
    function _originateLoanB() internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Build the loan terms on the second collateral set */
        terms = _loanTerms(PRINCIPAL_B, RATE_B, collateralTokenIds2);

        /* Move the deadlines one day after loan A */
        terms.repaymentSpec.day = REPAYMENT_DAY_B;

        /* Originate the loan */
        loanTermsHash = _originateTerms(terms);
    }

    /**
     * @notice Originate loan A with the delay and loan B without it
     * @return termsA Loan A terms
     * @return hashA Loan A terms hash
     * @return termsB Loan B terms
     * @return hashB Loan B terms hash
     */
    function _originatePortfolio()
        internal
        returns (
            ILoanRouterV2.LoanTermsV2 memory termsA,
            bytes32 hashA,
            ILoanRouterV2.LoanTermsV2 memory termsB,
            bytes32 hashB
        )
    {
        /* Originate loan A with the delay */
        (termsA, hashA) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Originate loan B without the delay */
        (termsB, hashB) = _originateLoanB();

        /* Loan B deadline is one day after the loan A deadline */
        assertEq(_deadline(termsB, 0), _deadline(termsA, 0) + 1 days, "loan B deadline");
    }

    /**
     * @notice Compute an amount less the admin fee
     * @param amount Amount before the admin fee
     * @return Amount after the admin fee
     */
    function _net(
        uint256 amount
    ) internal pure returns (uint256) {
        return amount - _adminFee(amount);
    }

    /**
     * @notice Divide by the fixed point scale and round up
     * @param value Scaled value
     * @return Unscaled value rounded up
     */
    function _ceil(
        uint256 value
    ) internal pure returns (uint256) {
        return (value + FIXED_POINT_SCALE - 1) / FIXED_POINT_SCALE;
    }

    /**
     * @notice Read the accounting and the accrued escrow interest
     * @return snapshot Snapshot
     */
    function _snapshot() internal view returns (Snapshot memory snapshot) {
        /* Read the accounting */
        snapshot.accounting = _accounting();

        /* Read the accrued escrow interest */
        snapshot.escrowAccrued = escrowTimelock.accrued();
    }

    /**
     * @notice Compute the conservative value from a snapshot
     * @param snapshot Snapshot
     * @return Conservative value
     */
    function _conservative(
        Snapshot memory snapshot
    ) internal pure returns (uint256) {
        return snapshot.accounting.nav - _net(snapshot.accounting.accrued) - _net(snapshot.escrowAccrued);
    }

    /**
     * @notice Build the expectation for a hook that changes no value
     * @param before Snapshot before the hook
     * @return expected Expected change
     */
    function _unchanged(
        Snapshot memory before
    ) internal pure returns (Expected memory expected) {
        /* Keep the accrued loan interest */
        expected.accrued = before.accounting.accrued;

        /* Keep the pool accrual rate */
        expected.poolRate = before.accounting.poolRate;

        /* Keep the accrued escrow interest */
        expected.escrowAccrued = before.escrowAccrued;
    }

    /**
     * @notice Check every accounting value against the expected change from one hook
     * @param before Snapshot before the hook, at the same timestamp
     * @param expected Expected change
     * @return afterAccounting Accounting after the hook
     */
    function _assertChange(
        Snapshot memory before,
        Expected memory expected
    ) internal view returns (Accounting memory afterAccounting) {
        /* Read the accounting after the hook */
        afterAccounting = _accounting();

        /* Deposits balance moves by the cash booked */
        assertEq(int256(afterAccounting.deposits), int256(before.accounting.deposits) + expected.deposits, "deposits");

        /* Pending loan balance moves by the principal */
        assertEq(int256(afterAccounting.pending), int256(before.accounting.pending) + expected.pending, "pending");

        /* Deposit timelock balance moves as expected */
        assertEq(int256(afterAccounting.timelock), int256(before.accounting.timelock) + expected.timelock, "timelock");

        /* Accrued loan interest is as expected */
        assertEq(afterAccounting.accrued, expected.accrued, "accrued");

        /* Pool accrual rate is as expected */
        assertEq(afterAccounting.poolRate, expected.poolRate, "pool rate");

        /* Accrued escrow interest is as expected */
        assertEq(escrowTimelock.accrued(), expected.escrowAccrued, "escrow accrued");

        /* Admin fee recipient gets the admin fee */
        assertEq(afterAccounting.adminFees, before.accounting.adminFees + expected.adminFee, "admin fees");

        /* Token balance moves by the cash that the deposits balance booked */
        assertEq(
            int256(afterAccounting.tokens) - int256(before.accounting.tokens),
            int256(afterAccounting.deposits) - int256(before.accounting.deposits),
            "solvency"
        );

        /* Conservative value moves only by cash */
        uint256 conservative =
            uint256(int256(_conservative(before)) + expected.deposits + expected.pending + expected.timelock);

        /* Optimistic value adds the accrued interest less the admin fee */
        uint256 nav = conservative + _net(expected.accrued) + _net(expected.escrowAccrued);

        /* Optimistic value is exact */
        assertEq(afterAccounting.nav, nav, "nav");

        /* Read the share count */
        uint256 shares = stakedUsdai.totalShares();

        /* Deposit share price uses the optimistic value */
        assertEq(afterAccounting.depositSharePrice, nav * FIXED_POINT_SCALE / shares, "deposit share price");

        /* Redemption share price uses the conservative value */
        assertEq(
            afterAccounting.redemptionSharePrice, conservative * FIXED_POINT_SCALE / shares, "redemption share price"
        );
    }

    /**
     * @notice Read a loan entry
     * @param loanHash Loan terms hash
     * @return entry Loan entry
     */
    function _loanEntry(
        bytes32 loanHash
    ) internal view returns (LoanEntry memory entry) {
        /* Read the accrual rate */
        entry.accrualRate = _loanAccrualRate(loanHash);

        /* Read the pending balance */
        entry.pending = _loanPendingBalance(loanHash);

        /* Read the last repayment timestamp */
        entry.lastRepayment = _loanLastRepayment(loanHash);
    }

    /**
     * @notice Read the liquidation timestamp of a loan entry
     * @param loanHash Loan terms hash
     * @return Liquidation timestamp
     */
    function _loanLiquidation(
        bytes32 loanHash
    ) internal view returns (uint64) {
        return uint64(uint256(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash) + 2))) >> 64);
    }

    /**
     * @notice Check that a loan entry did not change
     * @param loanHash Loan terms hash
     * @param entry Loan entry before
     */
    function _assertLoanEntry(bytes32 loanHash, LoanEntry memory entry) internal view {
        /* Accrual rate does not change */
        assertEq(_loanAccrualRate(loanHash), entry.accrualRate, "loan accrual rate");

        /* Pending balance does not change */
        assertEq(_loanPendingBalance(loanHash), entry.pending, "loan pending");

        /* Last repayment timestamp does not change */
        assertEq(_loanLastRepayment(loanHash), entry.lastRepayment, "loan last repayment");
    }

    /**
     * @notice Compute the scaled interest that a loan entry accrued since its last repayment
     * @param loanHash Loan terms hash
     * @return Scaled accrued interest
     */
    function _scaledAccrued(
        bytes32 loanHash
    ) internal view returns (uint256) {
        /* Read the loan entry */
        LoanEntry memory entry = _loanEntry(loanHash);

        return entry.accrualRate * (vm.getBlockTimestamp() - entry.lastRepayment);
    }

    /**
     * @notice Check that the pool totals are the sum of two loan entries
     * @param hashA Loan A terms hash
     * @param hashB Loan B terms hash, or zero for no loan
     */
    function _assertPortfolio(bytes32 hashA, bytes32 hashB) internal view {
        /* Read the pool totals */
        (uint256 pending, uint256 accrued) = stakedUsdai.loanRouterBalances();

        /* Pool rate is the sum of the loan rates */
        assertEq(stakedUsdai.accrualRate(), _loanAccrualRate(hashA) + _loanAccrualRate(hashB), "sum of rates");

        /* Pending balance is the sum of the loan pending balances */
        assertEq(pending, _loanPendingBalance(hashA) + _loanPendingBalance(hashB), "sum of pending");

        /* Accrued interest is the sum of the loan accruals */
        assertEq(accrued, (_scaledAccrued(hashA) + _scaledAccrued(hashB)) / FIXED_POINT_SCALE, "sum of accrued");
    }

    /**
     * @notice Repay the quoted window with an optional prepayment and check every value
     * @param terms Loan terms
     * @param loanHash Loan terms hash
     * @param extra Amount above the quote for a prepayment
     * @param otherHash Other loan terms hash, or zero for no loan
     * @return before Snapshot before the repayment
     * @return afterAccounting Accounting after the repayment
     */
    function _repayAndAssert(
        ILoanRouterV2.LoanTermsV2 memory terms,
        bytes32 loanHash,
        uint256 extra,
        bytes32 otherHash
    ) internal returns (Snapshot memory before, Accounting memory afterAccounting) {
        /* Quote the window payment */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) = loanRouter.quote(terms);

        /* Read the loan entries */
        LoanEntry memory entry = _loanEntry(loanHash);
        LoanEntry memory other = _loanEntry(otherHash);

        /* Compute the principal paid, with the prepayment capped at the balance */
        uint256 balance = _routerBalance(terms);
        uint256 paid = principalPayment + (balance - principalPayment < extra ? balance - principalPayment : extra);

        /* Compute the pending balance reduction, all of it when the loan closes */
        uint256 reduction = paid == balance ? entry.pending : (entry.pending < paid ? entry.pending : paid);

        /* Compute the new loan accrual rate */
        uint256 newRate = terms.trancheSpecs[0].rate * (entry.pending - reduction);

        /* Read the values before the repayment */
        before = _snapshot();

        /* Repay the window and the prepayment */
        _repay(terms, principalPayment + interestPayment + feePayment + extra);

        /* Build the expected change */
        Expected memory expected = _unchanged(before);

        /* Deposits get the principal and the interest less the admin fee */
        expected.deposits = int256(paid + _net(interestPayment));

        /* Pending balance drops by the principal */
        expected.pending = -int256(reduction);

        /* Only the other loan keeps accrued interest */
        expected.accrued = _scaledAccrued(otherHash) / FIXED_POINT_SCALE;

        /* Pool rate is the other rate and the new rate */
        expected.poolRate = other.accrualRate + newRate;

        /* Admin fee is a share of the interest */
        expected.adminFee = _adminFee(interestPayment);

        /* Check every value */
        afterAccounting = _assertChange(before, expected);

        /* Other loan entry does not change */
        _assertLoanEntry(otherHash, other);

        /* Loan entry restarts its accrual, or is deleted when the loan closes */
        _assertLoanEntry(
            loanHash,
            paid == balance
                ? LoanEntry(0, 0, 0)
                : LoanEntry(newRate, entry.pending - reduction, uint64(vm.getBlockTimestamp()))
        );
    }

    /*------------------------------------------------------------------------*/
    /* Test: repayments of two loans while one loan is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_RepaymentsRemoveOnlyOwnAccrual() public {
        /* Originate both loans */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA, ILoanRouterV2.LoanTermsV2 memory termsB, bytes32 hashB)
        = _originatePortfolio();

        /* Read the origination time */
        uint64 originationTime = uint64(vm.getBlockTimestamp());

        /* Move to the loan B deadline, one day late for loan A */
        vm.warp(_deadline(termsB, 0));

        /* Repay loan B on time */
        _repayAndAssert(termsB, hashB, 0, hashA);

        /* Read the accrued interest after the loan B hook */
        (, uint256 accrued) = stakedUsdai.loanRouterBalances();

        /* Loan A part is its rate on its pending balance since origination */
        assertEq(
            accrued, RATE * PRINCIPAL * (vm.getBlockTimestamp() - originationTime) / FIXED_POINT_SCALE, "loan A part"
        );

        /* Move to two days after the loan A deadline, inside its delay */
        vm.warp(_deadline(termsA, 0) + 2 days);

        /* Repay loan A late inside its delay */
        (Snapshot memory before, Accounting memory afterAccounting) = _repayAndAssert(termsA, hashA, 0, hashB);

        /* Late repayment drops the optimistic value */
        assertLt(afterAccounting.nav, before.accounting.nav, "nav drop");

        /* Late repayment does not drop the conservative price */
        assertGe(afterAccounting.redemptionSharePrice, before.accounting.redemptionSharePrice, "conservative price");

        /* Pool rate is the sum of the two new loan rates */
        assertEq(
            stakedUsdai.accrualRate(),
            RATE * _loanPendingBalance(hashA) + RATE_B * _loanPendingBalance(hashB),
            "pool rate"
        );

        /* Pool totals are the sum of the loan entries */
        _assertPortfolio(hashA, hashB);
    }

    /*------------------------------------------------------------------------*/
    /* Test: default of one loan while another loan is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_DefaultKeepsLateLoanAccrual() public {
        /* Originate both loans */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA, ILoanRouterV2.LoanTermsV2 memory termsB, bytes32 hashB)
        = _originatePortfolio();

        /* Read the origination time */
        uint64 originationTime = uint64(vm.getBlockTimestamp());

        /* Read the loan entries */
        LoanEntry memory entryA = _loanEntry(hashA);
        LoanEntry memory entryB = _loanEntry(hashB);

        /* Move to one day after the loan A deadline, inside its delay */
        vm.warp(_deadline(termsA, 0) + 1 days);

        /* Read the values before the breach */
        Snapshot memory before = _snapshot();

        /* Mark loan B as breached */
        vm.prank(liquidator);
        loanRouter.setLoanBreach(hashB);

        /* Breach changes no value */
        _assertChange(before, _unchanged(before));

        /* Read the values before the liquidation */
        before = _snapshot();

        /* Liquidate loan B */
        vm.prank(liquidator);
        loanRouter.liquidate(termsB);

        /* Build the expected change */
        Expected memory expected = _unchanged(before);

        /* Pool rate drops to the loan A rate */
        expected.poolRate = entryA.accrualRate;

        /* Liquidation stops the loan B accrual and keeps its interest */
        _assertChange(before, expected);

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Loan B entry does not change */
        _assertLoanEntry(hashB, entryB);

        /* Loan B entry records the liquidation time */
        assertEq(_loanLiquidation(hashB), vm.getBlockTimestamp(), "liquidation time");

        /* Read the liquidation time */
        uint64 liquidationTime = uint64(vm.getBlockTimestamp());

        /* Move one more day, still inside the loan A delay */
        vm.warp(_deadline(termsA, 0) + 2 days);

        /* Loan B interest is its window interest and one day of grace interest */
        uint256 interestB = _ceil(PRINCIPAL_B * RATE_B * (_deadline(termsB, 0) - originationTime))
            + _ceil(PRINCIPAL_B * GRACE_PERIOD_RATE * (vm.getBlockTimestamp() - _deadline(termsB, 0)));

        /* Fund the liquidator with the proceeds */
        uint256 proceeds = PRINCIPAL_B + interestB + SURPLUS;
        deal(address(usdai), liquidator, proceeds);

        /* Approve the router */
        vm.prank(liquidator);
        IERC20(address(usdai)).approve(address(loanRouter), proceeds);

        /* Read the values before the proceeds */
        before = _snapshot();

        /* Accrued interest holds loan A and the frozen loan B part */
        assertEq(
            before.accounting.accrued,
            (_scaledAccrued(hashA) + entryB.accrualRate * (liquidationTime - entryB.lastRepayment)) / FIXED_POINT_SCALE,
            "accrued before proceeds"
        );

        /* Deposit the liquidation proceeds */
        vm.prank(liquidator);
        loanRouter.depositLiquidationProceeds(termsB, proceeds);

        /* Build the expected change */
        expected = _unchanged(before);

        /* Deposits get the principal and the interest less the admin fee */
        expected.deposits = int256(PRINCIPAL_B + _net(interestB));

        /* Pending balance drops by the loan B pending balance */
        expected.pending = -int256(entryB.pending);

        /* Only loan A keeps accrued interest */
        expected.accrued = _scaledAccrued(hashA) / FIXED_POINT_SCALE;

        /* Admin fee is a share of the interest */
        expected.adminFee = _adminFee(interestB);

        /* Check every value */
        _assertChange(before, expected);

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Loan B entry is deleted */
        _assertLoanEntry(hashB, LoanEntry(0, 0, 0));

        /* Pool totals are the loan A entry */
        _assertPortfolio(hashA, bytes32(0));
    }

    /*------------------------------------------------------------------------*/
    /* Test: refinance and resale of one loan while another is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_RefinanceAndResellKeepLateLoanAccrual() public {
        /* Originate both loans */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA, ILoanRouterV2.LoanTermsV2 memory termsB, bytes32 hashB)
        = _originatePortfolio();

        /* Read the loan A entry */
        LoanEntry memory entryA = _loanEntry(hashA);

        /* Move to the loan B deadline, one day late for loan A */
        vm.warp(_deadline(termsB, 0));

        /* Repay loan B on time so that it can refinance */
        _repayAndAssert(termsB, hashB, 0, hashA);

        /* Read the loan B entry */
        LoanEntry memory entryB = _loanEntry(hashB);

        /* Compute the cash-in, rounded up */
        uint256 cashIn = (REFINANCE_CASH_IN * _routerBalance(termsB) + PRINCIPAL_B - 1) / PRINCIPAL_B;

        /* Read the values before the refinance */
        Snapshot memory before = _snapshot();

        /* Refinance loan B to a smaller tranche */
        ILoanRouterV2.LoanTermsV2 memory refinancedB = _refinance(termsB, PRINCIPAL_B - REFINANCE_CASH_IN);

        /* Hash the new loan B terms */
        bytes32 refinancedHashB = _loanHash(refinancedB);

        /* Build the expected change */
        Expected memory expected = _unchanged(before);

        /* Deposits get the cash-in */
        expected.deposits = int256(cashIn);

        /* Pending balance drops by the cash-in */
        expected.pending = -int256(cashIn);

        /* Pool rate is the loan A rate and the new loan B rate */
        expected.poolRate = entryA.accrualRate + RATE_B * (entryB.pending - cashIn);

        /* Check every value */
        _assertChange(before, expected);

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Old loan B entry is deleted */
        _assertLoanEntry(hashB, LoanEntry(0, 0, 0));

        /* New loan B entry starts its accrual now */
        _assertLoanEntry(
            refinancedHashB,
            LoanEntry(RATE_B * (entryB.pending - cashIn), entryB.pending - cashIn, uint64(vm.getBlockTimestamp()))
        );

        /* Read the new loan B entry */
        entryB = _loanEntry(refinancedHashB);

        /* Move one more day, still inside the loan A delay */
        vm.warp(_deadline(termsA, 0) + 2 days);

        /* Build the resale terms at the same rate */
        ILoanRouterV2.LoanTermsV2 memory resoldB = _buildResaleTerms(refinancedB, 0, RATE_B, RATE_B, SOLD_B);

        /* Read the values before the resale */
        before = _snapshot();

        /* Resell part of loan B */
        (uint256 principal, uint256 interest) = _resell(refinancedB, resoldB, 0);

        /* Compute the kept pending balance */
        uint256 keptPending = entryB.pending - (entryB.pending < principal ? entryB.pending : principal);

        /* Build the expected change */
        expected = _unchanged(before);

        /* Deposits get the sale principal and the interest less the admin fee */
        expected.deposits = int256(principal + _net(interest));

        /* Pending balance drops by the sold share */
        expected.pending = -int256(entryB.pending - keptPending);

        /* Accrued interest holds loan A and the kept share since the refinance */
        expected.accrued = (
            _scaledAccrued(hashA) + RATE_B * keptPending * (vm.getBlockTimestamp() - entryB.lastRepayment)
        ) / FIXED_POINT_SCALE;

        /* Pool rate is the loan A rate and the kept rate */
        expected.poolRate = entryA.accrualRate + RATE_B * keptPending;

        /* Admin fee is a share of the interest */
        expected.adminFee = _adminFee(interest);

        /* Check every value */
        _assertChange(before, expected);

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Resold loan B entry keeps its accrual clock */
        _assertLoanEntry(_loanHash(resoldB), LoanEntry(RATE_B * keptPending, keptPending, entryB.lastRepayment));

        /* Pool totals are the sum of the loan entries */
        _assertPortfolio(hashA, _loanHash(resoldB));
    }

    /*------------------------------------------------------------------------*/
    /* Test: escrow hooks while a loan is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_EscrowHooksKeepLateLoanAccrual() public {
        /* Originate loan A with the delay */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the loan A entry */
        LoanEntry memory entryA = _loanEntry(hashA);

        /* Move to one day after the loan A deadline, inside its delay */
        vm.warp(_deadline(termsA, 0) + 1 days);

        /* Read the values before the escrow deposit */
        Snapshot memory before = _snapshot();

        /* Deposit into the escrow timelock */
        vm.prank(users.manager);
        stakedUsdai.depositLoanEscrowTimelock(ESCROW_HASH, ESCROW_AMOUNT, RATE_10_PCT);

        /* Build the expected change */
        Expected memory expected = _unchanged(before);

        /* Deposits move to the deposit timelock balance */
        expected.deposits = -int256(ESCROW_AMOUNT);
        expected.timelock = int256(ESCROW_AMOUNT);

        /* Check every value */
        _assertChange(before, expected);

        /* Move half a day, still inside the loan A delay */
        vm.warp(vm.getBlockTimestamp() + 12 hours);

        /* Read the values before the interest repayment */
        before = _snapshot();

        /* Escrow accrued its rate for half a day */
        assertEq(before.escrowAccrued, ESCROW_AMOUNT * RATE_10_PCT * 12 hours / FIXED_POINT_SCALE, "escrow accrued");

        /* Repay half of the escrow interest */
        uint256 repaid = before.escrowAccrued / 2;

        /* Escrow admin repays the interest */
        vm.prank(users.admin);
        escrowTimelock.repayInterest(address(loanRouter), ESCROW_HASH, repaid);

        /* Build the expected change */
        expected = _unchanged(before);

        /* Deposits get the interest less the admin fee */
        expected.deposits = int256(_net(repaid));

        /* Accrued escrow interest drops by the repaid interest */
        expected.escrowAccrued = before.escrowAccrued - repaid;

        /* Admin fee is a share of the interest */
        expected.adminFee = _adminFee(repaid);

        /* Check every value */
        _assertChange(before, expected);

        /* Move half a day, still inside the loan A delay */
        vm.warp(vm.getBlockTimestamp() + 12 hours);

        /* Read the values before the principal repayment */
        before = _snapshot();

        /* Escrow admin repays part of the principal */
        vm.prank(users.admin);
        (, uint256 interest) =
            escrowTimelock.repayPrincipal(address(loanRouter), ESCROW_HASH, ESCROW_NEW_HASH, ESCROW_REPAID);

        /* Principal repayment pays all unpaid interest */
        assertEq(interest, before.escrowAccrued, "principal repayment interest");

        /* Build the expected change */
        expected = _unchanged(before);

        /* Deposits get the principal and the interest less the admin fee */
        expected.deposits = int256(ESCROW_REPAID + _net(interest));

        /* Deposit timelock balance drops by the principal */
        expected.timelock = -int256(ESCROW_REPAID);

        /* No escrow interest is left */
        expected.escrowAccrued = 0;

        /* Admin fee is a share of the interest */
        expected.adminFee = _adminFee(interest);

        /* Check every value */
        _assertChange(before, expected);

        /* Move half a day, still inside the loan A delay */
        vm.warp(vm.getBlockTimestamp() + 12 hours);

        /* Read the values before the cancel */
        before = _snapshot();

        /* Cancel the remaining escrow deposit */
        vm.prank(users.manager);
        stakedUsdai.cancelLoanEscrowTimelock(ESCROW_NEW_HASH);

        /* Build the expected change */
        expected = _unchanged(before);

        /* Deposits get the remainder and the interest less the admin fee */
        expected.deposits = int256(ESCROW_REMAINING + _net(before.escrowAccrued));

        /* Deposit timelock balance drops by the remainder */
        expected.timelock = -int256(ESCROW_REMAINING);

        /* No escrow interest is left */
        expected.escrowAccrued = 0;

        /* Admin fee is a share of the interest */
        expected.adminFee = _adminFee(before.escrowAccrued);

        /* Check every value */
        _assertChange(before, expected);

        /* Loan A is still inside its delay */
        assertLe(vm.getBlockTimestamp(), _deadline(termsA, 0) + INTEREST_DELAY, "inside delay");

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Pool totals are the loan A entry */
        _assertPortfolio(hashA, bytes32(0));
    }

    /*------------------------------------------------------------------------*/
    /* Test: deposit timelock while a loan is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_DepositTimelockKeepsLateLoanAccrual() public {
        /* Originate loan A with the delay */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the loan A entry */
        LoanEntry memory entryA = _loanEntry(hashA);

        /* Move to one day after the loan A deadline, inside its delay */
        vm.warp(_deadline(termsA, 0) + 1 days);

        /* Read the values before the deposit */
        Snapshot memory before = _snapshot();

        /* Deposit into the deposit timelock for a new context */
        vm.prank(users.manager);
        stakedUsdai.depositLoanDepositTimelock(CONTEXT_HASH, CONTEXT_AMOUNT, uint64(vm.getBlockTimestamp() + 12 hours));

        /* Build the expected change */
        Expected memory expected = _unchanged(before);

        /* Deposits move to the deposit timelock balance */
        expected.deposits = -int256(CONTEXT_AMOUNT);
        expected.timelock = int256(CONTEXT_AMOUNT);

        /* Check every value */
        _assertChange(before, expected);

        /* Move past the deposit expiration, still inside the loan A delay */
        vm.warp(vm.getBlockTimestamp() + 1 days);

        /* Read the values before the cancel */
        before = _snapshot();

        /* Cancel the deposit */
        vm.prank(users.manager);
        stakedUsdai.cancelLoanDepositTimelock(CONTEXT_HASH);

        /* Build the expected change */
        expected = _unchanged(before);

        /* Deposit timelock balance moves back to deposits */
        expected.deposits = int256(CONTEXT_AMOUNT);
        expected.timelock = -int256(CONTEXT_AMOUNT);

        /* Check every value */
        _assertChange(before, expected);

        /* Loan A is still inside its delay */
        assertLe(vm.getBlockTimestamp(), _deadline(termsA, 0) + INTEREST_DELAY, "inside delay");

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Pool totals are the loan A entry */
        _assertPortfolio(hashA, bytes32(0));
    }

    /*------------------------------------------------------------------------*/
    /* Test: user deposit while a loan is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_DepositInDelayPaysForLateInterest() public {
        /* Originate loan A with the delay */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA) = _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);

        /* Read the origination time */
        uint64 originationTime = uint64(vm.getBlockTimestamp());

        /* Move to one day after the loan A deadline, inside its delay */
        vm.warp(_deadline(termsA, 0) + 1 days);

        /* Read the values before the deposit */
        Snapshot memory before = _snapshot();

        /* Accrued interest counts the late day */
        assertEq(
            before.accounting.accrued,
            RATE * PRINCIPAL * (vm.getBlockTimestamp() - originationTime) / FIXED_POINT_SCALE,
            "accrued with late day"
        );

        /* Compute the value without the late day of interest */
        uint256 valueWithoutLateDay = _conservative(before)
            + _net(RATE * PRINCIPAL * (_deadline(termsA, 0) - originationTime) / FIXED_POINT_SCALE);

        /* Fund the user */
        deal(address(usdai), users.normalUser1, USER_DEPOSIT);

        /* User deposits inside the delay */
        vm.prank(users.normalUser1);
        uint256 shares = stakedUsdai.deposit(USER_DEPOSIT, users.normalUser1);

        /* Shares use the optimistic price */
        assertEq(shares, USER_DEPOSIT * FIXED_POINT_SCALE / before.accounting.depositSharePrice, "shares");

        /* Late day interest gives the user fewer shares */
        assertLt(
            shares,
            USER_DEPOSIT * FIXED_POINT_SCALE / (valueWithoutLateDay * FIXED_POINT_SCALE / stakedUsdai.totalShares()),
            "fewer shares"
        );

        /* Build the expected change */
        Expected memory expected = _unchanged(before);

        /* Deposits get the user deposit */
        expected.deposits = int256(USER_DEPOSIT);

        /* Check every value */
        _assertChange(before, expected);

        /* Repay loan A late inside its delay */
        (Snapshot memory beforeLate, Accounting memory afterLate) = _repayAndAssert(termsA, hashA, 0, bytes32(0));

        /* Late repayment drops the optimistic price */
        assertLt(afterLate.depositSharePrice, beforeLate.accounting.depositSharePrice, "price drop");

        /* Compute the user loss at the late repayment */
        uint256 loss =
            shares * (beforeLate.accounting.depositSharePrice - afterLate.depositSharePrice) / FIXED_POINT_SCALE;

        /* Loss is the user part of the value drop, within one price unit per share */
        assertApproxEqAbs(
            loss,
            shares * (beforeLate.accounting.nav - afterLate.nav) / stakedUsdai.totalShares(),
            shares / FIXED_POINT_SCALE + 1,
            "loss"
        );

        /* Repay window 1 on time */
        vm.warp(_deadline(termsA, 1));

        /* Repay loan A on time */
        (Snapshot memory beforeOnTime, Accounting memory afterOnTime) = _repayAndAssert(termsA, hashA, 0, bytes32(0));

        /* On time repayment raises the optimistic price */
        assertGt(afterOnTime.depositSharePrice, beforeOnTime.accounting.depositSharePrice, "price rise");

        /* Compute the user gain at the on time repayment */
        uint256 gain =
            shares * (afterOnTime.depositSharePrice - beforeOnTime.accounting.depositSharePrice) / FIXED_POINT_SCALE;

        /* Gain gives back the loss, within price rounding of a few units per share */
        assertApproxEqAbs(gain, loss, 3 * shares / FIXED_POINT_SCALE + 10, "gain");
    }

    /*------------------------------------------------------------------------*/
    /* Test: redemption while a loan is inside its delay */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_RedemptionInDelayUsesConservativePrice() public {
        /* Originate loan A with the longest delay */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA) =
            _originateDelayLoan(PRINCIPAL, RATE, MAX_INTEREST_DELAY);

        /* Read the loan A entry */
        LoanEntry memory entryA = _loanEntry(hashA);

        /* Read the next redemption timestamp */
        uint64 redemptionTime = stakedUsdai.redemptionTimestamp();

        /* Seed depositor requests a redemption */
        vm.prank(users.normalUser2);
        uint256 redemptionId = stakedUsdai.requestRedeem(REDEEM_SHARES, users.normalUser2, users.normalUser2);

        /* Move just past the redemption timestamp */
        vm.warp(redemptionTime + 1);

        /* Loan A is late */
        assertGt(vm.getBlockTimestamp(), _deadline(termsA, 0), "late");

        /* Loan A is inside its delay */
        assertLe(vm.getBlockTimestamp(), _deadline(termsA, 0) + MAX_INTEREST_DELAY, "inside delay");

        /* Read the values before the service */
        Snapshot memory before = _snapshot();

        /* Read the share count */
        uint256 totalShares = stakedUsdai.totalShares();

        /* Accrued interest counts the late days */
        assertEq(
            before.accounting.accrued,
            entryA.accrualRate * (vm.getBlockTimestamp() - entryA.lastRepayment) / FIXED_POINT_SCALE,
            "accrued with late days"
        );

        /* Redemption price holds no accrued interest */
        assertEq(
            before.accounting.redemptionSharePrice,
            _conservative(before) * FIXED_POINT_SCALE / totalShares,
            "redemption share price"
        );

        /* Service the redemption */
        vm.prank(users.manager);
        uint256 amount = stakedUsdai.serviceRedemptions(REDEEM_SHARES);

        /* Amount uses the conservative price */
        assertEq(amount, REDEEM_SHARES * before.accounting.redemptionSharePrice / FIXED_POINT_SCALE, "amount");

        /* Amount is less than the optimistic price gives */
        assertLt(amount, REDEEM_SHARES * before.accounting.depositSharePrice / FIXED_POINT_SCALE, "optimistic");

        /* Redemption holds the amount */
        (IStakedUSDai.Redemption memory redemption,) = stakedUsdai.redemption(redemptionId);
        assertEq(redemption.withdrawableAmount, amount, "withdrawable");

        /* Read the values after the service */
        Accounting memory afterAccounting = _accounting();

        /* Redemption balance holds the amount */
        (, uint256 redemptionBalance) = stakedUsdai.balances();
        assertEq(redemptionBalance, amount, "redemption balance");

        /* Deposits balance does not change */
        assertEq(afterAccounting.deposits, before.accounting.deposits, "deposits");

        /* Token balance does not change */
        assertEq(afterAccounting.tokens, before.accounting.tokens, "tokens");

        /* Accrued interest does not change */
        assertEq(afterAccounting.accrued, before.accounting.accrued, "accrued");

        /* Optimistic value drops by the amount */
        assertEq(afterAccounting.nav, before.accounting.nav - amount, "nav");

        /* Share count drops by the serviced shares */
        assertEq(stakedUsdai.totalShares(), totalShares - REDEEM_SHARES, "total shares");

        /* Loan A entry does not change */
        _assertLoanEntry(hashA, entryA);

        /* Repay loan A late inside its delay */
        _repayAndAssert(termsA, hashA, 0, bytes32(0));

        /* Late repayment does not change the serviced amount */
        (redemption,) = stakedUsdai.redemption(redemptionId);
        assertEq(redemption.withdrawableAmount, amount, "withdrawable after repayment");
    }

    /*------------------------------------------------------------------------*/
    /* Test: interleaved repayments over six windows */
    /*------------------------------------------------------------------------*/

    function test__Portfolio_InterleavedWindowsKeepPoolSums() public {
        /* Originate both loans */
        (ILoanRouterV2.LoanTermsV2 memory termsA, bytes32 hashA, ILoanRouterV2.LoanTermsV2 memory termsB, bytes32 hashB)
        = _originatePortfolio();

        /* Repay both loans for six windows */
        for (uint256 i; i < WINDOW_COUNT; i++) {
            /* Move to the loan B deadline, one day late for loan A */
            vm.warp(_deadline(termsB, i));

            /* Repay loan B on time, with a prepayment in window 2 */
            _repayAndAssert(termsB, hashB, i == 2 ? PREPAYMENT : 0, hashA);

            /* Pool totals are the sum of the loan entries */
            _assertPortfolio(hashA, hashB);

            /* Move to two days after the loan A deadline, inside its delay */
            vm.warp(_deadline(termsA, i) + 2 days);

            /* Repay loan A late, with a prepayment in window 3 */
            _repayAndAssert(termsA, hashA, i == 3 ? PREPAYMENT : 0, hashB);

            /* Pool totals are the sum of the loan entries */
            _assertPortfolio(hashA, hashB);
        }

        /* Move to the next loan B deadline */
        vm.warp(_deadline(termsB, WINDOW_COUNT));

        /* Pay off loan B */
        _repayAndAssert(termsB, hashB, _routerBalance(termsB), hashA);

        /* Pool totals are the loan A entry */
        _assertPortfolio(hashA, bytes32(0));

        /* Move to two days after the next loan A deadline */
        vm.warp(_deadline(termsA, WINDOW_COUNT) + 2 days);

        /* Pay off loan A */
        _repayAndAssert(termsA, hashA, _routerBalance(termsA), bytes32(0));

        /* No loan state is left */
        _assertNoLoanState();

        /* Read the values after both payoffs */
        Accounting memory accounting = _accounting();

        /* Optimistic and conservative prices are equal */
        assertEq(accounting.depositSharePrice, accounting.redemptionSharePrice, "prices");
    }
}
