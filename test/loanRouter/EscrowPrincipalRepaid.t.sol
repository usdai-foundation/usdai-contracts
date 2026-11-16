// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {IEscrowTimelock} from "@usdai-loan-router-contracts/interfaces/IEscrowTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {ILoanRouterPositionManager} from "src/interfaces/ILoanRouterPositionManager.sol";
import {LoanRouterPositionManagerLogic} from "src/positionManagers/LoanRouterPositionManagerLogic.sol";

import {BaseLoanRouterTest} from "./Base.t.sol";

contract EscrowPrincipalRepaidTest is BaseLoanRouterTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    bytes32 internal constant OLD_HASH = keccak256("escrow-principal-repaid-old-loan");
    bytes32 internal constant NEW_HASH = keccak256("escrow-principal-repaid-new-loan");
    uint256 internal constant DEPOSIT_AMOUNT = 100_000 ether;
    uint256 internal constant REPAID_AMOUNT = 95_000 ether;
    uint256 internal constant REMAINING_AMOUNT = 5000 ether;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public virtual override {
        /* Deploy the full local stack and seed StakedUSDai */
        super.setUp();

        /* Deploy the fee and interest rate models */
        feeModel = _deployAbsoluteFeeModel();

        rateModel = _deploySimpleInterestRateModel();
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    function _depositEscrow() internal {
        /* Deposit sUSDai escrow funds under the old loan terms hash */
        vm.prank(users.manager);
        stakedUsdai.depositLoanEscrowTimelock(OLD_HASH, DEPOSIT_AMOUNT, RATE_10_PCT);
    }

    function _repayPrincipal(
        bytes32 newHash
    ) internal returns (uint256 interest) {
        /* Repay part of the old escrow deposit principal as escrow admin */
        vm.prank(users.admin);
        (, interest) = escrowTimelock.repayPrincipal(address(loanRouter), OLD_HASH, newHash, REPAID_AMOUNT);
    }

    function _adminFee(
        uint256 interest
    ) internal pure returns (uint256) {
        return interest * LOAN_ROUTER_ADMIN_FEE_RATE / BASIS_POINTS_SCALE;
    }

    /*------------------------------------------------------------------------*/
    /* Test: onEscrowPrincipalRepaid accounting */
    /*------------------------------------------------------------------------*/

    function test__EscrowPrincipalRepaid_MovesPrincipalAndBooksInterest() public {
        /* Deposit escrow funds and let interest accrue */
        _depositEscrow();

        warp(30 days);

        /* Compute expected interest and admin fee */
        uint256 expectedInterest = calculateExpectedInterest(DEPOSIT_AMOUNT, RATE_10_PCT, 30 days);

        uint256 expectedAdminFee = _adminFee(expectedInterest);

        /* Record balances and nav */
        (uint256 depositBalanceBefore,) = stakedUsdai.balances();

        uint256 adminFeeBalanceBefore = IERC20(address(usdai)).balanceOf(users.adminFeeRecipient);

        uint256 navBefore = stakedUsdai.nav();

        /* Expect the principal repaid event */
        vm.expectEmit(true, true, false, true, address(stakedUsdai));
        emit ILoanRouterPositionManager.LoanEscrowTimelockPrincipalRepaid(
            OLD_HASH, NEW_HASH, REPAID_AMOUNT, expectedInterest
        );

        /* Repay escrow deposit principal */
        uint256 interest = _repayPrincipal(NEW_HASH);

        /* Check repaid interest */
        assertEq(interest, expectedInterest, "repaid interest");

        /* Check only the remaining amount stays in the deposit timelock balance */
        assertEq(stakedUsdai.depositTimelockBalance(), REMAINING_AMOUNT, "deposit timelock balance");

        /* Check deposit balance gains the returned principal and the net interest */
        (uint256 depositBalanceAfter,) = stakedUsdai.balances();

        assertEq(
            depositBalanceAfter - depositBalanceBefore,
            REPAID_AMOUNT + expectedInterest - expectedAdminFee,
            "deposit balance"
        );

        /* Check admin fee recipient receives the fee */
        assertEq(
            IERC20(address(usdai)).balanceOf(users.adminFeeRecipient) - adminFeeBalanceBefore,
            expectedAdminFee,
            "admin fee"
        );

        /* Check accrued escrow interest is cleared */
        assertEq(escrowTimelock.accrued(), 0, "accrued");

        /* Check nav does not change */
        assertApproxEqAbs(stakedUsdai.nav(), navBefore, 1, "nav");
    }

    function test__EscrowPrincipalRepaid_ZeroInterest_WhenRepaidImmediately() public {
        /* Deposit escrow funds */
        _depositEscrow();

        /* Record deposit balance and admin fee recipient balance */
        (uint256 depositBalanceBefore,) = stakedUsdai.balances();

        uint256 adminFeeBalanceBefore = IERC20(address(usdai)).balanceOf(users.adminFeeRecipient);

        /* Repay escrow deposit principal in the same block */
        uint256 interest = _repayPrincipal(NEW_HASH);

        /* Check no interest is paid */
        assertEq(interest, 0, "repaid interest");

        /* Check deposit balance gains only the returned principal */
        (uint256 depositBalanceAfter,) = stakedUsdai.balances();

        assertEq(depositBalanceAfter - depositBalanceBefore, REPAID_AMOUNT, "deposit balance");

        /* Check no admin fee is paid */
        assertEq(IERC20(address(usdai)).balanceOf(users.adminFeeRecipient), adminFeeBalanceBefore, "admin fee");
    }

    /*------------------------------------------------------------------------*/
    /* Test: after principal repaid */
    /*------------------------------------------------------------------------*/

    function test__EscrowPrincipalRepaid_CancelNewReturnsRemainder() public {
        /* Deposit escrow funds, let interest accrue, and repay principal */
        _depositEscrow();

        warp(30 days);

        _repayPrincipal(NEW_HASH);

        /* Let interest accrue on the remaining amount */
        warp(30 days);

        /* Compute expected interest on the remaining amount */
        uint256 expectedInterest = calculateExpectedInterest(REMAINING_AMOUNT, RATE_10_PCT, 30 days);

        /* Expect the cancel event for the remaining amount */
        vm.expectEmit(true, false, false, true, address(stakedUsdai));
        emit ILoanRouterPositionManager.LoanEscrowTimelockCancelled(NEW_HASH, REMAINING_AMOUNT, expectedInterest);

        /* Cancel the new escrow deposit */
        vm.prank(users.manager);
        stakedUsdai.cancelLoanEscrowTimelock(NEW_HASH);

        /* Check deposit timelock balance is cleared */
        assertEq(stakedUsdai.depositTimelockBalance(), 0, "deposit timelock balance");

        /* Check accrued escrow interest is cleared */
        assertEq(escrowTimelock.accrued(), 0, "accrued");
    }

    function test__EscrowPrincipalRepaid_RevertWhen_CancelOld() public {
        /* Deposit escrow funds and repay principal */
        _depositEscrow();

        _repayPrincipal(NEW_HASH);

        /* Expect revert because the old escrow deposit is gone */
        vm.expectRevert(IEscrowTimelock.InvalidDeposit.selector);

        /* Cancel the old escrow deposit */
        vm.prank(users.manager);
        stakedUsdai.cancelLoanEscrowTimelock(OLD_HASH);
    }

    function test__EscrowPrincipalRepaid_OriginateRemainderWithOffchainBuyer() public {
        /* Deposit escrow funds and let interest accrue */
        _depositEscrow();

        warp(30 days);

        /* Build new loan terms with sUSDai first and an offchain buyer second */
        ILoanRouterV2.LoanTermsV2 memory terms = createLoanTerms(DEPOSIT_AMOUNT, collateralTokenIds, address(usdai));

        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](2);

        trancheSpecs[0] =
            ILoanRouterV2.TrancheSpec({lender: address(stakedUsdai), amount: REMAINING_AMOUNT, rate: RATE_10_PCT});

        trancheSpecs[1] =
            ILoanRouterV2.TrancheSpec({lender: makeAddr("buyer"), amount: REPAID_AMOUNT, rate: RATE_10_PCT});

        terms.trancheSpecs = trancheSpecs;

        /* Point the fee and rate specs at real models */
        terms.feeSpecs[0].model = feeModel;

        terms.interestRateSpec.model = rateModel;

        terms.interestRateSpec.options = abi.encode(false, uint64(GRACE_PERIOD_DURATION), uint256(GRACE_PERIOD_RATE));

        /* Hash the new loan terms */
        bytes32 newHash = _loanHash(terms);

        /* Repay escrow deposit principal into the new loan terms hash */
        _repayPrincipal(newHash);

        /* Borrower escrows the collateral */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), newHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Build deposit infos with sUSDai escrow and the buyer offchain */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](2);

        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.EscrowTimelock, data: ""});

        depositInfos[1] = ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.Offchain, data: ""});

        /* Record nav before origination */
        uint256 navBefore = stakedUsdai.nav();

        /* Originate the new loan */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("ORIGINATOR_ROLE"), users.admin);

        vm.prank(users.admin);
        loanRouter.originate(terms, depositInfos, new bytes[](0));

        /* Check deposit timelock balance is cleared */
        assertEq(stakedUsdai.depositTimelockBalance(), 0, "deposit timelock balance");

        /* Check the remaining amount is now a pending loan balance */
        (uint256 pendingLoanBalance,) = stakedUsdai.loanRouterBalances();

        assertEq(pendingLoanBalance, REMAINING_AMOUNT, "pending loan balance");

        /* Check nav does not change */
        assertApproxEqAbs(stakedUsdai.nav(), navBefore, 1, "nav");
    }

    /*------------------------------------------------------------------------*/
    /* Test: onEscrowPrincipalRepaid reverts */
    /*------------------------------------------------------------------------*/

    function test__EscrowPrincipalRepaid_RevertWhen_NewHashHasDepositTimelockDeposit() public {
        /* Deposit escrow funds */
        _depositEscrow();

        /* Deposit sUSDai funds into the deposit timelock under the new hash */
        vm.prank(users.manager);
        stakedUsdai.depositLoanDepositTimelock(NEW_HASH, 1000 ether, uint64(block.timestamp + 7 days));

        /* Expect revert from the duplicate deposit check */
        vm.expectRevert(LoanRouterPositionManagerLogic.DuplicateDeposit.selector);

        /* Repay escrow deposit principal into the new hash */
        vm.prank(users.admin);
        escrowTimelock.repayPrincipal(address(loanRouter), OLD_HASH, NEW_HASH, REPAID_AMOUNT);
    }

    function test__OnEscrowPrincipalRepaid_RevertWhen_CallerNotEscrowTimelock() public {
        /* Deposit escrow funds */
        _depositEscrow();

        /* Expect revert from the caller check */
        vm.expectRevert(LoanRouterPositionManagerLogic.InvalidCaller.selector);

        /* Call the hook directly */
        vm.prank(users.normalUser1);
        stakedUsdai.onEscrowPrincipalRepaid(address(loanRouter), OLD_HASH, NEW_HASH, address(usdai), REPAID_AMOUNT, 0);
    }
}
