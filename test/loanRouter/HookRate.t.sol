// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {IAggregatorV3} from "@usdai-loan-router-contracts/interfaces/IAggregatorV3.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {BaseGracePeriodDelayTest} from "./GracePeriodDelayBase.t.sol";

/**
 * @title Mock SOFR feed with rounds that the test publishes
 */
contract MockSOFRFeed is IAggregatorV3 {
    /* Round ID offset of phase one */
    uint80 internal constant PHASE_OFFSET = uint80(1) << 64;

    /* Answers of the rounds in order */
    int256[] internal _answers;

    /* Update timestamps of the rounds in order */
    uint256[] internal _updatedAts;

    function decimals() external pure returns (uint8) {
        return 8;
    }

    function pushRound(int256 answer, uint256 updatedAt) external {
        _answers.push(answer);
        _updatedAts.push(updatedAt);
    }

    function getRoundData(
        uint80 roundId
    ) public view returns (uint80, int256, uint256, uint256, uint80) {
        /* Index of the round in phase one, which starts at round one */
        uint256 index = roundId - PHASE_OFFSET;

        /* Return an empty round when the round does not exist */
        if (index == 0 || index > _updatedAts.length) return (roundId, 0, 0, 0, roundId);

        return (roundId, _answers[index - 1], _updatedAts[index - 1], _updatedAts[index - 1], roundId);
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return getRoundData(PHASE_OFFSET + uint80(_updatedAts.length));
    }
}

/**
 * @title StakedUSDai accrues at the rate that the loan router hooks report
 * @notice A SOFR loan reports SOFR plus the tranche spread. The feed answer changes each day, so each window has a
 * different rate and a rate from the wrong window fails the test.
 */
