# ArchLiquid Lending

Collateralized ERC-20 money markets, Chainlink-backed pricing, and ERC-3156
flash liquidity built on a pinned Compound v2 codebase.

> **Status:** Testnet preview. These contracts have not been audited by an
> external security firm. Lending contracts hold and price collateral; review
> every market parameter and dependency before interacting with a deployment.

## What is included

| Contract | Purpose |
|---|---|
| [`ArchComptroller`](src/lending/ArchComptroller.sol) | Lists markets, checks account liquidity, enforces collateral factors and supply/borrow caps, and coordinates liquidation. |
| [`ArchUnitroller`](src/lending/ArchUnitroller.sol) | Compound-compatible proxy and two-step administration for the comptroller. |
| [`ArchCErc20`](src/lending/ArchCErc20.sol) | Timestamp-native ERC-20 lending market with pre-listing burn seeding, exact-transfer accounting, zero-share protection, and ERC-3156 flash loans over idle cash. |
| [`ArchLiquidPriceOracle`](src/lending/ArchLiquidPriceOracle.sol) | Converts configured Chainlink feed answers into Compound's price scale with separate bounded operational and liquidation freshness windows. |
| [`ArchJumpRateModel`](src/lending/ArchJumpRateModel.sol) | Compound-interface-compatible kinked utilization curve expressed per elapsed second. |
| [`DeployLending`](script/DeployLending.s.sol) | Deploys the comptroller proxy, implementation, oracle, and rate model with conservative initial parameters. |

## Architecture

```text
supplier ── underlying ──> ArchCErc20 market <── underlying ── borrower
                                │   │
                       exchange rate │ policy hooks
                                │   v
                         ArchComptroller proxy
                                │
              collateral factors, caps, pauses, liquidity
                                │
                                v
                     ArchLiquidPriceOracle
                                │
                                v
                      configured Chainlink feed
```

Each asset has a separate `ArchCErc20`. Markets share the comptroller and
oracle but retain their own cash, borrows, reserves, interest accrual, caps, and
flash-loan fee.

## Install and build

```bash
git clone --recurse-submodules https://github.com/ArchLiquid/archliquid-lending.git
cd archliquid-lending
forge build
forge test
forge build --sizes
```

Compiler settings are fixed in [`foundry.toml`](foundry.toml). The repository
pins Compound v2, OpenZeppelin Contracts, and Foundry's standard library at
exact commits.

## Deploy the shared market infrastructure

```bash
export PRIVATE_KEY=<deployment-key>
export PROTOCOL_MULTISIG=<multisig-address>

forge script script/DeployLending.s.sol:DeployLending \
  --rpc-url <rpc-url> \
  --broadcast
```

The script deploys:

- an `ArchUnitroller` proxy and `ArchComptroller` implementation;
- an `ArchLiquidPriceOracle` owned by `PROTOCOL_MULTISIG`; and
- an `ArchJumpRateModel` with a 2% base rate, 10% pre-kink slope, 100%
  post-kink jump multiplier, and an 80% utilization kink.

It initializes a 50% close factor and 8% liquidation incentive, then starts the
two-step Unitroller admin transfer to the multisig. The multisig must call
`_acceptAdmin()` before completing market configuration.

Never commit deployment keys or place an unprotected key in shell history. Use
a secure signer for live deployments.

## Add a market

After deploying an `ArchCErc20` for an underlying asset, configure and activate
it in this order. Public minting stays unavailable until `_supportMarket`:

```solidity
oracle.setFeed(
    address(cToken),
    chainlinkFeed,
    1 hours, // ordinary actions
    2 hours  // liquidation-only maximum
);

underlying.approve(address(cToken), seedAmount);
cToken.seedMarket(seedAmount); // mints the initial shares to 0x...dEaD
require(comptroller._supportMarket(cToken) == 0, "listing failed");

CToken[] memory markets = new CToken[](1);
markets[0] = cToken;

uint256[] memory supplyCaps = new uint256[](1);
supplyCaps[0] = 1_000_000 ether;
comptroller._setMarketSupplyCaps(markets, supplyCaps);

uint256[] memory borrowCaps = new uint256[](1);
borrowCaps[0] = 500_000 ether;
comptroller._setMarketBorrowCaps(markets, borrowCaps);

cToken._setReserveFactor(0.20e18);
require(
    comptroller._setCollateralFactor(cToken, 0.70e18) == 0,
    "collateral config failed"
);
```

The example values are illustrative, not recommended parameters. Collateral
factors, staleness limits, caps, reserve factors, interest curves, liquidity,
and oracle selection require asset- and network-specific risk analysis.

The permanently burned seed must be worth at least $1,000 at the configured
oracle price. Listing verifies that all initial cTokens are held by the
canonical dead address. A nonzero collateral factor additionally requires
finite nonzero supply and borrow caps. These checks prevent the Compound-v2
empty-pool donation attack from starting with attacker-owned dust shares.

`setFeed` caches the underlying and feed decimals when configured. It rejects
underlying decimals above 36, feed decimals above 77, zero staleness, a
liquidation window shorter than the operational window, and any liquidation
window above two hours. Missing, incomplete, non-positive, future-dated, stale,
or unscalable rounds return zero and fail closed.

