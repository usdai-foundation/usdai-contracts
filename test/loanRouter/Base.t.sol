// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.29;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";

import {BaseTest} from "../Base.t.sol";

import {ICollateralTimelock} from "@usdai-loan-router-contracts/interfaces/ICollateralTimelock.sol";
import {IDepositTimelock} from "@usdai-loan-router-contracts/interfaces/IDepositTimelock.sol";
import {ILoanRouterV2} from "@usdai-loan-router-contracts/interfaces/ILoanRouterV2.sol";

import {TestERC721} from "test/tokens/TestERC721.sol";

/**
 * @title Base test setup for LoanRouter Position Manager
 * @author USD.AI Foundation
 */
abstract contract BaseLoanRouterTest is BaseTest {
    /*------------------------------------------------------------------------*/
    /* Constants */
    /*------------------------------------------------------------------------*/

    /* Time constants */
    uint16 internal constant DURATION_DAYS = 1080; // 3 years - 5 days
    uint8 internal constant REPAYMENT_DAY = 1;
    uint64 internal constant GRACE_PERIOD_DURATION = 30 days;

    /* Rate constants (per second) */
    uint256 internal constant GRACE_PERIOD_RATE = 1585489599; // 5% APR in per-second rate (scaled by 1e18)
    uint256 internal constant RATE_10_PCT = 3171469679; // 10% APR (per-second, 1e18 scaled)

    /* Interest rate model options version */
    uint8 internal constant RATE_MODEL_OPTIONS_VERSION = 3;

    /* Number of NFTs minted for collateral */
    uint256 internal constant NUM_TOKEN_IDS = 128;

    /* StakedUSDai loans storage location (erc7201:stakedUSDai.loans) */
    bytes32 internal constant LOANS_STORAGE_LOCATION =
        0xeedf9bea8709bd441d5da250df505e80fc82bec74f9f1df28edf19fa1ed4bd00;

    /*------------------------------------------------------------------------*/
    /* Contract instances */
    /*------------------------------------------------------------------------*/

    address internal interestRateModel;
    address internal usdaiSwapAdapter;
    address internal originationFeeModel;

    /* Fee and interest rate models deployed from the loan router artifacts */
    address internal feeModel;
    address internal rateModel;

    TestERC721 internal testNFT;

    /*------------------------------------------------------------------------*/
    /* Test state */
    /*------------------------------------------------------------------------*/

    uint256[] internal collateralTokenIds;
    uint256[] internal collateralTokenIds2;

    /*------------------------------------------------------------------------*/
    /* Setup */
    /*------------------------------------------------------------------------*/

    function setUp() public virtual override {
        super.setUp();

        deployTestNFT();
        deploySentinels();

        setupCollateral();
        simulateYieldDeposit(10_000_000 ether);

        grantEscrowTimelockRoles();
    }

    /*------------------------------------------------------------------------*/
    /* Deployment functions */
    /*------------------------------------------------------------------------*/

    /**
     * @notice Stuff plausible non-zero addresses into LoanTermsV2 fields that the mock
     *         router never dereferences. Real fee/rate/adapter contracts would replace
     *         these in production.
     */
    function deploySentinels() internal {
        interestRateModel = makeAddr("interestRateModel");
        usdaiSwapAdapter = makeAddr("usdaiSwapAdapter");
        originationFeeModel = makeAddr("originationFeeModel");
    }

    function deployTestNFT() internal {
        vm.startPrank(users.deployer);
        testNFT = new TestERC721("TestNFT", "TNFT", "https://testnft.com/token/");
        vm.stopPrank();
    }

    /*------------------------------------------------------------------------*/
    /* Setup functions */
    /*------------------------------------------------------------------------*/

    function setupCollateral() internal {
        vm.startPrank(users.deployer);

        collateralTokenIds = new uint256[](NUM_TOKEN_IDS);
        for (uint256 i = 0; i < NUM_TOKEN_IDS; i++) {
            uint256 tokenId = 1000 + i;
            testNFT.mint(users.borrower, tokenId);
            collateralTokenIds[i] = tokenId;
        }

        collateralTokenIds2 = new uint256[](NUM_TOKEN_IDS);
        for (uint256 i = 0; i < NUM_TOKEN_IDS; i++) {
            uint256 tokenId = 2000 + i;
            testNFT.mint(users.borrower, tokenId);
            collateralTokenIds2[i] = tokenId;
        }

        vm.stopPrank();

        vm.startPrank(users.borrower);
        testNFT.setApprovalForAll(address(collateralTimelock), true);
        IERC20(USDC).approve(address(loanRouter), type(uint256).max);
        vm.stopPrank();
    }

    /*------------------------------------------------------------------------*/
    /* Helper functions */
    /*------------------------------------------------------------------------*/

    function createLoanTerms(
        uint256 principal
    ) internal view virtual returns (ILoanRouterV2.LoanTermsV2 memory) {
        return createLoanTerms(principal, collateralTokenIds);
    }

    function createLoanTerms(
        uint256 principal,
        uint256[] memory _collateralTokenIds
    ) internal view virtual returns (ILoanRouterV2.LoanTermsV2 memory) {
        return createLoanTerms(principal, _collateralTokenIds, USDC);
    }

    function createLoanTerms(
        uint256 principal,
        uint256[] memory _collateralTokenIds,
        address currencyToken
    ) internal view returns (ILoanRouterV2.LoanTermsV2 memory) {
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](1);
        trancheSpecs[0] =
            ILoanRouterV2.TrancheSpec({lender: address(stakedUsdai), amount: principal, rate: RATE_10_PCT});

        ILoanRouterV2.FeeSpec[] memory feeSpecs = new ILoanRouterV2.FeeSpec[](1);
        feeSpecs[0] = ILoanRouterV2.FeeSpec({
            kind: ILoanRouterV2.FeeKind.Origination,
            recipient: users.feeRecipient,
            model: originationFeeModel,
            options: abi.encode(uint256(principal / 100))
        });

        return ILoanRouterV2.LoanTermsV2({
            expiration: uint64(block.timestamp + 7 days),
            borrower: users.borrower,
            currencyToken: currencyToken,
            collateralToken: address(testNFT),
            collateralTokenIds: _collateralTokenIds,
            trancheSpecs: trancheSpecs,
            feeSpecs: feeSpecs,
            interestRateSpec: ILoanRouterV2.InterestRateSpec({
                model: interestRateModel,
                options: abi.encode(uint64(GRACE_PERIOD_DURATION), uint256(GRACE_PERIOD_RATE))
            }),
            repaymentSpec: ILoanRouterV2.RepaymentSpec({
                day: REPAYMENT_DAY,
                totalDurationDays: DURATION_DAYS,
                timezoneOffsetSeconds: 0
            }),
            approvalAddresses: new address[](0),
            options: ""
        });
    }

    function warp(
        uint256 timeInSeconds
    ) internal {
        vm.warp(block.timestamp + timeInSeconds);
    }

    function calculateExpectedInterest(
        uint256 principal,
        uint256 rate,
        uint256 duration
    ) internal pure returns (uint256) {
        return (principal * rate * duration) / FIXED_POINT_SCALE;
    }

    /**
     * @notice Originate a USDai loan through the real LoanRouterV2 with StakedUSDai as the lender
     * @param principal Principal amount in USDai
     * @param rate Origination rate per second scaled by 1e18
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateLoan(
        uint256 principal,
        uint256 rate
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        return _originateLoan(principal, rate, collateralTokenIds);
    }

    /**
     * @notice Build single-tranche USDai loan terms with StakedUSDai as the lender and real fee and rate models
     * @param principal Principal amount in USDai
     * @param rate Origination rate per second scaled by 1e18
     * @param tokenIds Collateral token IDs
     * @return terms Loan terms
     */
    function _loanTerms(
        uint256 principal,
        uint256 rate,
        uint256[] memory tokenIds
    ) internal view returns (ILoanRouterV2.LoanTermsV2 memory terms) {
        /* Build standard terms with the origination rate */
        terms = createLoanTerms(principal, tokenIds, address(usdai));

        /* Set the origination rate */
        terms.trancheSpecs[0].rate = rate;

        /* Point the fee spec at the real fee model */
        terms.feeSpecs[0].model = feeModel;

        /* Point the rate spec at the real rate model */
        terms.interestRateSpec.model = rateModel;

        /* Set the grace period options */
        terms.interestRateSpec.options = _rateModelOptions(0);
    }

    /**
     * @notice Encode the interest rate model options with a grace period interest delay
     * @param interestDelay Time after a repayment deadline with no grace period interest in seconds
     * @return Encoded interest rate model options
     */
    function _rateModelOptions(
        uint64 interestDelay
    ) internal pure returns (bytes memory) {
        return abi.encode(
            RATE_MODEL_OPTIONS_VERSION, false, uint64(GRACE_PERIOD_DURATION), interestDelay, uint256(GRACE_PERIOD_RATE)
        );
    }

    /**
     * @notice Originate a USDai loan with the given collateral through the real LoanRouterV2 with StakedUSDai as the
     *         lender
     * @param principal Principal amount in USDai
     * @param rate Origination rate per second scaled by 1e18
     * @param tokenIds Collateral token IDs
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateLoan(
        uint256 principal,
        uint256 rate,
        uint256[] memory tokenIds
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Build the loan terms */
        terms = _loanTerms(principal, rate, tokenIds);

        /* Originate the loan */
        loanTermsHash = _originateTerms(terms);
    }

    /**
     * @notice Originate single-tranche USDai loan terms through the real LoanRouterV2 with StakedUSDai as the lender
     * @param terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateTerms(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal returns (bytes32 loanTermsHash) {
        /* Read the principal */
        uint256 principal = terms.trancheSpecs[0].amount;

        /* Hash the loan terms */
        loanTermsHash = _loanHash(terms);

        /* Borrower escrows the collateral into the collateral timelock */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Fund StakedUSDai with the principal and deposit it into the deposit timelock */
        deal(address(usdai), address(stakedUsdai), IERC20(address(usdai)).balanceOf(address(stakedUsdai)) + principal);
        vm.startPrank(address(stakedUsdai));
        IERC20(address(usdai)).approve(address(depositTimelock), principal);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), principal, terms.expiration
        );
        vm.stopPrank();

        /* Build the deposit info for the deposit timelock */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](1);
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});

        /* Originate the loan on-chain */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("ORIGINATOR_ROLE"), users.admin);
        vm.prank(users.admin);
        loanRouter.originate(terms, depositInfos, new bytes[](0));
    }

    /**
     * @notice Originate a two-tranche USDai loan with StakedUSDai as the second tranche lender
     * @param otherLender First tranche lender
     * @param otherPrincipal First tranche principal in USDai
     * @param principal Second tranche principal in USDai
     * @param rate Origination rate per second scaled by 1e18
     * @return terms Loan terms
     * @return loanTermsHash Loan terms hash
     */
    function _originateTwoTrancheLoan(
        address otherLender,
        uint256 otherPrincipal,
        uint256 principal,
        uint256 rate
    ) internal returns (ILoanRouterV2.LoanTermsV2 memory terms, bytes32 loanTermsHash) {
        /* Build standard terms with the total principal */
        terms = createLoanTerms(otherPrincipal + principal, collateralTokenIds, address(usdai));

        /* Split the principal into two tranches with StakedUSDai second */
        ILoanRouterV2.TrancheSpec[] memory trancheSpecs = new ILoanRouterV2.TrancheSpec[](2);
        trancheSpecs[0] = ILoanRouterV2.TrancheSpec({lender: otherLender, amount: otherPrincipal, rate: rate});
        trancheSpecs[1] = ILoanRouterV2.TrancheSpec({lender: address(stakedUsdai), amount: principal, rate: rate});
        terms.trancheSpecs = trancheSpecs;

        /* Point the fee and rate specs at real models */
        terms.feeSpecs[0].model = feeModel;
        terms.interestRateSpec.model = rateModel;
        terms.interestRateSpec.options = _rateModelOptions(0);

        /* Hash the loan terms */
        loanTermsHash = _loanHash(terms);

        /* Borrower escrows the collateral into the collateral timelock */
        vm.prank(users.borrower);
        ICollateralTimelock(address(collateralTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(testNFT), terms.collateralTokenIds, terms.expiration
        );

        /* Let the other lender deposit into the deposit timelock */
        vm.prank(users.admin);
        IAccessControl(address(depositTimelock)).grantRole(keccak256("DEPOSITOR_ROLE"), otherLender);

        /* Fund the other lender with its principal and deposit it into the deposit timelock */
        deal(address(usdai), otherLender, otherPrincipal);
        vm.startPrank(otherLender);
        IERC20(address(usdai)).approve(address(depositTimelock), otherPrincipal);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), otherPrincipal, terms.expiration
        );
        vm.stopPrank();

        /* Fund StakedUSDai with its principal and deposit it into the deposit timelock */
        deal(address(usdai), address(stakedUsdai), IERC20(address(usdai)).balanceOf(address(stakedUsdai)) + principal);
        vm.startPrank(address(stakedUsdai));
        IERC20(address(usdai)).approve(address(depositTimelock), principal);
        IDepositTimelock(address(depositTimelock)).deposit(
            address(loanRouter), loanTermsHash, address(usdai), principal, terms.expiration
        );
        vm.stopPrank();

        /* Build the deposit info for both tranches */
        ILoanRouterV2.LenderDepositInfo[] memory depositInfos = new ILoanRouterV2.LenderDepositInfo[](2);
        depositInfos[0] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});
        depositInfos[1] =
            ILoanRouterV2.LenderDepositInfo({depositType: ILoanRouterV2.DepositType.DepositTimelock, data: ""});

        /* Originate the loan on-chain */
        vm.prank(users.admin);
        IAccessControl(address(loanRouter)).grantRole(keccak256("ORIGINATOR_ROLE"), users.admin);
        vm.prank(users.admin);
        loanRouter.originate(terms, depositInfos, new bytes[](0));
    }

    /**
     * @notice Hash loan terms the way the router does
     * @param terms Loan terms
     * @return Loan terms hash
     */
    function _loanHash(
        ILoanRouterV2.LoanTermsV2 memory terms
    ) internal view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, terms));
    }

    /**
     * @notice Deploy the real AbsoluteFeeModel from the loan-router artifacts
     * @return Fee model address
     */
    function _deployAbsoluteFeeModel() internal returns (address) {
        string memory json = vm.readFile("externalOut/AbsoluteFeeModel.sol/AbsoluteFeeModel.json");
        return _deployFromHex(vm.parseJsonString(json, ".bytecode.object"), "");
    }

    /**
     * @notice Deploy the real SimpleInterestRateModel, linking ScheduleLogic
     * @return Interest rate model address
     */
    function _deploySimpleInterestRateModel() internal returns (address) {
        /* Deploy ScheduleLogic which the model links against */
        address scheduleLogicLib = _deployFromHex(
            vm.parseJsonString(vm.readFile("externalOut/ScheduleLogic.sol/ScheduleLogic.json"), ".bytecode.object"), ""
        );

        /* Read, link, and deploy the model */
        string memory json = vm.readFile("externalOut/SimpleInterestRateModel.sol/SimpleInterestRateModel.json");
        bytes memory modelHex = bytes(vm.parseJsonString(json, ".bytecode.object"));
        _linkLibrary(modelHex, json, "src/ScheduleLogic.sol", "ScheduleLogic", scheduleLogicLib);
        return _deployFromHex(string(modelHex), "");
    }

    function _loanSlot(
        bytes32 loanHash
    ) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode(loanHash, uint256(LOANS_STORAGE_LOCATION) + 5)));
    }

    function _loanAccrualRate(
        bytes32 loanHash
    ) internal view returns (uint256) {
        return uint256(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash))));
    }

    function _loanPendingBalance(
        bytes32 loanHash
    ) internal view returns (uint256) {
        return uint256(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash) + 1)));
    }

    function _loanLastRepayment(
        bytes32 loanHash
    ) internal view returns (uint64) {
        return uint64(uint256(vm.load(address(stakedUsdai), bytes32(_loanSlot(loanHash) + 2))));
    }
}
