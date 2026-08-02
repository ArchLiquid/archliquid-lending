// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.10;

import {CErc20Immutable} from "compound/CErc20Immutable.sol";
import {ComptrollerInterface} from "compound/ComptrollerInterface.sol";
import {InterestRateModel} from "compound/InterestRateModel.sol";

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
    uint256 public constant MAX_FLASH_FEE_BPS = 100; // 1% hard ceiling

    uint256 public flashFeeBps;

    event FlashLoan(address indexed receiver, address indexed initiator, uint256 amount, uint256 fee);
    event NewFlashFee(uint256 oldBps, uint256 newBps);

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
        require(flashFeeBps_ <= MAX_FLASH_FEE_BPS, "flash: fee too high");
        flashFeeBps = flashFeeBps_;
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
