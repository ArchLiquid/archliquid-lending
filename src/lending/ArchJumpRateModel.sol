// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.10;

import {InterestRateModel} from "compound/InterestRateModel.sol";

/// @title ArchJumpRateModel
/// @notice Timestamp-native Compound-v2-compatible interest-rate model.
/// @dev Compound's legacy ABI describes rates as "per block". ArchLiquid's
///      cTokens deliberately interpret the returned rate as per second and
///      multiply it by an elapsed timestamp delta.
contract ArchJumpRateModel is InterestRateModel {
    uint256 private constant BASE = 1e18;

    uint256 public constant secondsPerYear = 365 days;
    bool public constant isPerSecondInterestRateModel = true;

    address public immutable owner;
    uint256 public baseRatePerSecond;
    uint256 public multiplierPerSecond;
    uint256 public jumpMultiplierPerSecond;
    uint256 public kink;

    event NewInterestParams(
        uint256 baseRatePerSecond, uint256 multiplierPerSecond, uint256 jumpMultiplierPerSecond, uint256 kink
    );

    constructor(
        uint256 baseRatePerYear,
        uint256 multiplierPerYear,
        uint256 jumpMultiplierPerYear,
        uint256 kink_,
        address owner_
    ) {
        require(owner_ != address(0), "rate model: zero owner");
        owner = owner_;
        _updateJumpRateModel(baseRatePerYear, multiplierPerYear, jumpMultiplierPerYear, kink_);
    }

    /// @notice Updates annualized curve parameters and converts them to rates
    ///         per elapsed second.
    function updateJumpRateModel(
        uint256 baseRatePerYear,
        uint256 multiplierPerYear,
        uint256 jumpMultiplierPerYear,
        uint256 kink_
    ) external {
        require(msg.sender == owner, "rate model: only owner");
        _updateJumpRateModel(baseRatePerYear, multiplierPerYear, jumpMultiplierPerYear, kink_);
    }

    function utilizationRate(uint256 cash, uint256 borrows, uint256 reserves) public pure returns (uint256) {
        if (borrows == 0) return 0;
        return (borrows * BASE) / (cash + borrows - reserves);
    }

    /// @dev Returned in 1e18-scaled units per second. The legacy Compound
    ///      interface names this concept a per-block rate.
    function getBorrowRate(uint256 cash, uint256 borrows, uint256 reserves) external view override returns (uint256) {
        return _getBorrowRate(cash, borrows, reserves);
    }

    /// @dev Returned in 1e18-scaled units per second.
    function getSupplyRate(uint256 cash, uint256 borrows, uint256 reserves, uint256 reserveFactorMantissa)
        external
        view
        override
        returns (uint256)
    {
        uint256 oneMinusReserveFactor = BASE - reserveFactorMantissa;
        uint256 rateToPool = (_getBorrowRate(cash, borrows, reserves) * oneMinusReserveFactor) / BASE;
        return (utilizationRate(cash, borrows, reserves) * rateToPool) / BASE;
    }

    function _getBorrowRate(uint256 cash, uint256 borrows, uint256 reserves) internal view returns (uint256) {
        uint256 utilization = utilizationRate(cash, borrows, reserves);
        if (utilization <= kink) {
            return ((utilization * multiplierPerSecond) / BASE) + baseRatePerSecond;
        }

        uint256 normalRate = ((kink * multiplierPerSecond) / BASE) + baseRatePerSecond;
        uint256 excessUtilization = utilization - kink;
        return ((excessUtilization * jumpMultiplierPerSecond) / BASE) + normalRate;
    }

    function _updateJumpRateModel(
        uint256 baseRatePerYear,
        uint256 multiplierPerYear,
        uint256 jumpMultiplierPerYear,
        uint256 kink_
    ) internal {
        require(kink_ > 0 && kink_ <= BASE, "rate model: invalid kink");

        baseRatePerSecond = baseRatePerYear / secondsPerYear;
        multiplierPerSecond = (multiplierPerYear * BASE) / (secondsPerYear * kink_);
        jumpMultiplierPerSecond = jumpMultiplierPerYear / secondsPerYear;
        kink = kink_;

        emit NewInterestParams(baseRatePerSecond, multiplierPerSecond, jumpMultiplierPerSecond, kink_);
    }
}
