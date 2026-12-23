# Architecture

EIP-1271 vault contracts for non-custodial Seaport order signing.

`Seavault` holds NFTs and funds. A hot **keeper** key can _sign Seaport orders
on the vault's behalf_ and _buy listings for its owner_. Owners can also opt into automatic
ETH/ERC20 withdrawals that send funds only to the current owner. The vault signs only for sales at
or above an owner-set floor and bids at or below an owner-set ceiling, and buys only within that
ceiling and owner-set allowances. A compromised keeper can trade at those bounds and, when opted
in, return funds to the owner.

`SeavaultFactory` deploys vaults and registers them, so an owner gets a vault in one transaction
and off-chain infrastructure resolves it on-chain instead of carrying an address per chain. Each
vault exposes its immutable `factory()` address and updates that factory's ownership index when
ownership changes. Every vault is a separate contract with its own assets, owner, policy and keeper.

## Security model

- `isValidSignature` receives only a digest, so the signature blob carries the order components,
  the keeper's ECDSA signature, and the collection witnesses. The vault re-derives the digest
  from the supplied components and checks it matches the one Seaport is about to execute.
- The vault verifies the witnesses against the owner's active `policyRoot` and applies the proven
  collection **listing floors** and **offer ceilings** to the order items. A collection's row also
  commits to the tokens with a listing floor of their own, so a witness cannot leave one out. The
  sale fee cap and the maximum order duration are read from storage.
- The fixed payment currencies are the native asset and the factory's `wNative` and `usdc`.
  The native asset and its wrapper use the same price units. A USDC order uses USDC for
  every payment item covered by the vault's policy, including fees and direct-buy tips.
- Within a denomination, a collection's listing floor is raised to its offer ceiling to prevent
  repeat buy-and-sell losses within the configured bounds. Bidding needs no floor. When enabling
  both denominations, the owner sets bounds in each currency and accounts for changes in their
  relative value.
- **Seaport stops asking the vault once an order is validated on-chain or partially filled.** Anyone
  can validate a posted order with its signature, and collection offers with a quantity fill
  partially as a matter of course. Every setter that can tighten policy therefore bumps the vault's
  Seaport counter in the same transaction: `setPolicyRoot` with a different root, which is how
  every collection and token bound changes, and `setMaxFeeBps` or `setMaxOrderDuration` with a
  lower value. That revokes outstanding orders even if Seaport has validated or partially filled
  them, and the keeper reposts under the new counter. Raising the fee cap or the duration leaves
  orders live. One root replacement carries any number of collection and token changes, so make
  the changes that belong together in one snapshot.
  Their reach is bounded as well: an order may neither span nor start more than `maxOrderDuration`
  ahead of the moment the vault vouches for it, so none of them outlives twice the value in force
  at that moment.
- `setKeeper` also bumps the vault's Seaport counter, so it revokes every outstanding order at once,
  validated or not. `incrementCounter` (owner) does the same without rotating, and `cancelOrders`
  (owner or keeper) retracts single orders.
- **Gasless cancels.** OpenSea cancels an order offchain once its offerer signs
  `OrderHash(bytes32 orderHash)` under Seaport's domain, and the vault vouches for that signature
  when its keeper made it. That digest types an `OrderHash`, never an order, so it cannot approve a
  fill, and it keeps working through a lapse. OpenSea does not document verifying it through
  EIP-1271, but accepts it for orders under its signed zone (checked live on Base). It refuses orders
  younger than about five minutes and orders without a zone, which includes OpenSea listings; use
  `cancelOrders` for those.
