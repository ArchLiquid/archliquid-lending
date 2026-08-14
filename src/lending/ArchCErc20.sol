// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.10;

import {CErc20Immutable} from "compound/CErc20Immutable.sol";
import {ComptrollerInterface} from "compound/ComptrollerInterface.sol";
import {InterestRateModel} from "compound/InterestRateModel.sol";

interface IPerSecondInterestRateModel {
    function isPerSecondInterestRateModel() external view returns (bool);
}

interface IArchLiquidComptroller {
    function isArchLiquidComptroller() external view returns (bool);
}

/// @notice ERC-3156 flash borrower callback.
interface IERC3156FlashBorrower {
    function onFlashLoan(address initiator, address token, uint256 amount, uint256 fee, bytes calldata data)
        external
        returns (bytes32);
}

/// @title ArchCErc20
/// @notice An ArchLiquid ERC-20 money market with an ERC-3156 flash-loan
///         facility over the market's own idle cash (atomic repay-plus-fee,
///         same-market reentrancy locked).
///
///         The flash fee accrues 100% to protocol reserves (withdrawable to the
///         treasury). Because cash and reserves both rise by the fee, the
///         market's exchange rate is unchanged, so suppliers are unaffected and
///         the fee is pure protocol revenue. The market's reentrancy lock wraps
///         the whole call, so a borrower cannot re-enter this market
///         (mint/redeem/borrow/repay) during the callback.
contract ArchCErc20 is CErc20Immutable {
    bytes32 internal constant CALLBACK_SUCCESS = keccak256("ERC3156FlashBorrower.onFlashLoan");
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;
    uint256 public constant MAX_FLASH_FEE_BPS = 100; // 1% hard ceiling
    bool public constant isTimestampBased = true;

    uint256 public flashFeeBps;
    bool public isMarketSeeded;

    event FlashLoan(address indexed receiver, address indexed initiator, uint256 amount, uint256 fee);
    event NewFlashFee(uint256 oldBps, uint256 newBps);
    event MarketSeeded(address indexed admin, uint256 underlyingAmount, uint256 burnedCTokens);

    constructor(
        address underlying_,
        ComptrollerInterface comptroller_,
        InterestRateModel interestRateModel_,
        uint256 initialExchangeRateMantissa_,
        string memory name_,
        string memory symbol_,
        uint8 decimals_,
        address payable admin_,
        uint256 flashFeeBps_
    )
        CErc20Immutable(
            underlying_,
            comptroller_,
            interestRateModel_,
            initialExchangeRateMantissa_,
            name_,
            symbol_,
            decimals_,
            admin_
        )
    {
        bool usesArchLiquidComptroller = false;
        try IArchLiquidComptroller(address(comptroller_)).isArchLiquidComptroller() returns (bool marker) {
            usesArchLiquidComptroller = marker;
        } catch {}
        require(usesArchLiquidComptroller, "market: ArchLiquid comptroller required");

        bool usesPerSecondRates = false;
        try IPerSecondInterestRateModel(address(interestRateModel_)).isPerSecondInterestRateModel() returns (
            bool marker
        ) {
            usesPerSecondRates = marker;
        } catch {}
        require(usesPerSecondRates, "market: per-second rate model required");
        require(flashFeeBps_ <= MAX_FLASH_FEE_BPS, "flash: fee too high");

        // Compound initializes this checkpoint through a base-constructor
        // virtual call, which resolves to the base block-number implementation.
        // Reset it explicitly so no deployed market can begin with mixed units.
        accrualBlockNumber = block.timestamp;
        flashFeeBps = flashFeeBps_;
    }

    /// @dev Compound's inherited storage and ABI call this a block number, but
    ///      every ArchLiquid market uses an elapsed-seconds clock.
    function getBlockNumber() internal view override returns (uint256) {
        return block.timestamp;
    }

    /// @dev ArchLiquid markets intentionally reject fee-on-transfer and other
    ///      balance-mutating underlyings. This keeps the Comptroller's
    ///      pre-transfer zero-share check exact and avoids accounting drift in
    ///      mint, repay, reserve, and flash-loan paths.
    function doTransferIn(address from, uint256 amount) internal override returns (uint256 actualAmount) {
        actualAmount = super.doTransferIn(from, amount);
        require(actualAmount == amount, "market: transfer amount mismatch");
    }

    /// @notice Explicit timestamp alias for the inherited
    ///         `accrualBlockNumber` storage getter.
    function accrualTimestamp() external view returns (uint256) {
        return accrualBlockNumber;
    }

    /// @notice Permanently seeds an unlisted market before public minting is
    ///         enabled. The initial cTokens are created directly at the dead
    ///         address, so no first depositor can own a dust supply and inflate
    ///         its exchange rate with a direct underlying donation.
    function seedMarket(uint256 underlyingAmount) external nonReentrant returns (uint256 burnedCTokens) {
        require(msg.sender == admin, "market seed: not admin");
        require(!isMarketSeeded && totalSupply == 0, "market seed: already seeded");
        require(underlyingAmount > 0, "market seed: zero amount");

        uint256 actualSeedAmount = doTransferIn(msg.sender, underlyingAmount);
        require(actualSeedAmount == underlyingAmount, "market seed: transfer mismatch");

        burnedCTokens = div_(actualSeedAmount, Exp({mantissa: initialExchangeRateMantissa}));
        require(burnedCTokens > 0, "market seed: zero cTokens");

        isMarketSeeded = true;
        totalSupply = burnedCTokens;
        accountTokens[DEAD] = burnedCTokens;

        emit Mint(DEAD, actualSeedAmount, burnedCTokens);
        emit Transfer(address(this), DEAD, burnedCTokens);
        emit MarketSeeded(msg.sender, actualSeedAmount, burnedCTokens);
    }

    /// @notice Current borrow rate per elapsed second, scaled by 1e18.
    function borrowRatePerSecond() external view returns (uint256) {
        return interestRateModel.getBorrowRate(getCashPrior(), totalBorrows, totalReserves);
    }

    /// @notice Current supply rate per elapsed second, scaled by 1e18.
    function supplyRatePerSecond() external view returns (uint256) {
        return interestRateModel.getSupplyRate(getCashPrior(), totalBorrows, totalReserves, reserveFactorMantissa);
    }

    /// @notice Maximum flashable amount: the market's currently-idle cash.
    function maxFlashLoan(address token) external view returns (uint256) {
        return token == underlying ? getCashPrior() : 0;
    }

    function flashFee(address token, uint256 amount) public view returns (uint256) {
        require(token == underlying, "flash: wrong token");
        return (amount * flashFeeBps) / 10_000;
    }

    /// @notice Flash-borrow the market's underlying. The receiver must repay
    ///         `amount + fee` (approved to this market) within its callback.
    function flashLoan(IERC3156FlashBorrower receiver, address token, uint256 amount, bytes calldata data)
        external
        nonReentrant
        returns (bool)
    {
        require(token == underlying, "flash: wrong token");
        require(amount > 0 && amount <= getCashPrior(), "flash: bad amount");
        require(accrueInterest() == 0, "flash: accrue failed");

        uint256 fee = (amount * flashFeeBps) / 10_000;
        uint256 cashBefore = getCashPrior();

        doTransferOut(payable(address(receiver)), amount);
        require(receiver.onFlashLoan(msg.sender, token, amount, fee, data) == CALLBACK_SUCCESS, "flash: bad callback");
        doTransferIn(address(receiver), amount + fee);

        // pool made whole plus fee; cash and reserves both rise by fee, so the
        // exchange rate is unchanged and the fee is pure protocol reserves
        require(getCashPrior() >= cashBefore + fee, "flash: not repaid");
        totalReserves = totalReserves + fee;

        emit FlashLoan(address(receiver), msg.sender, amount, fee);
        return true;
    }

    function _setFlashFeeBps(uint256 newBps) external {
        require(msg.sender == admin, "flash: not admin");
        require(newBps <= MAX_FLASH_FEE_BPS, "flash: fee too high");
        emit NewFlashFee(flashFeeBps, newBps);
        flashFeeBps = newBps;
    }
}
