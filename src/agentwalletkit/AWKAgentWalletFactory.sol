// SPDX-License-Identifier: MIT
//
//      _                    _ __        __    _ _      _   _  ___ _
//     / \   __ _  ___ _ __ | |\ \      / /_ _| | | ___| |_| |/ (_) |_
//    / _ \ / _` |/ _ \ '_ \| __\ \ /\ / / _` | | |/ _ \ __| ' /| | __|
//   / ___ \ (_| |  __/ | | | |_ \ V  V / (_| | | |  __/ |_| . \| | |_
//  /_/   \_\__, |\___|_| |_|\__| \_/\_/ \__,_|_|_|\___|\__|_|\_\_|\__|
//          |___/
//
//  Build verifiably secure onchain agents
//  https://agentwalletkit.com
//
//  For technical queries or guidance contact @krishan711
//
pragma solidity 0.8.38;

import {AWKAdapterRegistry as AdapterRegistry} from "./AWKAdapterRegistry.sol";
import {AWKAgentWalletV3 as AgentWallet} from "./AWKAgentWalletV3.sol";
import {AWKErrors} from "./AWKErrors.sol";
import {AccessControlEnumerable} from "@openzeppelin/contracts/access/extensions/AccessControlEnumerable.sol";
import {ERC1967Proxy} from "@openzeppelin/contracts/proxy/ERC1967/ERC1967Proxy.sol";
import {Create2} from "@openzeppelin/contracts/utils/Create2.sol";

error AgentAlreadyExists(address owner, uint256 ownerAgentIndex);
error NoAgentWalletImplementationSet();
error UnknownAgentProfile(bytes32 agentProfile);
error InvalidImplementationFactory();
error TooManyOperators();

/**
 * @title AWKAgentWalletProxy
 * @notice A custom ERC1967Proxy that queries the Factory for its implementation.
 * @dev This ensures the init-code hash is constant regardless of the implementation address. The proxy is created
 *      without init data, so the wallet address depends only on (owner, ownerAgentIndex); the factory calls
 *      initialize() in the same transaction (_deployWallet callers must do so).
 */
contract AWKAgentWalletProxy is ERC1967Proxy {
    constructor() ERC1967Proxy(address(AWKAgentWalletFactory(msg.sender).agentWalletImplementation()), "") {}

    function _unsafeAllowUninitialized() internal pure override returns (bool) {
        return true;
    }
}

/**
 * @title AWKAgentWalletFactory
 * @notice Abstract factory for deploying AgentWallet proxies using CREATE2
 * @dev Each agent wallet is tied to a specific base asset (e.g., USDC) and an agent profile (its agent type).
 *      Each agent profile has its own adapter registry. A wallet stores its agent profile at initialization and reads
 *      its registry from adapterRegistry(agentProfile) when it syncs.
 *      Users can create multiple agents with different ownerAgentIndex values
 *      Salt formula: keccak256(abi.encode(owner, ownerAgentIndex, agentProfile, extraSalt)), where extraSalt is whatever
 *      else the platform fixes at creation (YieldSeeker: the base asset), so tokens sent to a wallet's address before it
 *      exists can only land in a wallet with the profile and base asset they were sent for.
 *
 *      IMPORTANT: This contract is abstract and must be inherited. Subclasses must:
 *      1. Implement a public deployment function (e.g., createAgentWallet)
 *      2. Call _deployWallet() followed by initialize() ATOMICALLY in the same transaction
 *      3. See YieldSeekerAgentWalletFactory for the correct implementation pattern
 */
