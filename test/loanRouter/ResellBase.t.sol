// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {IStakedUSDai} from "src/interfaces/IStakedUSDai.sol";

import {BaseLoanRouterTest} from "./Base.t.sol";

/**
 * @title Resell base test
 * @author USD.AI Foundation
 *
 * @notice Shared setup and helpers for the partial and full resale tests of StakedUSDai through
 *         LoanRouterV2.resell()
 */
abstract contract ResellBaseTest is BaseLoanRouterTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Loan principal */
    uint256 internal constant PRINCIPAL = 50_000_000 ether;

    /* Amount sold to the buyer, 95% of the loan */
    uint256 internal constant SOLD_AMOUNT = 47_500_000 ether;

    /* Other lender principal in the two-tranche loan */
    uint256 internal constant OTHER_PRINCIPAL = 30_000_000 ether;

    /* Origination rate (8% APR per second, 1e18 scaled) */
    uint256 internal constant RATE = RATE_10_PCT * 8 / 10;

    /* Fixed resale premium */
    uint256 internal constant PREMIUM = 100_000 ether;

    /* NAV tolerance for rounding */
    uint256 internal constant NAV_TOLERANCE = 1e15;

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Buyer of the sold share */
    address internal buyer;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public virtual override {
        /* Deploy the full local stack and seed StakedUSDai */
        super.setUp();

        /* Deploy the fee and interest rate models */
        feeModel = _deployAbsoluteFeeModel();
        rateModel = _deploySimpleInterestRateModel();

        /* Grant the originator role to this test so it can resell */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("ORIGINATOR_ROLE"), address(this));

        /* Set up the buyer to deposit into the deposit timelock */
        buyer = makeAddr("buyer");
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), buyer);
        deal(address(usdai), buyer, PRINCIPAL * 2);
        vm.prank(buyer);
        IERC20(address(usdai)).approve(address(depositTimelock), type(uint256).max);
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Resell part of a tranche, with or without a rate change
     * @param oldTerms Old loan terms
     * @param trancheIndex Index of the tranche sold from
     * @param soldAmount Amount sold to the buyer
     * @param newRates True to give the buyer a lower rate and the seller a higher rate
     * @return newTerms Resale loan terms
     */
    function _resellTranche(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        uint8 trancheIndex,
        uint256 soldAmount,
        bool newRates
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Read the old tranche rate and amount */
        uint256 oldRate = oldTerms.trancheSpecs[trancheIndex].rate;
        uint256 oldAmount = oldTerms.trancheSpecs[trancheIndex].amount;

        /* Keep the rates, or give the buyer 90% of the old rate */
        uint256 buyerRate = newRates ? oldRate * 9 / 10 : oldRate;

        /* Compute the seller rate that keeps the weighted rate, rounded up */
        uint256 keptAmount = oldAmount - soldAmount;
        uint256 sellerRate = (oldRate * oldAmount - buyerRate * soldAmount + keptAmount - 1) / keptAmount;

        /* Build the resale terms */
        newTerms = _buildResaleTerms(oldTerms, trancheIndex, sellerRate, buyerRate, soldAmount);

        /* Round the seller rate down when rounding up changes the blended rate */
        if (_blendedRate(newTerms) != _blendedRate(oldTerms)) {
            newTerms = _buildResaleTerms(oldTerms, trancheIndex, sellerRate - 1, buyerRate, soldAmount);
        }

        /* Resell */
        _resell(oldTerms, newTerms, trancheIndex);
    }

    /**
     * @notice Refinance tranche 0 to a new amount, with borrower cash-in or StakedUSDai cash-out
     * @param oldTerms Old loan terms
     * @param newAmount New amount of tranche 0
     * @return newTerms Refinance loan terms
     */
    function _refinance(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        uint256 newAmount
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Build the refinance terms with the new tranche amount */
        newTerms = _refinanceTerms(oldTerms);
        newTerms.trancheSpecs[0].amount = newAmount;

        /* Read the old balance, principal and tranche amount */
        (,,, uint256 balance) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(oldTerms));
        uint256 oldPrincipal = _principal(oldTerms);
        uint256 oldAmount = oldTerms.trancheSpecs[0].amount;

        /* Fund the cash movement the way the router computes it */
        if (newAmount > oldAmount) {
            /* Cash-out rounds down */
            uint256 cashOut = (newAmount - oldAmount) * balance / oldPrincipal;

            /* Give StakedUSDai idle USDai and deposit it into the deposit timelock */
            _fundStrategyIdle(cashOut);
            vm.prank(users.manager);
            stakedUsdai.depositLoanDepositTimelock(_loanHash(newTerms), cashOut, newTerms.expiration);
        } else {
            /* Cash-in rounds up */
            uint256 cashIn = ((oldAmount - newAmount) * balance + oldPrincipal - 1) / oldPrincipal;

            /* Fund the borrower for the cash-in */
            deal(address(usdai), users.borrower, cashIn);
            vm.prank(users.borrower);
            IERC20(address(usdai)).approve(address(loanRouter), cashIn);
        }

        /* Refinance */
        ILoanRouterV2(address(loanRouter)).refinance(oldTerms, newTerms, balance);
    }

    /**
     * @notice Copy loan terms for a refinance with a zero refinance fee and a fresh expiration
     * @param oldTerms Old loan terms
     * @return newTerms Refinance loan terms
     */
    function _refinanceTerms(
        ILoanRouterV2.LoanTermsV2 memory oldTerms
    ) internal view returns (ILoanRouterV2.LoanTermsV2 memory newTerms) {
        /* Deep copy the old terms so mutations do not alias the original */
        newTerms = abi.decode(abi.encode(oldTerms), (ILoanRouterV2.LoanTermsV2));

        /* Set a fresh expiration */
        newTerms.expiration = uint64(block.timestamp + 30 days);

        /* Replace the fee specs with a zero refinance fee */
        ILoanRouterV2.FeeSpec[] memory feeSpecs = new ILoanRouterV2.FeeSpec[](1);
        feeSpecs[0] = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Refinance,
            recipient: address(stakedUsdai),
            model: feeModel,
            options: abi.encode(uint256(0))
        });
        newTerms.feeSpecs = feeSpecs;
    }

    /**
     * @notice Give StakedUSDai idle USDai and register it in the deposit balance
     * @param amount USDai amount
     */
    function _fundStrategyIdle(
        uint256 amount
    ) internal {
        /* Deal USDai to the strategy on top of any existing balance */
        deal(address(usdai), address(stakedUsdai), IERC20(address(usdai)).balanceOf(address(stakedUsdai)) + amount);

        /* Raise the deposits storage balance so the deposit timelock deposit sees idle funds */
        bytes32 depositsSlot = 0x2c5de62bb029e52f8f5651820547ac44294b098c752111b71e5fee4f80a66900;
        uint256 current = uint256(vm.load(address(stakedUsdai), depositsSlot));
        vm.store(address(stakedUsdai), depositsSlot, bytes32(current + amount));
    }

    /**
     * @notice Repay the current window at a timestamp and check that the hook books it with no accrual left
     * @param terms Loan terms
     * @param timestamp Repayment timestamp
     * @param trancheIndex Index of the StakedUSDai tranche
     */
    function _repayWindow(ILoanRouterV2.LoanTermsV2 memory terms, uint256 timestamp, uint8 trancheIndex) internal {
        /* Move to the repayment timestamp */
        vm.warp(timestamp);

        /* Quote and fund the repayment */
        uint256 amount = _quoteTotal(terms);
        deal(address(usdai), users.borrower, amount);
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), amount);

        /* Repay */
        (uint256 depositsBefore,) = stakedUsdai.balances();
        vm.prank(users.borrower);
        ILoanRouterV2(address(loanRouter)).repay(terms, amount);

        /* Repayment hook books the cash */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertGt(depositsAfter, depositsBefore, "repayment hook failed");

        /* Only loan has no accrued interest left after its repayment */
        (, uint256 accrued) = stakedUsdai.loanRouterBalances();
        assertEq(accrued, 0, "accrued interest left");

        /* Loan entry agrees with the totals */
        _assertLoanState(terms, trancheIndex);
    }

    /**
     * @notice Check that the only loan entry agrees with the total pending balance and accrual rate
     * @param terms Loan terms
     * @param trancheIndex Index of the StakedUSDai tranche
     */
    function _assertLoanState(ILoanRouterV2.LoanTermsV2 memory terms, uint8 trancheIndex) internal view {
        /* Read the loan entry */
        bytes32 loanHash = _loanHash(terms);
        uint256 pendingBalance = _loanPendingBalance(loanHash);

        /* Total pending balance is the loan pending balance */
        (uint256 totalPending,) = stakedUsdai.loanRouterBalances();
        assertEq(totalPending, pendingBalance, "total pending");

        /* Loan accrual rate is the tranche rate on the pending balance */
        assertEq(
            _loanAccrualRate(loanHash), terms.trancheSpecs[trancheIndex].rate * pendingBalance, "loan accrual rate"
        );

        /* Total accrual rate is the loan accrual rate */
        assertEq(stakedUsdai.accrualRate(), _loanAccrualRate(loanHash), "total accrual rate");

        /* Pending balance is within dust of the tranche share of the router balance */
        (,,, uint256 balance) = ILoanRouterV2(address(loanRouter)).loanState(loanHash);
        assertApproxEqAbs(
            pendingBalance, terms.trancheSpecs[trancheIndex].amount * balance / _principal(terms), 10, "share"
        );
    }

    /**
     * @notice Compute the blended rate the way the router does
     * @param terms Loan terms
     * @return Blended rate
     */
    function _blendedRate(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal pure returns (uint256) {
        /* Sum each tranche rate weighted by its amount */
        uint256 totalWeightedRate;
        for (uint256 i; i < terms.trancheSpecs.length; i++) {
            totalWeightedRate += terms.trancheSpecs[i].rate * terms.trancheSpecs[i].amount;
        }

        return totalWeightedRate / _principal(terms);
    }

    /**
     * @notice Build resale terms that sell part of one tranche to the buyer with a fixed premium
     * @param oldTerms Old loan terms
     * @param trancheIndex Index of the tranche sold from
     * @param sellerRate New rate of the seller tranche
     * @param buyerRate Rate of the buyer tranche
     * @param soldAmount Amount sold to the buyer
     * @return terms Resale loan terms
     */
    function _buildResaleTerms(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        uint8 trancheIndex,
        uint256 sellerRate,
        uint256 buyerRate,
        uint256 soldAmount
    ) internal view returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Deep copy the old terms so mutations do not alias the original */
        terms = abi.decode(abi.encode(oldTerms), (ILoanRouterV2.LoanTermsV2));

        /* Copy every old tranche, shrink the seller, and append the buyer */
        uint256 trancheCount = oldTerms.trancheSpecs.length;
        ILoanRouterV2.TrancheSpec[] memory tranches = new ILoanRouterV2.TrancheSpec[](trancheCount + 1);
        for (uint256 i; i < trancheCount; i++) {
            tranches[i] = terms.trancheSpecs[i];
        }
        tranches[trancheIndex].amount -= soldAmount;
        tranches[trancheIndex].rate = sellerRate;
        tranches[trancheCount] = ILoanRouterV2.TrancheSpec({lender: buyer, amount: soldAmount, rate: buyerRate});
        terms.trancheSpecs = tranches;

        /* Append a fixed resale premium to the fee recipient */
        _withPremium(terms);

        /* Set a fresh expiration */
        terms.expiration = uint64(block.timestamp + 30 days);
    }

    /**
     * @notice Build resale terms that sell one whole tranche to the buyer with a fixed premium
     * @param oldTerms Old loan terms
     * @param trancheIndex Index of the tranche sold
     * @return terms Resale loan terms
     */
    function _buildFullResaleTerms(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        uint8 trancheIndex
    ) internal view returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Deep copy the old terms so mutations do not alias the original */
        terms = abi.decode(abi.encode(oldTerms), (ILoanRouterV2.LoanTermsV2));

        /* Put the buyer in the sold slot with the same amount and rate */
        terms.trancheSpecs[trancheIndex].lender = buyer;

        /* Append a fixed resale premium to the fee recipient */
        _withPremium(terms);

        /* Set a fresh expiration */
        terms.expiration = uint64(block.timestamp + 30 days);
    }

    /**
     * @notice Replace any earlier resale fee specs with one fixed resale premium to the fee recipient
     * @param terms Loan terms to change
     */
    function _withPremium(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view {
        /* Build the fixed premium to the fee recipient */
        ILoanRouterV2.FeeSpec[] memory resaleFeeSpecs = new ILoanRouterV2.FeeSpec[](1);
        resaleFeeSpecs[0] = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Resale,
            recipient: users.feeRecipient,
            model: feeModel,
            options: abi.encode(PREMIUM)
        });

        /* Replace the resale fee specs with the premium */
        _replaceResaleFees(terms, resaleFeeSpecs);
    }

    /**
     * @notice Replace any earlier resale fee specs with new resale fee specs
     * @param terms Loan terms to change
     * @param resaleFeeSpecs New resale fee specs, which can be empty
     */
    function _replaceResaleFees(
        ILoanRouterV2.LoanTermsV2 memory terms,
        ILoanRouterV2.FeeSpec[] memory resaleFeeSpecs
    ) internal pure {
        /* Count the old fee specs that are not from an earlier resale */
        uint256 carriedCount;
        for (uint256 i; i < terms.feeSpecs.length; i++) {
            if (terms.feeSpecs[i].kind != ILoanRouterV2.FeeKind.Resale) carriedCount++;
        }

        /* Carry the old non-resale fee specs in order */
        ILoanRouterV2.FeeSpec[] memory feeSpecs = new ILoanRouterV2.FeeSpec[](carriedCount + resaleFeeSpecs.length);
        uint256 feeIndex;
        for (uint256 i; i < terms.feeSpecs.length; i++) {
            if (terms.feeSpecs[i].kind != ILoanRouterV2.FeeKind.Resale) feeSpecs[feeIndex++] = terms.feeSpecs[i];
        }

        /* Append the new resale fee specs */
        for (uint256 i; i < resaleFeeSpecs.length; i++) {
            feeSpecs[feeIndex++] = resaleFeeSpecs[i];
        }

        /* Set the new fee specs */
        terms.feeSpecs = feeSpecs;
    }

    /**
     * @notice Fund the buyer deposit and resell as the originator
     * @param oldTerms Old loan terms
     * @param newTerms Resale loan terms
     * @param trancheIndex Index of the tranche sold from
     * @return principal Par paid to the seller
     * @return interest Accrued interest paid to the seller
     */
    function _resell(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint8 trancheIndex
    ) internal returns (uint256 principal, uint256 interest) {
        /* Fund the buyer deposit and resell */
        (uint256 price, uint256 balance) = _depositAndResell(oldTerms, newTerms, trancheIndex);

        /* Read the buyer amount from the sold slot on a full sale, or from the last tranche */
        uint256 buyerAmount = newTerms.trancheSpecs.length == oldTerms.trancheSpecs.length
            ? newTerms.trancheSpecs[trancheIndex].amount
            : newTerms.trancheSpecs[newTerms.trancheSpecs.length - 1].amount;

        /* Recover par and interest from the sold share of the balance */
        principal = (buyerAmount * balance + _principal(oldTerms) - 1) / _principal(oldTerms);
        interest = price - principal - PREMIUM;
    }

    /**
     * @notice Fund the buyer deposit and resell as the originator
     * @param oldTerms Old loan terms
     * @param newTerms Resale loan terms
     * @param trancheIndex Index of the tranche sold from
     * @return price Amount withdrawn from the buyer
     * @return balance Old loan balance
     */
    function _depositAndResell(
        ILoanRouterV2.LoanTermsV2 memory oldTerms,
        ILoanRouterV2.LoanTermsV2 memory newTerms,
        uint8 trancheIndex
    ) internal returns (uint256 price, uint256 balance) {
        /* Read the old balance */
        (,,, balance) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(oldTerms));

        /* Buyer deposits more than any price under the new hash, which can be above the balance on a full sale */
        vm.prank(buyer);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), _loanHash(newTerms), address(usdai), balance * 11 / 10, newTerms.expiration
        );

        /* Resell */
        price = ILoanRouterV2(address(loanRouter)).resell(oldTerms, newTerms, balance, trancheIndex);
    }

    /**
     * @notice Repay the current window at its deadline and check that NAV does not move
     * @param terms Loan terms
     * @return amount Repayment amount
     */
    function _repayAtDeadline(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (uint256 amount) {
        /* Move to the window deadline */
        vm.warp(_nextDeadline(terms));

        /* Quote and fund the repayment */
        amount = _quoteTotal(terms);
        deal(address(usdai), users.borrower, amount);
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), amount);

        /* Repay and compare NAV */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        vm.prank(users.borrower);
        ILoanRouterV2(address(loanRouter)).repay(terms, amount);
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved at repayment");
    }

    /**
     * @notice Read the deadline of the current window
     * @param terms Loan terms
     * @return Current window deadline
     */
    function _nextDeadline(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint64) {
        /* Read the number of paid windows */
        (, uint16 repaymentCount,,) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(terms));

        return ILoanRouterV2(address(loanRouter)).deadlines(terms)[repaymentCount];
    }

    /**
     * @notice Quote the total repayment of the current window
     * @param terms Loan terms
     * @return Principal, interest and fee payment
     */
    function _quoteTotal(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256) {
        /* Quote the repayment */
        (uint256 principalPayment, uint256 interestPayment, uint256 feePayment) =
            ILoanRouterV2(address(loanRouter)).quote(terms);

        return principalPayment + interestPayment + feePayment;
    }

    /**
     * @notice Move to the middle of the current first window
     * @param terms Loan terms
     */
    function _warpMidWindow(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal {
        /* Read the origination and the first deadline */
        (,, uint64 origination,) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(terms));
        uint64 deadline = ILoanRouterV2(address(loanRouter)).deadlines(terms)[0];

        /* Warp halfway between them */
        vm.warp(origination + (deadline - origination) / 2);
    }

    /**
     * @notice Sum the tranche amounts
     * @param terms Loan terms
     * @return principal Total principal
     */
    function _principal(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal pure returns (uint256 principal) {
        for (uint256 i; i < terms.trancheSpecs.length; i++) {
            principal += terms.trancheSpecs[i].amount;
        }
    }

    /**
     * @notice Check that StakedUSDai has no loan router pending balance, accrued interest or accrual rate
     */
    function _assertNoLoanState() internal view {
        /* Read the loan router totals */
        (uint256 totalPending, uint256 accrued) = stakedUsdai.loanRouterBalances();

        /* No pending balance is left */
        assertEq(totalPending, 0, "total pending");

        /* No accrued interest is left */
        assertEq(accrued, 0, "accrued interest left");

        /* No accrual rate is left */
        assertEq(stakedUsdai.accrualRate(), 0, "total accrual rate");
    }
}
