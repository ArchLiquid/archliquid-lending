// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ArchLiquidPriceOracle, AggregatorV3Interface} from "../src/lending/ArchLiquidPriceOracle.sol";
import {MockERC20, MockFeeToken, MockAggregator} from "./mocks/Mocks.sol";
import {ArchComptroller} from "../src/lending/ArchComptroller.sol";
import {ArchJumpRateModel} from "../src/lending/ArchJumpRateModel.sol";
import {ArchCErc20} from "../src/lending/ArchCErc20.sol";
import {Unitroller} from "compound/Unitroller.sol";
import {Comptroller} from "compound/Comptroller.sol";
import {ComptrollerInterface} from "compound/ComptrollerInterface.sol";
import {CErc20Immutable} from "compound/CErc20Immutable.sol";
import {CToken} from "compound/CToken.sol";
import {JumpRateModelV2} from "compound/JumpRateModelV2.sol";
import {InterestRateModel} from "compound/InterestRateModel.sol";
import {PriceOracle} from "compound/PriceOracle.sol";

contract MockDecimalsERC20 is MockERC20 {
    uint8 private immutable _customDecimals;

    constructor(uint8 decimals_) MockERC20("Decimals Test", "DEC") {
        _customDecimals = decimals_;
    }

    function decimals() public view override returns (uint8) {
        return _customDecimals;
    }
}

contract MutableDecimalsAggregator is MockAggregator {
    constructor(uint8 decimals_, int256 answer_) MockAggregator(decimals_, answer_) {}

    function setDecimals(uint8 decimals_) external {
        decimals = decimals_;
    }
}

