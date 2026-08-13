# Task: migrate the Aave integration to Aave v4 (hub-and-spoke)

> ## ⏸ PAUSED — 2026-08-13, after Step 0
>
> Step 0 was completed and is written up in
> [`docs/aave-v4-integration-notes.md`](../../aave-v4-integration-notes.md). **Do not start M1 or M2.**
> Three findings, in descending order of importance:
>
> 1. **A supply-only Aave venue earns nothing, and never did — this applies to the shipped v3
>    integration too.** wstETH is a collateral-only asset on Aave in *both* versions (`borrowable ==
>    false` on all three v4 wstETH reserves; `borrowingEnabled` bit 58 = `0` on v3 mainnet). The
>    strategy's wstETH asset and its stETH-share debt both track staking yield and cancel, so the
>    venue's supply APY is the entire return — and on Aave that is structurally zero.
> 2. **Aave v4 has no flash loan at all**, so M2's build leg has nothing to port onto.
> 3. **The carry is negative**: stETH 2.20% vs 2.556% WETH borrow on the v4 Lido spoke.
>
> The remaining argument for M1 was a liquidity-migration hedge, not yield. **Owner's call, 2026-08-13:
> not worth it** — the same reasoning applies to the existing Aave v3 venue, so adding a second
> zero-yield venue buys nothing.
>
> **What would un-pause this:** wstETH becoming borrowable on an Aave v4 spoke (turning the venue into
> a real yield source), or v3 WETH borrow depth deteriorating enough that the shipped leverage
> strategies need a v4 alternative. Both are measurable; neither holds today. Everything below is
> preserved as-written for whoever picks it up — the ABI research in the notes file means Step 0 will
> not need repeating, only re-verifying against a newer tag.

Add Aave **v4** support to this repo. Aave v4 went live on Ethereum mainnet on **2026-03-30** with a
hub-and-spoke architecture, and every Aave integration in `src/` targets **v3**. This is the one
outstanding strategy task that is *maintenance* rather than upside: the v3 surface we integrate
against is the one liquidity is migrating away from.

Two milestones. **Milestone 1 is shippable on its own and must be merged before Milestone 2 starts.**

- **M1** — `AaveV4VenueAdapter` for the existing `LendingRouterStrategy` (supply-only).
- **M2** — `AaveV4LeverageStrategy`, a v4 port of `AaveLeverageStrategy`'s flash-loan leverage loop.

Read `CLAUDE.md` first (it loads automatically). Background research:
`docs/strategy-proposals/07-next-wave.md` §A1.

---

## Step 0 — mandatory before writing any Solidity

**Do not write the adapter from an architecture description.** The research behind this task
established v4's *shape* (Liquidity Hubs hold assets centrally; Spokes attach with their own
collateral types, risk params and liquidation rules, and move value via Hub-level `draw()` /
`restore()` primitives) but **not its exact ABI**. Signatures, argument orders, share-vs-amount
accounting and the e-mode/spoke selection mechanism must come from source.

Read, in this order:

1. `https://github.com/aave/aave-v4` — the Spoke and Hub contracts, plus whatever the repo's own
   integration docs say.
2. `https://aave.com/docs/aave-v4` and `https://aave.com/docs/aave-v4/liquidity/spokes`.
3. The **deployed** mainnet addresses (three hubs: Core, Plus, Prime; eleven spokes at launch). Verify
   on-chain code matches the repo tag you read.

Produce, as the first commit, a short markdown note at `docs/aave-v4-integration-notes.md` recording:

- the exact Spoke functions for supply / withdraw / borrow / repay, with signatures;
- which hub + spoke holds the **wstETH** market, and whether a **correlated-asset (e-mode) spoke** for
  wstETH-collateral / ETH-debt exists and is live with non-trivial caps;
- how a position balance is read for a given holder (the v4 equivalent of `aToken.balanceOf`), and
  whether it is rebasing, share-based, or requires a conversion call;
- whether v4 exposes a **flash loan** and on what terms (fee, callback interface, re-entrancy rules);
- whether v4 has an equivalent of v3's **credit delegation** (`approveDelegation` on a variable debt
  token), which `AaveLeverageStrategy` depends on to borrow on the forwarder's behalf.

If any of the last three come back "no" or "materially different", **stop and ask** before starting
M2. M1 is unaffected and can proceed regardless.

---

## Decisions already made — do not re-litigate

- `DECIDED:` **v4 is an additional venue, not a replacement.** Do not modify, deprecate or delete
  `AaveStrategy`, `AaveVenueAdapter` or `AaveLeverageStrategy`. They stay on v3, deployed positions
  keep working, and the router holds both venues simultaneously so liquidity — not us — decides.
  `LendingRouterStrategy` was built for exactly this.
- `DECIDED:` **M2 is a new contract, `AaveV4LeverageStrategy`, not an edit to `AaveLeverageStrategy`.**
  Precedent: `MorphoLeverageStrategy` is a separate contract rather than a generalisation of the Aave
  one. Per-venue leverage contracts are the established shape here; a venue-abstracted leverage
  strategy is explicitly a non-goal.
