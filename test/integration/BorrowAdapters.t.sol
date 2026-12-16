// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {YieldSeekerAgentWalletV3 as AgentWallet} from "../../src/AgentWalletV3.sol";
import {EModeNotAllowed, YieldSeekerAaveV3BorrowAdapter} from "../../src/adapters/AaveV3BorrowAdapter.sol";
import {AssetNotAllowed} from "../../src/adapters/Adapter.sol";
import {UnusableDebtPrice} from "../../src/adapters/BorrowAdapter.sol";
import {AdapterIsBlocked} from "../../src/agentwalletkit/AWKAgentWalletV3.sol";
import {AWKErrors} from "../../src/agentwalletkit/AWKErrors.sol";
import {MarketTargetMismatch} from "../../src/agentwalletkit/adapters/AWKBorrowAdapter.sol";
import {IMorphoBlue, MarketParams} from "../../src/agentwalletkit/adapters/AWKMorphoBlueBorrowAdapter.sol";
import {BORROW_FEE, YieldSeekerBorrowFeeModule} from "../../src/fees/BorrowFeeModule.sol";
import {FeePlanChoice} from "../../src/fees/FeeTracker.sol";
import {MockERC20, MockERC20WithDecimals} from "../mocks/MockERC20.sol";
import {MockLendingAaveV3Pool} from "../mocks/MockLendingMarkets.sol";
import {IntegrationBase} from "./IntegrationBase.t.sol";

