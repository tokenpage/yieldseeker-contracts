# Incident response


## Revoking an operator

Wallets cache operators because ERC-4337 validation does not read the factory. Removing an operator in the factory does not clear each wallet's cache until it syncs.

1. Call `pause()` on `vaultAdapterRegistry` and `borrowAdapterRegistry` with `EMERGENCY_ROLE`, and schedule both `unpause()` operations on the timelock at once so the 4-day delay starts. A pause stops operators and every call through an EntryPoint on that registry's wallets; an owner calling their wallet directly can still exit positions and withdraw.
2. Call `factory.removeAgentOperator(operator)` with `EMERGENCY_ROLE`. The removal is immediate. Only the timelock admin can add operators.
3. Call `syncFromFactory()` on every V3 wallet. Any account can do this. Check `isAgentOperator(operator)` on each wallet after sync.
4. If either registry was paused, schedule `unpause()` directly on the timelock and execute it after the delay. `Deploy.s.sol` and `Configure.s.sol` can't do it: they read the registry, so they revert while it is paused.
5. Before rerunning `Deploy.s.sol`, set `SERVER_ADDRESS` to the operator that should remain: a rerun grants `SERVER_ADDRESS` again if it is missing. Cancel any scheduled batch that would re-grant a revoked operator.

V2 wallets use the V2 factory and registry. Pause `agentWalletV2AdapterRegistry`, revoke the operator through the timelock, have owners or operators sync the affected wallets, then unpause through the timelock. A V2 pause also blocks owners' adapter calls. `Configure.s.sol` reverts until the V2 registry is unpaused.

## Compromised deployer key

The deployer key is a timelock proposer and canceller and an emergency admin of the V3 contracts. If it is compromised:

1. The Safe, as timelock admin, revokes the key's `PROPOSER_ROLE` and `CANCELLER_ROLE` on the timelock. This takes effect at once, and from then on the key can't cancel the Safe's operations.
2. Run `./script/check-timelock.sh` with `DEPLOYER_ADDRESS` set (and, before the factory handover, `SERVER_ADDRESS`) and cancel every pending operation not labelled `Safe`. The script labels an operation `Safe` only when a trace shows that the Safe, and no other account, made the call that emitted its `CallScheduled` event, and warns on any other operation sent through a Safe transaction. Operations the key sent itself are labelled `DEPLOYER_ADDRESS`.
3. At once, schedule one `unpause()` operation for each registry the key can pause (`vaultAdapterRegistry`, `borrowAdapterRegistry`, and `agentWalletV2AdapterRegistry` for keys that hold its role), each on its own. `schedule` doesn't call the target, so this works while the registry is unpaused. Once ready, executing it reverts with `ExpectedPause` and leaves it ready until the registry is paused; then the Safe can undo the pause as soon as its owners sign, without waiting for the delay. Executing it uses it up, so schedule a new one with a fresh salt afterwards. `check-timelock.sh` leaves a ready `unpause()` out of its bundle while its registry isn't paused and bundles at most one per registry.
4. Schedule one batch that revokes the key's `EMERGENCY_ROLE` on `vaultAdapterRegistry`, `borrowAdapterRegistry`, `priceOracle` and, after the handover, the factory, and then makes the re-grants of step 6. In the same batch, after the revocations, call `registerAdapter` for every adapter and then `setTargetAdapter` for every target in the configuration (in that order: `setTargetAdapter` reverts for an adapter that is not registered), `setSource` for every price source and `addSellableTokens` for the sell list, whether or not the key has removed anything yet. All four are safe to repeat, and anything the key removes in the 4 days before the batch runs is then restored in the same transaction that revokes it; otherwise restoring it needs a second operation and another 4 days. krishan711.eth keeps its emergency role, so pausing and operator removal stay available; grant the role to a new key too if krishan711.eth should not be the only one.
   - If step 2 cancelled the `Deploy.s.sol` or `Configure.s.sol` batch before it ran, everything in it is gone, not just the krishan711.eth grants: profile wiring, fee modules and plans, adapters, targets, price sources and markets. A cancelled Deploy batch also leaves a Configure batch scheduled behind it unable to run. Have the Safe grant a new deployer key `PROPOSER_ROLE` and `CANCELLER_ROLE`, then, once no registry is paused, rerun `Deploy.s.sol` with that key and `Configure.s.sol` with the new Deploy batch's ID as predecessor (or without one once that batch has run).
   - If the factory handover hasn't run yet, `check-timelock.sh` leaves it out of the bundle with a warning once the key is no longer a timelock proposer, and leaves out ready operations that call the factory. Have the Safe send the calls `factory-handover.sh <factory> <safe> <timelock> <new emergency admin> <server> <rpc>` prints first.
   - `Deploy.s.sol` makes the deployer an emergency admin of anything it deploys later, so rotate the deployer key too.
5. Until that batch runs, the key can still pause the registries, remove operators, targets and adapters, remove price sources and, if it holds the role on the sell list, remove sell tokens. While a V3 registry is paused, automation is stopped and owners can only act by calling their wallet directly, until the step 3 operation is ready; V2 owner position exits stay frozen.
6. Restore anything the key removed with calls scheduled directly on the timelock, in or after the step 4 batch so that the key can't undo them: `grantRole(AGENT_OPERATOR_ROLE, operator)` on the factory and then `syncFromFactory()` on every wallet, `registerAdapter`, `setTargetAdapter`, `setSource`, `addSellableTokens`. `Deploy.s.sol` and `Configure.s.sol` revert while a registry is paused.