contract HookRateTest is BaseGracePeriodDelayTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* SOFR answer of the first feed day, 4% with 8 decimals */
    uint256 internal constant FIRST_ANSWER = 400_000_000;

    /* Increase of the SOFR answer each day, 0.01% with 8 decimals */
    uint256 internal constant ANSWER_STEP = 1_000_000;

    /* Divisor that converts a feed answer to a per-second rate */
    uint256 internal constant RATE_SCALE = 100 * 1e8 * 360 days;

    /* Time of day of each feed round */
    uint256 internal constant FEED_TIME_OF_DAY = 14 hours;

    /* Maximum age of the fixing round before the cutoff */
    uint256 internal constant MAX_AGE = 30 hours;

    /* Amount of a prepayment */
    uint256 internal constant PREPAYMENT = 10_000_000 ether;

    /*------------------------------------------------------------------------*/
    /* State */
    /*------------------------------------------------------------------------*/

    /* SOFR interest rate model */
    address internal sofrModel;

    /* Start of the first day with a feed round */
    uint256 internal firstFeedDay;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public override {
        super.setUp();

        /* Deploy the feed with one round each day around the test period, 0.01% more each day */
        MockSOFRFeed feed = new MockSOFRFeed();
        firstFeedDay = block.timestamp / 1 days * 1 days - 10 days;
        for (uint256 i; i <= 130; i++) {
            feed.pushRound(int256(FIRST_ANSWER + i * ANSWER_STEP), firstFeedDay + i * 1 days + FEED_TIME_OF_DAY);
        }

        /* Deploy ScheduleLogic which the model links against */
        address scheduleLogicLib = _deployFromHex(
            vm.parseJsonString(vm.readFile("externalOut/ScheduleLogic.sol/ScheduleLogic.json"), ".bytecode.object"), ""
        );

        /* Read, link, and deploy the SOFR model */
        string memory json = vm.readFile("externalOut/SOFRInterestRateModel.sol/SOFRInterestRateModel.json");
        bytes memory modelHex = bytes(vm.parseJsonString(json, ".bytecode.object"));
        _linkLibrary(modelHex, json, "src/ScheduleLogic.sol", "ScheduleLogic", scheduleLogicLib);
        sofrModel = _deployFromHex(string(modelHex), abi.encode(address(feed), MAX_AGE));
    }

    /*------------------------------------------------------------------------*/
    /* Helpers */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Encode the SOFR model options with no base rate floor
     * @param interestDelay Grace period interest delay in seconds
     * @return Encoded SOFR model options
     */
    function _sofrOptions(
        uint64 interestDelay
    ) internal pure returns (bytes memory) {
        return abi.encode(
            RATE_MODEL_OPTIONS_VERSION,
            false,
            uint64(GRACE_PERIOD_DURATION),
            interestDelay,
            uint256(GRACE_PERIOD_RATE),
            uint256(0)
        );
    }

    /**
     * @notice Originate a SOFR loan with StakedUSDai as the lender at a spread of RATE
     * @param interestDelay Grace period interest delay in seconds
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateSOFRLoan(
        uint64 interestDelay
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Build the loan terms with the spread as the tranche rate */
        terms = _loanTerms(PRINCIPAL, RATE, collateralTokenIds);

        /* Point the rate spec at the SOFR model */
        terms.interestRateSpec.model = sofrModel;
        terms.interestRateSpec.options = _sofrOptions(interestDelay);

        /* Originate the loan */
        loanTermsHash = _originateTerms(terms);
    }

    /**
     * @notice Read the origination timestamp of a loan
     * @param terms Loan terms
     * @return originationTimestamp Origination timestamp
     */
    function _originationTimestamp(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (uint64 originationTimestamp) {
        (,, originationTimestamp,) = loanRouter.loanState(_loanHash(terms));
    }

    /**
     * @notice Compute the SOFR base rate of a window from its start
     * @dev The fixing cutoff is the start of the weekday before the window start day, so with one round each day the
     * fixing round is the round of the day before the cutoff: Thursday for a window that starts on Saturday, Sunday or
     * Monday, and two days before the window start day otherwise
     * @param windowStart Window start timestamp
     * @return Per-second base rate (1e18-scaled)
     */
    function _baseRate(
        uint256 windowStart
    ) internal view returns (uint256) {
        /* Day of the window start and its day of the week, 0 for Monday to 6 for Sunday */
        uint256 day = windowStart / 1 days;
        uint256 weekday = (day + 3) % 7;

        /* Days from the window start day back to the cutoff day, as in the model */
        uint256 cutoffDays = weekday == 0 ? 3 : weekday == 6 ? 2 : 1;

        /* Index of the fixing day, the day before the cutoff day, in the feed */
        uint256 index = ((day - cutoffDays - 1) * 1 days - firstFeedDay) / 1 days;

        return (FIRST_ANSWER + index * ANSWER_STEP) * 1e18 / RATE_SCALE;
    }

    /**
     * @notice Check that a loan and the pool accrue at a rate on the pending balance of the loan
     * @param loanHash Loan terms hash
     * @param rate Expected per-second rate (1e18-scaled)
     */
    function _assertAccrualRate(bytes32 loanHash, uint256 rate) internal view {
        assertGt(_loanPendingBalance(loanHash), 0, "pending balance");
        assertEq(_loanAccrualRate(loanHash), rate * _loanPendingBalance(loanHash), "loan accrual rate");
        assertEq(stakedUsdai.accrualRate(), rate * _loanPendingBalance(loanHash), "pool accrual rate");
    }

    /*------------------------------------------------------------------------*/
    /* Tests: origination */
    /*------------------------------------------------------------------------*/

    function test__HookRate_OriginationAccruesAtSOFRPlusSpread() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateSOFRLoan(0);

        /* Loan accrues at the window 0 fixing plus the spread, not at the tranche rate */
        _assertAccrualRate(loanHash, _baseRate(_originationTimestamp(terms)) + RATE);
        assertEq(_loanPendingBalance(loanHash), PRINCIPAL, "pending balance");
    }

    /*------------------------------------------------------------------------*/
    /* Tests: repayment */
    /*------------------------------------------------------------------------*/

    function test__HookRate_OnTimeRepaymentsUseFixingOfEachWindow() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateSOFRLoan(0);
        uint64 origination = _originationTimestamp(terms);
        uint64 deadline0 = _deadline(terms, 0);
        uint64 deadline1 = _deadline(terms, 1);

        /* Each window has a different fixing */
        assertNotEq(_baseRate(deadline0), _baseRate(origination), "window 1 fixing");
        assertNotEq(_baseRate(deadline1), _baseRate(deadline0), "window 2 fixing");

        /* Estimated interest at the deadline of window 0 matches the window 0 rate */
        vm.warp(deadline0);
        Accounting memory before = _accounting();
        assertApproxEqAbs(
            before.accrued,
            PRINCIPAL * (_baseRate(origination) + RATE) * (deadline0 - origination) / FIXED_POINT_SCALE,
            1,
            "window 0 accrued"
        );

        /* Pay window 0 on time, and NAV does not jump */
        _repayQuoteAt(terms, deadline0);
        assertApproxEqAbs(_accounting().nav, before.nav, 10, "window 0 nav");

        /* Window 1 accrues at the window 1 fixing plus the spread */
        _assertAccrualRate(loanHash, _baseRate(deadline0) + RATE);

        /* Estimated interest at the deadline of window 1 matches the window 1 rate */
        vm.warp(deadline1);
        before = _accounting();
        assertApproxEqAbs(
            before.accrued,
            _loanPendingBalance(loanHash) * (_baseRate(deadline0) + RATE) * (deadline1 - deadline0) / FIXED_POINT_SCALE,
            1,
            "window 1 accrued"
        );

        /* Pay window 1 on time, and NAV does not jump */
        _repayQuoteAt(terms, deadline1);
        assertApproxEqAbs(_accounting().nav, before.nav, 10, "window 1 nav");

        /* Window 2 accrues at the window 2 fixing plus the spread */
        _assertAccrualRate(loanHash, _baseRate(deadline1) + RATE);
    }

    function test__HookRate_LateRepaymentUsesFixingOfNextWindowStart() public {
        /* Originate the loan with no grace period delay */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateSOFRLoan(0);
        uint64 deadline0 = _deadline(terms, 0);

        /* Pay window 0 five days late, in the grace period */
        uint64 paidAt = deadline0 + 5 days;
        assertNotEq(_baseRate(paidAt), _baseRate(deadline0), "fixing of the payment day");
        _repayQuoteAt(terms, paidAt);

        /* Window 1 accrues at the fixing of its start, not at the fixing of the payment day */
        _assertAccrualRate(loanHash, _baseRate(deadline0) + RATE);
    }

    function test__HookRate_PrepaymentKeepsCurrentWindowRate() public {
        /* Originate the loan with a grace period delay */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateSOFRLoan(INTEREST_DELAY);
        uint64 deadline0 = _deadline(terms, 0);

        /* Pay window 0 on time */
        _repayQuoteAt(terms, deadline0);
        uint256 pendingBefore = _loanPendingBalance(loanHash);

        /* Prepay two days after the deadline, in the amendable period, on a day with a different fixing */
        vm.warp(deadline0 + 2 days);
        assertNotEq(_baseRate(block.timestamp), _baseRate(deadline0), "fixing of the prepayment day");
        _repay(terms, PREPAYMENT);

        /* Prepayment reduces the pending balance and does not move to the next window */
        assertEq(_loanPendingBalance(loanHash), pendingBefore - PREPAYMENT, "pending balance");
        (, uint16 repaymentCount,,) = loanRouter.loanState(loanHash);
        assertEq(repaymentCount, 1, "repayment count");

        /* Loan keeps the window 1 rate on the new pending balance */
        _assertAccrualRate(loanHash, _baseRate(deadline0) + RATE);
    }

    /*------------------------------------------------------------------------*/
    /* Tests: refinance */
    /*------------------------------------------------------------------------*/

    function test__HookRate_RefinanceUsesCurrentWindowRateOfNewLoan() public {
        /* Originate the loan with a grace period delay */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateSOFRLoan(INTEREST_DELAY);
        uint64 deadline0 = _deadline(terms, 0);

        /* Pay window 0 on time */
        _repayQuoteAt(terms, deadline0);
        uint256 pendingBefore = _loanPendingBalance(loanHash);

        /* Refinance to 80% of the tranche amount two days after the deadline, in the amendable
         * period, on a day with a different fixing */
        vm.warp(deadline0 + 2 days);
        assertNotEq(_baseRate(block.timestamp), _baseRate(deadline0), "fixing of the refinance day");
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinance(terms, PRINCIPAL * 4 / 5);
        bytes32 newLoanHash = _loanHash(newTerms);

        /* Old loan entry is closed */
        assertEq(_loanAccrualRate(loanHash), 0, "old loan accrual rate");
        assertEq(_loanPendingBalance(loanHash), 0, "old loan pending balance");

        /* New loan carries 80% of the pending balance at the window 1 rate */
        assertApproxEqAbs(_loanPendingBalance(newLoanHash), pendingBefore * 4 / 5, 10, "new loan pending balance");
        _assertAccrualRate(newLoanHash, _baseRate(deadline0) + RATE);
    }

    function test__HookRate_RefinanceFromFixedRateToSOFR() public {
        /* Originate a fixed-rate loan with a grace period delay */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) =
            _originateDelayLoan(PRINCIPAL, RATE, INTEREST_DELAY);
        uint64 deadline0 = _deadline(terms, 0);

        /* Pay window 0 on time, and the loan accrues at the tranche rate */
        _repayQuoteAt(terms, deadline0);
        uint256 pendingBefore = _loanPendingBalance(loanHash);
        _assertAccrualRate(loanHash, RATE);

        /* Refinance to the SOFR model with the same amount one day after the deadline */
        vm.warp(deadline0 + 1 days);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _refinanceTerms(terms);
        newTerms.interestRateSpec.model = sofrModel;
        newTerms.interestRateSpec.options = _sofrOptions(INTEREST_DELAY);
        ILoanRouterV2(address(loanRouter)).refinance(terms, newTerms, _routerBalance(terms));
        bytes32 newLoanHash = _loanHash(newTerms);

        /* New loan carries the pending balance at the window 1 fixing plus the spread */
        assertEq(_loanPendingBalance(newLoanHash), pendingBefore, "new loan pending balance");
        _assertAccrualRate(newLoanHash, _baseRate(deadline0) + RATE);
    }

    /*------------------------------------------------------------------------*/
    /* Tests: resale */
    /*------------------------------------------------------------------------*/

    function test__HookRate_PartialResaleUsesCurrentWindowRateOfNewLoan() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanHash) = _originateSOFRLoan(0);
        uint64 deadline0 = _deadline(terms, 0);
        uint64 deadline1 = _deadline(terms, 1);

        /* Pay window 0 on time */
        _repayQuoteAt(terms, deadline0);
        uint256 pendingBefore = _loanPendingBalance(loanHash);

        /* Sell 95% of the tranche at new spreads in the middle of window 1 */
        vm.warp(deadline0 + (deadline1 - deadline0) / 2);
        assertNotEq(_baseRate(block.timestamp), _baseRate(deadline0), "fixing of the resale day");
        ILoanRouterV2.LoanTermsV2 memory newTerms = _resellTranche(terms, 0, SOLD_AMOUNT, true);
        bytes32 newLoanHash = _loanHash(newTerms);

        /* Seller spread changed */
        assertNotEq(newTerms.trancheSpecs[0].rate, RATE, "seller spread");

        /* Old loan entry is closed */
        assertEq(_loanAccrualRate(loanHash), 0, "old loan accrual rate");

        /* Kept share accrues at the window 1 fixing plus the new seller spread */
        assertApproxEqAbs(
            _loanPendingBalance(newLoanHash),
            pendingBefore * (PRINCIPAL - SOLD_AMOUNT) / PRINCIPAL,
            10,
            "new loan pending balance"
        );
        _assertAccrualRate(newLoanHash, _baseRate(deadline0) + newTerms.trancheSpecs[0].rate);

        /* Pay window 1 on time, and NAV does not jump */
        vm.warp(deadline1);
        uint256 navBefore = _accounting().nav;
        _repayQuoteAt(newTerms, deadline1);
        assertApproxEqAbs(_accounting().nav, navBefore, NAV_TOLERANCE, "window 1 nav");

        /* Window 2 accrues at the window 2 fixing plus the new seller spread */
        _assertAccrualRate(newLoanHash, _baseRate(deadline1) + newTerms.trancheSpecs[0].rate);
    }

    function test__HookRate_FullResaleClosesLoan() public {
        /* Originate the loan */
        (ILoanRouterV2.LoanTermsV2 memory terms,) = _originateSOFRLoan(0);
        uint64 deadline0 = _deadline(terms, 0);
        uint64 deadline1 = _deadline(terms, 1);

        /* Pay window 0 on time */
        _repayQuoteAt(terms, deadline0);

        /* Sell the whole tranche in the middle of window 1 */
        vm.warp(deadline0 + (deadline1 - deadline0) / 2);
        ILoanRouterV2.LoanTermsV2 memory newTerms = _buildFullResaleTerms(terms, 0);
        _resell(terms, newTerms, 0);

        /* StakedUSDai has no loan state left */
        _assertNoLoanState();
    }
}