abstract contract AWKAgentWalletFactory is AccessControlEnumerable {
    bytes32 public constant AGENT_OPERATOR_ROLE = keccak256("AGENT_OPERATOR_ROLE");
    bytes32 public constant EMERGENCY_ROLE = keccak256("EMERGENCY_ROLE");
    uint256 public constant MAX_OPERATORS = 10;

    AgentWallet internal _agentWalletImplementation;
    mapping(bytes32 agentProfile => AdapterRegistry) internal _agentProfileAdapterRegistryMap;

    event AgentWalletCreated(address indexed wallet, address indexed owner, uint256 indexed ownerAgentIndex);
    event RegistryUpdated(bytes32 indexed agentProfile, address indexed oldRegistry, address indexed newAdapterRegistry);
    event ImplementationSet(address indexed newAgentWalletImplementation);

    /// @param admin Holder of the admin role (dangerous operations); the deployment passes the Safe, which hands it to
    ///        the AdminTimelock, so the factory address doesn't depend on the timelock
    /// @param emergencyAdmin Address that can remove agent operators at once (removeAgentOperator)
    /// @param agentOperator Address that can create agent wallets (the backend server, after the handover)
    constructor(address admin, address emergencyAdmin, address agentOperator) {
        if (admin == address(0) || emergencyAdmin == address(0) || agentOperator == address(0)) revert AWKErrors.ZeroAddress();
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(EMERGENCY_ROLE, emergencyAdmin);
        _grantRole(AGENT_OPERATOR_ROLE, agentOperator);
    }

    /**
     * @notice Remove an agent operator at once, e.g. when its key is exposed; adding operators stays with the admin
     * @dev Wallets drop the operator at their next sync, which anyone can trigger (syncFromFactory)
     */
    function removeAgentOperator(address operator) external onlyRole(EMERGENCY_ROLE) {
        _revokeRole(AGENT_OPERATOR_ROLE, operator);
    }

    /**
     * @notice List all addresses with the AGENT_OPERATOR_ROLE
     * @return Array of operator addresses
     */
    function listAgentOperators() external view returns (address[] memory) {
        uint256 count = getRoleMemberCount(AGENT_OPERATOR_ROLE);
        address[] memory operators = new address[](count);
        for (uint256 i = 0; i < count; i++) {
            operators[i] = getRoleMember(AGENT_OPERATOR_ROLE, i);
        }
        return operators;
    }

    /**
     * @dev Internal override to enforce the operator limit
     * @dev Only reverts if we're at the limit AND trying to add a new operator
     */
    function _grantRole(bytes32 role, address account) internal override returns (bool) {
        if (role == AGENT_OPERATOR_ROLE && getRoleMemberCount(role) >= MAX_OPERATORS && !hasRole(role, account)) revert TooManyOperators();
        return super._grantRole(role, account);
    }

    /**
     * @notice Get the current AgentWallet implementation
     * @return The implementation contract
     */
    function agentWalletImplementation() public view virtual returns (AgentWallet) {
        return _agentWalletImplementation;
    }

    /**
     * @notice Set the current implementation for NEW wallets
     * @param newAgentWalletImplementation Address of the new AgentWallet logic
     */
    function setAgentWalletImplementation(AgentWallet newAgentWalletImplementation) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (address(newAgentWalletImplementation) == address(0)) revert AWKErrors.ZeroAddress();
        if (address(newAgentWalletImplementation).code.length == 0) revert AWKErrors.NotAContract(address(newAgentWalletImplementation));
        if (address(newAgentWalletImplementation.FACTORY()) != address(this)) revert InvalidImplementationFactory();
        _agentWalletImplementation = newAgentWalletImplementation;
        emit ImplementationSet(address(newAgentWalletImplementation));
    }

    /**
     * @notice Get the AdapterRegistry of an agent profile
     * @param agentProfile The agent profile, e.g. keccak256("vault")
     * @return The registry contract, or address(0) if the agent profile has none
     */
    function adapterRegistry(bytes32 agentProfile) public view virtual returns (AdapterRegistry) {
        return _agentProfileAdapterRegistryMap[agentProfile];
    }

    /**
     * @notice Update the AdapterRegistry of an agent profile (its existing wallets pick it up on their next sync)
     * @param agentProfile The agent profile, e.g. keccak256("vault")
     * @param newAdapterRegistry The new registry contract
     */
    function setAdapterRegistry(bytes32 agentProfile, AdapterRegistry newAdapterRegistry) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (agentProfile == bytes32(0)) revert UnknownAgentProfile(agentProfile);
        if (address(newAdapterRegistry) == address(0)) revert AWKErrors.ZeroAddress();
        if (address(newAdapterRegistry).code.length == 0) revert AWKErrors.NotAContract(address(newAdapterRegistry));
        AdapterRegistry oldAdapterRegistry = _agentProfileAdapterRegistryMap[agentProfile];
        _agentProfileAdapterRegistryMap[agentProfile] = newAdapterRegistry;
        emit RegistryUpdated(agentProfile, address(oldAdapterRegistry), address(newAdapterRegistry));
    }

    /**
     * @notice Deploy a new wallet proxy and validate preconditions
     * @param owner The owner address for the wallet
     * @param ownerAgentIndex Index of this agent for the owner
     * @param agentProfile The wallet's agent profile, which must have an adapter registry; the caller passes it to initialize()
     * @param extraSalt Any other creation input the platform binds to the address; the caller passes the same input to initialize()
     * @return ret The deployed wallet proxy
     */
    function _deployWallet(address owner, uint256 ownerAgentIndex, bytes32 agentProfile, bytes32 extraSalt) internal returns (AgentWallet ret) {
        if (owner == address(0)) revert AWKErrors.ZeroAddress();
        if (address(_agentWalletImplementation) == address(0)) revert NoAgentWalletImplementationSet();
        if (address(_agentProfileAdapterRegistryMap[agentProfile]) == address(0)) revert UnknownAgentProfile(agentProfile);
        if (_walletAddress(owner, ownerAgentIndex, agentProfile, extraSalt).code.length != 0) revert AgentAlreadyExists(owner, ownerAgentIndex);
        ret = AgentWallet(payable(new AWKAgentWalletProxy{salt: keccak256(abi.encode(owner, ownerAgentIndex, agentProfile, extraSalt))}()));
    }

    /// @notice The address _deployWallet gives these inputs. Only this factory can put code there, so a contract at that
    ///         address is a wallet this factory created with exactly these inputs.
    function _walletAddress(address owner, uint256 ownerAgentIndex, bytes32 agentProfile, bytes32 extraSalt) internal view returns (address) {
        return Create2.computeAddress(keccak256(abi.encode(owner, ownerAgentIndex, agentProfile, extraSalt)), keccak256(type(AWKAgentWalletProxy).creationCode));
    }
}
