# Task: three new `LendingRouterStrategy` venue adapters — Euler v2, Spark, Fluid Lending

Add three wstETH supply venues to the existing `LendingRouterStrategy`. No new strategy, no new
factory, no proxy: an `ILendingVenueAdapter` is a **stateless, immutable, unprivileged** contract with
five view functions returning `Call[]` arrays that the user's forwarder executes. This is the cheapest
yield-per-line-of-code item on the roadmap, and it is also what makes the router's venue-selection and
rebalancing logic earn its keep — with two venues it is barely a router.

Read `CLAUDE.md` first (it loads automatically). Background research:
`docs/strategy-proposals/07-next-wave.md` §A2. The reference implementation you are copying is
`src/strategy/adapters/AaveVenueAdapter.sol` (74 lines, including comments — that is the target size).

## Decisions already made — do not re-litigate

- `DECIDED:` **All three are supply-only.** No borrowing, no leverage, no EVC batching, no Fluid vault
  positions. Fluid's *vault* product (smart collateral/debt) is a separate strategy —
  `task-10-fluid-smart-collateral.md`. Here, Fluid means the plain `fToken` lending side only.
- `DECIDED:` **Do the cheapest first and ship incrementally.** Order: Spark → Euler v2 → Fluid
  Lending. One PR each is fine; one PR for all three is also fine. Do not block Spark on Fluid.
- `DECIDED:` **Try to reuse `AaveVenueAdapter` unmodified for Spark.** SparkLend is an Aave v3 fork,
  so in the best case Spark is a *deployment* — a second `AaveVenueAdapter` instance constructed with
  Spark's pool and spToken addresses — and **no new contract at all**. Verify the fork has not
  diverged on `supply` / `withdraw` / aToken-balance semantics; if it has, write
  `SparkVenueAdapter.sol` and document the divergence in its NatSpec. Either outcome is a success;
  reusing is better.
- `DECIDED:` **No on-chain rate comparison.** Same rule the router already follows: the venue is
  chosen by the caller as a `venueId`.
- `DECIDED:` **No changes to `ILendingVenueAdapter` or `LendingRouterStrategy`.** If a venue cannot be
  expressed in the existing five-function shape, stop and ask rather than widening the interface.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/lending-router/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional. Do not "fix" them.
- On Windows, run everything under WSL2.
- Match `AaveVenueAdapter`'s comment density — it documents *why* the aToken address is a constructor
  argument rather than derived on-chain. Each new adapter should carry the equivalent note for its own
  venue.

## Architectural constraints — these cause real bugs if missed

1. **Adapters take all addresses in the constructor.** Do not derive a position token or market
   config on-chain: `AaveVenueAdapter` documents why (Aave v3's `ReserveData` layout shifted across
   versions, so decoding it couples correctness to a specific fork). Every venue here has the same
   hazard.
2. **`asset()` must equal the pool's WSTETH** — `LendingRouterStrategy.addVenue` enforces it. The
   pool's debt is stETH shares and `burnWsteth` needs **real wstETH** at the forwarder, so a venue that
   returns anything else is unusable.
3. **`balanceOf(holder)` must read a live balance**, not a mint-time snapshot, so accrued yield shows
   up in `wstethOf`. For ERC-4626 venues that means `convertToAssets(shareToken.balanceOf(holder))`,
   not the raw share balance.
4. `positionToken()` may return `address(0)` for venues whose position is internal accounting — the
   interface explicitly allows it (Morpho Blue already does this).
5. The forwarder is `Ownable` + `ReentrancyGuard` with only `doCall` / `doCallWithValue` / `sendValue`
   / `safeTransferERC20`. **No callback hooks, no `onERC721Received` / `onERC1155Received`.** If a
   venue `safeTransferFrom`s an NFT/1155 to the position holder, it reverts. Verify per venue and
   report before building.
