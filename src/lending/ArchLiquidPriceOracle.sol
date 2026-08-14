// SPDX-License-Identifier: LicenseRef-ArchLiquid-Proprietary
pragma solidity 0.8.30;

import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {PriceOracle} from "compound/PriceOracle.sol";
import {CToken} from "compound/CToken.sol";
import {CErc20Interface} from "compound/CTokenInterfaces.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData()
        external
        view
        returns (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound);
}

interface IERC20Decimals {
    function decimals() external view returns (uint8);
}

/// @title ArchLiquidPriceOracle
/// @notice Chainlink-backed price oracle for the ArchLiquid lending market.
///         Small and defensive by design: every price is validated for
///         positivity and freshness before use.
///
///         Robinhood Stock Tokens expose a Chainlink `AggregatorV3Interface`
///         whose answer already includes the ERC-8056 corporate-action
///         multiplier, so the feed value is used directly.
contract ArchLiquidPriceOracle is PriceOracle, Ownable2Step {
    uint8 public constant MAX_UNDERLYING_DECIMALS = 36;
    // 10 ** 77 fits uint256; 10 ** 78 does not.
    uint8 public constant MAX_FEED_DECIMALS = 77;
    // Keep the emergency liquidation window narrow. A long-lived stale price
    // can itself be weaponized after the real market recovers, so governance
    // cannot configure more than one additional hour beyond the default
    // one-hour operational heartbeat.
    uint64 public constant MAX_LIQUIDATION_STALENESS = 2 hours;
    bool public constant isLiquidationAware = true;

    struct FeedConfig {
        AggregatorV3Interface feed;
        uint8 underlyingDecimals;
        uint64 maxStaleness; // ordinary risk-increasing actions
        uint64 maxLiquidationStaleness; // bounded liquidation-only fallback
    }

    mapping(address => FeedConfig) public feeds; // cToken => feed config
    mapping(address => uint8) public feedDecimals; // cached at configuration time

    event FeedSet(
        address indexed cToken,
        address feed,
        uint8 underlyingDecimals,
        uint64 maxStaleness,
        uint64 maxLiquidationStaleness
    );
    event FeedDecimalsCached(address indexed cToken, uint8 feedDecimals);

    constructor(address owner_) Ownable(owner_) {}

    /// @notice Register (or update) the Chainlink feed for a cToken's underlying.
    function setFeed(address cToken, AggregatorV3Interface feed, uint64 maxStaleness, uint64 maxLiquidationStaleness)
        external
        onlyOwner
    {
        require(cToken != address(0) && address(feed) != address(0), "oracle: zero addr");
        require(maxStaleness > 0, "oracle: zero staleness");
        require(maxLiquidationStaleness >= maxStaleness, "oracle: liquidation window too short");
        require(maxLiquidationStaleness <= MAX_LIQUIDATION_STALENESS, "oracle: liquidation window too long");
        address underlying = CErc20Interface(cToken).underlying();
        uint8 dec = IERC20Decimals(underlying).decimals();
        require(dec <= MAX_UNDERLYING_DECIMALS, "oracle: decimals too high");
        uint8 feedDec = feed.decimals();
        require(feedDec <= MAX_FEED_DECIMALS, "oracle: feed decimals too high");
        feeds[cToken] = FeedConfig({
            feed: feed,
            underlyingDecimals: dec,
            maxStaleness: maxStaleness,
            maxLiquidationStaleness: maxLiquidationStaleness
        });
        feedDecimals[cToken] = feedDec;
        emit FeedSet(cToken, address(feed), dec, maxStaleness, maxLiquidationStaleness);
        emit FeedDecimalsCached(cToken, feedDec);
    }

    /// @notice The USD price of one whole underlying token, scaled by
    ///         1e(36 - underlyingDecimals) so that price * rawUnderlyingAmount
    ///         yields a 1e18-mantissa USD value. Returns 0 (the "unavailable"
    ///         sentinel) rather than reverting when the feed is missing,
    ///         non-positive, or stale, so the market's PRICE_ERROR handling
    ///         engages instead of bricking liquidity math for every holder of
    ///         the asset.
    function getUnderlyingPrice(CToken cToken) external view override returns (uint256) {
        return _getUnderlyingPrice(cToken, false);
    }

    /// @notice Price path used only by liquidation eligibility and seize math.
    ///         It tolerates the separately configured longer window but still
    ///         rejects invalid rounds and indefinitely stale prices.
    function getUnderlyingPriceForLiquidation(CToken cToken) external view returns (uint256) {
        return _getUnderlyingPrice(cToken, true);
    }

    function _getUnderlyingPrice(CToken cToken, bool forLiquidation) private view returns (uint256) {
        FeedConfig memory c = feeds[address(cToken)];
        if (address(c.feed) == address(0)) return 0;

        (uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound) =
            c.feed.latestRoundData();
        if (answer <= 0) return 0;
        if (roundId == 0 || answeredInRound < roundId || startedAt == 0 || updatedAt == 0) return 0;
        if (startedAt > updatedAt || updatedAt > block.timestamp) return 0;
        uint64 staleness = forLiquidation ? c.maxLiquidationStaleness : c.maxStaleness;
        if (block.timestamp - updatedAt > staleness) return 0;

        // safe: answer > 0 checked above, so it always fits uint256
        // forge-lint: disable-next-line(unsafe-typecast)
        uint256 price = uint256(answer);
        uint256 targetDecimals = MAX_UNDERLYING_DECIMALS - c.underlyingDecimals;
        uint256 cachedFeedDecimals = feedDecimals[address(cToken)];

        if (targetDecimals >= cachedFeedDecimals) {
            uint256 scale = 10 ** (targetDecimals - cachedFeedDecimals);
            if (price > type(uint256).max / scale) return 0;
            return price * scale;
        }
        return price / (10 ** (cachedFeedDecimals - targetDecimals));
    }
}