- **Buys.** `buy(order, conduitKey, witnesses)` (owner or keeper) fills someone else's listing through
  Seaport, with the vault paying and the owner receiving the NFTs in the same transaction. Everything paid,
  fees and tips included and counted at their highest, must fit within the offer ceilings of the
  NFTs bought, counted at their lowest. ETH spent comes out of `nativeBuyAllowance` and ERC20 out of
  the conduit allowance; those two are the hard cap on what a compromised keeper can spend, next to
  the wstETH and aUSDC balances of a vault that funds [yield-backed bids](#yield-backed-bids). The
  vault's own orders are refused: Seaport asks for no signature when the caller is the offerer, so
  one would settle without being held to policy.
- Residual risk: the keeper key can sell at the floor, or bid or buy at the ceiling until the
  allowances run out. **Floors are loss bounds, not live prices** — repricing below a floor needs an
  owner transaction.
- Only the owner can choose a withdrawal recipient. Owners can opt into keeper-triggered
  ETH/ERC20 withdrawals to the current owner; NFT withdrawals remain owner-only. `autoWithdrawERC20`
  takes any token address, so it also returns a legacy NFT with an ERC20-shaped `transfer` to the
  owner. Ordinary orders use the owner's approvals to Seaport's conduit.
- **Ownership moves in two steps**: `transferOwnership`, then `acceptOwnership` from the new wallet,
  and the vault's assets move with it. Acceptance clears the wstETH funding and automatic-withdrawal
  opt-ins and nothing else: the keeper, policy root, conduit approvals, allowances and every
  outstanding ordinary order carry over, so a vault moved between your own wallets keeps trading.
  When it changes hands, the previous owner's keeper can still trade at the previous owner's bounds
  until the new owner replaces them, USDC bids funded by aUSDC the vault holds included. Take the
  vault over empty, or accept and reconfigure in one
  transaction from a contract wallet: call `setKeeper` for your own key, which also revokes every
  order the old keeper signed, activate your own policy root, which replaces every collection and
  token bound, and review the conduit approvals and allowances before funding it.
  `vaultOf(creator, salt)` remains a creation lookup, and the vault's address stays tied to that
  creator: on a chain where the vault does not exist yet, only the creator can create it, and they
  own it there whoever owns it elsewhere. Check a vault's code and `owner()` on each chain before
  sending assets to its address. A wallet can own any number of vaults from one factory, created
  under different salts or received through transfers. Each vault has its own keeper, policy,
  allowances and subscription. `ownedVaultsOf(owner, offset, limit)` discovers the vaults a wallet
  currently owns and `pendingVaultsOf(recipient, offset, limit)` its incoming transfer proposals,
  both in pages of at most 100 addresses. Transfers update the owned and pending sets atomically
  in constant time; there is no creator array. Ordering in either set can change after a transfer,
  so refresh discovery when ownership changes. Creation history is available from `VaultCreated`
  events.

`createVault` accepts a native deposit and forwards it to the new vault in the same transaction.
An application can make Deposit the first interaction: native funds deploy and fund in one
transaction; a first ERC20 or NFT deposit deploys and then transfers directly from the owner's
wallet in two transactions, without a deposit approval. Later deposits are direct transfers.

Amounts are enforced per unit offered, because partial fills settle pro rata. Bundles sum the floors
(or ceilings) of every item. Variable-amount items are measured pessimistically: vault proceeds
and the NFTs it receives at their lowest point; fees, the NFTs it sells and its spend at their
highest.

## Collection policy snapshots

The vault stores one active root for collection price rules. Keep the matching snapshot off-chain so
the owner and their keepers can rebuild proofs independently. Use the following canonical encoding.

1. Record up to 1,024 rows of `(collection, floor, ceiling, salt, tokenFloors)`. Assign each row
   to the native denomination or to USDC. Use a nonzero collection address, at most one row per
   collection and denomination, and decimal uint256 strings for amounts in that currency's
   smallest units. Generate an independent, cryptographically random nonzero `bytes32` salt when
   adding a row or changing anything in it. Sort native rows first, then USDC rows, each by numeric
   collection address.
2. In `tokenFloors`, record up to 64 `(tokenId, floorPerUnit)` entries for the tokens of that
   collection with a listing floor of their own in that row's currency. List each token once, in
   ascending `tokenId` order. Leave the list empty when no token needs one.
3. For each row, compute
   `inner = keccak256(abi.encode(collection, floor, ceiling, salt, tokenFloors))` using the
   Solidity types `(address, uint256, uint256, bytes32, (uint256, uint256)[])`. The native leaf is
   `keccak256(bytes.concat(inner))`. The USDC leaf is `keccak256(bytes.concat(inner, hex"01"))`.
4. Pair adjacent hashes at each level and hash the two hashes in ascending byte order. Promote an
   unpaired last hash unchanged. Repeat to obtain the root. The empty snapshot has root zero.
5. Keep the snapshot before calling `setPolicyRoot(expectedRoot, newRoot)`. The contract requires
   `expectedRoot` to match the active root. A different root retires live orders, so the keeper
   uses the new proofs and Seaport counter when reposting. A zero root disables listings, bids and buys.

A witness contains the collection, amounts, salt, the row's whole `tokenFloors` list and up to ten
sibling hashes from leaf to root. Send one witness in the order's denomination per distinct NFT
collection, in ascending address order. Use the NFT offers when listing or buying, and the NFT
consideration when bidding. Bids and buys ignore token floors but still send the list, which the
leaf cannot be recomputed without.

A token with an entry answers to that entry in place of the row's floor, whether it is higher or
lower, and the vault then raises it to the proven ceiling like any other floor. A zero entry
withholds the token from listings in that currency, the way a zero row floor withholds the
collection, so a row with a zero floor and a few entries lists only those tokens. The vault uses
the first entry it finds for a token.

Each row prices its own currency. A token floor in the native row says nothing about USDC: a token
that is missing from the collection's USDC row sells there at that row's floor. Give a token that
has its own floor an entry in every row of its collection, with its floor in that currency or zero
to keep it out of that currency.

The list travels with every order of the collection, including bids and buys, and each entry adds
64 bytes to the signature blob. Keep it to the tokens that need it.

The salts protect unrevealed collection rows against guessing from a root or sibling hash. A proof
that lands on-chain discloses its row, token floors included. Global vault limits are readable
on-chain.

### On-chain proof disclosure

- **The owner saves a policy.** The owner's wallet submits `setPolicyRoot` with the expected and
  new roots.
- **A buyer takes our listing or a seller accepts our offer.** The taker's wallet submits the
  Seaport fill and pays gas. If the order has yet to be validated, the fill carries the signature.
  Seaport calls the vault's `isValidSignature` to check the witnesses before settlement.
- **A signed order can be prevalidated on-chain.** Anyone holding the signed order can pay to
  submit it to Seaport's `validate`, which checks the signature and saves the validation result.
  This is optional. Normal Listoor posting leaves the on-chain check to the taker's fill. After
  successful prevalidation or a partial fill, later fills can omit the previously checked signature.
  [Seaport 1.6 order validation](https://github.com/ProjectOpenSea/seaport/blob/1.6/docs/SeaportDocumentation.md).
- **The keeper buys directly.** The keeper submits `vault.buy` with the purchased collections'
  witnesses and the seller's signed order, and pays the gas. In the same transaction, the vault
  checks the witnesses and pays Seaport to deliver the NFTs to the owner.

Any included transaction carrying a witness reveals the collection, floor, ceiling, salt and
sibling hashes in its input, even if execution reverts.

## Subscription

Charging happens off the order entirely, because OpenSea's orderbook will not carry a fee: it rejects
any order with a consideration item it cannot attribute to itself or the collection
(`You have provided fees that we cannot attribute to OpenSea or the collection`), refuses one whose
first consideration item pays anyone but the offerer, and only accepts its own two zones. So there is
no room in a posted order for a protocol cut.

The factory handles subscription payments and records entitlements. The managed keeper reads them
to apply service tiers:

- Vaults are created with a **trial window** (`trialPeriod`, 30 days by default), so a fresh vault
  trades immediately.
- After that, `extendSubscription(vault, periods)` buys 30-day periods at `subscriptionPrice` wei
  each. Anyone may pay for any vault; payment must be exact and is forwarded to
  `subscriptionRecipient` on the spot. Paying early stacks onto the current expiry rather than
  discarding it; paying after a lapse starts from the moment of payment.
- **A lapse returns the keeper to the free tier.** The keeper allows three configured listings and
  three configured offers per vault on each chain, and disables snipes. On-chain, `isValidSignature`
  and `buy` enforce the designated keeper and the owner's trading policy regardless of expiry.
  Automatic withdrawals continue to require owner opt-in.
- **Paid time can only grow.** There is no code path that shortens `paidThrough`; raising the price or
  cutting the trial applies to future purchases only. The factory block flag controls managed
  keeper access independently of paid time.
- `setPriceOverride(vault, enabled, price)` prices individual vaults off-schedule — zero grants
  full-access exceptions for partner, subscriber or in-house vaults, or a discount.
- Shipping default is **free** (`subscriptionPrice = 0`), which makes every vault subscribed
  regardless of the clock and disables keeper tier restrictions. A positive per-vault override
  still follows its own subscription terms.

A per-fill cut is still possible on the **buy path** (`buy`), where the vault fulfills someone else's
order and the transaction is ours to build rather than the orderbook's to validate. `buy` does not
take one yet.

## Automatic withdrawals

Automatic withdrawals start disabled. The owner calls
`setAutoWithdrawEnabled(true)` to let the keeper call `autoWithdrawETH(amount)` or
`autoWithdrawERC20(token, amount)`. The owner may also call these methods. Both send only to
`owner()`; neither accepts a recipient. The keeper submits each transaction and pays its gas.
These methods do not run automatically on deposits or sale fills;
the keeper service must watch balances and submit withdrawals. They return funds held by the vault,
including deposits, so enabling them can reduce funds available for bids and buys.

The owner can disable automatic withdrawals at any time. Accepting ownership from another wallet
clears the opt-in. The new owner must enable it again.

Manual `withdrawETH`, `withdrawERC20`, `withdrawERC721` and `withdrawERC1155` are owner-only and
accept an owner-chosen recipient.

## Vault blocklist

The factory owner can call `setBlocked(vault, blocked)` to suspend or restore managed keeper service
for a registered vault. The keeper reads `isBlocked(vault)` before taking new trading work, and
`VaultBlockStatusUpdated` records changes. The flag applies independently of subscription entitlement.

Seavault authorizes trades and withdrawals under the owner's policy. To revoke outstanding orders,
cancel them, increment the Seaport counter or rotate the keeper.

## OpenSea sign-in

The owner can sign in to opensea.io as the vault, for example to set up notification emails for the
vault's offers and sales. OpenSea signs wallets in with Sign-In with Ethereum and verifies contract
accounts through EIP-1271 on chain 1, so signing in needs the vault deployed on Ethereum.

The owner never signs the sign-in message itself. They sign EIP-712 typed data
`OpenSeaLogin(string message, uint256 deadline)` under the domain
`{name: "Seavault", version: "1", chainId, verifyingContract: vault}`, and the vault vouches for
the message while `block.timestamp <= deadline` and that signature comes from the current `owner()`
(an EOA or an EIP-1271 wallet). Approvals are bound to one vault, chain, message and deadline, and
only validate while their signer owns the vault, including again if it regains ownership before the
deadline. The keeper cannot sign in.

The vault writes the opening of the message itself: OpenSea's preamble
`opensea.io wants you to sign in with your Ethereum account:` and its own EIP-55 address. An
approval therefore only ever signs the vault in to OpenSea, never an arbitrary message. OpenSea
validates the rest, including its single-use nonce and issue time. The sign-in digest is an
EIP-191 hash, so it can never approve a Seaport order or cancellation, and an order signature can
never approve a sign-in, even when the owner and keeper share a key. Like other owner actions, it
works while the vault is lapsed or blocked.

OpenSea controls the expiration and revocation of signed-in sessions. A vault ownership change
leaves existing sessions active until they expire or OpenSea revokes them.

## Layout

    src/Seavault.sol                        shared vault implementation
    src/SeavaultFactory.sol                 deployment, registry and keeper access
    src/SeavaultYieldOfferModule.sol         shared yield offer settlement hooks
    src/libraries/SeaportOrderHash.sol       Seaport digest re-derivation
    src/libraries/SeavaultClone.sol          fixed-target clone creation code
    script/DeploySeavaultFactory.s.sol      CREATE3 deployment of the factory
    script/DeploySeavaultYieldOfferModule.s.sol  yield offer hook module deployment
    script/CreateVault.s.sol                vault creation through the factory
    test/*.t.sol                            policy, admin, signature-encoding tests
    test/*.fork.t.sol                       real Seaport, conduit and CreateX

## Hook modules

The factory owner uses `setModuleAllowed(module, true)` to approve a module's runtime code hash.
Modules advertise the `ISeavaultHookModule` lifecycle interface through ERC-165. The factory checks
the approved hash when a creator selects that module with `createVault(salt, keeper, module)`.
The clone stores the selected address in its own runtime bytecode. `hookModule()` returns that
address, or zero for a vault created without a module. Vault address prediction still depends on
the factory, creator and salt.

The module executes with vault authority through delegatecall, so it can do anything the vault
can, moving its assets included. Approve reviewed standalone modules with fixed implementations:
the approved hash covers the module's own runtime code, not code it delegates to. Removing an
approval affects future creations. Each existing vault keeps its module, which receives an
ownership-change callback to clear owner-specific permissions. A vault can neither replace nor drop
its module, so check `hookModule()` before creating a vault with one or accepting ownership of one.

## Yield-backed bids

Select an approved `SeavaultYieldOfferModule` during vault creation. Call the
`ISeavaultYieldOffers` interface at the vault address. The module uses the vault's balances and
its own storage namespace in that vault. Seaport sees the vault as the offerer.

On Ethereum and Base, the module funds WETH bids from the vault's canonical wstETH and USDC bids
from its Aave v3 USDC deposit, so the money keeps earning until a seller takes a bid.

The owner opts into WETH bids by depositing wstETH and calling
`setYieldOfferFunding(maxWstethPerWeth)`. The rate is denominated in wstETH wei per 1 WETH of
seller proceeds. A zero rate disables them.

USDC bids have no switch. The vault's balance of Aave's aUSDC, the token
`usdcYieldReserveToken()` returns, enables them: supply USDC to Aave on the vault's behalf or send
it aUSDC. Withdrawing the aUSDC stops them without revoking them: a signed bid fills again once the
vault holds enough aUSDC. The module settles USDC bids only for canonical USDC on Ethereum and
native USDC on Base, and `usdcYieldReserveToken()` is zero for a factory set to any other token.

Every rate change and ownership transfer revokes the outstanding yield offers in both payment
tokens, and the Seaport counter still revokes them when the keeper or collection policy changes.
A vault that keeps the rate at zero has no call that revokes only its yield offers at once: cancel
them one by one, or advance the counter and retire its ordinary orders with them.

These bids spend neither the conduit allowance nor `nativeBuyAllowance`, and leave USDC the vault
holds outside Aave alone. The vault's wstETH and aUSDC balances are their budgets, and with them
the cap on what a compromised keeper can spend from each reserve. Deposit only what the bids
should be able to spend, and withdraw to lower it.

The keeper signs the digest returned by `yieldOfferDigest(bid)`. The same collection policy and
per-unit ceiling apply to each fill: the native row for a WETH bid and the USDC row for a USDC
bid. A bid specifies one ERC721 or ERC1155 item, its payment token, a fixed total amount and an
expiry. The keeper can specify the token ID or let any ID in the collection qualify. Each signed
bid fills once. The owner or keeper can revoke it with `cancelYieldOffer(digest)`.

A seller calls Seaport 1.6 `fulfillAdvancedOrder` with the vault as offerer and `OrderType.CONTRACT`.
The advanced order quotes the total payment and the seller's concrete NFT item. Use a zero
offerer conduit key, an empty order signature and a fraction of `1/1`. Encode
`(YieldOffer, bytes keeperSignature, CollectionWitness[])` in `extraData` with one witness.
See the [fork test](../test/SeavaultYieldOffers.fork.t.sol) for the calldata construction.

`generateOrder` swaps wstETH for the exact WETH payment on Uniswap v3, or withdraws the exact USDC
payment from Aave. The funding and the fill revert together if the swap price exceeds the owner's
rate cap, if Aave does not pay the withdrawal out in full, or if the NFT transfer fails. Aave
refuses a withdrawal larger than the vault's deposit, and one its market cannot serve while it is
paused or fully borrowed. Seaport transfers the NFT to the vault and consumes the vault's
temporary allowance before `ratifyOrder` confirms the fill. Yield offers settle one at a time per
vault and payment token: a batch that names two in one token fills the first and leaves the
second open.

The seller of a WETH bid chooses the block a fill lands in and can move the pool price inside the
same transaction, so the gap between the market rate and the rate cap is the seller's to take. Set
the rate close to the market and budget for every fill to cost the full rate. A USDC bid redeems
aUSDC one for one, within a unit of Aave's rounding, which leaves no rate to set and nothing for
the seller to take.

A fill needs no outside seller or NFT. Anyone can use Seaport's `matchAdvancedOrders` to match the
vault's own live WETH listing against its own WETH yield bid. At equal prices, which the policy
allows only at the collection's ceiling and for an NFT whose floor is no higher, the vault keeps the
NFT and the WETH and pays only for the wstETH swap, at up to the rate cap. A compromised keeper can
sign such pairs repeatedly, so what it can convert at the cap is the whole wstETH balance.

These bids use a direct Seaport fill. Publishing them and serving seller transactions through a
marketplace requires that marketplace's integration. Using this feature requires a vault created
with the yield offer module.

## Signature blob

The keeper signs Seaport's order digest and attaches the collection witnesses. In ethers:

```ts
const ORDER_COMPONENTS_TYPE =
    '(address offerer,address zone,(uint8 itemType,address token,uint256 identifierOrCriteria,uint256 startAmount,uint256 endAmount)[] offer,(uint8 itemType,address token,uint256 identifierOrCriteria,uint256 startAmount,uint256 endAmount,address recipient)[] consideration,uint8 orderType,uint256 startTime,uint256 endTime,bytes32 zoneHash,uint256 salt,bytes32 conduitKey,uint256 counter)';
const COLLECTION_WITNESSES_TYPE = '(address collection,uint256 floor,uint256 ceiling,bytes32 salt,(uint256 tokenId,uint256 floorPerUnit)[] tokenFloors,bytes32[] siblings)[]';

const signature = AbiCoder.defaultAbiCoder().encode(
    [ORDER_COMPONENTS_TYPE, 'bytes', COLLECTION_WITNESSES_TYPE],
    [orderComponents, ecdsaSignature, witnesses]
);
```

Sign orders one at a time. Seaport hands the vault the single-order digest, so a signature over a
bulk-order root never verifies.

Each collection witness increases the signature size. Verify acceptance at the intended
signature sizes before activating a new factory on a live integration.

For a gasless cancel, the keeper signs OpenSea's `OrderHash` message instead and sends
`abi.encode(orderHash, ecdsaSignature)` as the `offererSignature`. `cancellationDigest(orderHash)`
on the vault returns what it has to sign.

For an OpenSea sign-in, the wallet answering OpenSea's `personal_sign` request returns
`abi.encode(OPENSEA_LOGIN_TAG, messageBody, deadline, ownerSignature)`, where `messageBody` is the
message minus its first two lines (the preamble and the address) and the newline after each, and
`ownerSignature` is the owner's signature over the `OpenSeaLogin` typed data for the full message. Calling
`isValidSignature` with the message's EIP-191 hash checks the result before it is handed back.
