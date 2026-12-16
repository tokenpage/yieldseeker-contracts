// SPDX-License-Identifier: MIT
//
//   /$$     /$$ /$$           /$$       /$$  /$$$$$$                      /$$
//  |  $$   /$$/|__/          | $$      | $$ /$$__  $$                    | $$
//   \  $$ /$$/  /$$  /$$$$$$ | $$  /$$$$$$$| $$  \__/  /$$$$$$   /$$$$$$ | $$   /$$  /$$$$$$   /$$$$$$
//    \  $$$$/  | $$ /$$__  $$| $$ /$$__  $$|  $$$$$$  /$$__  $$ /$$__  $$| $$  /$$/ /$$__  $$ /$$__  $$
//     \  $$/   | $$| $$$$$$$$| $$| $$  | $$ \____  $$| $$$$$$$$| $$$$$$$$| $$$$$$/ | $$$$$$$$| $$  \__/
//      | $$    | $$| $$_____/| $$| $$  | $$ /$$  \ $$| $$_____/| $$_____/| $$_  $$ | $$_____/| $$
//      | $$    | $$|  $$$$$$$| $$|  $$$$$$$|  $$$$$$/|  $$$$$$$|  $$$$$$$| $$ \  $$|  $$$$$$$| $$
//      |__/    |__/ \_______/|__/ \_______/ \______/  \_______/ \_______/|__/  \__/ \_______/|__/
//
//  Build wealth on auto-pilot with DeFi agents
//  https://yieldseeker.xyz
//
//  For technical queries or guidance contact @krishan711
//
pragma solidity 0.8.38;

import {AWKErrors} from "./agentwalletkit/AWKErrors.sol";
import {AggregatorV3Interface as IPriceFeed} from "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

error NoPriceSource(address asset);
error InvalidPrice(address asset, int256 answer);
error StalePrice(address asset, uint256 updatedAt, uint256 maxStaleness);
error SequencerDown();
error InvalidSwapTolerance(uint256 swapToleranceBps);

interface IYieldSeekerPriceOracle {
    /// @notice USD price of one whole token, scaled to 1e18
    function getPrice(address asset) external view returns (uint256);

    /// @notice Value of `amount` of `fromToken` expressed in `toToken` units
    function quote(address fromToken, address toToken, uint256 amount) external view returns (uint256);

    /// @notice The least `toToken` a swap of `amount` of `fromToken` may return: the quote less both tokens' swap tolerances
    function minimumSwapOutput(address fromToken, address toToken, uint256 amount) external view returns (uint256);
}

/**
 * @title YieldSeekerPriceOracle
 * @notice USD prices per asset from Chainlink-style feeds, with a per-asset staleness limit
 * @dev Used by YieldSeekerBorrowSwapPolicy to bound swaps that sell the base asset (its price floor). The admin
 *      (timelock) sets sources; the emergency role can remove a source, which makes dependent operations revert.
 *      Prices revert while the L2 sequencer is down and for SEQUENCER_GRACE_PERIOD after it comes back.
 *      Each source also carries a swap tolerance: how far below the quote a swap of that token may honestly land,
 *      covering its feed's deviation threshold (the answer can lag the market by that much), the fee of the pool it
 *      trades in and some price impact. A pair's allowance is the sum of both tokens' tolerances, so a token with a
 *      thin or expensive pool gets more room without loosening the others.
 */
