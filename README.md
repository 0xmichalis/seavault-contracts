# seavault-contracts

Non-custodial Seaport trading accounts.
Owners deposit assets and set trading limits; a keeper signs orders and buys within those limits.
Owners can always withdraw assets. They can opt into keeper-triggered ETH/ERC20
withdrawals that send funds only to the current owner.

- EIP-1271 order validation with listing floors, offer ceilings and spending allowances.
- Deterministic factory and vault deployment through CreateX.
- Automatic account discovery, two-step ownership transfers and subscriptions.
- Owner-approved OpenSea sign-in as the vault.
- First ETH deposit and account creation in one transaction.
- [WETH bids funded from wstETH and USDC bids funded from Aave](docs/ARCHITECTURE.md#yield-backed-bids)
  on Ethereum and Base.

## Development

Requires [Foundry](https://getfoundry.sh). Dependencies are pinned with Soldeer.

```sh
forge soldeer install
forge build
forge test
forge fmt --check
forge lint
```

Run the full suite against Base and Ethereum forks before shipping changes:

```sh
BASE_RPC_URL=https://mainnet.base.org ETHEREUM_RPC_URL=https://mainnet.gateway.tenderly.co forge test
```

Fork tests skip without the RPC URL of their chain. They exercise the actual Seaport, conduit and CreateX
contracts. Dependency changes must update both `[dependencies]` and the manual remappings in
`foundry.toml`.

Run the yield offer tests on both forks with an archive endpoint for each chain.

```sh
BASE_RPC_URL=https://base.gateway.tenderly.co ETHEREUM_RPC_URL=https://mainnet.gateway.tenderly.co forge test --match-contract SeavaultYieldOffersForkTest
```

The adversarial suite in `test/SeavaultInvariant.fork.t.sol` runs stateful sequences against real
Seaport, conduit and WETH deployments with test ERC721/ERC1155 collections. It checks portfolio value,
asset conservation, spending caps and custody while a hostile keeper/taker trades, reenters during
settlement and replays orders across policy changes, cancellation and keeper rotation. Every sequence
ends by withdrawing the remaining assets as the owner, including blocked and lapsed states.
The portfolio oracle assigns each NFT unit a fixed test value of 1 ETH; generated owner policies
keep effective floors at least that value and ceilings at most that value. It does not model market
prices or compromise of the external settlement contracts. Campaign settings live in `foundry.toml`.

## Documentation

- [Architecture](docs/ARCHITECTURE.md): contracts, security model, deposits, discovery and signatures.
- [Deployment](docs/DEPLOYMENT.md): prediction, deployment and account configuration.

Keeper limits bound what a compromised key can trade. Replacing the collection policy root, which
holds every collection and token bound, or lowering the fee cap or the maximum order duration also
retires outstanding orders through Seaport's counter, validated and partially filled ones included.
The keeper enforces free-tier listing and offer quotas and reserves managed direct buys for active
subscribers. The factory owner can suspend managed keeper service for individual vaults.
See the architecture document for the full security model.

## License

Project-owned code is licensed under [MITNC-1.0](LICENSE). Third-party code and notices remain under their original terms.
