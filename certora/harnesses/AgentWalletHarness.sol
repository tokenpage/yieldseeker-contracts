// SPDX-License-Identifier: MIT
pragma solidity 0.8.38;

import {AWKBorrowAdapter} from "../../src/agentwalletkit/adapters/AWKBorrowAdapter.sol";
import {YieldSeekerAgentWalletV3, YieldSeekerStorageV1} from "../../src/AgentWalletV3.sol";
import {AWKAdapterRegistry} from "../../src/agentwalletkit/AWKAdapterRegistry.sol";
import {AgentWalletStorageV3} from "../../src/agentwalletkit/AWKAgentWalletV3.sol";
import {YieldSeekerFeeTracker} from "../../src/fees/FeeTracker.sol";
import {IYieldSeekerSwapPolicy} from "../../src/swaps/IYieldSeekerSwapPolicy.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";

contract MockBaseAsset {
    mapping(address account => uint256) private _balances;

    function balanceOf(address account) external view returns (uint256) {
        return _balances[account];
    }

    function transfer(address recipient, uint256 amount) external returns (bool) {
        uint256 senderBalance = _balances[msg.sender];
        require(senderBalance >= amount);
        _balances[msg.sender] = senderBalance - amount;
        _balances[recipient] += amount;
        return true;
    }
}

contract AgentWalletHarness is YieldSeekerAgentWalletV3 {
    address private constant OWNER = address(0xA11CE);
    address private constant OPERATOR = address(0xB0B);
    mapping(address target => address) public registeredAdapterFor;

    constructor() YieldSeekerAgentWalletV3(address(this)) {
        AgentWalletStorageV3.Layout storage wallet = AgentWalletStorageV3.getLayout();
        wallet.owner = OWNER;
        wallet.ownerAgentIndex = 7;
        wallet.agentProfile = keccak256("certora-profile");
        wallet.adapterRegistry = AWKAdapterRegistry(address(this));

        address[] memory operators = new address[](1);
        operators[0] = OPERATOR;
        _setAgentOperators(operators);
        YieldSeekerStorageV1.Layout storage yieldSeeker = YieldSeekerStorageV1.getLayout();
        yieldSeeker.baseAsset = IERC20(address(new MockBaseAsset()));
        yieldSeeker.feeTracker = YieldSeekerFeeTracker(address(this));
        yieldSeeker.swapPolicy = IYieldSeekerSwapPolicy(address(0));
    }

    function agentWalletImplementation() external view returns (address) {
        return address(this);
    }

    function adapterRegistry(bytes32) external view returns (address) {
        return address(this);
    }

    function feeTracker(bytes32) external view returns (YieldSeekerFeeTracker) {
        return YieldSeekerFeeTracker(address(this));
    }

    function swapPolicy(bytes32) external pure returns (IYieldSeekerSwapPolicy) {
        return IYieldSeekerSwapPolicy(address(0));
    }

    function getTargetAdapter(address target) external view returns (address) {
        return registeredAdapterFor[target];
    }

    function getTargetAdapterIgnoringPause(address target) external view returns (address) {
        return registeredAdapterFor[target];
    }

    function paused() external pure returns (bool) {
        return false;
    }

    function validateSignature(bytes calldata signature, bytes calldata callData, bytes calldata paymasterAndData, bytes32 userOpHash) external view returns (uint256) {
        return _validateUserOpSignature(signature, callData, paymasterAndData, userOpHash);
    }

    function validateCall(bytes calldata signature, bytes4 selector, bytes calldata arguments, address paymaster, bytes calldata paymasterData, bytes32 userOpHash) external view returns (uint256) {
        return this.validateSignature(signature, abi.encodePacked(selector, arguments), abi.encodePacked(paymaster, paymasterData), userOpHash);
    }

    function recoverSigner(bytes32 userOpHash, bytes calldata signature) external pure returns (address signer) {
        (signer,,) = ECDSA.tryRecover(MessageHashUtils.toEthSignedMessageHash(userOpHash), signature);
    }

    function currentImplementation() external view returns (address implementation) {
        assembly {
            implementation := sload(0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc)
        }
    }

    function isBorrowCheckpoint(bytes calldata data) external pure returns (bool) {
        return data.length >= 4 && bytes4(data[:4]) == AWKBorrowAdapter.checkpoint.selector;
    }

    function hasUsedBlocklists() external view returns (bool) {
        return AgentWalletStorageV3.getLayout().hasUsedBlocklists;
    }

    function walletInitialized() external view returns (bool) {
        return _getInitializedVersion() != 0;
    }

    function reentrancyGuardEntered() external view returns (bool) {
        return _reentrancyGuardEntered();
    }
}
