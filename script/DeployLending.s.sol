// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Script} from "forge-std/Script.sol";
import {console2} from "forge-std/console2.sol";
import {ArchLiquidPriceOracle} from "../src/lending/ArchLiquidPriceOracle.sol";
import {ArchComptroller} from "../src/lending/ArchComptroller.sol";
import {ArchUnitroller} from "../src/lending/ArchUnitroller.sol";
import {ArchJumpRateModel} from "../src/lending/ArchJumpRateModel.sol";
import {PriceOracle} from "compound/PriceOracle.sol";

/// @notice Deploys the ArchLiquid lending market: the ArchLiquid Compound-v2-derived
///         Comptroller (behind its Unitroller proxy), a per-second jump-rate model, and
///         the ArchLiquidPriceOracle. cToken markets are listed afterwards by
///         the multisig (per-asset feeds, collateral factors, 20% reserve
///         factor). COMP distribution is never enabled.
///         Env: PRIVATE_KEY, PROTOCOL_MULTISIG.
contract DeployLending is Script {
    // conservative global risk params
    uint256 constant CLOSE_FACTOR = 0.5e18; // half a position liquidatable at once
    uint256 constant LIQ_INCENTIVE = 1.08e18; // 8% liquidation bonus

    // Timestamp-native curve: base 2%, 10% slope to 80% kink, 100% jump after
    uint256 constant BASE_RATE = 0.02e18;
    uint256 constant MULTIPLIER = 0.1e18;
    uint256 constant JUMP_MULTIPLIER = 1e18;
    uint256 constant KINK = 0.8e18;

    function run() external {
        uint256 pk = vm.envUint("PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address multisig = vm.envAddress("PROTOCOL_MULTISIG");

        vm.startBroadcast(pk);

        ArchUnitroller unitroller = new ArchUnitroller();
        ArchComptroller impl = new ArchComptroller();
        unitroller._setPendingImplementation(address(impl));
        impl._become(unitroller);
        ArchComptroller comptroller = ArchComptroller(payable(address(unitroller)));

        ArchLiquidPriceOracle oracle = new ArchLiquidPriceOracle(multisig);
        comptroller._setPriceOracle(PriceOracle(address(oracle)));
        comptroller._setCloseFactor(CLOSE_FACTOR);
        comptroller._setLiquidationIncentive(LIQ_INCENTIVE);

        ArchJumpRateModel irm = new ArchJumpRateModel(BASE_RATE, MULTIPLIER, JUMP_MULTIPLIER, KINK, multisig);

        // hand the comptroller admin to the multisig (Unitroller two-step)
        unitroller._setPendingAdmin(payable(multisig));

        vm.stopBroadcast();

        console2.log("Unitroller/Comptroller ", address(comptroller));
        console2.log("PriceOracle            ", address(oracle));
        console2.log("Per-second rate model  ", address(irm));
        console2.log("Deployer               ", deployer);
        console2.log("");
        console2.log("Post-deploy, from the multisig:");
        console2.log("1. comptroller._acceptAdmin()");
        console2.log("2. deploy ArchCErc20 per asset (adds ERC-3156 flash loans; 5 bps flash fee -> reserves)");
        console2.log("3. oracle.setFeed(cToken, feed, operationalStaleness, liquidationStaleness)");
        console2.log("4. approve and cToken.seedMarket(amount worth at least $1,000)");
        console2.log("5. comptroller._supportMarket(cToken) for each");
        console2.log("6. set finite supply and borrow caps for every collateral market");
        console2.log("7. comptroller._setCollateralFactor(cToken, cf) for collateral assets");
        console2.log("8. cToken._setReserveFactor(0.20e18) -> protocol fee to reserves");
        console2.log("COMP distribution is disabled in ArchComptroller; nonzero speeds revert");
    }
}
