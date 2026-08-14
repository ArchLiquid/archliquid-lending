// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {ArchCErc20, IERC3156FlashBorrower} from "../src/lending/ArchCErc20.sol";
import {ArchJumpRateModel} from "../src/lending/ArchJumpRateModel.sol";
import {ArchComptroller} from "../src/lending/ArchComptroller.sol";
import {ArchLiquidPriceOracle, AggregatorV3Interface} from "../src/lending/ArchLiquidPriceOracle.sol";
import {MockERC20, MockFlashBorrower, MockAggregator} from "./mocks/Mocks.sol";
import {ArchUnitroller} from "../src/lending/ArchUnitroller.sol";
import {ComptrollerInterface} from "compound/ComptrollerInterface.sol";
import {InterestRateModel} from "compound/InterestRateModel.sol";
import {PriceOracle} from "compound/PriceOracle.sol";

contract ReentrantFlashBorrower is IERC3156FlashBorrower {
    bytes32 private constant CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");

    ArchCErc20 public immutable market;
    MockERC20 public immutable token;
    bool public reentryBlocked;

    constructor(ArchCErc20 market_, MockERC20 token_) {
        market = market_;
        token = token_;
    }

    function onFlashLoan(address, address tokenAddress, uint256 amount, uint256 fee, bytes calldata)
        external
        returns (bytes32)
    {
        require(msg.sender == address(market) && tokenAddress == address(token), "unexpected callback");
        try market.flashLoan(this, tokenAddress, 1, "") returns (bool) {
            revert("reentry unexpectedly succeeded");
        } catch {
            reentryBlocked = true;
        }
        token.approve(address(market), amount + fee);
        return CALLBACK_SUCCESS;
    }
}

