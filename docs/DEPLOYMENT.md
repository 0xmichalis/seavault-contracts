# Deployment

Both the factory and the vaults it creates go through [CreateX](https://github.com/pcaversaccio/createx)
at `0xba5Ed099633D3B313e4D5F7bdc1305d3c28ba5Ed`, which is deployed on every chain these contracts
target (ethereum, base, arbitrum, optimism, matic, zora, shape). With CREATE3 the address depends on the salt
alone, never on the init code, so **the same address is used on every chain even though constructor
arguments differ**. The factory deploys one implementation with each chain's Seaport, conduit,
wrapped native token and USDC address fixed in its code. It creates fixed-target clones and sets
each vault's owner and keeper in the creation transaction. Each clone holds its own assets and
policy and accepts ETH with empty calldata, including stipend-limited transfers.

Both salts are `bytes20(sender) ++ 0x00 ++ bytes11(digest)`, which asks CreateX for a permissioned,
chain-independent deploy: only that sender can use the salt (nobody can squat an address on a chain
you have not deployed to yet), and `block.chainid` is kept out of it. For the factory the sender is
the deployer key and the digest comes from the salt seed; for a vault the sender is the factory and
the digest covers `(owner, salt)`, where the owner is the wallet creating the vault. Transferring a
vault moves that chain's instance only. Its address on every other chain stays reserved for the
creator, who can still create and own a vault there.

Because vault addresses derive from the factory's address, **deploy the factory with the same key and
salt seed on every chain** — the script aborts if the broadcaster does not match the salt.

```sh
# 1. Predict the factory address; no key needed, and any chain gives the same answer
forge script script/DeploySeavaultFactory.s.sol --sig "predict(address,string)" \
  0xDEPLOYER seavault-factory-v4 --rpc-url base

# 2. Deploy the factory, per chain. FACTORY_OWNER (default: the deployer) becomes the fee
#    admin and initial fee recipient
FACTORY_SALT_SEED=seavault-factory-v4 \
  W_NATIVE=0x4200000000000000000000000000000000000006 \
  USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 \
  forge script script/DeploySeavaultFactory.s.sol --rpc-url base --account deployer \
    --broadcast --verify

# 3. Create a vault, per chain. Owner is the broadcasting key
FACTORY=0xFACTORY KEEPER=0xKEEPER VAULT_SALT=primary \
  forge script script/CreateVault.s.sol --rpc-url base --account cold --broadcast

# Look up an existing vault at any time
cast call 0xFACTORY "vaultOf(address,bytes32)(address)" 0xOWNER $(cast keccak primary) \
  --rpc-url base
```

`SEAPORT` and `CONDUIT` default to Seaport 1.6 (`0x0000…eB395`) and OpenSea's conduit
(`0x1E00…3c71`). Override them per chain if OpenSea points elsewhere. Set `W_NATIVE` to
the chain's canonical wrapped native token. Set `USDC` to the chain's
[Circle-issued USDC address](https://developers.circle.com/stablecoins/usdc-contract-addresses)
where one exists. On a chain without Circle-issued USDC, leave `USDC` unset so it defaults to
zero.

Set `FACTORY_SALT_SEED` explicitly for deployment. Use `seavault-factory-v4` for the current build.
The script rejects the reserved `seavault-factory-v1` and `seavault-factory-v3` seeds: each already
holds a factory with earlier vault code on Ethereum, and reusing one on another chain would put
different logic behind the same address.
A new factory seed yields a fresh factory and a fresh set of vault addresses, which is how you
roll out a new vault version. A wallet can own several vaults from one factory: each new vault
salt creates another, next to any received through ownership transfers.

`--verify` uses the `[etherscan]` config and a single `ETHERSCAN_API_KEY`. Zora and Shape are not on
Etherscan; verify those with `--verifier blockscout --verifier-url <explorer>/api`.

To verify on Sourcify without an Etherscan key, build with a copy of `foundry.toml` that leaves out
the `[etherscan]` section. Forge stops when `ETHERSCAN_API_KEY` is unset, and Forge 1.7.1 picks
Etherscan over `--verifier sourcify` when it is set.

```sh
sed '/^\[etherscan\]/,/^$/d' foundry.toml > cache/foundry-sourcify.toml
```

```sh
FOUNDRY_CONFIG=cache/foundry-sourcify.toml forge verify-contract --root . --chain mainnet --verifier sourcify --watch 0x9aFaCdb7f22fcb49b46079b001eC03c15cA59cda src/SeavaultFactory.sol:SeavaultFactory
```

`--account` reads an encrypted keystore from disk. To keep keys off the filesystem altogether, use
a hardware wallet (`--ledger`, `--trezor`) or `--browser`: forge serves a page on
`localhost:9545`, you connect a browser wallet, and each transaction waits there for your
signature. Forge connects before it simulates and takes the wallet's address as the sender, so the
salt is built for that wallet. The page does not switch networks for you: switch the wallet to the
target chain before pressing "Confirm Connection", because forge records the chain at that point
and refuses to send if it differs from the `--rpc-url` chain.

For a throwaway deployment, such as an end-to-end keeper test, give the factory a salt seed of its
own. Reusing the production seed with the production deployer would occupy the production address
on that chain for good.

```sh
FACTORY_SALT_SEED=seavault-factory-e2e-1 \
  W_NATIVE=0x4200000000000000000000000000000000000006 \
  USDC=0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 \
  forge script script/DeploySeavaultFactory.s.sol --rpc-url base --browser --broadcast
```

## Hook modules

The factory owner manages which modules creators can select. Deploy the yield offer module
separately on Base or Ethereum, using the factory's address in `FACTORY`. The script uses the
factory's Seaport, wrapped native token and USDC. The module settles USDC bids only when that USDC
is canonical USDC on Ethereum or native USDC on Base: check that `usdcYieldReserveToken()` on the
deployed module is Aave's aUSDC for it, and expect zero for a factory set to any other token.

```sh
forge script --root . script/DeploySeavaultYieldOfferModule.s.sol --rpc-url base --account deployer --broadcast --verify
```

```sh
forge script --root . script/DeploySeavaultYieldOfferModule.s.sol --rpc-url ethereum --account deployer --broadcast --verify
```

Rabby rejects the script's transaction under `--browser` because a contract creation has no `to`
address. With such a wallet, send the same creation code through the CREATE2 deployer at
`0x4e59b44847b379578588920cA78FbF26c0B4956C`. The arguments are Seaport, the wrapped native token,
wstETH, Uniswap's SwapRouter02, USDC and Aave's pool, as `YieldOfferModuleDeployment` sets them.
The module's address then depends on its code and arguments, not on the wallet.

The Ethereum v4 factory's module was deployed this way, at
`0xd456042f87749D70392B6CDCE25053d518d3077E` with runtime code hash
`0xd416d006714813cc30975893cde13f931dd84e758642a6ad590b323cb3035655`.

Base:

```sh
cast send 0x4e59b44847b379578588920cA78FbF26c0B4956C "$(cast concat-hex 0x0000000000000000000000000000000000000000000000000000000000000000 "$(forge inspect --root . src/SeavaultYieldOfferModule.sol:SeavaultYieldOfferModule bytecode)" "$(cast abi-encode "f(address,address,address,address,address,address)" 0x0000000000000068F116a894984e2DB1123eB395 0x4200000000000000000000000000000000000006 0xc1CBa3fCea344f92D9239c08C0568f6F2F0ee452 0x2626664c2603336E57B271c5C0b26F421741e481 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5)")" --rpc-url base --browser
```

Ethereum:

```sh
cast send 0x4e59b44847b379578588920cA78FbF26c0B4956C "$(cast concat-hex 0x0000000000000000000000000000000000000000000000000000000000000000 "$(forge inspect --root . src/SeavaultYieldOfferModule.sol:SeavaultYieldOfferModule bytecode)" "$(cast abi-encode "f(address,address,address,address,address,address)" 0x0000000000000068F116a894984e2DB1123eB395 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2 0x7f39C581F595B53c5cb19bD0b3f8dA6c935E2Ca0 0x68b3465833fb72A70ecDF485E0e4C7bD8665Fc45 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2)")" --rpc-url ethereum --browser
```

The factory owner approves the deployed module with `setModuleAllowed(module, true)`. The
`ModuleAllowanceUpdated` event and `allowedModuleCodeHash(module)` report the approved runtime
hash. Set `VAULT_MODULE` to that address in the vault creation step to select it. With
`VAULT_MODULE` unset, the script creates a vault without a module. Removing an approval with
`setModuleAllowed(module, false)` applies to future vaults.

## Deployment records

After the deployment confirms, generate its public record with the same contract build and
`FACTORY_SALT_SEED` used to deploy:

```sh
FACTORY_SALT_SEED=seavault-factory-v4 \
  forge script --root . script/DeploySeavaultFactory.s.sol --sig "record()" --rpc-url base
```

This read-only RPC step needs no wallet. It reads the latest broadcast file, requires a successful
receipt, compares its transaction input with this build, and checks the deployed factory's wiring and
vault implementation runtime. Recent deployment block hashes are also checked against the chain.
Recording runs separately because the deployment script executes before transactions are mined.
Pending or failed transactions produce no record.

Commit the resulting `deployments/<chain-id>/<factory-address>.json`. It includes the transaction,
block, source commit, constructor addresses (including `wNative` and `usdc`), salt seed and both
runtime code hashes. The factory runtime hash can be used for Listoor's `VAULT_FACTORY_CODEHASHES`.
Clone factories require Listoor to verify `vaultImplementation` and its runtime hash. Records
describe deployment-time values, including the initial owner.
The ignored broadcast and cache directories remain local.

For an earlier saved broadcast, use the `record(string)` entry point with its file path instead of
`record()`. Keep that broadcast file's original contracts revision and specify its original salt
seed when recording. Address prediction still accepts any seed, including the historical one.

## Post-deploy checklist, per chain

Payment support is fixed at deployment. The native asset and the factory's `wNative` share
native-denominated price bounds. The factory's `usdc`, when configured, uses separate
USDC-denominated bounds in the same policy root.

The vault owner sets the parameters below.

1. Build and save the [collection policy snapshot](ARCHITECTURE.md#collection-policy-snapshots)
   with the listing floors and bid or buy ceilings. Activate its root with
   `setPolicyRoot(expectedRoot, newRoot)`. Use the root of zero as `expectedRoot` for a new vault.
2. Give the tokens that need their own listing floor an entry in their collection's row of the
   snapshot. Add the entry to every row of that collection, native and USDC: its floor in that
   currency, or zero to keep the token out of that currency. A token missing from a row sells at
   that row's floor. A positive floor, including a token's own, is raised to at least the ceiling
   when the vault validates listings. Token floors change with the root, which bumps the Seaport
   counter and retires outstanding orders, so settle them before the keeper starts posting and
   change the ones that belong together in one snapshot.
3. Call `setConduitApprovalForAll(collection, true)` for every collection the vault sells from.
4. Call `setConduitAllowance` with a finite amount for each of wrapped native and USDC the vault
   will bid or buy in. The allowance caps spending in the approved token. The keeper can wrap
   the vault's native balance to fund wrapped-token orders.
5. Call `setNativeBuyAllowance` with a finite amount if the vault will buy listings priced in the
   native asset. Each buy draws the allowance down, so top it up as needed.
6. Adjust `setMaxOrderDuration` (default 30 days) and `setMaxFeeBps` (default 1000 = 10%) if the
   defaults do not fit the marketplace's fee structure. The duration caps both how long an order
   may run and how far ahead it may start, so no order outlives twice the duration the vault
   vouched for it under. Lowering either setting bumps the Seaport counter and retires outstanding
   orders. The keeper should read `maxFeeBps` before posting: a listing whose
   marketplace fee plus creator earnings exceed it fails validation.
7. Move the NFTs and the funds for bids and buys into the vault, then point the keeper at it and
   watch it in dry-run mode before letting it post orders. Give the keeper the snapshot whose root
   matches `policyRoot()` and keep a private copy for recovery.
8. To retain full managed keeper access after the trial, pay `extendSubscription` on the factory
   from any wallet. After expiry, the keeper serves free-tier listings and offers and pauses snipes.
   A zero effective subscription price grants full access.
9. Call `setAutoWithdrawEnabled(true)` if the keeper should return ETH and ERC20 balances to the
   current owner. Configure the keeper to submit `autoWithdrawETH(amount)` and
   `autoWithdrawERC20(token, amount)` transactions. The owner can opt out at any time, and
   ownership changes clear the opt-in.

## Factory versions

The factory and vault code are immutable. Changes to the contract logic or a factory's
constructor addresses require a new deployment with a fresh `FACTORY_SALT_SEED`, used
consistently across chains. Use each vault's `factory()` address to verify its membership.