/// @notice End-to-end test of the ArchLiquid lending market: Compound v2 core
///         accounting with ArchLiquid's timestamp-native cTokens and per-second
///         jump-rate model. Proves supply, collateral, borrow, clock safety,
///         oracle integration, and reserve accounting.
contract ArchLendingTest is Test {
    Unitroller unitroller;
    ArchComptroller comptroller; // the live comptroller (Unitroller proxy)
    ArchLiquidPriceOracle oracle;
    ArchJumpRateModel irm;

    MockERC20 usdc;
    MockERC20 stock; // an RWA stock token used as collateral
    ArchCErc20 cUSDC;
    ArchCErc20 cSTOCK;
    MockAggregator usdcFeed;
    MockAggregator stockFeed;

    address admin = address(this);
    address lender = makeAddr("lender");
    address borrower = makeAddr("borrower");

    function setUp() public {
        vm.warp(1_000_000); // off genesis for realistic timestamp accounting

        // ── Comptroller behind its Unitroller proxy (Compound wiring) ──
        unitroller = new Unitroller();
        ArchComptroller impl = new ArchComptroller();
        unitroller._setPendingImplementation(address(impl));
        impl._become(unitroller);
        comptroller = ArchComptroller(payable(address(unitroller)));

        oracle = new ArchLiquidPriceOracle(admin);
        comptroller._setPriceOracle(PriceOracle(address(oracle)));
        comptroller._setCloseFactor(0.5e18);
        comptroller._setLiquidationIncentive(1.08e18);

        // base 2%, slope 10% to kink 80%, jump 100% after
        irm = new ArchJumpRateModel(0.02e18, 0.1e18, 1e18, 0.8e18, admin);

        usdc = new MockERC20("USD Coin", "USDC");
        stock = new MockERC20("NVIDIA", "NVDAx");

        cUSDC = new ArchCErc20(
            address(usdc),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid USDC",
            "arUSDC",
            8,
            payable(admin),
            5
        );
        cSTOCK = new ArchCErc20(
            address(stock),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid NVDAx",
            "arNVDAx",
            8,
            payable(admin),
            5
        );

        // $1 USDC, $100 stock; 8-decimal feeds
        usdcFeed = new MockAggregator(8, 1e8);
        stockFeed = new MockAggregator(8, 100e8);
        usdcFeed.setAnswer(1e8, block.timestamp);
        stockFeed.setAnswer(100e8, block.timestamp);
        oracle.setFeed(address(cUSDC), AggregatorV3Interface(address(usdcFeed)), 1 hours, 2 hours);
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(stockFeed)), 1 hours, 2 hours);

        // Markets cannot be listed empty. Permanently burn at least $1,000 of
        // initial cToken supply before public minting is enabled.
        usdc.mint(admin, 1_000e18);
        stock.mint(admin, 10e18);
        usdc.approve(address(cUSDC), type(uint256).max);
        stock.approve(address(cSTOCK), type(uint256).max);
        cUSDC.seedMarket(1_000e18);
        cSTOCK.seedMarket(10e18);
        comptroller._supportMarket(cUSDC);
        comptroller._supportMarket(cSTOCK);

        CToken[] memory capMarkets = new CToken[](2);
        capMarkets[0] = CToken(address(cUSDC));
        capMarkets[1] = CToken(address(cSTOCK));
        uint256[] memory supplyCaps_ = new uint256[](2);
        supplyCaps_[0] = 2_000_000e18;
        supplyCaps_[1] = 10_000e18;
        uint256[] memory borrowCaps_ = new uint256[](2);
        borrowCaps_[0] = 1_000_000e18;
        borrowCaps_[1] = 5_000e18;
        comptroller._setMarketSupplyCaps(capMarkets, supplyCaps_);
        comptroller._setMarketBorrowCaps(capMarkets, borrowCaps_);

        // stock is 75% collateral; reserve factor 15% (our protocol fee)
        comptroller._setCollateralFactor(cSTOCK, 0.75e18);
        cUSDC._setReserveFactor(0.15e18);
        cSTOCK._setReserveFactor(0.15e18);

        usdc.mint(lender, 1_000_000e18);
        stock.mint(borrower, 1_000e18);
    }

    function test_oracle_pricesScaledForCompound() public view {
        // 18-decimal underlying => price scaled by 1e(36-18)=1e18
        assertEq(oracle.getUnderlyingPrice(CToken(address(stock2c()))), 100e18);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cUSDC))), 1e18);
    }

    function stock2c() internal view returns (ArchCErc20) {
        return cSTOCK;
    }

    function test_oracle_staleReturnsZero() public {
        // Compound treats 0 as "unavailable" and blocks the asset gracefully,
        // rather than the oracle reverting and freezing all liquidity math
        vm.warp(block.timestamp + 2 hours);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
    }

    function test_oracle_liquidationWindowIsBounded() public {
        vm.expectRevert("oracle: liquidation window too short");
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(stockFeed)), 1 hours, 59 minutes);

        vm.expectRevert("oracle: liquidation window too long");
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(stockFeed)), 1 hours, 2 hours + 1);
    }

    function test_oracle_invalidRoundMetadataReturnsZeroInBothModes() public {
        stockFeed.setRoundData(2, 100e8, block.timestamp, block.timestamp, 1);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
        assertEq(oracle.getUnderlyingPriceForLiquidation(CToken(address(cSTOCK))), 0);

        stockFeed.setRoundData(2, 100e8, block.timestamp + 1, block.timestamp, 2);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
        assertEq(oracle.getUnderlyingPriceForLiquidation(CToken(address(cSTOCK))), 0);
    }

    function test_oracle_futureAndNonPositivePricesReturnZero() public {
        stockFeed.setAnswer(100e8, block.timestamp + 1);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);

        stockFeed.setAnswer(0, block.timestamp);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);

        stockFeed.setAnswer(-1, block.timestamp);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
    }

    function test_oracle_noFeedReturnsZero() public {
        assertEq(oracle.getUnderlyingPrice(CToken(makeAddr("unlisted"))), 0);
    }

    function test_oracle_rejectsUnsafeFeedDecimalsAtConfiguration() public {
        MutableDecimalsAggregator unsafeFeed = new MutableDecimalsAggregator(78, 1);
        vm.expectRevert("oracle: feed decimals too high");
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(unsafeFeed)), 1 hours, 2 hours);
    }

    function test_oracle_rejectsUnsafeUnderlyingDecimalsAtConfiguration() public {
        ArchCErc20 market = _deployMarketWithUnderlyingDecimals(37);
        MutableDecimalsAggregator feed = new MutableDecimalsAggregator(8, 1e8);
        vm.expectRevert("oracle: decimals too high");
        oracle.setFeed(address(market), AggregatorV3Interface(address(feed)), 1 hours, 2 hours);
    }

    function test_oracle_cachedFeedDecimalsCannotChangeAfterConfiguration() public {
        MutableDecimalsAggregator mutableFeed = new MutableDecimalsAggregator(8, 100e8);
        mutableFeed.setAnswer(100e8, block.timestamp);
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(mutableFeed)), 1 hours, 2 hours);

        assertEq(oracle.feedDecimals(address(cSTOCK)), 8);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 100e18);

        mutableFeed.setDecimals(36);
        assertEq(oracle.feedDecimals(address(cSTOCK)), 8);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 100e18);
    }

    function test_oracle_scalingExponentBoundariesDoNotRevert() public {
        ArchCErc20 zeroDecimalMarket = _deployMarketWithUnderlyingDecimals(0);
        MutableDecimalsAggregator zeroDecimalFeed = new MutableDecimalsAggregator(0, 2);
        zeroDecimalFeed.setAnswer(2, block.timestamp);
        oracle.setFeed(address(zeroDecimalMarket), AggregatorV3Interface(address(zeroDecimalFeed)), 1 hours, 2 hours);
        assertEq(oracle.getUnderlyingPrice(CToken(address(zeroDecimalMarket))), 2e36);

        ArchCErc20 thirtySixDecimalMarket = _deployMarketWithUnderlyingDecimals(36);
        MutableDecimalsAggregator seventySevenDecimalFeed = new MutableDecimalsAggregator(77, 1e76);
        seventySevenDecimalFeed.setAnswer(1e76, block.timestamp);
        oracle.setFeed(
            address(thirtySixDecimalMarket), AggregatorV3Interface(address(seventySevenDecimalFeed)), 1 hours, 2 hours
        );
        assertEq(oracle.feedDecimals(address(thirtySixDecimalMarket)), 77);
        assertEq(oracle.getUnderlyingPrice(CToken(address(thirtySixDecimalMarket))), 0);
    }

    function test_oracle_upscaleOverflowReturnsZero() public {
        MutableDecimalsAggregator zeroDecimalFeed = new MutableDecimalsAggregator(0, type(int256).max);
        zeroDecimalFeed.setAnswer(type(int256).max, block.timestamp);
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(zeroDecimalFeed)), 1 hours, 2 hours);

        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
    }

    function test_compDistributionPermanentlyDisabled() public {
        assertEq(comptroller.getCompAddress(), address(0));

        CToken[] memory markets = new CToken[](1);
        markets[0] = CToken(address(cUSDC));
        uint256[] memory supplySpeeds = new uint256[](1);
        uint256[] memory borrowSpeeds = new uint256[](1);
        supplySpeeds[0] = 1;

        vm.expectRevert("comptroller: COMP disabled");
        comptroller._setCompSpeeds(markets, supplySpeeds, borrowSpeeds);

        vm.expectRevert("comptroller: COMP disabled");
        comptroller._setContributorCompSpeed(lender, 1);

        // Zero speeds remain accepted so an upgraded deployment can clear any
        // historical configuration without re-enabling rewards.
        supplySpeeds[0] = 0;
        comptroller._setCompSpeeds(markets, supplySpeeds, borrowSpeeds);
        comptroller._setContributorCompSpeed(lender, 0);
        comptroller.claimComp(lender);
        assertEq(comptroller.compAccrued(lender), 0);

        vm.expectRevert("comptroller: COMP disabled");
        comptroller._grantComp(lender, 1);

        address[] memory users = new address[](1);
        uint256[] memory amounts = new uint256[](1);
        vm.expectRevert("comptroller: COMP disabled");
        comptroller.fixBadAccruals(users, amounts);
    }

    function test_supplyBorrow_endToEnd() public {
        // lender supplies USDC
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.mint(500_000e18), 0);
        vm.stopPrank();

        // borrower supplies stock as collateral and enters the market
        vm.startPrank(borrower);
        stock.approve(address(cSTOCK), type(uint256).max);
        assertEq(cSTOCK.mint(100e18), 0); // 100 stock = $10,000
        address[] memory markets = new address[](1);
        markets[0] = address(cSTOCK);
        comptroller.enterMarkets(markets);

        // $10k collateral * 75% = $7.5k borrowing power; borrow $5k USDC
        assertEq(cUSDC.borrow(5_000e18), 0);
        assertEq(usdc.balanceOf(borrower), 5_000e18);
        vm.stopPrank();

        // liquidity is positive and consistent with the oracle
        (uint256 err, uint256 liquidity, uint256 shortfall) = comptroller.getAccountLiquidity(borrower);
        assertEq(err, 0);
        assertEq(shortfall, 0);
        assertApproxEqAbs(liquidity, 2_500e18, 1e18); // 7.5k power - 5k borrowed
    }

    function test_borrow_blockedWithoutCollateral() public {
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        cUSDC.mint(500_000e18);
        // lender has no collateral entered; the comptroller rejects the borrow
        vm.expectRevert();
        cUSDC.borrow(1_000e18);
        vm.stopPrank();
    }

    function test_underCollateralizedBorrowCanBeLiquidated() public {
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.mint(500_000e18), 0);
        vm.stopPrank();

        vm.startPrank(borrower);
        stock.approve(address(cSTOCK), type(uint256).max);
        assertEq(cSTOCK.mint(100e18), 0);
        address[] memory markets = new address[](1);
        markets[0] = address(cSTOCK);
        comptroller.enterMarkets(markets);
        assertEq(cUSDC.borrow(5_000e18), 0);
        vm.stopPrank();

        // Both markets must remain fresh on the same timestamp clock after a
        // long idle period; mixed block/timestamp units would brick this path.
        vm.warp(block.timestamp + 30 days);
        usdcFeed.setAnswer(1e8, block.timestamp);
        stockFeed.setAnswer(50e8, block.timestamp);
        (, uint256 liquidity, uint256 shortfall) = comptroller.getAccountLiquidity(borrower);
        assertEq(liquidity, 0);
        assertGt(shortfall, 0);

        uint256 lenderCollateralBefore = cSTOCK.balanceOf(lender);
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.liquidateBorrow(borrower, 1_000e18, cSTOCK), 0);
        vm.stopPrank();
        assertGt(cSTOCK.balanceOf(lender), lenderCollateralBefore);
        assertLt(cUSDC.borrowBalanceCurrent(borrower), 5_000e18);
    }

    function test_staleOperationalPriceStillAllowsBoundedLiquidation() public {
        _openBorrow();
        stockFeed.setAnswer(50e8, block.timestamp);
        usdcFeed.setAnswer(1e8, block.timestamp);
        vm.warp(block.timestamp + 90 minutes);

        (uint256 err,,) = comptroller.getAccountLiquidity(borrower);
        assertGt(err, 0, "ordinary liquidity must fail closed");
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
        assertEq(oracle.getUnderlyingPriceForLiquidation(CToken(address(cSTOCK))), 50e18);

        uint256 collateralBefore = cSTOCK.balanceOf(lender);
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.liquidateBorrow(borrower, 1_000e18, cSTOCK), 0);
        vm.stopPrank();
        assertGt(cSTOCK.balanceOf(lender), collateralBefore);
    }

    function test_unusedEnteredMarketCannotBlockLiquidationWhenItsFeedExpires() public {
        MockERC20 unusedUnderlying = new MockERC20("Unused", "UNUSED");
        ArchCErc20 unusedMarket = _deployMarket(unusedUnderlying, "arUNUSED");
        MockAggregator unusedFeed = new MockAggregator(8, 1e8);
        unusedFeed.setAnswer(1e8, block.timestamp);
        oracle.setFeed(address(unusedMarket), AggregatorV3Interface(address(unusedFeed)), 1 hours, 2 hours);
        unusedUnderlying.mint(admin, 1_000e18);
        unusedUnderlying.approve(address(unusedMarket), type(uint256).max);
        unusedMarket.seedMarket(1_000e18);
        assertEq(comptroller._supportMarket(unusedMarket), 0);

        _openBorrow();
        vm.prank(borrower);
        address[] memory markets = new address[](1);
        markets[0] = address(unusedMarket);
        comptroller.enterMarkets(markets);
        assertEq(unusedMarket.balanceOf(borrower), 0);
        assertEq(unusedMarket.borrowBalanceStored(borrower), 0);

        vm.warp(block.timestamp + 2 hours + 1);
        usdcFeed.setAnswer(1e8, block.timestamp);
        stockFeed.setAnswer(50e8, block.timestamp);
        assertEq(oracle.getUnderlyingPriceForLiquidation(CToken(address(unusedMarket))), 0);
        (uint256 ordinaryError,,) = comptroller.getAccountLiquidity(borrower);
        assertGt(ordinaryError, 0, "ordinary actions must retain strict freshness");

        uint256 collateralBefore = cSTOCK.balanceOf(lender);
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.liquidateBorrow(borrower, 1_000e18, cSTOCK), 0);
        vm.stopPrank();
        assertGt(cSTOCK.balanceOf(lender), collateralBefore);
    }

    function test_comptrollerUpgradePreservesSecurityCriticalStorage() public {
        address oldImplementation = unitroller.comptrollerImplementation();
        ArchComptroller replacement = new ArchComptroller();
        assertEq(unitroller._setPendingImplementation(address(replacement)), 0);
        replacement._become(unitroller);

        assertNotEq(unitroller.comptrollerImplementation(), oldImplementation);
        assertEq(unitroller.comptrollerImplementation(), address(replacement));
        assertEq(address(comptroller.oracle()), address(oracle));
        assertEq(comptroller.marketSeedValueMantissa(address(cUSDC)), 1_000e18);
        assertEq(comptroller.marketSeedValueMantissa(address(cSTOCK)), 1_000e18);
        assertEq(comptroller.supplyCaps(address(cUSDC)), 2_000_000e18);
        assertEq(comptroller.supplyCaps(address(cSTOCK)), 10_000e18);
        assertEq(comptroller.borrowCaps(address(cUSDC)), 1_000_000e18);
        assertEq(comptroller.borrowCaps(address(cSTOCK)), 5_000e18);
        assertEq(comptroller.getAllMarkets().length, 2);
    }

    function test_liquidationFailsClosedAfterEmergencyWindow() public {
        _openBorrow();
        stockFeed.setAnswer(50e8, block.timestamp);
        usdcFeed.setAnswer(1e8, block.timestamp);
        vm.warp(block.timestamp + 2 hours + 1);

        assertEq(oracle.getUnderlyingPriceForLiquidation(CToken(address(cSTOCK))), 0);
        uint256 debtBefore = cUSDC.borrowBalanceStored(borrower);
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        vm.expectRevert();
        cUSDC.liquidateBorrow(borrower, 1_000e18, cSTOCK);
        vm.stopPrank();
        assertEq(cUSDC.borrowBalanceStored(borrower), debtBefore);
    }

    function test_marketActivationSeedIsPermanentAndFullyBurned() public view {
        assertTrue(cUSDC.isMarketSeeded());
        assertEq(cUSDC.totalSupply(), cUSDC.balanceOf(cUSDC.DEAD()));
        assertEq(cUSDC.balanceOf(admin), 0);
        assertEq(usdc.balanceOf(address(cUSDC)), 1_000e18);
        assertEq(comptroller.marketSeedValueMantissa(address(cUSDC)), 1_000e18);
    }

    function test_unseededMarketCannotBeListed() public {
        MockERC20 underlying = new MockERC20("Unseeded", "UNS");
        ArchCErc20 market = _deployMarket(underlying, "arUNS");
        MockAggregator feed = new MockAggregator(8, 1e8);
        feed.setAnswer(1e8, block.timestamp);
        oracle.setFeed(address(market), AggregatorV3Interface(address(feed)), 1 hours, 2 hours);

        vm.expectRevert(ArchComptroller.MarketActivationFailed.selector);
        comptroller._supportMarket(market);
    }

    function test_seedIsAdminOnlyAndOneTime() public {
        MockERC20 underlying = new MockERC20("Seed", "SEED");
        ArchCErc20 market = _deployMarket(underlying, "arSEED");
        address attacker = makeAddr("seed attacker");
        underlying.mint(attacker, 1_000e18);

        vm.startPrank(attacker);
        underlying.approve(address(market), type(uint256).max);
        vm.expectRevert("market seed: not admin");
        market.seedMarket(1_000e18);
        vm.stopPrank();

        underlying.mint(admin, 2_000e18);
        underlying.approve(address(market), type(uint256).max);
        market.seedMarket(1_000e18);
        vm.expectRevert("market seed: already seeded");
        market.seedMarket(1_000e18);
    }

    function test_marketListingRejectsSeedBelowMinimumValue() public {
        MockERC20 underlying = new MockERC20("Low Seed", "LOW");
        ArchCErc20 market = _deployMarket(underlying, "arLOW");
        MockAggregator feed = new MockAggregator(8, 1e8);
        feed.setAnswer(1e8, block.timestamp);
        oracle.setFeed(address(market), AggregatorV3Interface(address(feed)), 1 hours, 2 hours);
        underlying.mint(admin, 999e18);
        underlying.approve(address(market), type(uint256).max);
        market.seedMarket(999e18);

        vm.expectRevert(ArchComptroller.MarketActivationFailed.selector);
        comptroller._supportMarket(market);
    }

    function test_directDonationCannotTurnZeroShareMintIntoLoss() public {
        address attacker = makeAddr("donation attacker");
        usdc.mint(attacker, 1_000_001e18);
        vm.startPrank(attacker);
        assertTrue(usdc.transfer(address(cUSDC), 1_000_000e18));
        usdc.approve(address(cUSDC), type(uint256).max);
        uint256 cashBefore = usdc.balanceOf(address(cUSDC));

        vm.expectRevert(ArchComptroller.MintWouldCreateZeroShares.selector);
        cUSDC.mint(1e11);
        vm.stopPrank();

        assertEq(usdc.balanceOf(address(cUSDC)), cashBefore, "failed mint retained underlying");
        assertEq(cUSDC.balanceOf(attacker), 0);
    }

    function test_burnedSeedMakesDonationCaptureUnprofitable() public {
        address attacker = makeAddr("capture attacker");
        usdc.mint(attacker, 1_001e18);
        vm.startPrank(attacker);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.mint(1e18), 0);
        assertTrue(usdc.transfer(address(cUSDC), 1_000e18));
        assertEq(cUSDC.redeem(cUSDC.balanceOf(attacker)), 0);
        vm.stopPrank();

        assertLt(usdc.balanceOf(attacker), 3e18, "attacker captured burned seed or donation");
    }

    function test_collateralMarketCapsCannotBeCleared() public {
        uint256[] memory zero = new uint256[](1);
        vm.expectRevert(ArchComptroller.FiniteCapRequired.selector);
        comptroller._setMarketSupplyCaps(_asCTokenArray(cSTOCK), zero);
        vm.expectRevert(ArchComptroller.FiniteCapRequired.selector);
        comptroller._setMarketBorrowCaps(_asCTokenArray(cSTOCK), zero);
    }

    function test_supplyCap_blocksMintOverCap() public {
        // cap the stock market at 150 tokens of underlying
        address[] memory m = new address[](1);
        m[0] = address(cSTOCK);
        uint256[] memory caps = new uint256[](1);
        caps[0] = 150e18;
        comptroller._setMarketSupplyCaps(_asCTokenArray(cSTOCK), caps);

        vm.startPrank(borrower);
        stock.approve(address(cSTOCK), type(uint256).max);
        stock.mint(borrower, 1_000e18);
        assertEq(cSTOCK.mint(100e18), 0); // under cap: ok

        // The $1,000 activation seed is 10 stock, so minting 50 more would
        // push total supplied underlying to 160 > 150: rejected.
        vm.expectRevert("market supply cap reached");
        cSTOCK.mint(50e18);

        // exactly to the cap is allowed
        assertEq(cSTOCK.mint(40e18), 0);
        vm.stopPrank();
    }

    function test_supplyCap_zeroMeansUncapped() public {
        vm.startPrank(borrower);
        stock.approve(address(cSTOCK), type(uint256).max);
        assertEq(cSTOCK.mint(100e18), 0); // no cap set: ok
        vm.stopPrank();
    }

    function test_supplyCap_onlyAdminOrGuardian() public {
        uint256[] memory caps = new uint256[](1);
        caps[0] = 1e18;
        vm.prank(makeAddr("stranger"));
        vm.expectRevert("only admin or cap guardian can set supply caps");
        comptroller._setMarketSupplyCaps(_asCTokenArray(cSTOCK), caps);
    }

    function _asCTokenArray(ArchCErc20 c) internal pure returns (CToken[] memory arr) {
        arr = new CToken[](1);
        arr[0] = CToken(address(c));
    }

    function _deployMarketWithUnderlyingDecimals(uint8 decimals_) internal returns (ArchCErc20 market) {
        MockDecimalsERC20 underlying = new MockDecimalsERC20(decimals_);
        market = _deployMarket(underlying, "arDEC");
    }

    function _deployMarket(MockERC20 underlying, string memory symbol) internal returns (ArchCErc20 market) {
        market = new ArchCErc20(
            address(underlying),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid Decimals Test",
            symbol,
            8,
            payable(admin),
            5
        );
    }

    function test_reserveFactor_accruesProtocolFee() public {
        // set up an active borrow so interest accrues
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        cUSDC.mint(500_000e18);
        vm.stopPrank();
        vm.startPrank(borrower);
        stock.approve(address(cSTOCK), type(uint256).max);
        cSTOCK.mint(100e18);
        address[] memory m = new address[](1);
        m[0] = address(cSTOCK);
        comptroller.enterMarkets(m);
        cUSDC.borrow(5_000e18);
        vm.stopPrank();

        assertEq(cUSDC.totalReserves(), 0);
        // advance one exact accounting year and accrue
        vm.warp(block.timestamp + 365 days);
        assertEq(cUSDC.accrueInterest(), 0);
        // reserves (the protocol's 15% cut of interest) are now positive
        assertGt(cUSDC.totalReserves(), 0);
    }

    function test_rateModelAnnualizesConfiguredCurvePerSecond() public view {
        uint256 year = irm.secondsPerYear();
        assertEq(year, 365 days);
        assertTrue(irm.isPerSecondInterestRateModel());

        uint256 baseAnnual = irm.baseRatePerSecond() * year;
        uint256 kinkAnnual = irm.getBorrowRate(20e18, 80e18, 0) * year;
        uint256 maxAnnual = irm.getBorrowRate(0, 100e18, 0) * year;

        assertApproxEqAbs(baseAnnual, 0.02e18, year);
        assertApproxEqAbs(kinkAnnual, 0.12e18, 3 * year);
        assertApproxEqAbs(maxAnnual, 0.32e18, 4 * year);
    }

    function test_rateModelRejectsInvalidConfigurationAndUnauthorizedUpdate() public {
        vm.expectRevert("rate model: zero owner");
        new ArchJumpRateModel(0.02e18, 0.1e18, 1e18, 0.8e18, address(0));

        vm.expectRevert("rate model: invalid kink");
        new ArchJumpRateModel(0.02e18, 0.1e18, 1e18, 0, admin);

        vm.prank(makeAddr("rate attacker"));
        vm.expectRevert("rate model: only owner");
        irm.updateJumpRateModel(0, 0, 0, 0.8e18);

        irm.updateJumpRateModel(0.01e18, 0.2e18, 2e18, 0.75e18);
        assertApproxEqAbs(irm.baseRatePerSecond() * 365 days, 0.01e18, 365 days);
        assertEq(irm.kink(), 0.75e18);
    }

    function test_timestampCheckpointInitializedWithoutMixedUnits() public view {
        assertTrue(cUSDC.isTimestampBased());
        assertEq(cUSDC.accrualBlockNumber(), block.timestamp);
        assertEq(cUSDC.accrualTimestamp(), block.timestamp);
        assertEq(cSTOCK.accrualBlockNumber(), block.timestamp);
        assertEq(comptroller.getBlockNumber(), block.number);
    }

    function test_marketRejectsLegacyPerBlockRateModel() public {
        JumpRateModelV2 legacyModel = new JumpRateModelV2(0.02e18, 0.1e18, 1e18, 0.8e18, admin);
        vm.expectRevert("market: per-second rate model required");
        new ArchCErc20(
            address(usdc),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(legacyModel)),
            2e26,
            "Unsafe Market",
            "unsafe",
            8,
            payable(admin),
            5
        );
    }

    function test_marketRejectsUnprotectedVanillaComptroller() public {
        Unitroller vanillaProxy = new Unitroller();
        Comptroller vanillaImpl = new Comptroller();
        vanillaProxy._setPendingImplementation(address(vanillaImpl));
        vanillaImpl._become(vanillaProxy);

        vm.expectRevert("market: ArchLiquid comptroller required");
        new ArchCErc20(
            address(usdc),
            ComptrollerInterface(address(vanillaProxy)),
            InterestRateModel(address(irm)),
            2e26,
            "Unsafe Comptroller Market",
            "unsafe-comp",
            8,
            payable(admin),
            5
        );
    }

    function test_marketRejectsFeeOnTransferUnderlyingAtSeed() public {
        MockFeeToken feeToken = new MockFeeToken();
        ArchCErc20 market = new ArchCErc20(
            address(feeToken),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "Fee Token Market",
            "arFEE",
            8,
            payable(admin),
            5
        );
        feeToken.mint(admin, 1_000e18);
        feeToken.approve(address(market), type(uint256).max);
        vm.expectRevert("market: transfer amount mismatch");
        market.seedMarket(1_000e18);
        assertEq(feeToken.balanceOf(address(market)), 0, "revert must roll back transfer");
    }

    function test_unremediatedCompoundMarketExchangeRateInflatesAfterDonation() public {
        Unitroller vanillaProxy = new Unitroller();
        Comptroller vanillaImpl = new Comptroller();
        vanillaProxy._setPendingImplementation(address(vanillaImpl));
        vanillaImpl._become(vanillaProxy);
        Comptroller vanillaComptroller = Comptroller(payable(address(vanillaProxy)));
        MockERC20 underlying = new MockERC20("Legacy", "LEG");
        CErc20Immutable legacyMarket = new CErc20Immutable(
            address(underlying),
            ComptrollerInterface(address(vanillaComptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "Legacy Market",
            "cLEG",
            8,
            payable(admin)
        );
        vanillaComptroller._supportMarket(legacyMarket);
        address attacker = makeAddr("legacy donation attacker");
        underlying.mint(attacker, 1_000_001e18);

        vm.startPrank(attacker);
        underlying.approve(address(legacyMarket), type(uint256).max);
        assertEq(legacyMarket.mint(2e8), 0);
        uint256 rateBefore = legacyMarket.exchangeRateStored();
        assertTrue(underlying.transfer(address(legacyMarket), 1_000_000e18));
        vm.stopPrank();

        assertEq(legacyMarket.totalSupply(), 1, "attacker owns dust supply");
        assertGt(legacyMarket.exchangeRateStored(), rateBefore * 1e12, "donation must inflate divisor");
    }

    function test_comptrollerRejectsLegacyBlockClockMarket() public {
        CErc20Immutable legacyMarket = new CErc20Immutable(
            address(usdc),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "Legacy Clock",
            "legacy",
            8,
            payable(admin)
        );

        vm.expectRevert();
        comptroller._supportMarket(legacyMarket);
    }

    function test_unauthorizedAccountCannotReplaceRateModel() public {
        JumpRateModelV2 legacyModel = new JumpRateModelV2(0.02e18, 0.1e18, 1e18, 0.8e18, admin);
        vm.prank(makeAddr("model attacker"));
        vm.expectRevert();
        cUSDC._setInterestRateModel(InterestRateModel(address(legacyModel)));
        assertEq(address(cUSDC.interestRateModel()), address(irm));
    }

    function test_parentOrL2BlockCadenceCannotChangeDebt() public {
        _openBorrow();
        uint256 borrowsBefore = cUSDC.totalBorrows();

        vm.roll(block.number + 5_000_000);
        assertEq(cUSDC.accrueInterest(), 0);
        assertEq(cUSDC.totalBorrows(), borrowsBefore);
    }

    function test_elapsedYearAccruesExactPerSecondRate() public {
        _openBorrow();
        uint256 borrowsBefore = cUSDC.totalBorrows();
        uint256 ratePerSecond = cUSDC.borrowRatePerSecond();
        assertEq(ratePerSecond, cUSDC.borrowRatePerBlock()); // legacy Compound ABI alias
        uint256 expectedInterest = (ratePerSecond * 365 days * borrowsBefore) / 1e18;

        vm.warp(block.timestamp + 365 days);
        assertEq(cUSDC.accrueInterest(), 0);
        assertEq(cUSDC.totalBorrows(), borrowsBefore + expectedInterest);
    }

    function test_longInactivityAccruesWithoutOverflowOrClockDrift() public {
        _openBorrow();
        uint256 borrowsBefore = cUSDC.totalBorrows();
        uint256 ratePerSecond = cUSDC.borrowRatePerSecond();
        uint256 elapsed = 50 * 365 days;
        uint256 expectedInterest = (ratePerSecond * elapsed * borrowsBefore) / 1e18;

        vm.warp(block.timestamp + elapsed);
        assertEq(cUSDC.accrueInterest(), 0);
        assertEq(cUSDC.totalBorrows(), borrowsBefore + expectedInterest);
        assertEq(cUSDC.accrualTimestamp(), block.timestamp);
    }

    function testFuzz_rateCurveIsMonotonic(uint256 firstUtilization, uint256 secondUtilization) public view {
        firstUtilization = bound(firstUtilization, 0, 1e18);
        secondUtilization = bound(secondUtilization, firstUtilization, 1e18);

        uint256 firstRate = irm.getBorrowRate(1e18 - firstUtilization, firstUtilization, 0);
        uint256 secondRate = irm.getBorrowRate(1e18 - secondUtilization, secondUtilization, 0);
        assertLe(firstRate, secondRate);
        assertLe(secondRate * 365 days, 0.32e18);
    }

    function _openBorrow() internal {
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        assertEq(cUSDC.mint(500_000e18), 0);
        vm.stopPrank();

        vm.startPrank(borrower);
        stock.approve(address(cSTOCK), type(uint256).max);
        assertEq(cSTOCK.mint(100e18), 0);
        address[] memory markets = new address[](1);
        markets[0] = address(cSTOCK);
        comptroller.enterMarkets(markets);
        assertEq(cUSDC.borrow(5_000e18), 0);
        vm.stopPrank();
    }
}