- `DECIDED:` **No on-chain rate comparison between v3 and v4.** Same rule the router already follows:
  venue choice is the caller's, expressed as a `venueId`.
- `DECIDED:` **Reuse the `ISwapAdapter` unwind design verbatim.** M2's exit leg swaps to repay for the
  same reason `AaveLeverageStrategy` documents — Lido unstaking cannot settle in one transaction. Do
  not redesign it.
- `DECIDED:` **The rate-aware entry gate is out of scope.** It is wanted (see
  `07-next-wave.md` on EIP-8363), but it belongs on both leverage strategies at once as its own task.
  Do not build a partial version here.

---

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/aave-v4/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2 (see `CLAUDE.md` — a Windows-global Foundry produces spurious
  fork-test reverts that look real).
- Follow `src/strategy/AaveStrategy.sol` for comment density and the habit of documenting *design
  decisions* inline. For M2, `src/strategy/AaveLeverageStrategy.sol` and
  `src/strategy/MorphoLeverageStrategy.sol` are the references.

## Architectural constraints — these cause real bugs if missed

1. Strategies are deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. The constructor must call `_disableInitializers()`. **Adapters are not
   proxied** — they are stateless and immutable, constructor-configured only.
2. **Use ERC-7201 namespaced storage** for any new strategy storage — follow
   `src/strategy/AaveLeverageStrategy.sol:139`. `AaveStrategy` uses plain slots; behind a proxy that
   is a latent upgrade hazard. **Do not copy that part.**
3. **The strategy ships PAUSED.** The constructor calls `_pauseFeature(SUPPLY_FEATURE)` and `Factory`
   grants only `DEFAULT_ADMIN_ROLE` and `SUPPLY_PAUSE_ROLE` — **`SUPPLY_RESUME_ROLE` is never granted
   by anything in `src/`.** Your deploy script and its README must state that the timelock has to
   grant `SUPPLY_RESUME_ROLE` and call `resumeSupply()`. (Also note: `_pauseFeature` in a *constructor*
   pauses the implementation, not the proxy — pause in `initialize`.)
4. Per-user custody is `StrategyCallForwarder` — `Ownable` + `ReentrancyGuard`, exposing only
   `doCall` / `doCallWithValue` / `sendValue` / `safeTransferERC20`. It has **no callback hooks and no
   `onERC721Received` / `onERC1155Received`**. If v4 hands the position holder an NFT or invokes a
   callback on it, the flow reverts — that is a Step 0 finding, report it before building.
5. Flash-loan callbacks fire on `msg.sender`, i.e. the **strategy**, not the forwarder. `onBehalf`-style
   custody transit is the compromise `MorphoLeverageStrategy` already documents; match it.
6. The pool's debt is denominated in **stETH shares**; `burnWsteth` requires **real wstETH** at the
   forwarder. `asset() == WSTETH` is enforced by `LendingRouterStrategy.addVenue` — keep it true.
7. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`), and `_checkAllowList`
   guards only `_deposit` (`AllowList.sol:86`). Forwarders calling `mintWsteth` / `burnWsteth` work
   unallowlisted. Do not add allowlist plumbing for forwarders.
8. Max leverage is bounded by the **pool**, not the venue: `1/reserveRatio` via
   `remainingMintingCapacitySharesOf`. Quote it from pool config, never from Aave's LTV or e-mode
   params.
9. Watch the 24KB limit — there is a `contract-sizes` CI workflow.

---

## Milestone 1 — `AaveV4VenueAdapter`

**Build:**

- `src/interfaces/aave/IAaveV4Spoke.sol` (and `IAaveV4Hub.sol` if the adapter needs Hub reads) —
  only the methods actually used. Do **not** extend `src/interfaces/aave/IAavePool.sol`; v3 and v4 are
  different protocols and sharing an interface file will mislead the next reader.
- `src/strategy/adapters/AaveV4VenueAdapter.sol` implementing `ILendingVenueAdapter`
  (`src/interfaces/lending/ILendingVenueAdapter.sol`). Model it on
  `src/strategy/adapters/AaveVenueAdapter.sol` — five view functions, no storage, no roles, no funds:

  ```solidity
  asset()                        // == WSTETH
  positionToken()                // the v4 position token, or address(0) if internal accounting
  supplyCalls(amount, holder)    // Call[] the forwarder executes: approve + spoke supply, credited to holder
  withdrawCalls(amount, holder)  // Call[]: spoke withdraw back to raw wstETH at holder
  balanceOf(holder)              // live wstETH-denominated balance, yield included
  ```

  Follow `AaveVenueAdapter`'s precedent of taking addresses (spoke, hub, position token) in the
  **constructor** rather than deriving them on-chain — that contract documents why, and v4's newer
  data layouts make it more important, not less.

- Registration path only, no new factory: the adapter is deployed standalone and registered with
  `LendingRouterStrategy.addVenue(id, adapter)` by `VENUE_MANAGER_ROLE`. Add a
  `script/DeployAaveV4Adapter.s.sol` plus a `config/` entry mirroring the existing adapter deploy
  scripts, and document the `addVenue` + `setVenueEnabled` timelock calls in the script README.

**Tests** — `test/unit/aave-v4/`, extending the existing lending-router harness rather than re-wiring
mocks per file:

- supply into the v4 venue; `wstethOf` reflects accrual
- exit from the v4 venue, full and partial
- multi-venue: a user holding v3 *and* v4 positions simultaneously — `wstethOf` sums, exit draws
  across both in `drawOrder`
- `rebalance` v3 → v4 and v4 → v3, including the post-condition tripping on a value-losing path
- adapter rejects a non-wstETH asset at `addVenue`
- disabled v4 venue blocks new supply but still permits exit

Plus a forked integration test `test/integration/aave-v4.test.sol` against the real mainnet v4 market.

**Foundry footgun** (bites repeatedly here): `vm.prank` and `vm.expectRevert` are consumed by the
*next* external call, so reading a role constant or a view inline in a pranked statement's arguments
silently spends the prank. Hoist such reads into locals.

**M1 acceptance:** `forge build` and `forge fmt --check` clean; `test/unit/aave-v4/*` green; contract
under 24KB; `docs/aave-v4-integration-notes.md` committed; v3 paths untouched and their tests still
green.

---

## Milestone 2 — `AaveV4LeverageStrategy`

Only start once M1 is merged **and** Step 0 confirmed v4 has usable flash-loan and delegation
equivalents.

**Build:**

- `src/strategy/AaveV4LeverageStrategy.sol` — a port of `AaveLeverageStrategy` onto v4's spoke API,
  targeting the **correlated-asset (e-mode) spoke** for wstETH collateral / ETH debt. Preserve the
  existing design decisions verbatim unless v4 makes one impossible (say so in a comment if it does):
  - build leg mints natively through the pool (`depositETH` + `mintWsteth`); only the **unwind** leg
    swaps, via the pluggable `ISwapAdapter`;
  - `supply`'s `params` carry `(flashBorrowWeth, wstethToMint)`; `requestExitByWsteth`'s `_params`
    carry `(flashBorrowWethForRepay, wstethToSwapForRepay, minWethOutFromSwap)`;
  - every leverage-changing call ends with a post-hoc `MIN_HEALTH_FACTOR_WAD` check;
  - no price oracle — sizing is passed in by the caller.
- `src/factories/AaveV4LeverageStrategyFactory.sol`, mirroring
  `src/factories/AaveLeverageStrategyFactory.sol`. `STRATEGY_ID = keccak256("strategy.aave-v4-leverage.v1")`.
- A `config/*.json` and `script/DeployAaveV4LeverageStrategy.s.sol` mirroring the v3 pair.

**Tests** — `test/unit/aave-v4-leverage/`, with a `SetupAaveV4LeverageStrategy.sol` harness following
`test/unit/aave-leverage/SetupAaveLeverageStrategy.sol` (mock spoke/hub, `MockWETH`, mock debt
accounting, `MockSwapAdapter`, WETH liquidity seeded so flash loans and unwind swaps actually settle).
Cover the same matrix as the v3 leverage suite — build to target leverage, partial unwind, full
unwind, health-factor floor trip, delegation granted lazily on first leveraged supply, pause/resume
gating, and a freshly-initialized strategy being paused — plus a forked
`test/integration/aave-v4-leverage.test.sol`.

**M2 acceptance:** all of the above green, contract under 24KB, and the health-factor and
capacity-ceiling claims in the NatSpec quoted from pool config rather than Aave params.

---

## Non-goals — do not build these

- Any change to `AaveStrategy`, `AaveVenueAdapter` or `AaveLeverageStrategy`.
- A venue-abstracted / generic leverage strategy.
- A v3 → v4 position migration path for existing users. The router's `rebalance` already moves a
  supply-only position between venues; leveraged migration is a separate, harder task.
- The rate-aware entry gate (separate task, both leverage strategies at once).
- On-chain rate comparison or automatic venue selection.
- Aave v4 on non-Ethereum networks.
- Mainnet deploy configs beyond what mirrors the existing scripts.

## Ask me before proceeding if

- Step 0 finds no v4 flash loan, no credit-delegation equivalent, or a callback/NFT interaction that
  `StrategyCallForwarder` cannot receive (constraint 4).
- The wstETH e-mode spoke is not live, or its caps are too conservative to make M2 worth building
  — report the caps and your recommendation.
- v4's position accounting is share-based in a way that makes `balanceOf` non-monotonic or requires a
  conversion call that could revert. `wstethOf` feeds pool-side bookkeeping; changing its behaviour is
  not a local decision.
- Supporting v4 requires any change to `ILendingVenueAdapter`, `IStrategy` or `LendingRouterStrategy`.
