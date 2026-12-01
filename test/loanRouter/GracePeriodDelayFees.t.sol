// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Fee hooks inside the grace period interest delay
 * @author USD.AI Foundation
 *
 * @notice Pins the StakedUSDai accounting when the router pays a fee to StakedUSDai together with a repayment,
 *         refinance or resale, before, inside and after the grace period interest delay
 */
contract GracePeriodDelayFeesTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Repayment fee per average month (0.1%) */
    uint256 internal constant REPAYMENT_WINDOW_RATE = 1e15;

    /* Average month length of the prorated fee model in seconds */
    uint256 internal constant REFERENCE_WINDOW_DURATION = 2_628_000;

    /* Repayment fee on the balance (0.05%) */
    uint256 internal constant BALANCE_FEE_RATE = 5e14;

    /* Refinance fee on the old balance (0.2%) */
    uint256 internal constant REFINANCE_FEE_RATE = 2e15;

    /* Fixed exit fee */
    uint256 internal constant EXIT_FEE = 250_000 ether;

    /* Excess amount that the borrower prepays */
    uint256 internal constant PREPAYMENT = 1_000_000 ether;

    /* Time after a deadline when the borrower pays the window */
    uint64 internal constant LATE = 2 days;

    /* USDai that a user stakes before the loans */
    uint256 internal constant STAKE = 1_000_000 ether;

    /* RatioFeeModel mode that charges on the loan balance */
    uint8 internal constant MODE_BALANCE = 0;

    /* RatioFeeModel mode that charges on the scaled amount */
    uint8 internal constant MODE_AMOUNT = 1;

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* Real ProratedRatioFeeModel */
    address internal proratedFeeModel;

    /* Real RatioFeeModel */
    address internal ratioFeeModel;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        /* Deploy the stack and the base fee and rate models */
        super.setUp();

        /* Deploy the prorated fee model */
        proratedFeeModel = _deployProratedRatioFeeModel();

        /* Deploy the ratio fee model */
        ratioFeeModel = _deployRatioFeeModel();

        /* Fund a staker so the share prices are not fixed */
        deal(address(usdai), users.normalUser1, STAKE);

        /* Approve StakedUSDai */
        vm.prank(users.normalUser1);
        IERC20(address(usdai)).approve(address(stakedUsdai), STAKE);

        /* Stake the USDai */
        vm.prank(users.normalUser1);
        stakedUsdai.deposit(STAKE, users.normalUser1);
    }

    /*------------------------------------------------------------------------*/
    /* Deploy helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Deploy the real ProratedRatioFeeModel, linking ScheduleLogic
     * @return Fee model address
     */
    function _deployProratedRatioFeeModel() internal returns (address) {
        /* Deploy ScheduleLogic which the model links against */
        address scheduleLogicLib = _deployFromHex(
            vm.parseJsonString(vm.readFile("externalOut/ScheduleLogic.sol/ScheduleLogic.json"), ".bytecode.object"), ""
        );

        /* Read the model artifact */
        string memory json = vm.readFile("externalOut/ProratedRatioFeeModel.sol/ProratedRatioFeeModel.json");

        /* Read the model bytecode */
        bytes memory modelHex = bytes(vm.parseJsonString(json, ".bytecode.object"));

        /* Link ScheduleLogic */
        _linkLibrary(modelHex, json, "src/ScheduleLogic.sol", "ScheduleLogic", scheduleLogicLib);

        return _deployFromHex(string(modelHex), "");
    }

    /**
     * @notice Deploy the real RatioFeeModel
     * @return Fee model address
     */
    function _deployRatioFeeModel() internal returns (address) {
        /* Read the model artifact */
        string memory json = vm.readFile("externalOut/RatioFeeModel.sol/RatioFeeModel.json");

        return _deployFromHex(vm.parseJsonString(json, ".bytecode.object"), "");
    }

    /*------------------------------------------------------------------------*/
    /* Loan helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Build delay loan terms with StakedUSDai as the lender and one extra fee spec
     * @param feeSpec Extra fee spec
     * @return terms Loan terms
     */
    function _feeTerms(
        ILoanRouterV2.FeeSpec memory feeSpec
    ) internal view returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Build the loan terms */
        terms = _loanTerms(PRINCIPAL, RATE, collateralTokenIds);

        /* Set the grace period interest delay */
        terms.interestRateSpec.options = _rateModelOptions(INTEREST_DELAY);

        /* Keep the origination fee and add the extra fee */
        ILoanRouterV2.FeeSpec[] memory feeSpecs = new ILoanRouterV2.FeeSpec[](2);

        /* Copy the origination fee */
        feeSpecs[0] = terms.feeSpecs[0];

        /* Add the extra fee last */
        feeSpecs[1] = feeSpec;

        /* Set the fee specs */
        terms.feeSpecs = feeSpecs;
    }

    /**
     * @notice Originate a delay loan with StakedUSDai as the lender and one extra fee spec
     * @param feeSpec Extra fee spec
     * @return terms Loan terms
     */
    function _originateWithFee(
        ILoanRouterV2.FeeSpec memory feeSpec
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Build the loan terms */
        terms = _feeTerms(feeSpec);

        /* Originate the loan */
        _originateTerms(terms);
    }

    /**
     * @notice Originate a delay loan with one extra fee spec and another account as the only lender
     * @param feeSpec Extra fee spec
     * @return terms Loan terms
     */
    function _originateOtherLenderWithFee(
        ILoanRouterV2.FeeSpec memory feeSpec
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Create the other lender */
        address otherLender = makeAddr("otherLender");

        /* Build the loan terms */
        terms = _feeTerms(feeSpec);

        /* Give the tranche to the other lender */
        terms.trancheSpecs[0].lender = otherLender;

        /* Hash the loan terms */
        bytes32 loanTermsHash = _loanHash(terms);

        /* Borrower escrows the collateral */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Let the other lender deposit into the deposit timelock */
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), otherLender);

        /* Fund the other lender */
        deal(address(usdai), otherLender, PRINCIPAL);

        /* Approve the deposit timelock */
        vm.prank(otherLender);
        IERC20(address(usdai)).approve(address(depositTimelock), PRINCIPAL);

        /* Deposit the principal */
        vm.prank(otherLender);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), PRINCIPAL, terms.expiration
        );

        /* Build the deposit info */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](1);

        /* Point the deposit info at the deposit timelock */
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});

        /* Originate as the originator */
        loanRouter.originate(terms, depositInfos, new bytes[](0));
    }

    /**
     * @notice Build a prorated Repayment fee spec
     * @param recipient Fee recipient
     * @return Fee spec
     */
    function _proratedRepaymentFee(
        address recipient
    ) internal view returns (ILoanRouterV2.FeeSpec memory) {
        return ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Repayment,
            recipient: recipient,
            model: proratedFeeModel,
            options: abi.encode(REPAYMENT_WINDOW_RATE)
        });
    }

    /**
     * @notice Build a fixed Exit fee spec to StakedUSDai
     * @return Fee spec
     */
    function _exitFee() internal view returns (ILoanRouterV2.FeeSpec memory) {
        return ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Exit,
            recipient: address(stakedUsdai),
            model: feeModel,
            options: abi.encode(EXIT_FEE)
        });
    }

    /*------------------------------------------------------------------------*/
    /* Expected value helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Read the current window of a loan
     * @param terms Loan terms
     * @return balance Router loan balance
     * @return deadline Current window deadline
     * @return duration Current window length in seconds
     */
    function _window(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256 balance, uint64 deadline, uint64 duration) {
        /* Read the loan state */
        (, uint16 count, uint64 origination, uint256 balance_) = loanRouter.loanState(_loanHash(terms));

        /* Read the schedule */
        uint64[] memory deadlines = loanRouter.deadlines(terms);

        /* Set the balance */
        balance = balance_;

        /* Read the current deadline */
        deadline = deadlines[count];

        /* Window starts at origination or at the previous deadline */
        duration = deadline - (count == 0 ? origination : deadlines[count - 1]);
    }

    /**
     * @notice Compute the prorated Repayment fee of the current window
     * @param terms Loan terms
     * @return Fee amount
     */
    function _proratedFee(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256) {
        /* Read the current window */
        (uint256 balance,, uint64 duration) = _window(terms);

        return Math.mulDiv(
            balance, REPAYMENT_WINDOW_RATE * duration, FIXED_POINT_SCALE * REFERENCE_WINDOW_DURATION, Math.Rounding.Ceil
        );
    }

    /**
     * @notice Compute the window interest that the simple rate model charges now
     * @param terms Loan terms
     * @return interest Window interest plus any grace period interest
     */
    function _expectedInterest(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint256 interest) {
        /* Read the current window */
        (uint256 balance, uint64 deadline, uint64 duration) = _window(terms);

        /* Window interest at the tranche rate */
        interest = Math.mulDiv(balance * RATE, duration, FIXED_POINT_SCALE, Math.Rounding.Ceil);

        /* Grace period interest from the deadline after the delay */
        if (vm.getBlockTimestamp() > deadline + INTEREST_DELAY) {
            /* Add the grace period interest */
            interest += Math.mulDiv(
                balance * GRACE_PERIOD_RATE,
                Math.min(vm.getBlockTimestamp() - deadline, INTEREST_DELAY + GRACE_PERIOD_DURATION),
                FIXED_POINT_SCALE,
                Math.Rounding.Ceil
            );
        }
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

    /*------------------------------------------------------------------------*/
    /* Payment helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Pay the current window at a timestamp and check every value
     * @param terms Loan terms
     * @param timestamp Payment timestamp
     * @param prepayment Excess principal paid with the window
     * @param repaymentFee Expected Repayment fee
     * @param exitFee Expected Exit fee
     * @return booked Cash that StakedUSDai booked into deposits
     */
    function _payWindow(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint64 timestamp,
        uint256 prepayment,
        uint256 repaymentFee,
        uint256 exitFee
    ) internal returns (uint256 booked) {
        /* Move to the payment time */
        vm.warp(timestamp);

        /* Quote the window */
        (uint256 principal, uint256 interest, uint256 quotedFee) = loanRouter.quote(terms);

        /* Interest matches the rate model formula */
        assertEq(interest, _expectedInterest(terms), "window interest");

        /* Fee matches the fee model formula */
        assertEq(quotedFee, repaymentFee, "repayment fee");

        /* StakedUSDai gets the lender cash only when it holds the tranche */
        bool lends = terms.trancheSpecs[0].lender == address(stakedUsdai);

        /* StakedUSDai gets the fees only when it is the fee recipient */
        bool getsFees = terms.feeSpecs[terms.feeSpecs.length - 1].recipient == address(stakedUsdai);

        /* Repay and check the booked cash */
        booked = _checkedRepay(
            terms,
            principal + interest + quotedFee + prepayment + exitFee,
            (lends ? principal + prepayment + interest : 0) + (getsFees ? repaymentFee + exitFee : 0),
            lends ? _adminFee(interest) : 0,
            lends ? principal + prepayment : 0
        );
    }

    /**
     * @notice Repay an exact amount and check every value
     * @param terms Loan terms
     * @param amount Amount that the borrower pays
     * @param cash Cash to StakedUSDai before the admin fee
     * @param adminFee Admin fee on the interest
     * @param principalPart Principal and prepayment to StakedUSDai
     * @return booked Cash that StakedUSDai booked into deposits
     */
    function _checkedRepay(
        ILoanRouterV2.LoanTermsV2 memory terms,
        uint256 amount,
        uint256 cash,
        uint256 adminFee,
        uint256 principalPart
    ) internal returns (uint256 booked) {
        /* Hash the loan terms */
        bytes32 loanTermsHash = _loanHash(terms);

        /* Snapshot before the payment */
        Accounting memory before = _snapshot(loanTermsHash);

        /* Router pulls the exact amount */
        assertEq(_repay(terms, amount), amount, "amount pulled");

        /* Snapshot after the payment */
        Accounting memory after_ = _accounting();

        /* Read the router balance after the payment */
        uint256 balance = _routerBalance(terms);

        /* Closing payment drops the whole pending balance */
        uint256 pendingDrop = balance == 0 ? before.pending : Math.min(before.pending, principalPart);

        /* Check the cash and the valuation */
        _assertBooked(before, after_, cash, adminFee, pendingDrop);

        /* No accrued interest is left after the hook */
        assertEq(after_.accrued, 0, "accrued after");

        /* StakedUSDai tracks the loan only as an open lender */
        bool tracked = terms.trancheSpecs[0].lender == address(stakedUsdai) && balance != 0;

        /* Check the loan entry */
        _assertLoanEntry(loanTermsHash, after_.pending, tracked ? uint64(vm.getBlockTimestamp()) : 0);

        /* Return the booked cash */
        booked = cash - adminFee;
    }

    /*------------------------------------------------------------------------*/
    /* Assertion helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Snapshot the accounting and check the accrued interest of the loan
     * @param loanTermsHash Loan terms hash
     * @return accounting StakedUSDai accounting
     */
    function _snapshot(
        bytes32 loanTermsHash
    ) internal view returns (Accounting memory accounting) {
        /* Read the accounting */
        accounting = _accounting();

        /* Accrued interest is the loan rate since its last hook */
        assertEq(
            accounting.accrued,
            _loanAccrualRate(loanTermsHash) * (vm.getBlockTimestamp() - _loanLastRepayment(loanTermsHash))
                / FIXED_POINT_SCALE,
            "accrued before"
        );
    }

    /**
     * @notice Check the StakedUSDai accounting after hooks at one timestamp
     * @param before Accounting before the hooks
     * @param after_ Accounting after the hooks
     * @param cash Cash to StakedUSDai before the admin fee
     * @param adminFee Admin fee on the interest
     * @param pendingDrop Drop of the pending loan balance
     */
    function _assertBooked(
        Accounting memory before,
        Accounting memory after_,
        uint256 cash,
        uint256 adminFee,
        uint256 pendingDrop
    ) internal view {
        /* Read the share count */
        uint256 shares = stakedUsdai.totalShares();

        /* Read the net accrued escrow interest */
        uint256 escrowNet = _net(escrowTimelock.accrued());

        /* Deposits book the cash less the admin fee */
        assertEq(after_.deposits, before.deposits + cash - adminFee, "deposits");

        /* Token balance moves with the deposits */
        assertEq(after_.tokens, before.tokens + cash - adminFee, "token balance");

        /* Admin fee recipient gets the admin fee */
        assertEq(after_.adminFees, before.adminFees + adminFee, "admin fee");

        /* Pending balance drops by the principal part */
        assertEq(after_.pending, before.pending - pendingDrop, "pending");

        /* Deposit timelock balance does not move */
        assertEq(after_.timelock, before.timelock, "timelock");

        /* NAV moves by the cash, the pending drop and the accrued change */
        assertEq(
            after_.nav + _net(before.accrued) + pendingDrop, before.nav + cash - adminFee + _net(after_.accrued), "nav"
        );

        /* Deposit share price follows the NAV */
        assertEq(after_.depositSharePrice, after_.nav * FIXED_POINT_SCALE / shares, "deposit share price");

        /* Compute the conservative value before the hooks */
        uint256 conservativeBefore = before.nav - _net(before.accrued) - escrowNet;

        /* Redemption share price before follows the conservative value */
        assertEq(
            before.redemptionSharePrice, conservativeBefore * FIXED_POINT_SCALE / shares, "redemption price before"
        );

        /* Conservative value moves by cash only */
        assertEq(
            after_.redemptionSharePrice,
            (conservativeBefore + cash - adminFee - pendingDrop) * FIXED_POINT_SCALE / shares,
            "redemption price after"
        );

        /* Redemption share price does not drop */
        assertGe(after_.redemptionSharePrice, before.redemptionSharePrice, "redemption price dropped");
    }

    /**
     * @notice Check the only loan entry and the pool accrual rate
     * @param loanTermsHash Loan terms hash
     * @param pending Expected pending balance
     * @param lastRepayment Expected last repayment timestamp
     */
    function _assertLoanEntry(bytes32 loanTermsHash, uint256 pending, uint64 lastRepayment) internal view {
        /* Loan pending balance */
        assertEq(_loanPendingBalance(loanTermsHash), pending, "loan pending");

        /* Loan accrual rate on the pending balance */
        assertEq(_loanAccrualRate(loanTermsHash), RATE * pending, "loan accrual rate");

        /* Loan last repayment */
        assertEq(_loanLastRepayment(loanTermsHash), lastRepayment, "loan last repayment");

        /* Pool accrual rate is the loan accrual rate */
        assertEq(stakedUsdai.accrualRate(), RATE * pending, "pool accrual rate");
    }

    /**
     * @notice Check that the loan is repaid and StakedUSDai has no loan state left
     * @param terms Loan terms
     */
    function _assertClosed(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view {
        /* Read the loan status */
        (ILoanRouterV2.LoanStatus status,,,) = loanRouter.loanState(_loanHash(terms));

        /* Loan is repaid */
        assertEq(uint8(status), uint8(ILoanRouterV2.LoanStatus.Repaid), "loan status");

        /* Borrower gets the collateral back */
        assertEq(testNFT.ownerOf(terms.collateralTokenIds[0]), users.borrower, "collateral owner");

        /* StakedUSDai has no loan state */
        _assertNoLoanState();
    }

    /*------------------------------------------------------------------------*/
    /* Test: Repayment fee inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RepaymentFee_LatePaymentInsideDelay() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Compute the fee of the first window */
        uint256 fee = _proratedFee(terms);

        /* Fee is not zero */
        assertGt(fee, 0, "zero fee");

        /* Pay the first window late inside the delay */
        _payWindow(terms, _deadline(terms, 0) + LATE, 0, fee, 0);
    }

    function test__RepaymentFee_OneSecondPastDelay() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Read the first deadline */
        uint64 deadline = _deadline(terms, 0);

        /* Quote at the last second of the delay */
        (, uint256 interestInDelay, uint256 feeInDelay) = loanRouter.quote(terms, deadline + INTEREST_DELAY);

        /* Quote one second past the delay */
        (, uint256 interestPastDelay, uint256 feePastDelay) = loanRouter.quote(terms, deadline + INTEREST_DELAY + 1);

        /* Fee does not change past the delay */
        assertEq(feePastDelay, feeInDelay, "fee changed");

        /* Interest adds grace interest from the deadline */
        assertEq(
            interestPastDelay - interestInDelay,
            Math.mulDiv(
                _routerBalance(terms) * GRACE_PERIOD_RATE, INTEREST_DELAY + 1, FIXED_POINT_SCALE, Math.Rounding.Ceil
            ),
            "grace interest"
        );

        /* Pay the first window one second past the delay */
        _payWindow(terms, deadline + INTEREST_DELAY + 1, 0, _proratedFee(terms), 0);
    }

    function test__RepaymentFee_ExcessPrepaymentInsideDelay() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Pay the first window late with an excess prepayment */
        _payWindow(terms, _deadline(terms, 0) + LATE, PREPAYMENT, _proratedFee(terms), 0);
    }

    function test__RepaymentFee_StandalonePrepaymentInsideDelay() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Pay the first window late inside the delay */
        _payWindow(terms, _deadline(terms, 0) + LATE, 0, _proratedFee(terms), 0);

        /* Move one hour, still inside the delay */
        skip(1 hours);

        /* Read the quote in the repaid window */
        (uint256 principal, uint256 interest, uint256 fee) = loanRouter.quote(terms);

        /* No scheduled payment is due */
        assertEq(principal + interest + fee, 0, "quote not zero");

        /* Prepay with no Repayment fee */
        _checkedRepay(terms, PREPAYMENT, PREPAYMENT, 0, PREPAYMENT);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Exit fee inside the delay */
    /*------------------------------------------------------------------------*/

    function test__ExitFee_PayoffInsideDelay() public {
        /* Originate with an Exit fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_exitFee());

        /* Compute the payment time inside the delay */
        uint64 timestamp = _deadline(terms, 0) + LATE;

        /* Quote the window principal */
        (uint256 principal,,) = loanRouter.quote(terms, timestamp);

        /* Pay the late window and the rest of the balance */
        _payWindow(terms, timestamp, _routerBalance(terms) - principal, 0, EXIT_FEE);

        /* Loan is closed */
        _assertClosed(terms);
    }

    function test__ExitFee_StandalonePayoffInsideDelay() public {
        /* Originate with an Exit fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_exitFee());

        /* Pay the first window late with no fee */
        _payWindow(terms, _deadline(terms, 0) + LATE, 0, 0, 0);

        /* Move one hour, still inside the delay */
        skip(1 hours);

        /* Read the balance */
        uint256 balance = _routerBalance(terms);

        /* Prepay the balance and the Exit fee */
        _checkedRepay(terms, balance + EXIT_FEE, balance + EXIT_FEE, 0, balance);

        /* Loan is closed */
        _assertClosed(terms);
    }

    /*------------------------------------------------------------------------*/
    /* Test: Repayment fee recipients */
    /*------------------------------------------------------------------------*/

    function test__RepaymentFee_OtherLender() public {
        /* Originate for another lender with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms =
            _originateOtherLenderWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Compute the fee of the first window */
        uint256 fee = _proratedFee(terms);

        /* Pay late and check that StakedUSDai books only the fee */
        assertEq(_payWindow(terms, _deadline(terms, 0) + LATE, 0, fee, 0), fee, "booked not fee");
    }

    function test__RepaymentFee_PlainRecipient() public {
        /* Build a balance Repayment fee to a plain account */
        ILoanRouterV2.FeeSpec memory feeSpec = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Repayment,
            recipient: users.feeRecipient,
            model: ratioFeeModel,
            options: abi.encode(MODE_BALANCE, BALANCE_FEE_RATE)
        });

        /* Originate with the fee */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(feeSpec);

        /* Compute the balance fee */
        uint256 fee = Math.mulDiv(_routerBalance(terms), BALANCE_FEE_RATE, FIXED_POINT_SCALE, Math.Rounding.Ceil);

        /* Read the fee recipient balance */
        uint256 recipientBefore = IERC20(address(usdai)).balanceOf(users.feeRecipient);

        /* Pay late and check that StakedUSDai books no fee */
        _payWindow(terms, _deadline(terms, 0) + LATE, 0, fee, 0);

        /* Fee recipient gets the fee */
        assertEq(IERC20(address(usdai)).balanceOf(users.feeRecipient), recipientBefore + fee, "recipient fee");
    }

    function test__RepaymentFee_TwelveLateWindows() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Snapshot before the payments */
        Accounting memory start = _accounting();

        /* Sum the booked cash of every event */
        uint256 total;

        /* Pay twelve windows late inside the delay */
        for (uint256 i; i < 12; i++) {
            /* Pay one window and add its cash */
            total += _payWindow(terms, _deadline(terms, i) + LATE, 0, _proratedFee(terms), 0);
        }

        /* Snapshot after the payments */
        Accounting memory end = _accounting();

        /* Deposits gain the sum of the event cash */
        assertEq(end.deposits - start.deposits, total, "total deposits");

        /* Token balance gains the same cash */
        assertEq(end.tokens - start.tokens, total, "total tokens");
    }

    /*------------------------------------------------------------------------*/
    /* Test: Refinance and resale fees inside the delay */
    /*------------------------------------------------------------------------*/

    function test__RefinanceFee_InsideDelay() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Pay the first window late inside the delay */
        _payWindow(terms, _deadline(terms, 0) + LATE, 0, _proratedFee(terms), 0);

        /* Move one hour, still inside the delay */
        skip(1 hours);

        /* Build refinance terms with the same tranche */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(terms);

        /* Charge a ratio fee on the old balance */
        newTerms.feeSpecs[0].model = ratioFeeModel;

        /* Set the refinance fee rate */
        newTerms.feeSpecs[0].options = abi.encode(MODE_AMOUNT, REFINANCE_FEE_RATE);

        /* Read the old balance */
        uint256 balance = _routerBalance(terms);

        /* Compute the refinance fee */
        uint256 fee = Math.mulDiv(balance, REFINANCE_FEE_RATE, FIXED_POINT_SCALE, Math.Rounding.Ceil);

        /* Fund the borrower for the fee */
        deal(address(usdai), users.borrower, fee);

        /* Approve the router */
        vm.prank(users.borrower);
        IERC20(address(usdai)).approve(address(loanRouter), fee);

        /* Snapshot before the refinance */
        Accounting memory before = _snapshot(_loanHash(terms));

        /* Refinance as the originator */
        loanRouter.refinance(terms, newTerms, balance);

        /* Snapshot after the refinance */
        Accounting memory after_ = _accounting();

        /* StakedUSDai books only the fee */
        _assertBooked(before, after_, fee, 0, 0);

        /* Refinance removes the accrued interest */
        assertEq(after_.accrued, 0, "accrued after");

        /* Borrower paid the whole fee */
        assertEq(IERC20(address(usdai)).balanceOf(users.borrower), 0, "borrower balance");

        /* Old entry is gone */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "old entry");

        /* New entry carries the pending balance from now */
        _assertLoanEntry(_loanHash(newTerms), before.pending, uint64(vm.getBlockTimestamp()));
    }

    function test__ResaleFee_InsideDelay() public {
        /* Originate with a Repayment fee to StakedUSDai */
        ILoanRouterV2.LoanTermsV2 memory terms = _originateWithFee(_proratedRepaymentFee(address(stakedUsdai)));

        /* Pay the first window late inside the delay */
        _payWindow(terms, _deadline(terms, 0) + LATE, 0, _proratedFee(terms), 0);

        /* Move past the delay, when the next window is due and a resale is allowed */
        vm.warp(_deadline(terms, 0) + INTEREST_DELAY + 1);

        /* Build resale terms at the same rates */
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildResaleTerms(terms, 0, RATE, RATE, SOLD_AMOUNT);

        /* Send the resale premium to StakedUSDai */
        newTerms.feeSpecs[newTerms.feeSpecs.length - 1].recipient = address(stakedUsdai);

        /* Read the last repayment of the old entry */
        uint64 lastRepayment = _loanLastRepayment(_loanHash(terms));

        /* Snapshot before the resale */
        Accounting memory before = _snapshot(_loanHash(terms));

        /* Resell part of the tranche */
        (uint256 principal, uint256 interest) = _resell(terms, newTerms, 0);

        /* Snapshot after the resale */
        Accounting memory after_ = _accounting();

        /* Buyer pays prorated interest since the late deadline */
        assertGt(interest, 0, "zero resale interest");

        /* Compute the sold pending balance */
        uint256 pendingDrop = Math.min(before.pending, principal);

        /* Compute the kept pending balance */
        uint256 kept = before.pending - pendingDrop;

        /* Kept share accrues from the last repayment */
        assertEq(
            after_.accrued, RATE * kept * (vm.getBlockTimestamp() - lastRepayment) / FIXED_POINT_SCALE, "accrued after"
        );

        /* StakedUSDai books the sale and the premium */
        _assertBooked(before, after_, principal + interest + PREMIUM, _adminFee(interest), pendingDrop);

        /* Old entry is gone */
        assertEq(_loanLastRepayment(_loanHash(terms)), 0, "old entry");

        /* New entry keeps the accrual clock */
        _assertLoanEntry(_loanHash(newTerms), kept, lastRepayment);
    }
}