contract BorrowAdaptersIntegrationTest is IntegrationBase {
    uint256 private constant YEAR = 365 days;
    uint256 private constant COLLATERAL = 1_000e6;
    uint256 private constant BORROWED_WETH = 1e18;

    function test_AaveV3SupplyBorrowCheckpointRepayMaxAndOwnerExit() public {
        AgentWallet wallet = _createBorrowWallet(owner, 1);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, BORROWED_WETH)));
        _fundWallet(wallet, address(weth), BORROWED_WETH);

        assertEq(aaveV3CollateralAToken.balanceOf(address(wallet)), COLLATERAL);
        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), BORROWED_WETH);
        assertEq(weth.balanceOf(address(wallet)), BORROWED_WETH * 2);
        assertTrue(borrowFeeTracker.isAccountedToken(address(wallet), address(weth)));
        assertFalse(borrowFeeTracker.isAccountedToken(address(wallet), address(rewardToken)));

        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));

        uint256 expectedBorrowFee = 10e6;
        assertEq(borrowFeeModule.feesOwed(address(wallet)), expectedBorrowFee);
        assertEq(_feesCollected(address(usdc)), 0);

        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));
        assertEq(aaveV3LendingPool.lastRepayAmount(), BORROWED_WETH);
        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), 0);
        assertEq(weth.balanceOf(address(wallet)), BORROWED_WETH);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), expectedBorrowFee);

        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));
        assertEq(_feesCollected(address(usdc)), expectedBorrowFee);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL - expectedBorrowFee);

        vm.prank(owner);
        wallet.withdrawAllAssetToUser(owner, address(usdc));
        vm.prank(owner);
        wallet.withdrawAllAssetToUser(owner, address(weth));
        assertEq(usdc.balanceOf(owner), COLLATERAL - expectedBorrowFee);
        assertEq(weth.balanceOf(owner), BORROWED_WETH);
        assertEq(usdc.balanceOf(address(wallet)), 0);
        assertEq(weth.balanceOf(address(wallet)), 0);
    }

    function test_AaveV3WithdrawAboveCollateralWithdrawsEverything() public {
        AgentWallet wallet = _createBorrowWallet(owner, 20);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));

        uint256 requested = COLLATERAL + 1;
        bytes memory result = _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, requested)));
        assertEq(abi.decode(result, (uint256)), COLLATERAL);
        assertEq(aaveV3CollateralAToken.balanceOf(address(wallet)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL);
    }

    function test_AaveV3SupplyEnablesCollateralEvenIfItWasTurnedOff() public {
        AgentWallet wallet = _createBorrowWallet(owner, 21);
        _fundWallet(wallet, address(usdc), 2 * COLLATERAL);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        assertTrue(aaveV3LendingPool.usingAsCollateral(address(wallet), address(usdc)));

        vm.prank(address(wallet));
        aaveV3LendingPool.setUserUseReserveAsCollateral(address(usdc), false);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        assertTrue(aaveV3LendingPool.usingAsCollateral(address(wallet), address(usdc)));
    }

    function test_AaveV4SupplyBorrowCheckpointRepayMaxAndWithdraw() public {
        AgentWallet wallet = _createBorrowWallet(owner, 2);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(aaveV4BorrowAdapter), aaveV4BorrowAdapter.marketTarget(aaveV4Market), abi.encodeCall(aaveV4BorrowAdapter.supplyCollateral, (aaveV4Market, COLLATERAL)));
        _execute(wallet, address(aaveV4BorrowAdapter), aaveV4BorrowAdapter.marketTarget(aaveV4Market), abi.encodeCall(aaveV4BorrowAdapter.borrow, (aaveV4Market, BORROWED_WETH)));

        assertTrue(aaveV4Spoke.usingAsCollateral(1, address(wallet)));
        assertEq(aaveV4Spoke.getUserTotalDebt(2, address(wallet)), BORROWED_WETH);
        assertEq(weth.balanceOf(address(wallet)), BORROWED_WETH);

        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV4BorrowAdapter), aaveV4BorrowAdapter.marketTarget(aaveV4Market), abi.encodeCall(aaveV4BorrowAdapter.checkpoint, (aaveV4Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 10e6);

        _execute(wallet, address(aaveV4BorrowAdapter), aaveV4BorrowAdapter.marketTarget(aaveV4Market), abi.encodeCall(aaveV4BorrowAdapter.repay, (aaveV4Market, type(uint256).max)));
        assertEq(aaveV4Spoke.getUserTotalDebt(2, address(wallet)), 0);
        _execute(wallet, address(aaveV4BorrowAdapter), aaveV4BorrowAdapter.marketTarget(aaveV4Market), abi.encodeCall(aaveV4BorrowAdapter.withdrawCollateral, (aaveV4Market, type(uint256).max)));

        assertEq(_feesCollected(address(usdc)), 10e6);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL - 10e6);
        assertEq(aaveV4Spoke.getUserSuppliedAssets(1, address(wallet)), 0);
        vm.prank(owner);
        wallet.withdrawAllAssetToUser(owner, address(usdc));
        assertEq(usdc.balanceOf(owner), COLLATERAL - 10e6);
    }

    function test_MorphoSupplyBorrowCheckpointRepayMaxAndWithdraw() public {
        AgentWallet wallet = _createBorrowWallet(owner, 3);
        MarketParams memory params;
        (, params) = _decodeMorphoMarket(morphoMarket);
        bytes32 marketId = keccak256(abi.encode(params));
        address target = morphoBlueBorrowAdapter.marketTarget(morphoMarket);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.supplyCollateral, (morphoMarket, COLLATERAL)));
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.borrow, (morphoMarket, BORROWED_WETH)));

        (uint256 supplyShares, uint128 borrowShares, uint128 collateral) = morpho.position(marketId, address(wallet));
        assertEq(supplyShares, 0);
        assertGt(borrowShares, 0);
        uint256 collateralYield = 100e6;
        morpho.accrueCollateral(params, address(wallet), collateralYield);
        (, borrowShares, collateral) = morpho.position(marketId, address(wallet));
        assertEq(collateral, COLLATERAL + collateralYield);
        assertEq(weth.balanceOf(address(wallet)), BORROWED_WETH);

        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.checkpoint, (morphoMarket)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 10e6);

        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.repay, (morphoMarket, type(uint256).max)));
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.withdrawCollateral, (morphoMarket, type(uint256).max)));
        (, borrowShares, collateral) = morpho.position(marketId, address(wallet));
        assertEq(borrowShares, 0);
        assertEq(collateral, 0);
        assertEq(_feesCollected(address(usdc)), 20e6);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL + collateralYield - 20e6);
        vm.prank(owner);
        wallet.withdrawAllAssetToUser(owner, address(usdc));
        assertEq(usdc.balanceOf(owner), COLLATERAL + collateralYield - 20e6);
    }

    function test_BorrowFeeUsesMarketPriceAtEachCheckpointAfterPriceSourceRemoval() public {
        AgentWallet wallet = _createBorrowWallet(owner, 4);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        priceOracle.removeSource(address(usdc));
        priceOracle.removeSource(address(weth));
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 10e6);

        aaveV3Oracle.setAssetPrice(address(weth), 1_000e8);
        vm.warp(start + 2 * YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 15e6);

        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));
        assertEq(_feesCollected(address(usdc)), 15e6);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL - 15e6);
    }

    function test_BorrowAtZeroMarketPriceRevertsAndRepayFallsBackToLastPrice() public {
        AgentWallet wallet = _createBorrowWallet(owner, 24);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        aaveV3Oracle.setAssetPrice(address(weth), 0);
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, BORROWED_WETH)), abi.encodeWithSelector(UnusableDebtPrice.selector));

        aaveV3Oracle.setAssetPrice(address(weth), 2_000e8);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, BORROWED_WETH)));
        aaveV3Oracle.setAssetPrice(address(weth), 0);
        vm.warp(vm.getBlockTimestamp() + YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 10e6);
    }

    function test_ZeroMorphoPriceAndZeroAaveCollateralPriceStillLetPositionsUnwind() public {
        AgentWallet morphoWallet = _createBorrowWallet(owner, 25);
        address morphoTarget = morphoBlueBorrowAdapter.marketTarget(morphoMarket);
        _fundWallet(morphoWallet, address(usdc), COLLATERAL);
        _execute(morphoWallet, address(morphoBlueBorrowAdapter), morphoTarget, abi.encodeCall(morphoBlueBorrowAdapter.supplyCollateral, (morphoMarket, COLLATERAL)));
        _execute(morphoWallet, address(morphoBlueBorrowAdapter), morphoTarget, abi.encodeCall(morphoBlueBorrowAdapter.borrow, (morphoMarket, BORROWED_WETH / 2)));
        AgentWallet aaveWallet = _createBorrowWallet(owner, 26);
        _supplyAndBorrowAaveV3(aaveWallet, COLLATERAL, BORROWED_WETH);

        morphoOracle.setPrice(0);
        aaveV3Oracle.setAssetPrice(address(usdc), 0);
        _executeExpectRevert(morphoWallet, address(morphoBlueBorrowAdapter), morphoTarget, abi.encodeCall(morphoBlueBorrowAdapter.borrow, (morphoMarket, BORROWED_WETH / 2)), abi.encodeWithSelector(UnusableDebtPrice.selector));
        _executeExpectRevert(aaveWallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, 1)), abi.encodeWithSelector(UnusableDebtPrice.selector));

        vm.warp(vm.getBlockTimestamp() + YEAR);
        _execute(morphoWallet, address(morphoBlueBorrowAdapter), morphoTarget, abi.encodeCall(morphoBlueBorrowAdapter.repay, (morphoMarket, type(uint256).max)));
        _execute(morphoWallet, address(morphoBlueBorrowAdapter), morphoTarget, abi.encodeCall(morphoBlueBorrowAdapter.withdrawCollateral, (morphoMarket, type(uint256).max)));
        assertEq(_feesCollected(address(usdc)), 5e6);
        _execute(aaveWallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));
        assertEq(borrowFeeModule.feesOwed(address(aaveWallet)), 10e6);
    }

    function test_DegenerateMorphoPriceTooLargeToStoreStillLetsThePositionUnwind() public {
        AgentWallet wallet = _createBorrowWallet(owner, 27);
        address target = morphoBlueBorrowAdapter.marketTarget(morphoMarket);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.supplyCollateral, (morphoMarket, COLLATERAL)));
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.borrow, (morphoMarket, BORROWED_WETH / 2)));

        morphoOracle.setPrice(1);
        _executeExpectRevert(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.borrow, (morphoMarket, 1)), abi.encodeWithSelector(UnusableDebtPrice.selector));
        vm.warp(vm.getBlockTimestamp() + YEAR);
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.repay, (morphoMarket, type(uint256).max)));
        _execute(wallet, address(morphoBlueBorrowAdapter), target, abi.encodeCall(morphoBlueBorrowAdapter.withdrawCollateral, (morphoMarket, type(uint256).max)));
        assertEq(_feesCollected(address(usdc)), 5e6);
    }

    function test_WithdrawnCollateralPaysBorrowAndYieldFees() public {
        AgentWallet wallet = _createBorrowWallet(owner, 5);
        uint256 collateralYield = 100e6;
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        aaveV3LendingPool.accrueCollateral(address(usdc), address(wallet), collateralYield);

        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));

        uint256 expectedBorrowFee = 10e6;
        uint256 expectedYieldFee = 10e6;
        assertEq(_feesCollected(address(usdc)), expectedBorrowFee + expectedYieldFee);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 0);
        assertEq(borrowYieldFeeModule.feesOwed(address(wallet)), 0);
        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV3BorrowAdapter.collateralPosition(aaveV3Market)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL + collateralYield - expectedBorrowFee - expectedYieldFee);
    }

    function test_AaveV3CollateralYieldIsChargedProRataAcrossPartialAndFullWithdrawals() public {
        AgentWallet wallet = _createBorrowWallet(owner, 6);
        uint256 collateralYield = 2_000e6;
        _fundWallet(wallet, address(usdc), COLLATERAL);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        aaveV3LendingPool.accrueCollateral(address(usdc), address(wallet), collateralYield);

        uint256 heldBefore = COLLATERAL + collateralYield;
        uint256 partialWithdrawal = heldBefore / 2;
        uint256 partialBasisReleased = COLLATERAL * partialWithdrawal / heldBefore;
        uint256 partialFee = (partialWithdrawal - partialBasisReleased) * YIELD_FEE_BPS / 10_000;
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, partialWithdrawal)));

        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV3BorrowAdapter.collateralPosition(aaveV3Market)), COLLATERAL - partialBasisReleased);
        assertEq(_feesCollected(address(usdc)), partialFee);
        assertEq(usdc.balanceOf(address(wallet)), partialWithdrawal - partialFee);

        uint256 remainingCollateral = heldBefore - partialWithdrawal;
        uint256 remainingBasis = COLLATERAL - partialBasisReleased;
        uint256 finalFee = (remainingCollateral - remainingBasis) * YIELD_FEE_BPS / 10_000;
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));

        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV3BorrowAdapter.collateralPosition(aaveV3Market)), 0);
        assertEq(_feesCollected(address(usdc)), partialFee + finalFee);
        assertEq(usdc.balanceOf(address(wallet)), heldBefore - partialFee - finalFee);
    }

    function test_AaveV4CollateralYieldIsChargedProRataAcrossPartialAndFullWithdrawals() public {
        AgentWallet wallet = _createBorrowWallet(owner, 7);
        uint256 collateralYield = 2_000e6;
        _fundWallet(wallet, address(usdc), COLLATERAL);
        address target = aaveV4BorrowAdapter.marketTarget(aaveV4Market);
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.supplyCollateral, (aaveV4Market, COLLATERAL)));
        aaveV4Spoke.accrueSuppliedAssets(1, address(wallet), collateralYield);

        uint256 heldBefore = COLLATERAL + collateralYield;
        uint256 partialWithdrawal = heldBefore / 2;
        uint256 partialBasisReleased = COLLATERAL * partialWithdrawal / heldBefore;
        uint256 partialFee = (partialWithdrawal - partialBasisReleased) * YIELD_FEE_BPS / 10_000;
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.withdrawCollateral, (aaveV4Market, partialWithdrawal)));

        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV4BorrowAdapter.collateralPosition(aaveV4Market)), COLLATERAL - partialBasisReleased);
        assertEq(_feesCollected(address(usdc)), partialFee);
        assertEq(usdc.balanceOf(address(wallet)), partialWithdrawal - partialFee);

        uint256 remainingCollateral = heldBefore - partialWithdrawal;
        uint256 remainingBasis = COLLATERAL - partialBasisReleased;
        uint256 finalFee = (remainingCollateral - remainingBasis) * YIELD_FEE_BPS / 10_000;
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.withdrawCollateral, (aaveV4Market, type(uint256).max)));

        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV4BorrowAdapter.collateralPosition(aaveV4Market)), 0);
        assertEq(_feesCollected(address(usdc)), partialFee + finalFee);
        assertEq(usdc.balanceOf(address(wallet)), heldBefore - partialFee - finalFee);
    }

    function test_AaveV3CollateralLossDoesNotChargeYieldFee() public {
        AgentWallet wallet = _createBorrowWallet(owner, 8);
        uint256 loss = 200e6;
        _fundWallet(wallet, address(usdc), COLLATERAL);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        aaveV3CollateralAToken.burn(address(wallet), loss);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));

        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV3BorrowAdapter.collateralPosition(aaveV3Market)), 0);
        assertEq(borrowYieldFeeModule.feesOwed(address(wallet)), 0);
        assertEq(_feesCollected(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL - loss);
    }

    function test_AaveV4UsesReserveDecimalsForMarketPrice() public {
        MockERC20WithDecimals collateral = new MockERC20WithDecimals("Collateral", "CBTC", 8);
        MockERC20WithDecimals debt = new MockERC20WithDecimals("Debt", "USDC", 6);
        aaveV4Spoke.setReserve(3, address(collateral), 8);
        aaveV4Spoke.setReserve(4, address(debt), 6);
        aaveV4Spoke.setReservePrice(3, 20_000e8);
        aaveV4Spoke.setReservePrice(4, 1e8);
        bytes memory market = abi.encode(address(aaveV4Spoke), uint256(3), uint256(4));
        address target = aaveV4BorrowAdapter.marketTarget(market);
        borrowRegistry.setTargetAdapter(target, address(aaveV4BorrowAdapter));
        vm.prank(operator);
        AgentWallet wallet = AgentWallet(payable(address(factory.createAgentWallet(owner, 9, address(collateral), BORROW_AGENT_PROFILE, new FeePlanChoice[](0)))));
        _fundWallet(wallet, address(collateral), 2e8);
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.supplyCollateral, (market, 2e8)));
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.borrow, (market, 100e6)));

        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.checkpoint, (market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 2_500);

        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.repay, (market, type(uint256).max)));
        _execute(wallet, address(aaveV4BorrowAdapter), target, abi.encodeCall(aaveV4BorrowAdapter.withdrawCollateral, (market, type(uint256).max)));
        assertEq(collateral.balanceOf(feeCollector), 2_500);
        assertEq(collateral.balanceOf(address(wallet)), 2e8 - 2_500);
        vm.prank(owner);
        wallet.withdrawAllAssetToUser(owner, address(collateral));
        assertEq(collateral.balanceOf(owner), 2e8 - 2_500);
    }

    function test_ExternalDebtReductionCheckpointChargesOldDebtThenReducedDebt() public {
        AgentWallet wallet = _createBorrowWallet(owner, 10);
        uint256 borrowed = 100e18;
        _supplyAndBorrowAaveV3(wallet, 10_000e6, borrowed);
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        aaveV3LendingPool.reduceDebt(address(weth), address(wallet), 60e18);
        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), 40e18);

        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 1_000e6);
        (uint128 recordedDebt,,) = borrowFeeModule.debtPositions(address(wallet), target);
        assertEq(recordedDebt, 40e18);

        vm.warp(start + 2 * YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 1_400e6);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, 2_000e6)));
        assertEq(_feesCollected(address(usdc)), 1_400e6);
        assertEq(usdc.balanceOf(address(wallet)), 600e6);
        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), 40e18);
    }

    function test_DustDebtDoesNotPreventCollateralWithdrawalOrEraseAccruedFee() public {
        AgentWallet wallet = _createBorrowWallet(owner, 19);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        weth.burn(address(wallet), BORROWED_WETH);
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        aaveV3LendingPool.reduceDebt(address(weth), address(wallet), BORROWED_WETH - 1);

        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, 100e6)));

        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), 1);
        assertEq(_feesCollected(address(usdc)), 10e6);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 0);
        assertEq(usdc.balanceOf(address(wallet)), 90e6);
    }

    function test_ExternalFullRepayCheckpointChargesAtLastReportedPrice() public {
        AgentWallet wallet = _createBorrowWallet(owner, 11);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        uint256 start = vm.getBlockTimestamp();
        uint256 expectedBorrowFee = 10e6;
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        address externalRepayer = makeAddr("external repayer");
        vm.warp(start + YEAR);

        uint256 debt = aaveV3VariableDebtToken.balanceOf(address(wallet));
        _fund(address(weth), externalRepayer, debt);
        vm.prank(externalRepayer);
        weth.approve(address(aaveV3LendingPool), debt);
        vm.prank(externalRepayer);
        aaveV3LendingPool.repay(address(weth), type(uint256).max, 2, address(wallet));
        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), 0);

        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), expectedBorrowFee);
        assertEq(borrowFeeModule.pendingFee(address(wallet), target), 0);
        assertEq(_feesCollected(address(usdc)), 0);

        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));
        assertEq(_feesCollected(address(usdc)), expectedBorrowFee);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL - expectedBorrowFee);
    }

    function test_OwnerBlockStopsBorrowingButNotTheCheckpoint() public {
        AgentWallet wallet = _createBorrowWallet(owner, 41);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        vm.startPrank(owner);
        wallet.setTargetBlocked(target, true);
        wallet.setAdapterBlocked(address(aaveV3BorrowAdapter), true);
        vm.stopPrank();
        vm.warp(vm.getBlockTimestamp() + YEAR);
        aaveV3LendingPool.setAssetPrice(address(usdc), 0.5e8);

        vm.expectRevert(abi.encodeWithSelector(AdapterIsBlocked.selector, address(aaveV3BorrowAdapter)));
        vm.prank(operator);
        wallet.executeViaAdapter(address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, 1)));
        vm.expectRevert(abi.encodeWithSelector(AdapterIsBlocked.selector, address(aaveV3BorrowAdapter)));
        vm.prank(operator);
        wallet.executeViaAdapter(address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, 1)));

        vm.prank(operator);
        wallet.executeViaAdapter(address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 20e6);
    }

    function test_ShortCallDataWithACheckpointSelectorInItsPaddingStaysBlocked() public {
        AgentWallet wallet = _createBorrowWallet(owner, 42);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        vm.prank(owner);
        wallet.setAdapterBlocked(address(aaveV3BorrowAdapter), true);
        bytes4 checkpointSelector = aaveV3BorrowAdapter.checkpoint.selector;

        for (uint256 length = 0; length < 4; length++) {
            bytes memory callData = abi.encodePacked(wallet.executeViaAdapter.selector, abi.encode(address(aaveV3BorrowAdapter), target, uint256(96), length), bytes32(checkpointSelector));
            vm.prank(operator);
            (bool success, bytes memory result) = address(wallet).call(callData);
            assertFalse(success);
            assertEq(result, abi.encodeWithSelector(AdapterIsBlocked.selector, address(aaveV3BorrowAdapter)));
        }
    }

    function test_BorrowFeeChargesInterestOnceCheckpointed() public {
        AgentWallet wallet = _createBorrowWallet(owner, 12);
        uint256 borrowed = 100e18;
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, borrowed);
        aaveV3LendingPool.growDebt(address(weth), address(wallet), 10e18);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);

        _execute(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));

        assertEq(borrowFeeModule.feesOwed(address(wallet)), 1_100e6);
    }

    function test_BorrowFeePaymentIsCappedByAvailableBaseAsset() public {
        AgentWallet wallet = _createBorrowWallet(owner, 13);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        uint256 partialPayment = 4e6;
        _fundWallet(wallet, address(usdc), partialPayment);
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));

        assertEq(_feesCollected(address(usdc)), partialPayment);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 6e6);
        assertEq(usdc.balanceOf(address(wallet)), 0);
        assertEq(weth.balanceOf(address(wallet)), 0);

        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (aaveV3Market, type(uint256).max)));
        assertEq(_feesCollected(address(usdc)), 10e6);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL + partialPayment - 10e6);
    }

    function test_RepayMaxRepaysHeldBalanceBelowDebtAndRevertsWithNothingHeld() public {
        AgentWallet wallet = _createBorrowWallet(owner, 22);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        uint256 held = BORROWED_WETH / 2;
        weth.burn(address(wallet), BORROWED_WETH - held);
        address target = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        bytes memory repayMax = abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max));

        bytes memory result = _execute(wallet, address(aaveV3BorrowAdapter), target, repayMax);

        assertEq(abi.decode(result, (uint256)), held);
        assertEq(aaveV3VariableDebtToken.balanceOf(address(wallet)), BORROWED_WETH - held);
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), BORROWED_WETH - held);
        assertEq(weth.balanceOf(address(wallet)), 0);
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), target, repayMax, abi.encodeWithSelector(AWKErrors.InsufficientBalance.selector));
    }

    function test_BorrowFeeAccrualIsIsolatedAcrossMarkets() public {
        AgentWallet wallet = _createBorrowWallet(owner, 14);
        MockERC20WithDecimals secondDebt = new MockERC20WithDecimals("Second Debt", "SDT", 18);
        MockERC20 secondDebtToken = new MockERC20("Second Debt Position", "sdSDT");
        aaveV3LendingPool.setReserve(address(secondDebt), address(0), address(secondDebtToken));
        aaveV3Oracle.setAssetPrice(address(secondDebt), 1e8);
        bytes memory secondMarket = abi.encode(address(aaveV3LendingPool), address(usdc), address(secondDebt), uint8(0));
        address firstTarget = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        address secondTarget = aaveV3BorrowAdapter.marketTarget(secondMarket);
        borrowRegistry.setTargetAdapter(secondTarget, address(aaveV3BorrowAdapter));
        _fundWallet(wallet, address(usdc), 2 * COLLATERAL);
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, BORROWED_WETH)));
        _execute(wallet, address(aaveV3BorrowAdapter), secondTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (secondMarket, COLLATERAL)));
        _execute(wallet, address(aaveV3BorrowAdapter), secondTarget, abi.encodeCall(aaveV3BorrowAdapter.borrow, (secondMarket, 100e18)));

        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 0);
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 10e6);
        _execute(wallet, address(aaveV3BorrowAdapter), secondTarget, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (secondMarket)));
        assertEq(borrowFeeModule.feesOwed(address(wallet)), 10_500_000);
    }

    function test_CollateralSharedByTwoMarketsReleasesItsBasisThroughEither() public {
        AgentWallet wallet = _createBorrowWallet(owner, 41);
        MockERC20WithDecimals secondDebt = new MockERC20WithDecimals("Second Debt", "SDT", 18);
        aaveV3LendingPool.setReserve(address(secondDebt), address(0), address(new MockERC20("Second Debt Position", "sdSDT")));
        aaveV3Oracle.setAssetPrice(address(secondDebt), 1e8);
        bytes memory secondMarket = abi.encode(address(aaveV3LendingPool), address(usdc), address(secondDebt), uint8(0));
        address firstTarget = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        address secondTarget = aaveV3BorrowAdapter.marketTarget(secondMarket);
        borrowRegistry.setTargetAdapter(secondTarget, address(aaveV3BorrowAdapter));
        assertEq(aaveV3BorrowAdapter.collateralPosition(secondMarket), aaveV3BorrowAdapter.collateralPosition(aaveV3Market));

        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        _execute(wallet, address(aaveV3BorrowAdapter), secondTarget, abi.encodeCall(aaveV3BorrowAdapter.withdrawCollateral, (secondMarket, type(uint256).max)));

        assertEq(_feesCollected(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL);
        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV3BorrowAdapter.collateralPosition(aaveV3Market)), 0);
    }

    function test_AaveV4MarketsSharingADebtReserveChargeItsBorrowFeeOnce() public {
        aaveV4Spoke.setReserve(6, address(usdc), 6);
        aaveV4Spoke.setReservePrice(6, 1e8);
        bytes memory secondMarket = abi.encode(address(aaveV4Spoke), uint256(6), uint256(2));
        address firstTarget = aaveV4BorrowAdapter.marketTarget(aaveV4Market);
        address secondTarget = aaveV4BorrowAdapter.marketTarget(secondMarket);
        borrowRegistry.setTargetAdapter(secondTarget, address(aaveV4BorrowAdapter));
        assertEq(aaveV4BorrowAdapter.debtPosition(secondMarket), aaveV4BorrowAdapter.debtPosition(aaveV4Market));

        AgentWallet wallet = _createBorrowWallet(owner, 42);
        _fundWallet(wallet, address(usdc), 10 * COLLATERAL);
        _execute(wallet, address(aaveV4BorrowAdapter), firstTarget, abi.encodeCall(aaveV4BorrowAdapter.supplyCollateral, (aaveV4Market, 10 * COLLATERAL)));
        _execute(wallet, address(aaveV4BorrowAdapter), firstTarget, abi.encodeCall(aaveV4BorrowAdapter.borrow, (aaveV4Market, BORROWED_WETH)));
        _execute(wallet, address(aaveV4BorrowAdapter), secondTarget, abi.encodeCall(aaveV4BorrowAdapter.checkpoint, (secondMarket)));
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), BORROWED_WETH);

        vm.warp(vm.getBlockTimestamp() + YEAR);
        _execute(wallet, address(aaveV4BorrowAdapter), firstTarget, abi.encodeCall(aaveV4BorrowAdapter.checkpoint, (aaveV4Market)));
        _execute(wallet, address(aaveV4BorrowAdapter), secondTarget, abi.encodeCall(aaveV4BorrowAdapter.checkpoint, (secondMarket)));

        assertEq(borrowFeeModule.feesOwed(address(wallet)) + _feesCollected(address(usdc)), 10e6);
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), BORROWED_WETH);
    }

    function test_AaveV4CollateralSharedByTwoMarketsReleasesItsBasisThroughEither() public {
        MockERC20WithDecimals secondDebt = new MockERC20WithDecimals("Second Debt", "SDT", 18);
        aaveV4Spoke.setReserve(5, address(secondDebt), 18);
        aaveV4Spoke.setReservePrice(5, 1e8);
        bytes memory secondMarket = abi.encode(address(aaveV4Spoke), uint256(1), uint256(5));
        address firstTarget = aaveV4BorrowAdapter.marketTarget(aaveV4Market);
        address secondTarget = aaveV4BorrowAdapter.marketTarget(secondMarket);
        borrowRegistry.setTargetAdapter(secondTarget, address(aaveV4BorrowAdapter));
        assertEq(aaveV4BorrowAdapter.collateralPosition(secondMarket), aaveV4BorrowAdapter.collateralPosition(aaveV4Market));

        AgentWallet wallet = _createBorrowWallet(owner, 43);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        _execute(wallet, address(aaveV4BorrowAdapter), firstTarget, abi.encodeCall(aaveV4BorrowAdapter.supplyCollateral, (aaveV4Market, COLLATERAL)));
        _execute(wallet, address(aaveV4BorrowAdapter), secondTarget, abi.encodeCall(aaveV4BorrowAdapter.withdrawCollateral, (secondMarket, type(uint256).max)));

        assertEq(_feesCollected(address(usdc)), 0);
        assertEq(usdc.balanceOf(address(wallet)), COLLATERAL);
        assertEq(borrowYieldFeeModule.costBasis(address(wallet), aaveV4BorrowAdapter.collateralPosition(aaveV4Market)), 0);
    }

    function test_TokenDebtTracksBorrowPartialRepayAndExternalRepayCheckpoint() public {
        AgentWallet wallet = _createBorrowWallet(owner, 20);
        _supplyAndBorrowAaveV3(wallet, 3 * COLLATERAL, BORROWED_WETH);
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), BORROWED_WETH);

        uint256 partialRepayment = 0.4e18;
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, partialRepayment)));
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), BORROWED_WETH - partialRepayment);

        uint256 externalRepayment = 0.1e18;
        aaveV3LendingPool.reduceDebt(address(weth), address(wallet), externalRepayment);
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), BORROWED_WETH - partialRepayment);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));
        uint256 remainingDebt = BORROWED_WETH - partialRepayment - externalRepayment;
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), remainingDebt);

        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, type(uint256).max)));
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), 0);
    }

    function test_TokenDebtSumsMarketsWithTheSameDebtToken() public {
        AgentWallet wallet = _createBorrowWallet(owner, 21);
        MockLendingAaveV3Pool secondPool = new MockLendingAaveV3Pool();
        MockERC20 secondCollateralAToken = new MockERC20("Second Aave USDC", "aUSDC2");
        MockERC20 secondDebtToken = new MockERC20("Second Aave WETH Debt", "vdWETH2");
        secondPool.setReserve(address(usdc), address(secondCollateralAToken), address(0));
        secondPool.setReserve(address(weth), address(0), address(secondDebtToken));
        secondPool.setAssetPrice(address(usdc), 1e8);
        secondPool.setAssetPrice(address(weth), 2000e8);
        bytes memory secondMarket = abi.encode(address(secondPool), address(usdc), address(weth), uint8(0));
        address firstTarget = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        address secondTarget = aaveV3BorrowAdapter.marketTarget(secondMarket);
        borrowRegistry.setTargetAdapter(secondTarget, address(aaveV3BorrowAdapter));

        uint256 firstDebt = 0.1e18;
        uint256 secondDebt = 0.2e18;
        _fundWallet(wallet, address(usdc), 2 * COLLATERAL);
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, COLLATERAL)));
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, firstDebt)));
        _execute(wallet, address(aaveV3BorrowAdapter), secondTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (secondMarket, COLLATERAL)));
        _execute(wallet, address(aaveV3BorrowAdapter), secondTarget, abi.encodeCall(aaveV3BorrowAdapter.borrow, (secondMarket, secondDebt)));
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), firstDebt + secondDebt);

        uint256 partialRepayment = 0.04e18;
        _execute(wallet, address(aaveV3BorrowAdapter), firstTarget, abi.encodeCall(aaveV3BorrowAdapter.repay, (aaveV3Market, partialRepayment)));
        assertEq(borrowFeeModule.tokenDebt(address(wallet), address(weth)), firstDebt + secondDebt - partialRepayment);
    }

    function test_AssignedBorrowFeePlanRateAppliesToRealWallet() public {
        uint256 customRate = 100;
        uint256 planId = borrowFeeTracker.createPlan(BORROW_FEE, abi.encode(YieldSeekerBorrowFeeModule.Plan({rateBps: customRate})));
        FeePlanChoice[] memory plans = new FeePlanChoice[](1);
        plans[0] = FeePlanChoice({feeType: BORROW_FEE, planId: planId});
        AgentWallet wallet = _createBorrowWallet(owner, 18, plans);
        _supplyAndBorrowAaveV3(wallet, COLLATERAL, BORROWED_WETH);
        uint256 start = vm.getBlockTimestamp();
        vm.warp(start + YEAR);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (aaveV3Market)));

        assertEq(borrowFeeModule.feesOwed(address(wallet)), 20e6);
    }

    function test_AaveV3RejectsEModeOnSupplyAndCheckpoint() public {
        AgentWallet wallet = _createBorrowWallet(owner, 15);
        bytes memory eModeMarket = abi.encode(address(aaveV3LendingPool), address(usdc), address(weth), uint8(1));
        address target = aaveV3BorrowAdapter.marketTarget(eModeMarket);
        borrowRegistry.setTargetAdapter(target, address(aaveV3BorrowAdapter));
        bytes memory eModeError = abi.encodeWithSelector(EModeNotAllowed.selector, uint8(1));
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (eModeMarket, COLLATERAL)), eModeError);
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (eModeMarket)), eModeError);
    }

    function test_LendingMarketTargetsCannotBeReusedForDifferentMarketData() public {
        AgentWallet wallet = _createBorrowWallet(owner, 16);
        bytes memory differentEMode = abi.encode(address(aaveV3LendingPool), address(usdc), address(weth), uint8(1));
        address registeredTarget = aaveV3BorrowAdapter.marketTarget(aaveV3Market);
        address expectedTarget = aaveV3BorrowAdapter.marketTarget(differentEMode);
        bytes memory mismatch = abi.encodeWithSelector(MarketTargetMismatch.selector, registeredTarget, expectedTarget);
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), registeredTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (differentEMode, COLLATERAL)), mismatch);
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), registeredTarget, abi.encodeCall(aaveV3BorrowAdapter.checkpoint, (differentEMode)), mismatch);

        (address morphoAddress, MarketParams memory params) = _decodeMorphoMarket(morphoMarket);
        address morphoTarget = morphoBlueBorrowAdapter.marketTarget(morphoMarket);
        params.oracle = address(0x2222);
        bytes memory substitutedMorphoMarket = abi.encode(morphoAddress, params);
        bytes memory morphoMismatch = abi.encodeWithSelector(MarketTargetMismatch.selector, morphoTarget, morphoBlueBorrowAdapter.marketTarget(substitutedMorphoMarket));
        _executeExpectRevert(wallet, address(morphoBlueBorrowAdapter), morphoTarget, abi.encodeCall(morphoBlueBorrowAdapter.borrow, (substitutedMorphoMarket, BORROWED_WETH)), morphoMismatch);
    }

    function test_EveryBorrowAdapterRejectsAZeroAmountOnEveryOperation() public {
        AgentWallet wallet = _createBorrowWallet(owner, 40);
        _fundWallet(wallet, address(usdc), COLLATERAL);
        bytes memory zeroAmount = abi.encodeWithSelector(AWKErrors.ZeroAmount.selector);
        address[3] memory adapters = [address(aaveV3BorrowAdapter), address(aaveV4BorrowAdapter), address(morphoBlueBorrowAdapter)];
        bytes[3] memory markets = [aaveV3Market, aaveV4Market, morphoMarket];
        bytes4[4] memory operations = [aaveV3BorrowAdapter.supplyCollateral.selector, aaveV3BorrowAdapter.withdrawCollateral.selector, aaveV3BorrowAdapter.borrow.selector, aaveV3BorrowAdapter.repay.selector];
        for (uint256 i; i < 3; i++) {
            address target = YieldSeekerAaveV3BorrowAdapter(adapters[i]).marketTarget(markets[i]);
            _execute(wallet, adapters[i], target, abi.encodeWithSelector(operations[0], markets[i], 100e6));
            _execute(wallet, adapters[i], target, abi.encodeWithSelector(operations[2], markets[i], 1e15));
            for (uint256 j; j < 4; j++) {
                _executeExpectRevert(wallet, adapters[i], target, abi.encodeWithSelector(operations[j], markets[i], 0), zeroAmount);
            }
        }
    }

    function test_UnregisteredMarketAndNonBaseCollateralAreRejected() public {
        AgentWallet wallet = _createBorrowWallet(owner, 17);
        bytes memory unregisteredMarket = abi.encode(address(aaveV3LendingPool), address(usdc), address(weth), uint8(2));
        address unregisteredTarget = aaveV3BorrowAdapter.marketTarget(unregisteredMarket);
        vm.expectRevert(abi.encodeWithSelector(AWKErrors.AdapterNotRegistered.selector, address(aaveV3BorrowAdapter)));
        _execute(wallet, address(aaveV3BorrowAdapter), unregisteredTarget, abi.encodeCall(aaveV3BorrowAdapter.borrow, (unregisteredMarket, BORROWED_WETH)));

        MockERC20WithDecimals unsupported = new MockERC20WithDecimals("Unsupported", "BAD", 6);
        bytes memory unsupportedMarket = abi.encode(address(aaveV3LendingPool), address(unsupported), address(weth), uint8(0));
        address unsupportedTarget = aaveV3BorrowAdapter.marketTarget(unsupportedMarket);
        borrowRegistry.setTargetAdapter(unsupportedTarget, address(aaveV3BorrowAdapter));
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), unsupportedTarget, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (unsupportedMarket, 1e6)), abi.encodeWithSelector(AssetNotAllowed.selector));
    }

    function test_MarketBorrowingTheBaseAssetIsRejected() public {
        AgentWallet wallet = _createBorrowWallet(owner, 23);
        bytes memory sameAssetMarket = abi.encode(address(aaveV3LendingPool), address(usdc), address(usdc), uint8(0));
        address target = aaveV3BorrowAdapter.marketTarget(sameAssetMarket);
        borrowRegistry.setTargetAdapter(target, address(aaveV3BorrowAdapter));
        _fundWallet(wallet, address(usdc), COLLATERAL);
        bytes memory assetNotAllowed = abi.encodeWithSelector(AssetNotAllowed.selector);

        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (sameAssetMarket, COLLATERAL)), assetNotAllowed);
        _executeExpectRevert(wallet, address(aaveV3BorrowAdapter), target, abi.encodeCall(aaveV3BorrowAdapter.borrow, (sameAssetMarket, COLLATERAL)), assetNotAllowed);
    }

    function _supplyAndBorrowAaveV3(AgentWallet wallet, uint256 collateralAmount, uint256 borrowAmount) private {
        _fundWallet(wallet, address(usdc), collateralAmount);
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.supplyCollateral, (aaveV3Market, collateralAmount)));
        _execute(wallet, address(aaveV3BorrowAdapter), aaveV3BorrowAdapter.marketTarget(aaveV3Market), abi.encodeCall(aaveV3BorrowAdapter.borrow, (aaveV3Market, borrowAmount)));
    }

    function _decodeMorphoMarket(bytes memory encoded) private pure returns (address morphoAddress, MarketParams memory params) {
        (morphoAddress, params) = abi.decode(encoded, (address, MarketParams));
    }
}