## Other compromised keys

- The old deployer `0xF8CBf6437d2473eC59885299Af38D9A13cE97ecA` holds no roles: none on the timelock, none on V3, and its `EMERGENCY_ROLE` on the V2 sell list (`agentWalletV2SwapSellPolicy`) and the V2 vault registry was revoked by the batch `0xb18eacf8…d78d`, executed in December 2026. Nothing needs doing if it is compromised.
- If the krishan711.eth key is compromised, schedule a batch that revokes its `EMERGENCY_ROLE` on the factory, both V3 registries, the price oracle, the sell list, the V2 sell list and the V2 vault registry, and follow steps 3, 5 and 6 of [Compromised deployer key](#compromised-deployer-key). In the same batch, after the revocations, register everything again as in step 4: `registerAdapter` for every adapter and then `setTargetAdapter` for every target on each registry, `setSource` for every price source and `addSellableTokens` for both sell lists. Otherwise anything the key removes in the 4 days before the batch runs needs a second operation and another 4 days, about 8 days in total. Before the next `Deploy.s.sol` run, remove or replace `KRISHAN711_ETH` in `Deploy.s.sol`: a rerun grants it again whenever it is missing.

## Fault in the wallet implementation

Only an owner can upgrade their wallet, so after a fault in the wallet code some wallets stay on the faulty implementation until their owners act. A registry pause covers all of them at once, but unpausing releases all of them at once too, the faulty ones included. To release only the wallets that have upgraded:

1. Call `pause()` on the affected registry with `EMERGENCY_ROLE`. Do not schedule its `unpause()`: this registry stays paused for good. Owners can still exit and withdraw by calling their wallet directly.
2. Build the fixed implementation so that it reads its registry under a new key instead of its agent profile: `_syncFromFactory()` sets the registry to `FACTORY.adapterRegistry(keccak256(abi.encode(agentProfile(), "release-1")))`, and reverts if that registry has no code. The fee tracker and swap policy are still read under the agent profile.
3. Deploy a new registry and, in one timelock batch, register in it every adapter and target of the paused one (`registerAdapter` before `setTargetAdapter`), call `factory.setAdapterRegistry(releaseKey, newRegistry)` and call `factory.setAgentWalletImplementation(fixedImplementation)`. Execute it after the 4-day delay.
4. Owners call `upgradeToLatest()` from their own address; it is refused through an EntryPoint while the old registry is paused. The upgrade syncs, so the wallet moves to the new registry and its automation resumes. New wallets are created on the fixed implementation and use the new registry from the start.
5. A wallet still on the faulty implementation keeps reading the old key, so `syncFromFactory()`, which anyone can call, leaves it on the paused registry. Its owner can still exit directly, or upgrade.
6. Point `script/config/base.json`, `deployments.json` and the deploy scripts at the new registry before the next run, and grant `EMERGENCY_ROLE` on it as on the old one.

Do not use `factory.setAdapterRegistry(agentProfile, newRegistry)` for this: anyone can sync a faulty wallet onto the new registry. `test_UpgradedWalletsLeaveAPausedRegistryWhileOthersStayPaused` runs these steps against a stand-in implementation.

## Emergency target removal and recovery

After an emergency target removal, cancel any scheduled timelock operation that would restore it with `cancel(id)` and `CANCELLER_ROLE`, and repeat the removal in every registry that maps the target or registers the adapter: the V2 vault registry, the V3 vault registry and the borrow registry. The routers, Merkl and the agent-transfer adapter are in the borrow registry too. Scripts can put a removed target back:

- `Configure.s.sol` schedules every entry of `script/config/base.json` that is missing on-chain, so a run puts back a removed vault, market, price source or sellable token unless its entry is taken out of the config first.
- `Deploy.s.sol` schedules its fixed targets again whenever they are missing: the routers, Merkl and agent transfers in the borrow registry, and the CL2, CL3 and CL4 routers and agent transfers in the vault registry.
- `Deploy.s.sol` re-registers any V3 adapter in `deployments.json` that is not registered, so a rerun undoes an emergency unregistration unless that operation is cancelled or the adapter's key is replaced. It never registers V2 adapters.
- After an emergency `unregisterAdapter`, `Configure.s.sol` reverts for every config entry that uses that adapter until it is registered again (by a Deploy rerun for V3 adapters, by `registerAdapter` scheduled directly on the timelock for V2 adapters), or until those entries are taken out of the config.
- `Deploy.s.sol` grants `EMERGENCY_ROLE` to `KRISHAN711_ETH` again wherever it is missing, so a rerun undoes a revocation unless the constant is changed.

After an emergency removal, check the batch a rerun prints and cancel it if it would restore a removed target.

A removed position target can be restored by registering it again through the timelock. The owner or operator can then unwind the position through its adapter; the yield fee uses the target's recorded cost basis. If an adapter was unregistered, registering it again reactivates its previous target mappings. Unregistering an adapter is a pause mechanism, not a permanent target removal.

An unlisted reward token cannot be sold. Add it to `sellableTokens` in `script/config/base.json` and run `Configure.s.sol`, then an operator can sell it for the base asset. Other unaccounted tokens, such as unsolicited airdrops, cannot be withdrawn by the owner and remain in the wallet. A reward token that is itself a registry target, such as another base asset's vault share or aToken, can't be sold even when listed and can't be withdrawn, so it stays in the wallet for good.