/// @notice ERC-3156 flash loans on the ArchCErc20 market (Compound v2 CErc20
///         extended). Verifies the loan is delivered, repaid with fee, the fee
///         accrues to protocol reserves, and every abuse path reverts.
contract ArchFlashLoanTest is Test {
    ArchComptroller comptroller;
    ArchJumpRateModel irm;
    MockERC20 usdc;
    ArchCErc20 cUSDC;
    MockFlashBorrower borrower;

    address admin = address(this);
    address lender = makeAddr("lender");

    uint256 constant FLASH_FEE_BPS = 5; // 0.05%

    function setUp() public {
        vm.warp(1_000_000);
        ArchUnitroller unitroller = new ArchUnitroller();
        ArchComptroller impl = new ArchComptroller();
        unitroller._setPendingImplementation(address(impl));
        impl._become(unitroller);
        comptroller = ArchComptroller(payable(address(unitroller)));

        ArchLiquidPriceOracle oracle = new ArchLiquidPriceOracle(admin);
        comptroller._setPriceOracle(PriceOracle(address(oracle)));

        irm = new ArchJumpRateModel(0.02e18, 0.1e18, 1e18, 0.8e18, admin);
        usdc = new MockERC20("USD Coin", "USDC");

        cUSDC = new ArchCErc20(
            address(usdc),
            ComptrollerInterface(address(comptroller)),
            InterestRateModel(address(irm)),
            2e26,
            "ArchLiquid USDC",
            "arUSDC",
            8,
            payable(admin),
            FLASH_FEE_BPS
        );
        MockAggregator feed = new MockAggregator(8, 1e8);
        feed.setAnswer(1e8, block.timestamp);
        oracle.setFeed(address(cUSDC), AggregatorV3Interface(address(feed)), 1 hours, 2 hours);

        usdc.mint(admin, 1_000e18);
        usdc.approve(address(cUSDC), type(uint256).max);
        cUSDC.seedMarket(1_000e18);
        comptroller._supportMarket(cUSDC);

        // seed the market with cash so there is something to flash-borrow
        usdc.mint(lender, 999_000e18);
        vm.startPrank(lender);
        usdc.approve(address(cUSDC), type(uint256).max);
        cUSDC.mint(999_000e18);
        vm.stopPrank();

        borrower = new MockFlashBorrower();
    }

    function test_views() public {
        assertEq(cUSDC.maxFlashLoan(address(usdc)), 1_000_000e18);
        assertEq(cUSDC.maxFlashLoan(makeAddr("other")), 0);
        assertEq(cUSDC.flashFee(address(usdc), 100_000e18), 50e18); // 0.05%
    }

    function test_flashLoan_repaysWithFeeToReserves() public {
        uint256 amount = 500_000e18;
        uint256 fee = (amount * FLASH_FEE_BPS) / 10_000; // 250
        usdc.mint(address(borrower), fee); // borrower funds the fee

        assertEq(cUSDC.totalReserves(), 0);
        uint256 cashBefore = usdc.balanceOf(address(cUSDC));

        cUSDC.flashLoan(IERC3156FlashBorrower(address(borrower)), address(usdc), amount, "");

        // pool made whole plus fee; fee earmarked as protocol reserves
        assertEq(usdc.balanceOf(address(cUSDC)), cashBefore + fee);
        assertEq(cUSDC.totalReserves(), fee);
        assertEq(borrower.lastFee(), fee);
    }

    function test_flashLoan_notRepaidReverts() public {
        borrower.setRepay(false); // don't approve repayment
        vm.expectRevert(); // doTransferIn (transferFrom) fails without approval
        cUSDC.flashLoan(IERC3156FlashBorrower(address(borrower)), address(usdc), 500_000e18, "");
    }

    function test_flashLoan_badCallbackReverts() public {
        borrower.setRetVal(keccak256("wrong"));
        usdc.mint(address(borrower), 1e18);
        vm.expectRevert("flash: bad callback");
        cUSDC.flashLoan(IERC3156FlashBorrower(address(borrower)), address(usdc), 500_000e18, "");
    }

    function test_flashLoan_callbackCannotReenterMarket() public {
        uint256 amount = 500_000e18;
        uint256 fee = (amount * FLASH_FEE_BPS) / 10_000;
        ReentrantFlashBorrower reentrant = new ReentrantFlashBorrower(cUSDC, usdc);
        usdc.mint(address(reentrant), fee);

        assertTrue(cUSDC.flashLoan(reentrant, address(usdc), amount, ""));
        assertTrue(reentrant.reentryBlocked());
        assertEq(cUSDC.totalReserves(), fee);
    }

    function test_flashLoan_exceedsCashReverts() public {
        usdc.mint(address(borrower), 1e18);
        vm.expectRevert("flash: bad amount");
        cUSDC.flashLoan(IERC3156FlashBorrower(address(borrower)), address(usdc), 1_000_001e18, "");
    }

    function test_flashLoan_wrongTokenReverts() public {
        MockERC20 other = new MockERC20("Other", "OTH");
        vm.expectRevert("flash: wrong token");
        cUSDC.flashLoan(IERC3156FlashBorrower(address(borrower)), address(other), 1e18, "");
    }

    function test_reserves_reduceToTreasury() public {
        // fee accrues as reserves, then the admin sweeps it (to treasury on prod)
        uint256 amount = 500_000e18;
        uint256 fee = (amount * FLASH_FEE_BPS) / 10_000;
        usdc.mint(address(borrower), fee);
        cUSDC.flashLoan(IERC3156FlashBorrower(address(borrower)), address(usdc), amount, "");

        assertEq(cUSDC._reduceReserves(fee), 0); // admin withdraws reserves
        assertEq(usdc.balanceOf(admin), fee);
        assertEq(cUSDC.totalReserves(), 0);
    }

    function test_setFlashFee_adminOnlyAndCapped() public {
        vm.prank(makeAddr("stranger"));
        vm.expectRevert("flash: not admin");
        cUSDC._setFlashFeeBps(10);

        vm.expectRevert("flash: fee too high");
        cUSDC._setFlashFeeBps(101); // above MAX_FLASH_FEE_BPS

        cUSDC._setFlashFeeBps(20);
        assertEq(cUSDC.flashFeeBps(), 20);
    }
}
