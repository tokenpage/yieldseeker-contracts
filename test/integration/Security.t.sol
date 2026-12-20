pragma solidity 0.8.38;

import {YieldSeekerAdapterRegistry as AdapterRegistry} from "../../src/AdapterRegistry.sol";
import {YieldSeekerAgentWalletV3 as AgentWallet} from "../../src/AgentWalletV3.sol";
import {AWKAdapterRegistry} from "../../src/agentwalletkit/AWKAdapterRegistry.sol";
import {AWKAdapterTarget} from "../../src/agentwalletkit/AWKAdapterTarget.sol";
import {AdapterExecutionFailed, AdapterIsBlocked, AgentWalletStorageV3, TargetIsBlocked} from "../../src/agentwalletkit/AWKAgentWalletV3.sol";
import {AWKErrors} from "../../src/agentwalletkit/AWKErrors.sol";
import {AWKUniswapV3SwapAdapterCore} from "../../src/agentwalletkit/adapters/AWKUniswapV3SwapAdapter.sol";
import {IntegrationBase} from "./IntegrationBase.t.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuardTransient} from "@openzeppelin/contracts/utils/ReentrancyGuardTransient.sol";

interface ISecurityWallet {
    function executeViaAdapter(address adapter, address target, bytes calldata data) external returns (bytes memory);
}

contract ReenterExecuteAdapter {
    fallback(bytes calldata data) external payable returns (bytes memory result) {
        bytes memory nestedCall = abi.encodeCall(ISecurityWallet.executeViaAdapter, (address(this), AWKAdapterTarget.get(), data));
        (bool success, bytes memory returndata) = address(this).delegatecall(nestedCall);
        if (!success) {
            assembly {
                revert(add(returndata, 0x20), mload(returndata))
            }
        }
        return returndata;
    }
}

// NOTE(krishan711): stands for a fixed implementation shipped after a fault in the wallet code: it reads its registry
// under a release key, so only wallets that upgraded to it leave the paused registry
contract ReleasedAgentWallet is AgentWallet {
    constructor(address factory) AgentWallet(factory) {}

    function releaseProfile() public view returns (bytes32) {
        return keccak256(abi.encode(agentProfile(), "release-1"));
    }

    function _syncFromFactory() internal override {
        super._syncFromFactory();
        AgentWalletStorageV3.getLayout().adapterRegistry = AWKAdapterRegistry(address(FACTORY.adapterRegistry(releaseProfile())));
    }
}

