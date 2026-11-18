// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {IStakedUSDai} from "src/interfaces/IStakedUSDai.sol";

import {ResellBaseTest} from "./ResellBase.t.sol";

/**
 * @title Sell-down test
 * @author USD.AI Foundation
 *
 * @notice StakedUSDai funds a loan through the escrow timelock, then sells 95% or all of it to a buyer. A sale
 *         in escrow splits or cancels the escrow deposit, and the buyer funds offchain. A sale after escrow uses
 *         LoanRouterV2.resell() on a due date or in the middle of a window, at par or at a premium. A premium in
 *         escrow is paid offchain, so the escrow sale tests cover it at par. Each scenario checks that NAV does
 *         not move at the sale, that the next repayment works, and that liquidation is not blocked.
 */
contract SellDownTest is ResellBaseTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Escrow period before the loan converts */
    uint256 internal constant ESCROW_DURATION = 90 days;

    /* Time in escrow before an escrow sale, which is in the middle of the second month */
    uint256 internal constant ESCROW_SALE_DELAY = 44 days;

    /* Escrow rate (7% APR per second, 1e18 scaled) */
    uint256 internal constant ESCROW_RATE = RATE_10_PCT * 7 / 10;

    /* Premium rate to the insurance fund, 70% of a 1.0526% premium */
    uint256 internal constant INSURANCE_PREMIUM_RATE = 7_368_200_000_000_000;

    /* Premium rate to the parent, 30% of a 1.0526% premium */
    uint256 internal constant PARENT_PREMIUM_RATE = 3_157_800_000_000_000;

    /* Tolerance for rounding when a loan splits into tranches */
    uint256 internal constant SPLIT_TOLERANCE = 10;

    /*------------------------------------------------------------------------*/
    /* Types */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Sale scenario
     * @param EscrowPartial Sell 95% in escrow and keep 5%
     * @param EscrowFull Sell all in escrow
     * @param DueDatePar Sell 95% at par right after a repayment
     * @param DueDatePremium Sell 95% at a premium right after a repayment
     * @param MidWindowPar Sell 95% at par in the middle of a window
     * @param MidWindowPremium Sell 95% at a premium in the middle of a window
     * @param DueDateFull Sell all at par right after a repayment
     * @param MidWindowFull Sell all at par in the middle of a window
     */
    enum Scenario {
        EscrowPartial,
        EscrowFull,
        DueDatePar,
        DueDatePremium,
        MidWindowPar,
        MidWindowPremium,
        DueDateFull,
        MidWindowFull
    }

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Ratio fee model for the premium */
    address internal ratioFeeModel;

    /* Insurance fund that gets most of the premium */
    address internal insuranceFund;

    /* Parent that gets the rest of the premium */
    address internal parent;

    /* Liquidator */
    address internal liquidator;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public virtual override {
        /* Deploy the stack and the buyer */
        super.setUp();

        /* Deploy the real RatioFeeModel */
        ratioFeeModel = _deployFromHex(
            vm.parseJsonString(vm.readFile("externalOut/RatioFeeModel.sol/RatioFeeModel.json"), ".bytecode.object"), ""
        );

        /* Create the premium recipients */
        insuranceFund = makeAddr("insuranceFund");
        parent = makeAddr("parent");

        /* Create the liquidator and grant it the liquidator role */
        liquidator = makeAddr("liquidator");
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("LIQUIDATOR_ROLE"), liquidator);
    }

    /*------------------------------------------------------------------------*/
    /* Test: sale in escrow */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A 95% sale in escrow keeps NAV at the split and at the origination
     */
    function test__EscrowPartialKeepsNav() public {
        _run(Scenario.EscrowPartial, true);
    }

    /**
     * @notice A 95% sale in escrow does not change the next repayment and pays each holder its share
     */
    function test__EscrowPartialNextRepayment() public {
        _checkNextRepayment(Scenario.EscrowPartial);
    }

    /**
     * @notice A 95% sale in escrow does not block liquidation
     */
    function test__EscrowPartialLiquidation() public {
        _checkLiquidation(Scenario.EscrowPartial);
    }

    /**
     * @notice A full sale in escrow keeps NAV at the cancel and at the origination
     */
    function test__EscrowFullKeepsNav() public {
        _run(Scenario.EscrowFull, true);
    }

    /**
     * @notice A full sale in escrow does not change the next repayment and pays all of it to the buyer
     */
    function test__EscrowFullNextRepayment() public {
        _checkNextRepayment(Scenario.EscrowFull);
    }

    /**
     * @notice A full sale in escrow does not block liquidation
     */
    function test__EscrowFullLiquidation() public {
        _checkLiquidation(Scenario.EscrowFull);
    }

    /*------------------------------------------------------------------------*/
    /* Test: partial sale after escrow */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A 95% sale at par on a due date keeps NAV
     */
    function test__DueDateParKeepsNav() public {
        _run(Scenario.DueDatePar, true);
    }

    /**
     * @notice A 95% sale at par on a due date does not change the next repayment
     */
    function test__DueDateParNextRepayment() public {
        _checkNextRepayment(Scenario.DueDatePar);
    }

    /**
     * @notice A 95% sale at par on a due date does not block liquidation
     */
    function test__DueDateParLiquidation() public {
        _checkLiquidation(Scenario.DueDatePar);
    }

    /**
     * @notice A 95% sale at a premium on a due date keeps NAV
     */
    function test__DueDatePremiumKeepsNav() public {
        _run(Scenario.DueDatePremium, true);
    }

    /**
     * @notice A 95% sale at a premium on a due date pays the premium to the insurance fund and the parent
     */
    function test__DueDatePremiumPaysGainSplit() public {
        _checkGainSplit(Scenario.DueDatePremium);
    }

    /**
     * @notice A 95% sale at a premium on a due date does not change the next repayment
     */
    function test__DueDatePremiumNextRepayment() public {
        _checkNextRepayment(Scenario.DueDatePremium);
    }

    /**
     * @notice A 95% sale at a premium on a due date does not block liquidation
     */
    function test__DueDatePremiumLiquidation() public {
        _checkLiquidation(Scenario.DueDatePremium);
    }

    /**
     * @notice A 95% sale at par in the middle of a window keeps NAV
     */
    function test__MidWindowParKeepsNav() public {
        _run(Scenario.MidWindowPar, true);
    }

    /**
     * @notice A 95% sale at par in the middle of a window does not change the next repayment
     */
    function test__MidWindowParNextRepayment() public {
        _checkNextRepayment(Scenario.MidWindowPar);
    }

    /**
     * @notice A 95% sale at par in the middle of a window does not block liquidation
     */
    function test__MidWindowParLiquidation() public {
        _checkLiquidation(Scenario.MidWindowPar);
    }

    /**
     * @notice A 95% sale at a premium in the middle of a window keeps NAV
     */
    function test__MidWindowPremiumKeepsNav() public {
        _run(Scenario.MidWindowPremium, true);
    }

    /**
     * @notice A 95% sale at a premium in the middle of a window pays the premium to the insurance fund and the parent
     */
    function test__MidWindowPremiumPaysGainSplit() public {
        _checkGainSplit(Scenario.MidWindowPremium);
    }

    /**
     * @notice A 95% sale at a premium in the middle of a window does not change the next repayment
     */
    function test__MidWindowPremiumNextRepayment() public {
        _checkNextRepayment(Scenario.MidWindowPremium);
    }

    /**
     * @notice A 95% sale at a premium in the middle of a window does not block liquidation
     */
    function test__MidWindowPremiumLiquidation() public {
        _checkLiquidation(Scenario.MidWindowPremium);
    }

    /*------------------------------------------------------------------------*/
    /* Test: full sale after escrow */
    /*------------------------------------------------------------------------*/

    /**
     * @notice A full sale on a due date keeps NAV
     */
    function test__DueDateFullKeepsNav() public {
        _run(Scenario.DueDateFull, true);
    }

    /**
     * @notice A full sale on a due date does not change the next repayment
     */
    function test__DueDateFullNextRepayment() public {
        _checkNextRepayment(Scenario.DueDateFull);
    }

    /**
     * @notice A full sale on a due date does not block liquidation
     */
    function test__DueDateFullLiquidation() public {
        _checkLiquidation(Scenario.DueDateFull);
    }

    /**
     * @notice A full sale in the middle of a window keeps NAV
     */
    function test__MidWindowFullKeepsNav() public {
        _run(Scenario.MidWindowFull, true);
    }

    /**
     * @notice A full sale in the middle of a window does not change the next repayment
     */
    function test__MidWindowFullNextRepayment() public {
        _checkNextRepayment(Scenario.MidWindowFull);
    }

    /**
     * @notice A full sale in the middle of a window does not block liquidation
     */
    function test__MidWindowFullLiquidation() public {
        _checkLiquidation(Scenario.MidWindowFull);
    }

    /*------------------------------------------------------------------------*/
    /* Checks */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Check that the borrower pays the same as with no sale, the buyer gets its share, and NAV does not move
     * @param scenario Sale scenario
     */
    function _checkNextRepayment(
        Scenario scenario
    ) internal {
        /* Quote the next repayment of the same loan with no sale */
        uint256 snapshot = vm.snapshotState();
        ILoanRouterV2.LoanTermsV2 memory unsoldTerms = _run(scenario, false);
        uint64 deadline = _nextDeadline(unsoldTerms);
        vm.warp(deadline);
        uint256 expectedPayment = _quoteTotal(unsoldTerms);
        vm.revertToState(snapshot);

        /* Run the scenario with the sale */
        ILoanRouterV2.LoanTermsV2 memory terms = _run(scenario, true);

        /* Sale does not move the next deadline */
        assertEq(_nextDeadline(terms), deadline, "deadline");

        /* Read balances before the repayment */
        uint256 buyerBalanceBefore = IERC20(address(usdai)).balanceOf(buyer);
        (uint256 depositsBefore,) = stakedUsdai.balances();

        /* Repay at the deadline, which checks that NAV does not move */
        uint256 payment = _repayAtDeadline(terms);

        /* Borrower pays the same as with no sale */
        assertApproxEqAbs(payment, expectedPayment, SPLIT_TOLERANCE, "payment");

        /* Buyer gets its share of the payment */
        assertApproxEqAbs(
            IERC20(address(usdai)).balanceOf(buyer) - buyerBalanceBefore,
            payment * _buyerAmount(terms) / PRINCIPAL,
            SPLIT_TOLERANCE,
            "buyer share"
        );

        /* Read deposits after the repayment */
        (uint256 depositsAfter,) = stakedUsdai.balances();

        /* StakedUSDai books its kept share, or nothing after a full sale */
        if (_keepsShare(terms)) {
            /* Repayment hook books the cash */
            assertGt(depositsAfter, depositsBefore, "deposits");

            /* No accrued interest is left and the entry agrees with the totals */
            (, uint256 accrued) = stakedUsdai.loanRouterBalances();
            assertEq(accrued, 0, "accrued interest left");
            _assertLoanState(terms, 0);
        } else {
            /* Deposits do not move */
            assertEq(depositsAfter, depositsBefore, "deposits");

            /* No loan state is left */
            _assertNoLoanState();
        }
    }

    /**
     * @notice Check that liquidation after the grace period pays each holder its share of the proceeds
     * @param scenario Sale scenario
     */
    function _checkLiquidation(
        Scenario scenario
    ) internal {
        /* Run the scenario with the sale */
        ILoanRouterV2.LoanTermsV2 memory terms = _run(scenario, true);
        bytes32 loanHash = _loanHash(terms);

        /* Move past the grace period of the current window */
        vm.warp(_nextDeadline(terms) + GRACE_PERIOD_DURATION + 1);

        /* Liquidate */
        vm.prank(liquidator);
        ILoanRouterV2(address(loanRouter)).liquidate(terms);

        /* Liquidator receives the collateral */
        assertEq(testNFT.ownerOf(terms.collateralTokenIds[0]), liquidator, "collateral");

        /* Read the balance and the balances before the proceeds */
        (,,, uint256 balance) = ILoanRouterV2(address(loanRouter)).loanState(loanHash);
        uint256 buyerBalanceBefore = IERC20(address(usdai)).balanceOf(buyer);
        (uint256 depositsBefore,) = stakedUsdai.balances();

        /* Deposit proceeds equal to the balance */
        deal(address(usdai), liquidator, balance);
        vm.startPrank(liquidator);
        IERC20(address(usdai)).approve(address(loanRouter), balance);
        ILoanRouterV2(address(loanRouter)).depositLiquidationProceeds(terms, balance);
        vm.stopPrank();

        /* Loan is closed */
        (ILoanRouterV2.LoanStatus status,,,) = ILoanRouterV2(address(loanRouter)).loanState(loanHash);
        assertEq(uint8(status), uint8(ILoanRouterV2.LoanStatus.CollateralLiquidated), "status");

        /* Buyer gets its share of the proceeds */
        assertApproxEqAbs(
            IERC20(address(usdai)).balanceOf(buyer) - buyerBalanceBefore,
            balance * _buyerAmount(terms) / PRINCIPAL,
            SPLIT_TOLERANCE,
            "buyer share"
        );

        /* StakedUSDai gets its kept share, or nothing after a full sale */
        (uint256 depositsAfter,) = stakedUsdai.balances();
        assertApproxEqAbs(
            depositsAfter - depositsBefore,
            _keepsShare(terms) ? balance * terms.trancheSpecs[0].amount / PRINCIPAL : 0,
            SPLIT_TOLERANCE,
            "kept share"
        );

        /* No loan state is left */
        _assertNoLoanState();
    }

    /**
     * @notice Check that a premium sale pays the premium to the insurance fund and the parent
     * @param scenario Premium sale scenario
     */
    function _checkGainSplit(
        Scenario scenario
    ) internal {
        /* Run the scenario with the sale */
        ILoanRouterV2.LoanTermsV2 memory terms = _run(scenario, true);

        /* Par is the buyer share of the balance, which repayments of interest only do not reduce */
        (,,, uint256 balance) = ILoanRouterV2(address(loanRouter)).loanState(_loanHash(terms));
        uint256 par = (_buyerAmount(terms) * balance + PRINCIPAL - 1) / PRINCIPAL;

        /* Insurance fund gets its premium rate on par */
        assertApproxEqAbs(
            IERC20(address(usdai)).balanceOf(insuranceFund), par * INSURANCE_PREMIUM_RATE / 1e18, 1, "insurance"
        );

        /* Parent gets its premium rate on par */
        assertApproxEqAbs(IERC20(address(usdai)).balanceOf(parent), par * PARENT_PREMIUM_RATE / 1e18, 1, "parent");
    }

    /*------------------------------------------------------------------------*/
    /* Scenario */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Fund a loan through escrow and run a scenario up to the sale, with or without the sale
     * @param scenario Sale scenario
     * @param sell True to sell, false to keep the whole loan on the same timeline
     * @return terms Loan terms after the scenario
     */
    function _run(Scenario scenario, bool sell) internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Read the start of the escrow */
        uint256 start = vm.getBlockTimestamp();

        /* Build StakedUSDai loan terms that stay valid after the escrow */
        ILoanRouterV2.LoanTermsV2 memory fundedTerms = _loanTerms(PRINCIPAL, RATE, collateralTokenIds);
        fundedTerms.expiration = uint64(start + ESCROW_DURATION + 30 days);

        /* Deposit the principal into the escrow timelock */
        _fundStrategyIdle(PRINCIPAL);
        vm.prank(users.manager);
        stakedUsdai.depositLoanEscrowTimelock(_loanHash(fundedTerms), PRINCIPAL, ESCROW_RATE);

        /* Sell in escrow, then originate when the escrow ends */
        if (scenario == Scenario.EscrowPartial || scenario == Scenario.EscrowFull) {
            /* Move to the escrow sale */
            vm.warp(start + ESCROW_SALE_DELAY);

            /* Sell or keep the loan */
            terms = sell ? _sellInEscrow(fundedTerms, scenario == Scenario.EscrowFull) : fundedTerms;

            /* Originate when the escrow ends */
            vm.warp(start + ESCROW_DURATION);
            _originate(terms);

            return terms;
        }

        /* Originate when the escrow ends */
        vm.warp(start + ESCROW_DURATION);
        _originate(fundedTerms);

        /* Repay the first window at its deadline */
        _repayWindow(fundedTerms, _nextDeadline(fundedTerms), 0);

        /* Move one second past the paid deadline, the first time a sale can run */
        skip(1);

        /* Move to the middle of the second window for a mid-window sale */
        if (
            scenario == Scenario.MidWindowPar || scenario == Scenario.MidWindowPremium
                || scenario == Scenario.MidWindowFull
        ) {
            uint64[] memory deadlines = ILoanRouterV2(address(loanRouter)).deadlines(fundedTerms);
            vm.warp(deadlines[0] + (deadlines[1] - deadlines[0]) / 2);
        }

        /* Keep the whole loan */
        if (!sell) return fundedTerms;

        /* Build full or 95% sale terms */
        terms = scenario == Scenario.DueDateFull || scenario == Scenario.MidWindowFull
            ? _buildFullResaleTerms(fundedTerms, 0)
            : _buildResaleTerms(fundedTerms, 0, RATE, RATE, SOLD_AMOUNT);

        /* Set the premium or sell at par */
        _replaceResaleFees(
            terms,
            scenario == Scenario.DueDatePremium || scenario == Scenario.MidWindowPremium
                ? _premiumFeeSpecs()
                : new ILoanRouterV2.FeeSpec[](0)
        );

        /* Resell and check that NAV does not move */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        _depositAndResell(fundedTerms, terms, 0);
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved at sale");
    }

    /**
     * @notice Sell 95% or all of an escrow deposit to the buyer, who funds the escrow admin offchain
     * @param fundedTerms StakedUSDai loan terms of the escrow deposit
     * @param full True to sell all, false to sell 95%
     * @return terms Loan terms with the buyer
     */
    function _sellInEscrow(
        ILoanRouterV2.LoanTermsV2 memory fundedTerms,
        bool full
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Build full or 95% sale terms with no resale fee */
        terms =
            full ? _buildFullResaleTerms(fundedTerms, 0) : _buildResaleTerms(fundedTerms, 0, RATE, RATE, SOLD_AMOUNT);
        _replaceResaleFees(terms, new ILoanRouterV2.FeeSpec[](0));

        /* Keep the expiration valid after the escrow */
        terms.expiration = fundedTerms.expiration;

        /* Buyer pays the escrow admin offchain */
        vm.prank(buyer);
        IERC20(address(usdai)).transfer(users.admin, _buyerAmount(terms));

        /* Read NAV before the sale */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();

        /* Cancel the escrow deposit, or split the sold amount out of it */
        if (full) {
            vm.prank(users.manager);
            stakedUsdai.cancelLoanEscrowTimelock(_loanHash(fundedTerms));
        } else {
            vm.prank(users.admin);
            escrowTimelock.repayPrincipal(address(loanRouter), _loanHash(fundedTerms), _loanHash(terms), SOLD_AMOUNT);
        }

        /* NAV does not move */
        assertApproxEqAbs(IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved at sale");
    }

    /**
     * @notice Originate a loan with StakedUSDai funded from escrow and any other lender funded offchain
     * @param terms Loan terms
     */
    function _originate(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal {
        /* Hash the loan terms */
        bytes32 loanHash = _loanHash(terms);

        /* Borrower escrows the collateral */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Fund StakedUSDai from escrow and other lenders offchain */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos =
            new ILoanRouterV2.LenderDepositInfo[](terms.trancheSpecs.length);
        for (uint256 i; i < terms.trancheSpecs.length; i++) {
            depositInfos[i] = ILoanRouterV2.LenderDepositInfo({
                depositType: terms.trancheSpecs[i].lender == address(stakedUsdai)
                    ? ILoanRouterV2.DepositType.EscrowTimelock
                    : ILoanRouterV2.DepositType.Offchain,
                data: ""
            });
        }

        /* Originate and check that NAV does not move */
        uint256 navBefore = IStakedUSDai(address(stakedUsdai)).nav();
        ILoanRouterV2(address(loanRouter)).originate(terms, depositInfos, new bytes[](0));
        assertApproxEqAbs(
            IStakedUSDai(address(stakedUsdai)).nav(), navBefore, NAV_TOLERANCE, "NAV moved at origination"
        );
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Build the premium fee specs, a ratio of par to the insurance fund and to the parent
     * @return feeSpecs Resale fee specs
     */
    function _premiumFeeSpecs() internal view returns (ILoanRouterV2.FeeSpec[] memory feeSpecs) {
        /* Ratio fee on the buyer principal to each recipient */
        feeSpecs = new ILoanRouterV2.FeeSpec[](2);
        feeSpecs[0] = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Resale,
            recipient: insuranceFund,
            model: ratioFeeModel,
            options: abi.encode(uint8(1), INSURANCE_PREMIUM_RATE)
        });
        feeSpecs[1] = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Resale,
            recipient: parent,
            model: ratioFeeModel,
            options: abi.encode(uint8(1), PARENT_PREMIUM_RATE)
        });
    }

    /**
     * @notice Read the buyer amount, which is the last tranche
     * @param terms Loan terms
     * @return Buyer amount
     */
    function _buyerAmount(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal pure returns (uint256) {
        return terms.trancheSpecs[terms.trancheSpecs.length - 1].amount;
    }

    /**
     * @notice Check whether StakedUSDai keeps a share, which is the first tranche
     * @param terms Loan terms
     * @return True when StakedUSDai keeps a share
     */
    function _keepsShare(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (bool) {
        return terms.trancheSpecs[0].lender == address(stakedUsdai);
    }
}
