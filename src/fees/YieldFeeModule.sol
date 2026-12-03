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

import {IAgentWallet} from "../IAgentWallet.sol";
import {AWKErrors} from "../agentwalletkit/AWKErrors.sol";
import {FeeActions} from "./FeeActions.sol";
import {YieldSeekerFeeTracker} from "./FeeTracker.sol";
import {IYieldSeekerFeeModule, InvalidFeeRate} from "./IYieldSeekerFeeModule.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

bytes32 constant YIELD_FEE = keccak256("yield");

/**
 * @title YieldSeekerYieldFeeModule
 * @notice Yield fee: a share of the yield a wallet realises in its base asset, for every agent type
 * @dev Each deposit target keeps only its cost basis, the base asset put in. A withdrawal of `spent` out of the
 *      `heldBefore` the wallet held there (vault shares, or the balance for rebasing vaults) releases the same fraction
 *      of the cost basis, and anything received above it is yield. Rewards paid as vault shares or rebasing tokens
 *      have no cost basis, so they are charged when withdrawn. Rewards claimed in the base asset, and the base asset
 *      received for selling a reward token (REWARD_SALE), are yield when they arrive; other trades (SWAP) are not.
 *      Fees are paid from the base asset as soon as the wallet holds it; what can't be paid stays owed.
 *      Only the fee tracker reports actions (onAction), for the wallet that reported them to it.
 *      The rate comes from the wallet's YIELD_FEE plan in the fee tracker (a Plan, at most MAX_FEE_RATE_BPS).
 */
contract YieldSeekerYieldFeeModule is IYieldSeekerFeeModule {
    bytes32 public constant FEE_TYPE = YIELD_FEE;
    address public immutable FEE_TRACKER;
    uint256 public immutable MAX_FEE_RATE_BPS;

    struct Plan {
        uint256 rateBps;
    }

    mapping(address wallet => mapping(address target => uint256)) public costBasis;
    mapping(address wallet => uint256) public feesOwed;

    event YieldRecorded(address indexed wallet, uint256 yield, uint256 fee);
    event FeePaid(address indexed wallet, uint256 amount);

    constructor(YieldSeekerFeeTracker feeTracker, uint256 maxFeeRateBps) {
        if (address(feeTracker) == address(0)) revert AWKErrors.ZeroAddress();
        if (maxFeeRateBps > 1e4) revert InvalidFeeRate();
        FEE_TRACKER = address(feeTracker);
        MAX_FEE_RATE_BPS = maxFeeRateBps;
    }

    /// @dev This module starts empty, so it can only be a fee type's first module
    function REPLACES() external view virtual returns (address) {
        return address(0);
    }

    function onAction(address wallet, bytes32 action, bytes calldata data, uint256 maxPayment) external returns (uint256 payment) {
        if (msg.sender != FEE_TRACKER) revert AWKErrors.Unauthorized(msg.sender);
        uint256 yield;
        if (action == FeeActions.DEPOSIT) {
            FeeActions.Deposit memory deposit = abi.decode(data, (FeeActions.Deposit));
            costBasis[wallet][deposit.target] += deposit.assetsIn;
        } else if (action == FeeActions.WITHDRAW) {
            yield = _releaseCostBasis(wallet, abi.decode(data, (FeeActions.Withdraw)));
        } else if (action == FeeActions.REWARD_SALE) {
            FeeActions.Swap memory sale = abi.decode(data, (FeeActions.Swap));
            if (sale.bought == _baseAsset(wallet)) yield = sale.boughtAmount;
        } else if (action == FeeActions.CLAIM) {
            FeeActions.Claim memory claim = abi.decode(data, (FeeActions.Claim));
            if (claim.token == _baseAsset(wallet)) yield = claim.amount;
        }
        uint256 owed = feesOwed[wallet];
        if (yield > 0) {
            uint256 fee = Math.mulDiv(yield, walletPlan(wallet).rateBps, 1e4, Math.Rounding.Ceil);
            owed += fee;
            emit YieldRecorded(wallet, yield, fee);
        }
        if (owed == 0) return 0;
        payment = Math.min(owed, maxPayment);
        feesOwed[wallet] = owed - payment;
        if (payment > 0) emit FeePaid(wallet, payment);
    }

    function isValidPlan(bytes calldata plan) external view returns (bool) {
        return plan.length == 32 && abi.decode(plan, (Plan)).rateBps <= MAX_FEE_RATE_BPS;
    }

    /// @notice The wallet's yield fee plan (rate 0 until YIELD_FEE has plans)
    function walletPlan(address wallet) public view returns (Plan memory plan) {
        bytes memory data = YieldSeekerFeeTracker(FEE_TRACKER).walletPlan(wallet, YIELD_FEE);
        if (data.length > 0) plan = abi.decode(data, (Plan));
    }

    /// @notice The base asset is accounted for by the fee tracker itself; this module accounts for no other token
    function isAccountedToken(address, address) external pure returns (bool) {
        return false;
    }

    /// @notice Yield fees are owed in the base asset
    function feesOwedInBaseAsset(address wallet) external view returns (uint256) {
        return feesOwed[wallet];
    }

    /// @dev Base asset out of a position the wallet held nothing in can't be principal, so all of it is yield
    function _releaseCostBasis(address wallet, FeeActions.Withdraw memory withdrawal) internal returns (uint256 yield) {
        if (withdrawal.spent == 0 || withdrawal.heldBefore == 0) return withdrawal.assetsOut;
        uint256 basis = costBasis[wallet][withdrawal.target];
        uint256 releasedBasis = withdrawal.spent >= withdrawal.heldBefore ? basis : Math.mulDiv(basis, withdrawal.spent, withdrawal.heldBefore);
        costBasis[wallet][withdrawal.target] = basis - releasedBasis;
        if (withdrawal.assetsOut > releasedBasis) yield = withdrawal.assetsOut - releasedBasis;
    }

    function _baseAsset(address wallet) internal view returns (address) {
        return address(IAgentWallet(wallet).baseAsset());
    }
}