contract YieldSeekerPriceOracle is AccessControl, IYieldSeekerPriceOracle {
    bytes32 public constant EMERGENCY_ROLE = keccak256("EMERGENCY_ROLE");
    uint256 public constant SEQUENCER_GRACE_PERIOD = 1 hours;
    uint256 public constant MAX_SWAP_TOLERANCE_BPS = 300;

    IPriceFeed public immutable SEQUENCER_UPTIME_FEED;

    struct PriceSource {
        IPriceFeed feed;
        uint32 maxStaleness;
        uint16 swapToleranceBps;
    }

    mapping(address asset => PriceSource) public sources;

    event PriceSourceSet(address indexed asset, address indexed feed, uint32 maxStaleness, uint16 swapToleranceBps);
    event PriceSourceRemoved(address indexed asset);

    constructor(address admin, address emergencyAdmin, IPriceFeed sequencerUptimeFeed) {
        if (admin == address(0) || emergencyAdmin == address(0) || address(sequencerUptimeFeed) == address(0)) revert AWKErrors.ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(EMERGENCY_ROLE, emergencyAdmin);
        SEQUENCER_UPTIME_FEED = sequencerUptimeFeed;
    }

    function setSource(address asset, IPriceFeed feed, uint32 maxStaleness, uint16 swapToleranceBps) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (asset == address(0) || address(feed) == address(0)) revert AWKErrors.ZeroAddress();
        if (maxStaleness == 0) revert AWKErrors.ZeroAmount();
        if (swapToleranceBps > MAX_SWAP_TOLERANCE_BPS) revert InvalidSwapTolerance(swapToleranceBps);
        sources[asset] = PriceSource({feed: feed, maxStaleness: maxStaleness, swapToleranceBps: swapToleranceBps});
        emit PriceSourceSet(asset, address(feed), maxStaleness, swapToleranceBps);
    }

    function removeSource(address asset) external onlyRole(EMERGENCY_ROLE) {
        delete sources[asset];
        emit PriceSourceRemoved(asset);
    }

    function getPrice(address asset) external view returns (uint256 price) {
        _requireSequencerUp();
        (price,) = _price(asset);
    }

    function quote(address fromToken, address toToken, uint256 amount) external view returns (uint256 quoted) {
        (quoted,) = _quote(fromToken, toToken, amount);
    }

    function minimumSwapOutput(address fromToken, address toToken, uint256 amount) external view returns (uint256) {
        (uint256 quoted, uint256 toleranceBps) = _quote(fromToken, toToken, amount);
        return Math.mulDiv(quoted, 1e4 - toleranceBps, 1e4, Math.Rounding.Ceil);
    }

    function _quote(address fromToken, address toToken, uint256 amount) internal view returns (uint256 quoted, uint256 toleranceBps) {
        _requireSequencerUp();
        (uint256 fromPrice, uint256 fromToleranceBps) = _price(fromToken);
        (uint256 toPrice, uint256 toToleranceBps) = _price(toToken);
        uint256 fromValue = Math.mulDiv(amount, fromPrice, 10 ** IERC20Metadata(fromToken).decimals());
        quoted = Math.mulDiv(fromValue, 10 ** IERC20Metadata(toToken).decimals(), toPrice);
        toleranceBps = fromToleranceBps + toToleranceBps;
    }

    function _requireSequencerUp() internal view {
        (, int256 sequencerStatus, uint256 sequencerUpSince,,) = SEQUENCER_UPTIME_FEED.latestRoundData();
        if (sequencerStatus != 0 || sequencerUpSince == 0 || block.timestamp < sequencerUpSince + SEQUENCER_GRACE_PERIOD) revert SequencerDown();
    }

    function _price(address asset) internal view returns (uint256 price, uint256 swapToleranceBps) {
        PriceSource memory source = sources[asset];
        if (address(source.feed) == address(0)) revert NoPriceSource(asset);
        (, int256 answer,, uint256 updatedAt,) = source.feed.latestRoundData();
        if (answer <= 0) revert InvalidPrice(asset, answer);
        if (updatedAt == 0 || updatedAt > block.timestamp || block.timestamp > updatedAt + source.maxStaleness) revert StalePrice(asset, updatedAt, source.maxStaleness);
        return (Math.mulDiv(uint256(answer), 1e18, 10 ** source.feed.decimals()), source.swapToleranceBps);
    }
}
