// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

import {IUSDai} from "../interfaces/IUSDai.sol";

import {IEscrowTimelock} from "@usdai-loan-router-contracts/interfaces/IEscrowTimelock.sol";
import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {ILoanRouterPositionManager} from "../interfaces/ILoanRouterPositionManager.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {LoanRouterPositionManager} from "./LoanRouterPositionManager.sol";
import {StakedUSDaiStorage} from "../StakedUSDaiStorage.sol";
import {PositionManager} from "./PositionManager.sol";

/**
 * @title Loan Router Position Manager Logic
 * @author USD.AI Foundation
 */
library LoanRouterPositionManagerLogic {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Fixed point scale
     */
    uint256 private constant FIXED_POINT_SCALE = 1e18;

    /**
     * @notice Basis points scale
     */
    uint256 private constant BASIS_POINTS_SCALE = 10_000;

    /*------------------------------------------------------------------------*/
    /* Errors */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Invalid caller
     */
    error InvalidCaller();

    /**
     * @notice Invalid lender
     */
    error InvalidLender();

    /**
     * @notice Duplicate origination
     */
    error DuplicateOrigination();

    /**
     * @notice Duplicate deposit
     */
    error DuplicateDeposit();

    /**
     * @notice Loan not found
     */
    error LoanNotFound();

    /**
     * @notice Invalid currency token
     */
    error InvalidCurrencyToken();

    /*------------------------------------------------------------------------*/
    /* Internal helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Validate hook context
     * @param loanTerms Loan terms
     * @param trancheIndex Tranche index
     * @param loanRouter Loan router
     */
    function _validateHookContext(
        ILoanRouterV2.LoanTermsV2 calldata loanTerms,
        uint8 trancheIndex,
        address loanRouter
    ) internal view {
        /* Validate caller is loan router */
        if (msg.sender != loanRouter) revert InvalidCaller();

        /* Validate loan terms */
        if (loanTerms.trancheSpecs[trancheIndex].lender != address(this)) revert InvalidLender();
    }

    /**
     * @notice Update accrued interest and timestamp
     * @param accrual Accrual
     * @param oldAccrualRate Old accrual rate
     * @param timestamp Timestamp
     * @param lastRepaymentTimestamp Last repayment timestamp
     */
    function _accrue(
        LoanRouterPositionManager.Accrual storage accrual,
        uint256 oldAccrualRate,
        uint64 timestamp,
        uint64 lastRepaymentTimestamp
    ) internal {
        /* Accrue scaled interest */
        accrual.accrued = accrual.accrued + accrual.rate * (block.timestamp - accrual.timestamp)
            - (oldAccrualRate * (timestamp - lastRepaymentTimestamp));

        /* Update timestamp */
        accrual.timestamp = uint64(block.timestamp);
    }

    /**
     * @notice Handle escrow interest accrued
     * @param depositsStorage Deposits storage
     * @param usdai USDai
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     * @param interest Interest amount
     */
    function _escrowInterestAccrued(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        address usdai,
        uint256 adminFeeRate,
        address adminFeeRecipient,
        uint256 interest
    ) internal {
        /* Do nothing if interest is 0 */
        if (interest == 0) return;

        /* Compute admin fee amount */
        uint256 adminFee = interest * adminFeeRate / BASIS_POINTS_SCALE;

        /* Update deposit balance with interest amount minus admin fee */
        depositsStorage.balance += interest - adminFee;

        /* Transfer admin fee to recipient */
        if (adminFee != 0) IUSDai(usdai).transfer(adminFeeRecipient, adminFee);
    }

    /*------------------------------------------------------------------------*/
    /* Getter */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Get loan router balances
     * @param loansStorage Loans storage
     * @param usdai USDai
     * @return Pending loan balance
     * @return Accrued loan interest balance
     */
    function loanRouterBalances(
        LoanRouterPositionManager.Loans storage loansStorage,
        address usdai
    ) external view returns (uint256, uint256) {
        /* Get USDai accrual */
        LoanRouterPositionManager.Accrual storage accrual = loansStorage.interestAccruals[usdai];

        /* Compute unscaled accrued interest */
        uint256 accrued = (accrual.accrued + accrual.rate * (block.timestamp - accrual.timestamp)) / FIXED_POINT_SCALE;

        /* Return loan router balance */
        return (loansStorage.pendingBalances[usdai], accrued);
    }

    /*------------------------------------------------------------------------*/
    /* Hook Logic */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Handle deposit timelock withdrawn hook
     * @param depositsStorage Deposits storage
     * @param depositTimelock Deposit timelock
     * @param refundedAmount Refunded amount
     */
    function depositWithdrawn(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        address depositTimelock,
        uint256 refundedAmount
    ) external {
        /* Validate caller is deposit timelock */
        if (msg.sender != depositTimelock) revert InvalidCaller();

        /* Do nothing if amount is 0 */
        if (refundedAmount == 0) return;

        /* Update deposit balance with refunded amount */
        depositsStorage.balance += refundedAmount;
    }

    /**
     * @notice Handle loan originated hook
     * @param depositTimelockStorage Deposit timelock storage
     * @param loansStorage Loans storage
     * @param loanTerms Loan terms
     * @param loanTermsHash Loan terms hash
     * @param trancheIndex Tranche index
     * @param rate Per-second interest rate of the tranche (1e18-scaled)
     * @param usdai USDai
     * @param loanRouter Loan router
     */
    function loanOriginated(
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        LoanRouterPositionManager.Loans storage loansStorage,
        ILoanRouterV2.LoanTermsV2 calldata loanTerms,
        bytes32 loanTermsHash,
        uint8 trancheIndex,
        uint256 rate,
        address usdai,
        address loanRouter
    ) external {
        /* Validate hook context */
        _validateHookContext(loanTerms, trancheIndex, loanRouter);

        /* Validate USDai */
        if (loanTerms.currencyToken != usdai) revert InvalidCurrencyToken();

        /* Subtract deposited USDai amount from deposit timelock balance */
        depositTimelockStorage.balance -= depositTimelockStorage.amounts[loanTermsHash];

        /* Delete deposit timelock amount for loan terms hash */
        delete depositTimelockStorage.amounts[loanTermsHash];

        /* Compute scaled accrual rate */
        uint256 accrualRate = rate * loanTerms.trancheSpecs[trancheIndex].amount;

        /* Validate loan not already tracked */
        if (loansStorage.loan[loanTermsHash].lastRepaymentTimestamp != 0) revert DuplicateOrigination();

        /* Update loan in loans storage */
        loansStorage.loan[loanTermsHash] = LoanRouterPositionManager.Loan(
            accrualRate, loanTerms.trancheSpecs[trancheIndex].amount, uint64(block.timestamp), 0
        );

        /* Add loan balance to currency token balances storage */
        loansStorage.pendingBalances[loanTerms.currencyToken] += loanTerms.trancheSpecs[trancheIndex].amount;

        /* Get interest accrual */
        LoanRouterPositionManager.Accrual storage accrual = loansStorage.interestAccruals[loanTerms.currencyToken];

        /* Update accrued interest and timestamp */
        _accrue(accrual, 0, 0, 0);

        /* Update scaled accrual rate */
        accrual.rate += accrualRate;
    }

    /**
     * @notice Handle loan repayment hook
     * @param depositsStorage Deposits storage
     * @param loansStorage Loans storage
     * @param loanTerms Loan terms
     * @param loanTermsHash Loan terms hash
     * @param trancheIndex Tranche index
     * @param loanBalance Loan balance
     * @param principal Principal amount
     * @param interest Interest amount
     * @param rate Per-second interest rate of the tranche (1e18-scaled)
     * @param loanRouter Loan router
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     */
    function loanRepayment(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.Loans storage loansStorage,
        ILoanRouterV2.LoanTermsV2 calldata loanTerms,
        bytes32 loanTermsHash,
        uint8 trancheIndex,
        uint256 loanBalance,
        uint256 principal,
        uint256 interest,
        uint256 rate,
        address loanRouter,
        uint256 adminFeeRate,
        address adminFeeRecipient
    ) external {
        /* Validate hook context */
        _validateHookContext(loanTerms, trancheIndex, loanRouter);

        /* Get loan */
        LoanRouterPositionManager.Loan storage loan = loansStorage.loan[loanTermsHash];

        /* Compute admin fee amount */
        uint256 adminFee = interest * adminFeeRate / BASIS_POINTS_SCALE;

        /* Compute pending balance reduction, adjusted for rounding losses and rounding gains */
        uint256 pendingBalanceReduction =
            loanBalance == 0 ? loan.pendingBalance : Math.min(loan.pendingBalance, principal);

        /* Update deposit balance */
        depositsStorage.balance += principal + interest - adminFee;

        /* Update total pending loan balances */
        loansStorage.pendingBalances[loanTerms.currencyToken] -= pendingBalanceReduction;

        /* Compute new loan balance */
        uint256 newLoanBalance = loan.pendingBalance - pendingBalanceReduction;

        /* Compute scaled new accrual rate */
        uint256 newAccrualRate = rate * newLoanBalance;

        /* Get interest accrual */
        LoanRouterPositionManager.Accrual storage accrual = loansStorage.interestAccruals[loanTerms.currencyToken];

        /* Update accrued interest and timestamp */
        _accrue(accrual, loan.accrualRate, uint64(block.timestamp), loan.lastRepaymentTimestamp);

        /* Update scaled accrual rate */
        accrual.rate = accrual.rate + newAccrualRate - loan.accrualRate;

        /* Delete loan if fully repaid */
        if (loanBalance == 0) {
            delete loansStorage.loan[loanTermsHash];
        } else {
            /* Update loan */
            loan.accrualRate = newAccrualRate;
            loan.pendingBalance = newLoanBalance;
            loan.lastRepaymentTimestamp = uint64(block.timestamp);
        }

        /* Transfer admin fee to recipient */
        if (adminFee != 0) IUSDai(loanTerms.currencyToken).transfer(adminFeeRecipient, adminFee);
    }

    /**
     * @notice Handle loan refinanced hook
     * @param depositsStorage Deposits storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param loansStorage Loans storage
     * @param oldLoanTerms Old loan terms
     * @param newLoanTerms New loan terms
     * @param oldLoanTermsHash Old loan terms hash
     * @param newLoanTermsHash New loan terms hash
     * @param trancheIndex Tranche index
     * @param cashOut Cash out amount
     * @param cashIn Cash in amount
     * @param rate Per-second interest rate of the tranche (1e18-scaled) in the new loan, or zero when the new loan
     * terms have no tranche at this index
     * @param loanRouter Loan router
     */
    function loanRefinanced(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        LoanRouterPositionManager.Loans storage loansStorage,
        ILoanRouterV2.LoanTermsV2 calldata oldLoanTerms,
        ILoanRouterV2.LoanTermsV2 calldata newLoanTerms,
        bytes32 oldLoanTermsHash,
        bytes32 newLoanTermsHash,
        uint8 trancheIndex,
        uint256 cashOut,
        uint256 cashIn,
        uint256 rate,
        address loanRouter
    ) external {
        /* Validate hook context for the old loan terms */
        _validateHookContext(oldLoanTerms, trancheIndex, loanRouter);

        /* Check if the new loan terms dropped this contract as the tranche lender */
        bool isTrancheRemoved = trancheIndex >= newLoanTerms.trancheSpecs.length
            || newLoanTerms.trancheSpecs[trancheIndex].lender != address(this);

        /* Get loans */
        LoanRouterPositionManager.Loan memory oldLoan = loansStorage.loan[oldLoanTermsHash];
        LoanRouterPositionManager.Loan storage newLoan = loansStorage.loan[newLoanTermsHash];

        /* Revert if old loan is not tracked by this position manager */
        if (oldLoan.lastRepaymentTimestamp == 0) revert LoanNotFound();

        /* Revert if new loan is already tracked by this position manager */
        if (!isTrancheRemoved && newLoan.lastRepaymentTimestamp != 0) revert DuplicateOrigination();

        /* Revert if old and new loan currency tokens are different */
        if (oldLoanTerms.currencyToken != newLoanTerms.currencyToken) revert InvalidCurrencyToken();

        /* If deposit timelock amount exists, subtract deposited USDai amount from deposit timelock balance */
        if (depositTimelockStorage.amounts[newLoanTermsHash] != 0) {
            depositTimelockStorage.balance -= depositTimelockStorage.amounts[newLoanTermsHash];

            /* Delete deposit timelock amount for loan terms hash */
            delete depositTimelockStorage.amounts[newLoanTermsHash];
        }

        /* Get currency accrual state */
        LoanRouterPositionManager.Accrual storage currencyAccrual =
            loansStorage.interestAccruals[oldLoanTerms.currencyToken];

        /* Update accrued interest and remove old loan's past interest */
        _accrue(currencyAccrual, oldLoan.accrualRate, uint64(block.timestamp), oldLoan.lastRepaymentTimestamp);

        /* Remove old accrual rate from currency pool */
        currencyAccrual.rate -= oldLoan.accrualRate;

        /* Delete old loan entry */
        delete loansStorage.loan[oldLoanTermsHash];

        /* Credit the cash-in principal to the deposit balance */
        depositsStorage.balance += cashIn;

        /* Close out the tranche if the new loan terms removed it */
        if (isTrancheRemoved) {
            /* Remove the old pending balance from the total pending loan balance */
            loansStorage.pendingBalances[oldLoanTerms.currencyToken] -= oldLoan.pendingBalance;

            /* Skip the new loan entry since the tranche is paid out */
            return;
        }

        /* Update total pending loan balance by the notional delta */
        loansStorage.pendingBalances[oldLoanTerms.currencyToken] =
            loansStorage.pendingBalances[oldLoanTerms.currencyToken] + cashOut - cashIn;

        /* Compute new pending balance */
        uint256 newPendingBalance = oldLoan.pendingBalance + cashOut - cashIn;

        /* Compute new accrual rate on the outstanding balance */
        uint256 newAccrualRate = rate * newPendingBalance;

        /* Add new accrual rate to currency pool */
        currencyAccrual.rate += newAccrualRate;

        /* Create loan entry carrying the outstanding balance forward */
        loansStorage.loan[newLoanTermsHash] = LoanRouterPositionManager.Loan({
            accrualRate: newAccrualRate,
            pendingBalance: newPendingBalance,
            lastRepaymentTimestamp: uint64(block.timestamp),
            liquidationTimestamp: 0
        });
    }

    /**
     * @notice Handle loan resold hook
     * @dev Book the sold share as cash and keep accruing the new loan from the
     * last repayment. A full sale closes the entry. NAV moves only by the
     * timing difference of an early or late last repayment, the same as at a
     * normal repayment.
     * @param depositsStorage Deposits storage
     * @param loansStorage Loans storage
     * @param oldLoanTerms Old loan terms
     * @param newLoanTerms New loan terms
     * @param oldLoanTermsHash Old loan terms hash
     * @param newLoanTermsHash New loan terms hash
     * @param trancheIndex Tranche index, the same in old and new loan terms
     * @param principal Par paid for the sold share
     * @param interest Accrued interest paid for the sold share
     * @param rate Per-second interest rate of the tranche (1e18-scaled) in the new loan
     * @param loanRouter Loan router
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     */
    function loanResold(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.Loans storage loansStorage,
        ILoanRouterV2.LoanTermsV2 calldata oldLoanTerms,
        ILoanRouterV2.LoanTermsV2 calldata newLoanTerms,
        bytes32 oldLoanTermsHash,
        bytes32 newLoanTermsHash,
        uint8 trancheIndex,
        uint256 principal,
        uint256 interest,
        uint256 rate,
        address loanRouter,
        uint256 adminFeeRate,
        address adminFeeRecipient
    ) external {
        /* Validate hook context for the old loan terms */
        _validateHookContext(oldLoanTerms, trancheIndex, loanRouter);

        /* A full sale gives the whole tranche to the buyer */
        bool fullSale = newLoanTerms.trancheSpecs[trancheIndex].lender != address(this);

        /* Get old loan */
        LoanRouterPositionManager.Loan memory oldLoan = loansStorage.loan[oldLoanTermsHash];

        /* Revert if old loan is not tracked by this position manager */
        if (oldLoan.lastRepaymentTimestamp == 0) revert LoanNotFound();

        /* Revert if new loan is already tracked by this position manager */
        if (loansStorage.loan[newLoanTermsHash].lastRepaymentTimestamp != 0) revert DuplicateOrigination();

        /* Get currency accrual state */
        LoanRouterPositionManager.Accrual storage currencyAccrual =
            loansStorage.interestAccruals[oldLoanTerms.currencyToken];

        /* Update accrued interest and remove old loan's past interest */
        _accrue(currencyAccrual, oldLoan.accrualRate, uint64(block.timestamp), oldLoan.lastRepaymentTimestamp);

        /* Remove old accrual rate from currency pool */
        currencyAccrual.rate -= oldLoan.accrualRate;

        /* Delete old loan entry */
        delete loansStorage.loan[oldLoanTermsHash];

        /* Compute admin fee amount on the interest */
        uint256 adminFee = interest * adminFeeRate / BASIS_POINTS_SCALE;

        /* Credit the sale proceeds less the admin fee to the deposit balance */
        depositsStorage.balance += principal + interest - adminFee;

        /* Compute the sold share of the pending balance, adjusted for rounding, or all of it on a full sale */
        uint256 soldPendingBalance = fullSale ? oldLoan.pendingBalance : Math.min(oldLoan.pendingBalance, principal);

        /* Remove the sold share from the total pending loan balance */
        loansStorage.pendingBalances[oldLoanTerms.currencyToken] -= soldPendingBalance;

        /* Only a partial sale keeps a share */
        if (!fullSale) {
            /* Compute new pending balance */
            uint256 newPendingBalance = oldLoan.pendingBalance - soldPendingBalance;

            /* Compute new accrual rate at the new tranche rate */
            uint256 newAccrualRate = rate * newPendingBalance;

            /* Add new accrual rate to currency pool */
            currencyAccrual.rate += newAccrualRate;

            /* Add back the new loan interest since the last repayment */
            currencyAccrual.accrued += newAccrualRate * (block.timestamp - oldLoan.lastRepaymentTimestamp);

            /* Create loan entry for the new loan, keeping its accrual clock */
            loansStorage.loan[newLoanTermsHash] = LoanRouterPositionManager.Loan({
                accrualRate: newAccrualRate,
                pendingBalance: newPendingBalance,
                lastRepaymentTimestamp: oldLoan.lastRepaymentTimestamp,
                liquidationTimestamp: 0
            });
        }

        /* Transfer admin fee to recipient */
        if (adminFee != 0) IUSDai(oldLoanTerms.currencyToken).transfer(adminFeeRecipient, adminFee);
    }

    /**
     * @notice Handle loan fee paid hook
     * @param depositsStorage Deposits storage
     * @param loanTerms Loan terms
     * @param fee Fee paid
     * @param usdai USDai
     * @param loanRouter Loan router
     */
    function loanFeePaid(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        ILoanRouterV2.LoanTermsV2 calldata loanTerms,
        bytes32,
        uint8,
        uint256 fee,
        address usdai,
        address loanRouter
    ) external {
        /* Validate caller is loan router */
        if (msg.sender != loanRouter) revert InvalidCaller();

        /* Validate loan currency token is USDai */
        if (loanTerms.currencyToken != usdai) revert InvalidCurrencyToken();

        /* Update deposit balance */
        depositsStorage.balance += fee;
    }

    /**
     * @notice Handle loan liquidated hook
     * @param loansStorage Loans storage
     * @param loanTerms Loan terms
     * @param loanTermsHash Loan terms hash
     * @param trancheIndex Tranche index
     * @param loanRouter Loan router
     */
    function loanLiquidated(
        LoanRouterPositionManager.Loans storage loansStorage,
        ILoanRouterV2.LoanTermsV2 calldata loanTerms,
        bytes32 loanTermsHash,
        uint8 trancheIndex,
        address loanRouter
    ) external {
        /* Validate hook context */
        _validateHookContext(loanTerms, trancheIndex, loanRouter);

        /* Get loan */
        LoanRouterPositionManager.Loan storage loan = loansStorage.loan[loanTermsHash];

        /* Get interest accrual */
        LoanRouterPositionManager.Accrual storage accrual = loansStorage.interestAccruals[loanTerms.currencyToken];

        /* Update accrued interest and timestamp */
        _accrue(accrual, 0, 0, 0);

        /* Update scaled accrual rate */
        accrual.rate -= loan.accrualRate;

        /* Update liquidation timestamp */
        loan.liquidationTimestamp = uint64(block.timestamp);
    }

    /**
     * @notice Handle loan collateral liquidated hook
     * @param depositsStorage Deposits storage
     * @param loansStorage Loans storage
     * @param loanTerms Loan terms
     * @param loanTermsHash Loan terms hash
     * @param trancheIndex Tranche index
     * @param principal Principal amount
     * @param interest Interest amount
     * @param loanRouter Loan router
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     */
    function loanCollateralLiquidated(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.Loans storage loansStorage,
        ILoanRouterV2.LoanTermsV2 calldata loanTerms,
        bytes32 loanTermsHash,
        uint8 trancheIndex,
        uint256 principal,
        uint256 interest,
        address loanRouter,
        uint256 adminFeeRate,
        address adminFeeRecipient
    ) external {
        /* Validate hook context */
        _validateHookContext(loanTerms, trancheIndex, loanRouter);

        /* Get loan */
        LoanRouterPositionManager.Loan memory loan = loansStorage.loan[loanTermsHash];

        /* Compute admin fee amount */
        uint256 adminFee = interest * adminFeeRate / BASIS_POINTS_SCALE;

        /* Update deposit balance */
        depositsStorage.balance += principal + interest - adminFee;

        /* Subtract loan balance from pending balances storage */
        loansStorage.pendingBalances[loanTerms.currencyToken] -= loan.pendingBalance;

        /* Get interest accrual */
        LoanRouterPositionManager.Accrual storage accrual = loansStorage.interestAccruals[loanTerms.currencyToken];

        /* Update accrued interest and timestamp */
        _accrue(accrual, loan.accrualRate, loan.liquidationTimestamp, loan.lastRepaymentTimestamp);

        /* Delete loan */
        delete loansStorage.loan[loanTermsHash];

        /* Transfer admin fee to recipient */
        if (adminFee != 0) IUSDai(loanTerms.currencyToken).transfer(adminFeeRecipient, adminFee);
    }

    /**
     * @notice Handle escrow withdrawn hook
     * @param depositsStorage Deposits storage
     * @param usdai USDai
     * @param escrowTimelock Escrow timelock
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     * @param loanTermsHash Loan terms hash
     * @param interest Interest amount
     */
    function escrowWithdrawn(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        address usdai,
        address escrowTimelock,
        uint256 adminFeeRate,
        address adminFeeRecipient,
        bytes32 loanTermsHash,
        uint256 interest
    ) external {
        /* Validate caller is escrow timelock */
        if (msg.sender != escrowTimelock) revert InvalidCaller();

        /* Handle interest accrued */
        _escrowInterestAccrued(depositsStorage, usdai, adminFeeRate, adminFeeRecipient, interest);

        /* Emit LoanEscrowTimelockWithdrawn */
        emit ILoanRouterPositionManager.LoanEscrowTimelockWithdrawn(loanTermsHash, interest);
    }

    /**
     * @notice Handle escrow interest repaid hook
     * @param depositsStorage Deposits storage
     * @param usdai USDai
     * @param escrowTimelock Escrow timelock
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     * @param loanTermsHash Loan terms hash
     * @param interest Interest amount
     */
    function escrowInterestRepaid(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        address usdai,
        address escrowTimelock,
        uint256 adminFeeRate,
        address adminFeeRecipient,
        bytes32 loanTermsHash,
        uint256 interest
    ) external {
        /* Validate caller is escrow timelock */
        if (msg.sender != escrowTimelock) revert InvalidCaller();

        /* Handle interest accrued */
        _escrowInterestAccrued(depositsStorage, usdai, adminFeeRate, adminFeeRecipient, interest);

        /* Emit LoanEscrowTimelockInterestRepaid */
        emit ILoanRouterPositionManager.LoanEscrowTimelockInterestRepaid(loanTermsHash, interest);
    }

    /**
     * @notice Handle escrow principal repaid hook
     * @param depositsStorage Deposits storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param usdai USDai
     * @param escrowTimelock Escrow timelock
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     * @param oldLoanTermsHash Old loan terms hash
     * @param newLoanTermsHash New loan terms hash of the remaining deposit
     * @param amount Repaid principal amount
     * @param interest Interest amount
     */
    function escrowPrincipalRepaid(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        address usdai,
        address escrowTimelock,
        uint256 adminFeeRate,
        address adminFeeRecipient,
        bytes32 oldLoanTermsHash,
        bytes32 newLoanTermsHash,
        uint256 amount,
        uint256 interest
    ) external {
        /* Validate caller is escrow timelock */
        if (msg.sender != escrowTimelock) revert InvalidCaller();

        /* Validate new loan terms hash has no deposit */
        if (depositTimelockStorage.amounts[newLoanTermsHash] != 0) revert DuplicateDeposit();

        /* Move remaining amount to new loan terms hash */
        depositTimelockStorage.amounts[newLoanTermsHash] = depositTimelockStorage.amounts[oldLoanTermsHash] - amount;

        /* Delete deposit timelock amount for old loan terms hash */
        delete depositTimelockStorage.amounts[oldLoanTermsHash];

        /* Update deposit timelock balance */
        depositTimelockStorage.balance -= amount;

        /* Update deposit balance */
        depositsStorage.balance += amount;

        /* Handle interest accrued */
        _escrowInterestAccrued(depositsStorage, usdai, adminFeeRate, adminFeeRecipient, interest);

        /* Emit LoanEscrowTimelockPrincipalRepaid */
        emit ILoanRouterPositionManager.LoanEscrowTimelockPrincipalRepaid(
            oldLoanTermsHash, newLoanTermsHash, amount, interest
        );
    }

    /*------------------------------------------------------------------------*/
    /* Timelock Logic */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Deposit funds
     * @param depositsStorage Deposits storage
     * @param redemptionStateStorage Redemption state storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param usdai USDai
     * @param usdaiAmount USDai amount
     * @param loanTermsHash Loan terms hash
     * @param timelock Timelock
     */
    function _depositFunds(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        StakedUSDaiStorage.RedemptionState storage redemptionStateStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        address usdai,
        uint256 usdaiAmount,
        bytes32 loanTermsHash,
        address timelock
    ) internal {
        /* Get USDai balance */
        uint256 usdaiBalance = depositsStorage.balance - redemptionStateStorage.balance;

        /* Validate USDai balance */
        if (usdaiAmount > usdaiBalance) revert PositionManager.InsufficientBalance();

        /* Validate not already deposited */
        if (depositTimelockStorage.amounts[loanTermsHash] != 0) revert DuplicateDeposit();

        /* Update deposit balance */
        depositsStorage.balance -= usdaiAmount;

        /* Update deposit timelock balance and amounts */
        depositTimelockStorage.balance += usdaiAmount;
        depositTimelockStorage.amounts[loanTermsHash] = usdaiAmount;

        /* Approve USDai */
        IERC20(usdai).approve(timelock, usdaiAmount);
    }

    /**
     * @notice Withdraw funds
     * @param depositsStorage Deposits storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param loanTermsHash Loan terms hash
     * @return USDai amount
     */
    function _withdrawFunds(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        bytes32 loanTermsHash
    ) internal returns (uint256) {
        /* Get USDai amount */
        uint256 usdaiAmount = depositTimelockStorage.amounts[loanTermsHash];

        /* Update deposit timelock balance */
        depositTimelockStorage.balance -= usdaiAmount;

        /* Delete deposit timelock amount for loan terms hash */
        delete depositTimelockStorage.amounts[loanTermsHash];

        /* Update deposit balance */
        depositsStorage.balance += usdaiAmount;

        /* Return USDai amount */
        return usdaiAmount;
    }

    /**
     * @notice Deposit funds into escrow timelock
     * @param depositsStorage Deposits storage
     * @param redemptionStateStorage Redemption state storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param usdai USDai
     * @param escrowTimelock Escrow timelock
     * @param loanRouter Loan router
     * @param loanTermsHash Loan terms hash
     * @param usdaiAmount USDai amount
     * @param interestRate Interest rate
     */
    function depositEscrowTimelock(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        StakedUSDaiStorage.RedemptionState storage redemptionStateStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        address usdai,
        address escrowTimelock,
        address loanRouter,
        bytes32 loanTermsHash,
        uint256 usdaiAmount,
        uint256 interestRate
    ) external {
        /* Handle deposit accounting and approval */
        _depositFunds(
            depositsStorage,
            redemptionStateStorage,
            depositTimelockStorage,
            usdai,
            usdaiAmount,
            loanTermsHash,
            escrowTimelock
        );

        /* Deposit funds against the V2 router */
        IEscrowTimelock(escrowTimelock).deposit(loanRouter, loanTermsHash, usdai, usdaiAmount, interestRate);

        /* Emit LoanEscrowTimelockDeposited */
        emit ILoanRouterPositionManager.LoanEscrowTimelockDeposited(loanTermsHash, usdaiAmount, interestRate);
    }

    /**
     * @notice Deposit funds into deposit timelock
     * @param depositsStorage Deposits storage
     * @param redemptionStateStorage Redemption state storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param usdai USDai
     * @param depositTimelock Deposit timelock
     * @param loanRouter Loan router
     * @param loanTermsHash Loan terms hash
     * @param usdaiAmount USDai amount
     * @param expiration Expiration timestamp
     */
    function depositDepositTimelock(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        StakedUSDaiStorage.RedemptionState storage redemptionStateStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        address usdai,
        address depositTimelock,
        address loanRouter,
        bytes32 loanTermsHash,
        uint256 usdaiAmount,
        uint64 expiration
    ) external {
        /* Handle deposit accounting and approval */
        _depositFunds(
            depositsStorage,
            redemptionStateStorage,
            depositTimelockStorage,
            usdai,
            usdaiAmount,
            loanTermsHash,
            depositTimelock
        );

        /* Deposit funds against the V2 router */
        IDepositTimelock(depositTimelock).deposit(loanRouter, loanTermsHash, usdai, usdaiAmount, expiration);

        /* Emit LoanDepositTimelockDeposited */
        emit ILoanRouterPositionManager.LoanDepositTimelockDeposited(loanTermsHash, usdaiAmount, expiration);
    }

    /**
     * @notice Cancel escrow timelock deposit
     * @param depositsStorage Deposits storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param usdai USDai
     * @param escrowTimelock Escrow timelock
     * @param loanRouter Loan router
     * @param adminFeeRate Admin fee rate
     * @param adminFeeRecipient Admin fee recipient
     * @param loanTermsHash Loan terms hash
     */
    function cancelEscrowTimelock(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        address usdai,
        address escrowTimelock,
        address loanRouter,
        uint256 adminFeeRate,
        address adminFeeRecipient,
        bytes32 loanTermsHash
    ) external {
        /* Handle withdraw accounting */
        uint256 usdaiAmount = _withdrawFunds(depositsStorage, depositTimelockStorage, loanTermsHash);

        /* Cancel deposit */
        (uint256 depositAmount, uint256 interestAmount) =
            IEscrowTimelock(escrowTimelock).cancel(loanRouter, loanTermsHash);
        if (depositAmount != usdaiAmount) revert ILoanRouterPositionManager.InvalidTimelockCancellation();

        /* Handle interest accrued */
        _escrowInterestAccrued(depositsStorage, usdai, adminFeeRate, adminFeeRecipient, interestAmount);

        /* Emit LoanEscrowTimelockCancelled */
        emit ILoanRouterPositionManager.LoanEscrowTimelockCancelled(loanTermsHash, usdaiAmount, interestAmount);
    }

    /**
     * @notice Cancel deposit timelock deposit
     * @param depositsStorage Deposits storage
     * @param depositTimelockStorage Deposit timelock storage
     * @param depositTimelock Deposit timelock
     * @param loanRouter Loan router
     * @param loanTermsHash Loan terms hash
     */
    function cancelDepositTimelock(
        StakedUSDaiStorage.Deposits storage depositsStorage,
        LoanRouterPositionManager.DepositTimelock storage depositTimelockStorage,
        address depositTimelock,
        address loanRouter,
        bytes32 loanTermsHash
    ) external {
        /* Handle withdraw accounting */
        uint256 usdaiAmount = _withdrawFunds(depositsStorage, depositTimelockStorage, loanTermsHash);

        /* Cancel deposit */
        if (IDepositTimelock(depositTimelock).cancel(loanRouter, loanTermsHash) != usdaiAmount) {
            revert ILoanRouterPositionManager.InvalidTimelockCancellation();
        }

        /* Emit LoanDepositTimelockCancelled */
        emit ILoanRouterPositionManager.LoanDepositTimelockCancelled(loanTermsHash, usdaiAmount);
    }

    /**
     * @notice Donate USDai to the vault
     * @param depositsStorage Deposits storage
     * @param usdai USDai
     * @param usdaiAmount USDai amount
     */
    function donate(StakedUSDaiStorage.Deposits storage depositsStorage, address usdai, uint256 usdaiAmount) external {
        /* Update deposit balance */
        depositsStorage.balance += usdaiAmount;

        /* Transfer USDai from donor to the vault */
        IERC20(usdai).transferFrom(msg.sender, address(this), usdaiAmount);

        /* Emit Donated */
        emit ILoanRouterPositionManager.Donated(msg.sender, usdaiAmount);
    }
}