Ordinary borrowing, collateral withdrawal, transfer, and market-exit checks use
the shorter operational window. Liquidation eligibility and seize math use the
separately bounded liquidation window. An entered market with no borrow and no
effective collateral contribution is ignored only during liquidation, so an
expired feed for an unused market cannot be used as a liquidation veto.

## Supply, collateralize, borrow, and repay

```solidity
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ArchCErc20} from "@archliquid/lending/ArchCErc20.sol";
import {ArchComptroller} from
    "@archliquid/lending/ArchComptroller.sol";

IERC20(underlying).approve(address(market), supplyAmount);
require(market.mint(supplyAmount) == 0, "mint failed");

address[] memory collateralMarkets = new address[](1);
collateralMarkets[0] = address(market);
uint256[] memory results = comptroller.enterMarkets(collateralMarkets);
require(results[0] == 0, "enter market failed");

require(market.borrow(borrowAmount) == 0, "borrow failed");

IERC20(underlying).approve(address(market), repayAmount);
require(market.repayBorrow(repayAmount) == 0, "repay failed");
```

Compound-style methods return numeric error codes for many policy failures.
Clients must inspect the return value rather than treating a successful EVM
transaction as proof that the requested operation occurred.

## ERC-3156 flash loans

`ArchCErc20` lends only its own underlying and only up to current idle cash.
The fee is capped permanently at 1% and accrues entirely to market reserves.

```solidity
bytes32 constant CALLBACK_SUCCESS =
    keccak256("ERC3156FlashBorrower.onFlashLoan");

function onFlashLoan(
    address,
    address token,
    uint256 amount,
    uint256 fee,
    bytes calldata
) external returns (bytes32) {
    // Execute the atomic operation, then approve the calling market.
    IERC20(token).approve(msg.sender, amount + fee);
    return CALLBACK_SUCCESS;
}

market.flashLoan(
    IERC3156FlashBorrower(address(this)),
    underlying,
    amount,
    data
);
```

The callback must return the exact ERC-3156 success hash and make
`amount + fee` available to the market in the same transaction. The market's
reentrancy guard covers the full flash-loan call.

## Risk controls

The comptroller supports:

- per-market collateral factors;
- global close factor and liquidation incentive;
- per-market supply and borrow caps;
- mint, borrow, transfer, and seize pauses;
- separate pause and cap guardians; and
- account-liquidity and hypothetical-liquidity queries.

Markets and their interest model are unit-gated. `ArchCErc20` accrues against
`block.timestamp`, resets the inherited Compound checkpoint to timestamp units
at construction, and accepts only an `ArchJumpRateModel` carrying the
per-second marker. The comptroller accepts only timestamp-native ArchLiquid
markets. Legacy ABI names such as `borrowRatePerBlock()` remain for Compound
compatibility but return a per-second value; use `borrowRatePerSecond()` and
`supplyRatePerSecond()` in new integrations.

COMP distribution is disabled. Nonzero reward speeds revert, and grant paths
do not transfer a governance reward token.

The cToken administrator controls reserve factor, reserve reduction, interest
model updates, flash-loan fee, comptroller replacement, and its two-step admin
transfer. The Unitroller administrator can replace the comptroller
implementation. These are explicit trust boundaries inherited from Compound
v2, not permissions available to public callers. Production administration
should use a reviewed multisig plus timelock, with monitoring for every admin
change; do not leave these roles on a deployment key.

## Dependency pins

| Dependency | Commit |
|---|---|
| Compound Protocol | `a3214f67b73310d547e00fc578e8355911c9d376` |
| Foundry standard library | `c179529c064588ede54a0661ec3cc98219460d07` |
| OpenZeppelin Contracts | `5fd1781b1454fd1ef8e722282f86f9293cacf256` |

Third-party files retain their original licenses. ArchLiquid first-party files
carry their own file-level notices and repository license.

## Tests

The suites cover supply and borrow flows, collateral enforcement, timestamp
annualization, market activation, the Compound empty-pool donation attack,
zero-share mints, exact-transfer underlyings, liquidation through bounded stale
prices, unused-market liquidation vetoes, supply and borrow caps, reserve
accrual, malformed oracle data, decimal-scaling boundaries, upgrade storage
preservation, permanently disabled COMP distribution, flash-loan repayment,
callback reentrancy, cash limits, reserve accounting, and fee bounds.

```bash
forge fmt --check
forge test -vv
forge build --sizes
```

## Related repositories

- [Core](https://github.com/ArchLiquid/archliquid-core)
- [Token](https://github.com/ArchLiquid/archliquid-token)
- [Integration contracts](https://github.com/ArchLiquid/archliquid-contracts)

## Security

Read [SECURITY.md](SECURITY.md) before reporting a vulnerability. Use GitHub's
private vulnerability reporting flow; do not publish exploit details in an
issue.

## License

Copyright (c) 2026 ArchLiquid. This repository is public source, not open
source. No permission to use, copy, modify, compile, deploy, or distribute the
first-party materials is granted without prior written approval. See
[LICENSE](LICENSE). Files marked `LicenseRef-ArchLiquid-Proprietary` are
governed by that license. Compound-derived files marked `BSD-3-Clause` and
third-party dependencies remain under their respective licenses.
