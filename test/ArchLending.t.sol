// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ArchLiquidPriceOracle, AggregatorV3Interface} from "../src/lending/ArchLiquidPriceOracle.sol";
import {MockERC20, MockAggregator} from "./mocks/Mocks.sol";
import {ArchComptroller} from "../src/lending/ArchComptroller.sol";
import {Unitroller} from "compound/Unitroller.sol";
import {ComptrollerInterface} from "compound/ComptrollerInterface.sol";
import {CErc20Immutable} from "compound/CErc20Immutable.sol";
import {CErc20} from "compound/CErc20.sol";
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

/// @notice End-to-end test of the ArchLiquid lending market: the unmodified
///         Compound v2 core (Comptroller + cTokens + JumpRateModelV2) driven by
///         our ArchLiquidPriceOracle. Proves supply, collateral, borrow, the
///         oracle integration, and the reserve factor (our protocol fee) all
///         work against the vendored core.
contract ArchLendingTest is Test {
    ArchComptroller comptroller; // the live comptroller (Unitroller proxy)
    ArchLiquidPriceOracle oracle;
    JumpRateModelV2 irm;

    MockERC20 usdc;
    MockERC20 stock; // an RWA stock token used as collateral
    CErc20Immutable cUSDC;
    CErc20Immutable cSTOCK;
    MockAggregator usdcFeed;
    MockAggregator stockFeed;

    address admin = address(this);
    address lender = makeAddr("lender");
    address borrower = makeAddr("borrower");

    function setUp() public {
        // ── Comptroller behind its Unitroller proxy (Compound wiring) ──
        Unitroller unitroller = new Unitroller();
        ArchComptroller impl = new ArchComptroller();
        unitroller._setPendingImplementation(address(impl));
        impl._become(unitroller);
        comptroller = ArchComptroller(payable(address(unitroller)));

        oracle = new ArchLiquidPriceOracle(admin);
        comptroller._setPriceOracle(PriceOracle(address(oracle)));
        comptroller._setCloseFactor(0.5e18);
        comptroller._setLiquidationIncentive(1.08e18);

        // base 2%, slope 10% to kink 80%, jump 100% after
        irm = new JumpRateModelV2(0.02e18, 0.1e18, 1e18, 0.8e18, admin);

        usdc = new MockERC20("USD Coin", "USDC");
        stock = new MockERC20("NVIDIA", "NVDAx");

        cUSDC = new CErc20Immutable(
            address(usdc),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid USDC",
            "arUSDC",
            8,
            payable(admin)
        );
        cSTOCK = new CErc20Immutable(
            address(stock),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid NVDAx",
            "arNVDAx",
            8,
            payable(admin)
        );

        comptroller._supportMarket(cUSDC);
        comptroller._supportMarket(cSTOCK);

        // $1 USDC, $100 stock; 8-decimal feeds
        usdcFeed = new MockAggregator(8, 1e8);
        stockFeed = new MockAggregator(8, 100e8);
        vm.warp(1_000_000); // move off genesis so staleness math is realistic
        usdcFeed.setAnswer(1e8, block.timestamp);
        stockFeed.setAnswer(100e8, block.timestamp);
        oracle.setFeed(address(cUSDC), AggregatorV3Interface(address(usdcFeed)), 1 hours);
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(stockFeed)), 1 hours);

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

    function stock2c() internal view returns (CErc20Immutable) {
        return cSTOCK;
    }

    function test_oracle_staleReturnsZero() public {
        // Compound treats 0 as "unavailable" and blocks the asset gracefully,
        // rather than the oracle reverting and freezing all liquidity math
        vm.warp(block.timestamp + 2 hours);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 0);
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
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(unsafeFeed)), 1 hours);
    }

    function test_oracle_rejectsUnsafeUnderlyingDecimalsAtConfiguration() public {
        CErc20Immutable market = _deployMarketWithUnderlyingDecimals(37);
        MutableDecimalsAggregator feed = new MutableDecimalsAggregator(8, 1e8);
        vm.expectRevert("oracle: decimals too high");
        oracle.setFeed(address(market), AggregatorV3Interface(address(feed)), 1 hours);
    }

    function test_oracle_cachedFeedDecimalsCannotChangeAfterConfiguration() public {
        MutableDecimalsAggregator mutableFeed = new MutableDecimalsAggregator(8, 100e8);
        mutableFeed.setAnswer(100e8, block.timestamp);
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(mutableFeed)), 1 hours);

        assertEq(oracle.feedDecimals(address(cSTOCK)), 8);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 100e18);

        mutableFeed.setDecimals(36);
        assertEq(oracle.feedDecimals(address(cSTOCK)), 8);
        assertEq(oracle.getUnderlyingPrice(CToken(address(cSTOCK))), 100e18);
    }

    function test_oracle_scalingExponentBoundariesDoNotRevert() public {
        CErc20Immutable zeroDecimalMarket = _deployMarketWithUnderlyingDecimals(0);
        MutableDecimalsAggregator zeroDecimalFeed = new MutableDecimalsAggregator(0, 2);
        zeroDecimalFeed.setAnswer(2, block.timestamp);
        oracle.setFeed(address(zeroDecimalMarket), AggregatorV3Interface(address(zeroDecimalFeed)), 1 hours);
        assertEq(oracle.getUnderlyingPrice(CToken(address(zeroDecimalMarket))), 2e36);

        CErc20Immutable thirtySixDecimalMarket = _deployMarketWithUnderlyingDecimals(36);
        MutableDecimalsAggregator seventySevenDecimalFeed = new MutableDecimalsAggregator(77, 1e76);
        seventySevenDecimalFeed.setAnswer(1e76, block.timestamp);
        oracle.setFeed(
            address(thirtySixDecimalMarket), AggregatorV3Interface(address(seventySevenDecimalFeed)), 1 hours
        );
        assertEq(oracle.feedDecimals(address(thirtySixDecimalMarket)), 77);
        assertEq(oracle.getUnderlyingPrice(CToken(address(thirtySixDecimalMarket))), 0);
    }

    function test_oracle_upscaleOverflowReturnsZero() public {
        MutableDecimalsAggregator zeroDecimalFeed = new MutableDecimalsAggregator(0, type(int256).max);
        zeroDecimalFeed.setAnswer(type(int256).max, block.timestamp);
        oracle.setFeed(address(cSTOCK), AggregatorV3Interface(address(zeroDecimalFeed)), 1 hours);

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

        // minting 60 more would push supplied to 160 > 150: rejected
        vm.expectRevert("market supply cap reached");
        cSTOCK.mint(60e18);

        // exactly to the cap is allowed
        assertEq(cSTOCK.mint(50e18), 0);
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

    function _asCTokenArray(CErc20Immutable c) internal pure returns (CToken[] memory arr) {
        arr = new CToken[](1);
        arr[0] = CToken(address(c));
    }

    function _deployMarketWithUnderlyingDecimals(uint8 decimals_) internal returns (CErc20Immutable market) {
        MockDecimalsERC20 underlying = new MockDecimalsERC20(decimals_);
        market = new CErc20Immutable(
            address(underlying),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid Decimals Test",
            "arDEC",
            8,
            payable(admin)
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
        // advance a year of blocks and accrue
        vm.roll(block.number + 2_600_000);
        assertEq(cUSDC.accrueInterest(), 0);
        // reserves (the protocol's 15% cut of interest) are now positive
        assertGt(cUSDC.totalReserves(), 0);
    }
}
