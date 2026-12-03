using AgentWalletHarness as wallet;
using MockBaseAsset as token;

methods {
    // Adapter code is unconstrained: the wallet delegatecalls it with arbitrary call data, which the Prover can't
    // resolve and so treats as able to change anything. onlyExecutors protects the only calls into it.
    unresolved external in AgentWalletHarness.executeViaAdapter(address, address, bytes) => DISPATCH [
        AgentWalletHarness.getTargetAdapter(address),
        AgentWalletHarness.getTargetAdapterIgnoringPause(address),
        AgentWalletHarness.paused()
    ] default HAVOC_ALL;
    unresolved external in AgentWalletHarness.executeViaAdapterBatch(address[], address[], bytes[]) => DISPATCH [
        AgentWalletHarness.getTargetAdapter(address),
        AgentWalletHarness.getTargetAdapterIgnoringPause(address),
        AgentWalletHarness.paused()
    ] default HAVOC_ALL;
    function MockBaseAsset.balanceOf(address) external returns (uint256) envfree;
}

// Property 7: an untrusted caller cannot alter wallet controls or reduce balances; syncFromFactory is intentionally public.
rule untrustedCallerCannotChangeWalletAuthorityOrReduceBalances(method f)
filtered {
    f -> !f.isView && f.contract == wallet && f.selector != sig:syncFromFactory().selector
}
{
    env e;
    calldataarg args;
    address operatorProbe;
    address adapterProbe;
    address targetProbe;

    address walletAddress = currentContract;
    address ownerBefore = currentContract.owner(e);
    address registryBefore = currentContract.adapterRegistry(e);
    bool operatorBefore = currentContract.isAgentOperator(e, operatorProbe);
    bool adapterBlockedBefore = currentContract.isAdapterBlocked(e, adapterProbe);
    bool targetBlockedBefore = currentContract.isTargetBlocked(e, targetProbe);
    address implementationBefore = currentContract.currentImplementation(e);
    uint256 baseAssetBalanceBefore = token.balanceOf(walletAddress);
    mathint nativeBalanceBefore = nativeBalances[walletAddress];

    require currentContract.walletInitialized(e);
    require e.msg.sender != ownerBefore;
    require !currentContract.isEntryPoint(e, e.msg.sender);
    require !currentContract.isAgentOperator(e, e.msg.sender);
    // The wallet only calls itself from its own owner or executor flows, never as an outside caller.
    require e.msg.sender != currentContract;

    wallet.f@withrevert(e, args);

    assert lastReverted ||
        (currentContract.owner(e) == ownerBefore &&
        currentContract.adapterRegistry(e) == registryBefore &&
        currentContract.isAgentOperator(e, operatorProbe) == operatorBefore &&
        currentContract.isAdapterBlocked(e, adapterProbe) == adapterBlockedBefore &&
        currentContract.isTargetBlocked(e, targetProbe) == targetBlockedBefore &&
        currentContract.currentImplementation(e) == implementationBefore &&
        token.balanceOf(walletAddress) >= baseAssetBalanceBefore &&
        nativeBalances[walletAddress] >= nativeBalanceBefore);
}

// Reachability witness: each covered method admits a model with a consistent untrusted caller.
rule untrustedCallerCanInvokeEachCoveredMethod(method f)
filtered {
    f -> !f.isView && f.contract == wallet && f.selector != sig:syncFromFactory().selector
}
{
    env e;
    calldataarg args;
    address ownerBefore = currentContract.owner(e);

    require currentContract.walletInitialized(e);
    require currentContract.baseAsset(e) == token;
    require ownerBefore != 0;
    require e.msg.sender != ownerBefore;
    require !currentContract.isEntryPoint(e, e.msg.sender);
    require !currentContract.isAgentOperator(e, e.msg.sender);
    require e.msg.sender != currentContract;

    wallet.f@withrevert(e, args);
    satisfy true, "the untrusted caller reaches this covered method with consistent preconditions";
}

// Positive control: the owner can change both user blocklists through the guarded wallet methods.
rule ownerCanChangeWalletBlocklists(env e, address adapterProbe, address targetProbe) {
    address ownerBefore = currentContract.owner(e);
    require currentContract.walletInitialized(e);
    require ownerBefore != 0;
    require e.msg.sender == ownerBefore;
    require !currentContract.isAdapterBlocked(e, adapterProbe);
    require !currentContract.isTargetBlocked(e, targetProbe);

    currentContract.setAdapterBlocked(e, adapterProbe, true);
    currentContract.setTargetBlocked(e, targetProbe, true);
    satisfy currentContract.isAdapterBlocked(e, adapterProbe) &&
        currentContract.isTargetBlocked(e, targetProbe);
}

// Positive control: the owner can reduce the wallet's native-asset balance through its withdrawal method.
rule ownerCanWithdrawNativeAsset(env e, address recipient) {
    address ownerBefore = currentContract.owner(e);
    address walletAddress = currentContract;
    mathint balanceBefore = nativeBalances[walletAddress];
    require currentContract.walletInitialized(e);
    require ownerBefore != 0;
    require e.msg.sender == ownerBefore;
    require recipient != 0 && recipient != walletAddress;
    require balanceBefore > 0;

    currentContract.withdrawEthToUser(e, recipient, 1);
    satisfy nativeBalances[walletAddress] < balanceBefore,
        "the owner withdrawal reduces the native-asset balance";
}

// Positive control: the owner can reduce the wallet's base-asset balance, so the balance check above can fail.
rule ownerCanWithdrawBaseAsset(env e, address recipient, uint256 amount) {
    address ownerBefore = currentContract.owner(e);
    address walletAddress = currentContract;
    uint256 balanceBefore = token.balanceOf(walletAddress);
    require currentContract.walletInitialized(e);
    require currentContract.baseAsset(e) == token;
    require ownerBefore != 0;
    require e.msg.sender == ownerBefore;
    require recipient != 0 && recipient != walletAddress;
    require amount > 0 && amount <= balanceBefore;

    currentContract.withdrawAssetToUser(e, recipient, token, amount);
    satisfy token.balanceOf(walletAddress) < balanceBefore,
        "the owner withdrawal reduces the base-asset balance";
}
