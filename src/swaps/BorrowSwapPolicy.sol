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
import {IYieldSeekerPriceOracle} from "../PriceOracle.sol";
import {IYieldSeekerSwapSellPolicy} from "../adapters/SwapSellPolicy.sol";
import {AWKErrors} from "../agentwalletkit/AWKErrors.sol";
import {BORROW_FEE, YieldSeekerBorrowFeeModule} from "../fees/BorrowFeeModule.sol";
import {FeeActions} from "../fees/FeeActions.sol";
import {SwapNotAllowed} from "./IYieldSeekerSwapPolicy.sol";
import {YieldSeekerVaultSwapPolicy} from "./VaultSwapPolicy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

error SwapBelowOraclePrice(uint256 received, uint256 minimum);
error SwapAboveDebt(uint256 held, uint256 debt);

/**
 * @title YieldSeekerBorrowSwapPolicy
 * @notice Borrow agents sell reward tokens for the base asset, and sell the base asset (their collateral) for a token
 *         they borrowed, no further below the price oracle's quote than the two tokens' swap tolerances and only up to
 *         what they owe in it plus DEBT_BUFFER_BPS
 * @dev Buying a borrowed token is for repaying: after the swap the wallet may hold at most its debt in that token as
 *      of each market's last report (the BORROW_FEE module's tokenDebt; checkpoint first to include fresh interest),
 *      plus DEBT_BUFFER_BPS of it. Swaps fix the amount sold, not the amount bought, so a close can't buy exactly the
 *      debt; the buffer lets it buy enough to repay in full despite interest accrued since the report and slippage.
 *      Borrowed tokens can never be sold, so one wallet's collateral can't be drained with round trips; registered
 *      markets that form a collateral-to-debt cycle would allow it across the owner's wallets, so none may be
 *      registered. The cap is on the balance held after each swap, not on the total bought: agent transfers can move
 *      the token to the owner's other wallets, so an operator can keep converting idle base asset, losing up to
 *      the pair's swap tolerance on each swap (the price oracle's minimumSwapOutput: the timelock sets a tolerance
 *      per token, and a pair's allowance is their sum). Selling the base asset is a trade (FeeActions.SWAP), not yield.
 *      The floor is measured from the oracle quote, which crosses two feeds, and each feed can sit its deviation
 *      threshold away from the market while still valid. So against the market the floor can be the pair's tolerance
 *      plus the deviation thresholds of both feeds below it.
 */
contract YieldSeekerBorrowSwapPolicy is YieldSeekerVaultSwapPolicy {
    IYieldSeekerPriceOracle public immutable PRICE_ORACLE;
    uint256 public constant DEBT_BUFFER_BPS = 300;

    constructor(IYieldSeekerSwapSellPolicy sellPolicy, IYieldSeekerPriceOracle priceOracle) YieldSeekerVaultSwapPolicy(sellPolicy) {
        if (address(priceOracle) == address(0)) revert AWKErrors.ZeroAddress();
        PRICE_ORACLE = priceOracle;
    }

    function checkSwap(address wallet, address sellToken, address buyToken) public view override {
        if (sellToken == address(IAgentWallet(wallet).baseAsset())) {
            if (!_isBorrowedToken(wallet, buyToken)) revert SwapNotAllowed(sellToken, buyToken);
            return;
        }
        if (_isBorrowedToken(wallet, sellToken)) revert SwapNotAllowed(sellToken, buyToken);
        _checkRewardSale(wallet, sellToken, buyToken);
    }

    function checkSwapResult(address wallet, address sellToken, uint256 soldAmount, address buyToken, uint256 boughtAmount) public view override returns (bytes32) {
        if (sellToken != address(IAgentWallet(wallet).baseAsset())) return FeeActions.REWARD_SALE;
        uint256 minimum = PRICE_ORACLE.minimumSwapOutput(sellToken, buyToken, soldAmount);
        if (boughtAmount < minimum) revert SwapBelowOraclePrice(boughtAmount, minimum);
        uint256 held = IERC20(buyToken).balanceOf(wallet);
        uint256 debt = _borrowFeeModule(wallet).tokenDebt(wallet, buyToken);
        if (held > Math.mulDiv(debt, 1e4 + DEBT_BUFFER_BPS, 1e4)) revert SwapAboveDebt(held, debt);
        return FeeActions.SWAP;
    }

    function _isBorrowedToken(address wallet, address token) internal view returns (bool) {
        YieldSeekerBorrowFeeModule borrowFeeModule = _borrowFeeModule(wallet);
        return address(borrowFeeModule) != address(0) && borrowFeeModule.isAccountedToken(wallet, token);
    }

    function _borrowFeeModule(address wallet) internal view returns (YieldSeekerBorrowFeeModule) {
        return YieldSeekerBorrowFeeModule(address(IAgentWallet(wallet).feeTracker().feeModules(BORROW_FEE)));
    }
}
