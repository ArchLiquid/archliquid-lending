// SPDX-License-Identifier: BSD-3-Clause
pragma solidity ^0.8.10;

import {Unitroller} from "compound/Unitroller.sol";

/// @title ArchUnitroller
/// @notice The upgradeable admin proxy for the ArchLiquid lending market. The
///         market's storage lives at this address and every call is delegated
///         to the comptroller implementation, which the admin may upgrade.
contract ArchUnitroller is Unitroller {}