6. Calls execute **as the forwarder**, so a venue whose accounting is keyed to a "sub-account" or
   "operator" concept (Euler's EVC) must work with the forwarder as the plain account owner. Do not
   introduce an operator/authorization step without asking.
7. Adapters are not proxied and hold no funds or roles. A buggy adapter can at worst return calldata
   that reverts or loses value in the forwarder — the router's rebalance post-condition is the
   backstop. Keep that property: **no storage, no roles, no token custody.**

## Scope — build this

### 1. Spark (SparkLend)

Aave v3 fork. First establish whether `AaveVenueAdapter` works as-is against Spark's pool + spWSTETH.
If yes: no contract, just a deploy script entry and tests. If no:
`src/strategy/adapters/SparkVenueAdapter.sol`, with the divergence documented.

Spark is validated as a venue by Lido's own stRATEGY vault allocating there.

### 2. Euler v2

`src/interfaces/euler/IEulerVault.sol` (or reuse OpenZeppelin's `IERC4626` if the surface is
genuinely stock) + `src/strategy/adapters/EulerVenueAdapter.sol`.

EVK vaults are ERC-4626, so this should be close to the minimum possible adapter:
`supplyCalls` = `approve` + `deposit`, `withdrawCalls` = `withdraw`, `balanceOf` =
`convertToAssets(balanceOf)`. Two things to check first and note in NatSpec:

- **wstETH on Euler is typically an *escrow* vault** (collateral-only, borrowing enabled through the
  EVC). For a supply-only router that is fine and the EVC can be ignored entirely — confirm that
  deposit/withdraw work without any EVC enable/authorization call. If they don't, see constraint 6.
- Whether the vault's `withdraw` can partially fill under utilisation pressure. `withdrawCalls` must
  either withdraw exactly `amount` or revert — a silent partial fill would corrupt the router's exit
  accounting.

### 3. Fluid Lending

`src/interfaces/fluid/IFToken.sol` + `src/strategy/adapters/FluidVenueAdapter.sol`. Fluid's lending
side exposes ERC-4626 `fToken`s; same shape as Euler. Explicitly **not** the vault/NFT product.

### 4. Deployment + registration

One `script/DeployLendingVenueAdapters.s.sol` (or per-venue scripts, matching whatever the existing
adapter deploy scripts do) plus `config/` entries. Each script's README must state the two timelock
calls needed to activate a venue: `addVenue(id, adapter)` then `setVenueEnabled(id, true)`, both
`VENUE_MANAGER_ROLE`.

## Tests required

Extend `test/unit/lending-router/` and its existing harness — **do not re-wire mocks per file**. Add
`MockEulerVault` / `MockFluidFToken` (ERC-4626 mocks with configurable exchange rates) to
`test/mocks/`, and reuse the existing Aave mock for Spark.

Per venue:
- supply and full exit round-trip; `wstethOf` reflects accrual after the mock's rate moves
- partial exit
- adapter with a non-wstETH `asset()` is rejected by `addVenue`
- disabled venue blocks new supply, still permits exit
- a venue whose `withdraw` under-delivers causes a revert, not a silent shortfall

Across venues:
- a user holding positions in three venues at once — `wstethOf` sums with unequal accrual
- exit drawing across all three in an explicit `drawOrder`
- `rebalance` between each new venue and Aave v3, including the post-condition tripping on a
  value-losing path
- keeper cooldown and self-rebalance exemption still behave with >2 venues

Plus `test/integration/lending-router.test.sol` extended to cover at least one new **real** venue on a
mainnet fork.

**Foundry footgun:** `vm.prank` / `vm.expectRevert` are consumed by the *next* external call, so
reading a role constant or view inline in a pranked statement's arguments silently spends the prank.
Hoist into locals.

## Acceptance criteria

- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/lending-router/*'` all green, including the
  pre-existing cases.
- Each adapter has no storage, no roles, and holds no funds.
- Every `DECIDED:` above respected; `ILendingVenueAdapter` and `LendingRouterStrategy` unchanged.
- Each adapter's NatSpec records why its addresses are constructor arguments and any venue quirk found
  while building (partial-fill behaviour, EVC requirements, escrow-vault semantics).

## Non-goals — do not build these

- Fluid vaults / smart collateral / smart debt (that is `task-10-fluid-smart-collateral.md`).
- Any borrowing, leverage, or EVC-mediated cross-vault position.
- Changes to `ILendingVenueAdapter` or `LendingRouterStrategy`.
- On-chain rate comparison or automatic venue selection.
- Reward/incentive claiming for these venues (separate task — see `task-11-reward-claims.md`).
- Non-Ethereum deployments.

## Ask me before proceeding if

- Any venue cannot be expressed in the existing five-function adapter shape.
- Euler's wstETH vault requires an EVC `enableCollateral` / operator authorization call for plain
  deposit and withdraw (constraint 6).
- A venue's `withdraw` can only ever partially fill and cannot be made exact-or-revert.
- SparkLend has diverged from Aave v3 enough that reusing `AaveVenueAdapter` would be misleading even
  though it technically compiles.
