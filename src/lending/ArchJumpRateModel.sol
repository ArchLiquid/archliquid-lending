// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.10;

import {JumpRateModelV2} from "compound/JumpRateModelV2.sol";

/// @title ArchJumpRateModel
/// @notice The ArchLiquid lending interest-rate model: a base rate plus a linear
///         slope up to a target-utilization kink, then a steeper slope above it.
contract ArchJumpRateModel is JumpRateModelV2 {
    constructor(
        uint256 baseRatePerYear,
        uint256 multiplierPerYear,
        uint256 jumpMultiplierPerYear,
        uint256 kink_,
        address owner_
    ) JumpRateModelV2(baseRatePerYear, multiplierPerYear, jumpMultiplierPerYear, kink_, owner_) {}
}