contract SecurityTest is IntegrationBase {
    address private attacker = makeAddr("attacker");
    ReenterExecuteAdapter private reenterExecute;

    function test_OwnerAndOperatorCanExecuteButAttackerCannot() public {
        AgentWallet wallet = _createVaultWallet(owner, 1);
        uint256 depositAmount = 100e6;
        _fundWallet(wallet, address(usdc), depositAmount * 3);
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (depositAmount));

        _execute(wallet, address(erc4626Adapter), address(erc4626Vault), depositData);

        vm.prank(owner);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);

        vm.expectRevert(abi.encodeWithSelector(AWKErrors.Unauthorized.selector, attacker));
        vm.prank(attacker);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);

        assertEq(erc4626Vault.balanceOf(address(wallet)), depositAmount * 2);
        assertEq(usdc.balanceOf(address(wallet)), depositAmount);
    }

    function test_UnregisteringAdapterBlocksExecutionAndReregisteringRestoresIt() public {
        AgentWallet wallet = _createVaultWallet(owner, 1);
        _fundWallet(wallet, address(usdc), 100e6);
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (50e6));

        vaultRegistry.unregisterAdapter(address(erc4626Adapter));
        vm.expectRevert(abi.encodeWithSelector(AWKErrors.AdapterNotRegistered.selector, address(erc4626Adapter)));
        vm.prank(operator);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        assertEq(usdc.balanceOf(address(wallet)), 100e6);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 0);

        vaultRegistry.registerAdapter(address(erc4626Adapter));
        _execute(wallet, address(erc4626Adapter), address(erc4626Vault), depositData);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 50e6);
    }

    function test_RegistryPauseStopsEveryoneButTheOwnerCallingDirectlyUntilUnpaused() public {
        AgentWallet wallet = _createVaultWallet(owner, 1);
        address entryPoint = address(wallet.entryPoint());
        _fundWallet(wallet, address(usdc), 100e6);
        _execute(wallet, address(erc4626Adapter), address(erc4626Vault), abi.encodeCall(erc4626Adapter.deposit, (50e6)));
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (10e6));

        vaultRegistry.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(operator);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(entryPoint);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(entryPoint);
        wallet.withdrawAssetToUser(owner, address(usdc), 1e6);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(entryPoint);
        wallet.setTargetBlocked(address(erc4626Vault), true);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(entryPoint);
        wallet.upgradeToLatest();
        assertEq(usdc.balanceOf(address(wallet)), 50e6);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 50e6);

        vm.startPrank(owner);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), abi.encodeCall(erc4626Adapter.withdraw, (erc4626Vault.balanceOf(address(wallet)))));
        wallet.withdrawAllAssetToUser(owner, address(usdc));
        vm.stopPrank();
        assertEq(erc4626Vault.balanceOf(address(wallet)), 0);
        assertEq(usdc.balanceOf(owner), 100e6);

        vaultRegistry.unpause();
        _fundWallet(wallet, address(usdc), 10e6);
        _execute(wallet, address(erc4626Adapter), address(erc4626Vault), depositData);
        vm.prank(entryPoint);
        wallet.withdrawAssetToUser(owner, address(usdc), 0);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 10e6);
    }

    function test_UpgradedWalletsLeaveAPausedRegistryWhileOthersStayPaused() public {
        AgentWallet upgraded = _createVaultWallet(owner, 7);
        AgentWallet offline = _createVaultWallet(owner, 8);
        _fundWallet(upgraded, address(usdc), 100e6);
        _fundWallet(offline, address(usdc), 100e6);
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (10e6));

        vaultRegistry.pause();
        ReleasedAgentWallet fixedImplementation = new ReleasedAgentWallet(address(factory));
        AdapterRegistry releaseRegistry = new AdapterRegistry(admin, admin);
        _registerTarget(releaseRegistry, address(erc4626Vault), address(erc4626Adapter));
        factory.setAdapterRegistry(keccak256(abi.encode(VAULT_AGENT_PROFILE, "release-1")), releaseRegistry);
        factory.setAgentWalletImplementation(fixedImplementation);

        vm.prank(owner);
        upgraded.upgradeToLatest();
        assertEq(address(upgraded.adapterRegistry()), address(releaseRegistry));
        _execute(upgraded, address(erc4626Adapter), address(erc4626Vault), depositData);
        assertEq(erc4626Vault.balanceOf(address(upgraded)), 10e6);
        upgraded.syncFromFactory();
        assertEq(address(upgraded.adapterRegistry()), address(releaseRegistry));

        offline.syncFromFactory();
        assertEq(address(offline.adapterRegistry()), address(vaultRegistry));
        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(operator);
        offline.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        vm.prank(owner);
        offline.withdrawAllAssetToUser(owner, address(usdc));
        assertEq(usdc.balanceOf(owner), 100e6);

        AgentWallet created = _createVaultWallet(owner, 9);
        assertEq(address(created.adapterRegistry()), address(releaseRegistry));
    }

    function test_FirstBlockOnAWalletAppliesWhetherItIsATargetOrAnAdapter() public {
        AgentWallet targetBlocker = _createVaultWallet(owner, 5);
        AgentWallet adapterBlocker = _createVaultWallet(owner, 6);
        _fundWallet(targetBlocker, address(usdc), 100e6);
        _fundWallet(adapterBlocker, address(usdc), 100e6);
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (10e6));
        vm.startPrank(owner);
        targetBlocker.setTargetBlocked(address(erc4626Vault), true);
        adapterBlocker.setAdapterBlocked(address(erc4626Adapter), true);
        vm.stopPrank();

        vm.expectRevert(abi.encodeWithSelector(TargetIsBlocked.selector, address(erc4626Vault)));
        vm.prank(operator);
        targetBlocker.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        vm.expectRevert(abi.encodeWithSelector(AdapterIsBlocked.selector, address(erc4626Adapter)));
        vm.prank(operator);
        adapterBlocker.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
    }

    function test_OwnerBlocksSurviveASyncAndAnUnblockOfSomethingElse() public {
        AgentWallet wallet = _createVaultWallet(owner, 4);
        _fundWallet(wallet, address(usdc), 100e6);
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (10e6));
        _execute(wallet, address(erc4626Adapter), address(erc4626Vault), depositData);

        vm.startPrank(owner);
        wallet.setAdapterBlocked(address(aaveV3Adapter), true);
        wallet.setAdapterBlocked(address(aaveV3Adapter), false);
        wallet.setTargetBlocked(address(erc4626Vault), true);
        vm.stopPrank();
        wallet.syncFromFactory();

        vm.expectRevert(abi.encodeWithSelector(TargetIsBlocked.selector, address(erc4626Vault)));
        vm.prank(operator);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        assertEq(address(wallet.adapterRegistry()), address(vaultRegistry));

        vm.prank(owner);
        wallet.setTargetBlocked(address(erc4626Vault), false);
        _execute(wallet, address(erc4626Adapter), address(erc4626Vault), depositData);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 20e6);
    }

    function test_RemovedTargetStaysBlockedForTheOwnerWhilePaused() public {
        AgentWallet wallet = _createVaultWallet(owner, 2);
        _fundWallet(wallet, address(usdc), 100e6);
        vaultRegistry.pause();
        vaultRegistry.removeTarget(address(erc4626Vault));

        vm.expectRevert(abi.encodeWithSelector(AWKErrors.AdapterNotRegistered.selector, address(erc4626Adapter)));
        vm.prank(owner);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), abi.encodeCall(erc4626Adapter.deposit, (50e6)));
    }

    function test_OwnerSellsARewardWhilePaused() public {
        AgentWallet wallet = _createVaultWallet(owner, 3);
        _fundWallet(wallet, address(rewardToken), 10e18);
        AWKUniswapV3SwapAdapterCore.SwapRoute memory route = AWKUniswapV3SwapAdapterCore.SwapRoute({path: new address[](2), fees: new uint24[](1)});
        route.path[0] = address(rewardToken);
        route.path[1] = address(usdc);
        route.fees[0] = 3000;
        bytes memory swap = abi.encodeCall(uniswapV3SwapAdapter.swap, (address(rewardToken), address(usdc), route, 10e18, 9e6, block.timestamp));
        vaultRegistry.pause();

        vm.expectRevert(Pausable.EnforcedPause.selector);
        vm.prank(operator);
        wallet.executeViaAdapter(address(uniswapV3SwapAdapter), address(uniswapV3Router), swap);
        vm.prank(owner);
        wallet.executeViaAdapter(address(uniswapV3SwapAdapter), address(uniswapV3Router), swap);
        assertEq(rewardToken.balanceOf(address(wallet)), 0);
        assertGt(usdc.balanceOf(address(wallet)), 0);
    }

    function test_RemovingTargetPreventsExecutionAfterAdapterReregistration() public {
        AgentWallet wallet = _createVaultWallet(owner, 1);
        _fundWallet(wallet, address(usdc), 100e6);
        bytes memory depositData = abi.encodeCall(erc4626Adapter.deposit, (50e6));

        vaultRegistry.unregisterAdapter(address(erc4626Adapter));
        vaultRegistry.removeTarget(address(erc4626Vault));
        vaultRegistry.registerAdapter(address(erc4626Adapter));
        vm.expectRevert(abi.encodeWithSelector(AWKErrors.AdapterNotRegistered.selector, address(erc4626Adapter)));
        vm.prank(operator);
        wallet.executeViaAdapter(address(erc4626Adapter), address(erc4626Vault), depositData);
        assertEq(usdc.balanceOf(address(wallet)), 100e6);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 0);
    }

    function test_ZeroDepositAndWithdrawRevertWithExactErrors() public {
        AgentWallet wallet = _createVaultWallet(owner, 1);
        _fundWallet(wallet, address(usdc), 100e6);

        _executeExpectRevert(wallet, address(erc4626Adapter), address(erc4626Vault), abi.encodeCall(erc4626Adapter.deposit, (0)), abi.encodeWithSelector(AWKErrors.ZeroAmount.selector));
        _executeExpectRevert(wallet, address(erc4626Adapter), address(erc4626Vault), abi.encodeCall(erc4626Adapter.withdraw, (0)), abi.encodeWithSelector(AWKErrors.ZeroAmount.selector));

        assertEq(usdc.balanceOf(address(wallet)), 100e6);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 0);
    }

    function test_ReentrantBatchFailureRollsBackPriorDeposit() public {
        AgentWallet wallet = _createVaultWallet(owner, 1);
        _fundWallet(wallet, address(usdc), 200e6);
        _registerReentrantAdapters();
        address[] memory adapters = new address[](2);
        address[] memory targets = new address[](2);
        bytes[] memory datas = new bytes[](2);

        adapters[0] = address(erc4626Adapter);
        adapters[1] = address(reenterExecute);
        targets[0] = address(erc4626Vault);
        targets[1] = address(reenterExecute);
        datas[0] = abi.encodeCall(erc4626Adapter.deposit, (100e6));
        datas[1] = "";

        vm.expectRevert(abi.encodeWithSelector(AdapterExecutionFailed.selector, abi.encodeWithSelector(ReentrancyGuardTransient.ReentrancyGuardReentrantCall.selector)));
        vm.prank(operator);
        wallet.executeViaAdapterBatch(adapters, targets, datas);

        assertEq(usdc.balanceOf(address(wallet)), 200e6);
        assertEq(erc4626Vault.balanceOf(address(wallet)), 0);
        assertEq(usdc.balanceOf(address(erc4626Vault)), 0);
    }

    function _registerReentrantAdapters() private {
        reenterExecute = new ReenterExecuteAdapter();
        vaultRegistry.registerAdapter(address(reenterExecute));
        vaultRegistry.setTargetAdapter(address(reenterExecute), address(reenterExecute));
    }
}
