# Task: implement `CompositeStrategy` — split one deposit across multiple child strategies

> **STATUS: ✅ DONE — both milestones implemented, green, committed and pushed.**
> - **Milestone 1 (synchronous children)** — commit `5f3c247`. `CompositeStrategy` + `ICompositeChild`
>   + `CompositeStrategyFactory`, composing `AaveStrategy` + `LendingRouterStrategy`. Unit suite
>   `test/unit/composite/` (19 tests), fork integration test `test/integration/composite.test.sol`,
>   deploy script `script/DeployCompositeStrategyFactory.s.sol`, runbook `docs/composite-deploy.md`.
> - **Milestone 2 (async/epoch children)** — commit `a868e6c`. `SymbioticStrategy` implements
>   `ICompositeChild`; `test/unit/composite/CompositeAsync.test.sol` (7 tests) proves partial
>   settlement (sync leg settles immediately, epoch leg after its vault epoch). The M1
>   `finalizeRequestExit` already carried the partial-settlement state machine, so M2 was additive.
> - Composite 26/26 green, `AaveStrategy`/`LendingRouterStrategy`/`SymbioticStrategy` suites unaffected,
>   `forge build` + `forge fmt --check` clean, `CompositeStrategy` runtime 18,688 bytes (<24KB).
> - Notable deviations from this spec (all deliberate): `ICompositeChild` is a **separate** interface
>   rather than an extension of `IStrategy` (7 implementers now); constraint 7 resolved by routing all
>   `depositETH` through the composite (children ship allowlist-disabled); child resume is idempotent
>   because `AaveStrategy`/`SymbioticStrategy` ship unpaused.

Implement a strategy for this repo that owns **no venue integration of its own** and instead splits a
user's supply across N child strategies by configured weight, fanning exits back out. `IStrategy` in,
`IStrategy` out — the composite pattern.

Read `CLAUDE.md` first (it loads automatically). Background research, optional but useful:
`docs/strategy-proposals/06-composite-router.md`.

**Prerequisite:** at least two child strategies must exist. `AaveStrategy` is live; the natural second
child is `LendingRouterStrategy` or `SymbioticStrategy`. If only `AaveStrategy` exists, say so and
stop.

## Why this exists

`Factory.createPoolStart` takes exactly one `strategyFactory`, and `createPoolFinish` deploys exactly
one strategy proxy and allowlists it (`Factory.sol:619-630`). **One pool = one strategy.** Offering a
diversified product today means deploying several pools (fragmenting stv liquidity, multiplying
vaults, validators and timelocks) or writing a bespoke multi-venue contract every time the allocation
changes. This lifts that limit without touching `Factory` — from the factory's point of view the
composite is just another `IStrategyFactory`.

## Custody model — the decision everything depends on

- `DECIDED:` **Option (b): the composite is "the user" from each child's perspective.** The
  composite's per-user forwarder (`forwarder_C`) calls `child.supply(...)`, so each child sees a
  normal `_msgSender()` and keys its own forwarder on `forwarder_C`.

```
user
 └─ CompositeStrategy ── forwarder_C
     ├─ child A -> forwarder_A (owned by child A, keyed on forwarder_C)
     └─ child B -> forwarder_B (owned by child B, keyed on forwarder_C)
```

  **Why (b):** it composes `AaveStrategy`, `MellowStrategy` and `GGVStrategy` *exactly as they are
  today* — no modification, no re-audit. The alternative (passing the real user through) would require
  adding `supplyFor(user, ...)` plus a trusted-caller role to `IStrategy` and **every**
  implementation. Cost of (b): a two-level forwarder chain, and child positions keyed on an address
  only the composite can map back to a user.

**Minting capacity under fragmentation is fine — already verified, do not re-investigate.**
Capacity is computed per account (`StvStETHPool.sol:285`) but
`calcStethSharesToMintForAssets` is `mulDiv(assets, BP - reserveRatioBP, BP)`
(`StvStETHPool.sol:396`) — strictly linear, no floors or thresholds. Splitting `E` across N forwarders
yields the same total capacity as holding `E` in one, up to per-forwarder rounding-down dust. Add a
test bounding that dust; it is not a design constraint.

## Other decisions already made

- `DECIDED:` **Milestone 1 is congruent, synchronous children only** (`AaveStrategy` +
  `LendingRouterStrategy`). This version is independently shippable: aggregation is provable and there
  is no partial-settlement machinery. Milestone 2 adds async/epoch children and the settlement state
  machine. **Do not start milestone 2 until milestone 1 is green.** — ✅ **DONE:** M1 shipped green at
  `5f3c247`, M2 (added `SymbioticStrategy` as an epoch child) shipped green at `a868e6c`.
- `DECIDED:` **Rebalance new flow only.** Do not move existing positions between children. Moving
  value from an epoch-bounded child to a synchronous one is not atomic — exit, wait, then supply, with
  funds idle and weights wrong in between. Weight drift between children is accepted and documented.
- `DECIDED:` **`perChildParams` is caller-supplied, one blob per enabled child.** Children have
  incompatible param encodings (`MellowStrategy` needs a merkle proof and an `isSync` flag,
  `GGVStrategy` needs `minimumMint`, `AaveStrategy` needs nothing). The composite stays agnostic and
  passes blobs through. Do not try to synthesise them.
- `DECIDED:` **The composite factory deploys its own children.** Children need `POOL` at construction,
  and the pool address only exists inside `createPoolFinish`. So `CompositeStrategyFactory` holds child
  *factory* addresses as immutables and calls their `deploy(pool, ...)` from within its own `deploy` —
  it cannot accept pre-built child addresses. This is the one place this task touches the two-phase
  deployment's assumptions; be deliberate.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/composite/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2.

## Architectural constraints — these cause real bugs if missed

1. Deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. Constructor must call `_disableInitializers()`.
2. **Use ERC-7201 namespaced storage** — follow `src/strategy/AaveLeverageStrategy.sol:139`.
   `AaveStrategy.sol:75-76` uses plain slots behind a proxy; a latent upgrade hazard, **do not copy
   it**.
3. **The strategy ships PAUSED.** Constructor calls `_pauseFeature(SUPPLY_FEATURE)`, and `Factory`
   grants only `DEFAULT_ADMIN_ROLE` and `SUPPLY_PAUSE_ROLE` — **`SUPPLY_RESUME_ROLE` is never granted
   by anything in `src/`.** This applies to the composite **and to every child**, which are also
   deployed paused. The deploy script must resume all of them.
4. **A paused or broken child must not block exits from other children.** Fan-out must allow per-child
   partial exits, with a `skipChild` escape hatch for the admin.
5. **`wstethOf` can decrease** if a child can lose principal (e.g. `SymbioticStrategy` under slashing).
   Do not add caching, snapshotting, or "max seen" logic that assumes monotonic growth.
6. **Composite exit latency is the max over its children.** Mixing a synchronous child with an
   epoch-bounded one makes the whole product epoch-bounded. Document this; do not paper over it.
7. Only the composite proxy is allowlisted on the pool (`Factory.sol:629`), and `_checkAllowList`
   guards only `_deposit` (`AllowList.sol:86`). **Check carefully whether child strategies calling
   `depositETH` need allowlisting** — in the existing single-strategy design the strategy itself calls
   `depositETH`, so under composition the *child* would be the caller and is not allowlisted. Resolve
   this explicitly: either route all `depositETH` calls through the composite, or allowlist children.
   Flag your choice.
8. Watch the 24KB contract size limit.

## Scope — build this

**Interfaces** — extend `src/interfaces/IStrategy.sol` with the view surface the composite needs:
```solidity
enum ExitModel { Sync, Async, Epoch, Maturity }
function exitModel() external view returns (ExitModel);
function previewRedeemWsteth(address user) external view returns (uint256);
function isClaimable(bytes32 requestId) external view returns (bool);
```
Add these to the three existing strategies — one line each, and useful to front-ends regardless.

**Contracts:**
- `src/strategy/CompositeStrategy.sol` — implements `IStrategy`, inherits `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`. Immutables: `POOL`, `WSTETH`.
  - Namespaced storage: `Child { address strategy; uint16 weightBps; bool enabled; }`,
    `Child[] children`, `mapping(bytes32 => ChildRequest[]) subRequests`,
    `ChildRequest { uint8 childIndex; bytes32 childRequestId; bool settled; }`.
  - Roles: `SUPPLY_PAUSE_ROLE` / `SUPPLY_RESUME_ROLE`, plus `ALLOCATION_MANAGER_ROLE` (timelock).
  - **Invariant asserted on every weight change: enabled weights sum to `10_000`.**
- `src/factories/CompositeStrategyFactory.sol` —
  `STRATEGY_ID = keccak256("strategy.composite.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled, address[] childFactories, uint16[] weightsBps)`.

**Key signatures:**
```solidity
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
  // params: abi.encode(bytes[] perChildParams), one per enabled child
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 compositeRequestId);
  // splits pro-rata across children by current value; records ChildRequest[]
finalizeRequestExit(bytes32 compositeRequestId);
  // settles every ready child sub-request; reverts only if none are ready; idempotent per child
settlementStatusOf(bytes32 id) view returns (uint256 settled, uint256 total);
wstethOf(address user) view returns (uint256);   // sum over children
childCount() / childAt(uint256) / weightsOf() views;
setWeights(uint16[] w);                          // ALLOCATION_MANAGER_ROLE
setChildEnabled(uint8 index, bool enabled);      // ALLOCATION_MANAGER_ROLE
```

**Disabling a child must block new supply into it but must never block exits from it.**

## Tests required

`test/unit/composite/`, composing two real child strategies against existing mocks. Cover:

- weight-sum invariant enforced on every change
- pro-rata split correctness with **unequal child accrual**
- **partial settlement: one child ready, one not** — `finalizeRequestExit` settles the ready one and
  does not revert (milestone 2)
- disabled child: no new supply, but exit still works
- **paused child does not block other children's exits** (constraint 4)
- `perChildParams` length mismatch reverts clearly
- nested forwarder ownership: assert **only** the composite's forwarder can drive child positions
- **fragmentation rounding dust is bounded** (per the capacity note above)
- `wstethOf` non-monotonicity tolerated (constraint 5)
- full round trip: supply → accrue → partial exit → full exit
- pause gating, and that a freshly-initialized composite *and its children* are paused

Plus `test/integration/composite.test.sol` with two live children on a forked chain.

## Acceptance criteria — all met ✅

- [x] Milestone 1 (sync children only) independently green and committed before milestone 2 starts.
  (M1 `5f3c247`, then M2 `a868e6c`.)
- [x] `forge build` clean, `forge fmt --check` clean.
- [x] `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/composite/*'` all green (26 tests).
- [x] Contract under 24KB (`CompositeStrategy` runtime 18,688 bytes).
- [x] Constraint 7 (child allowlisting) explicitly resolved (route all `depositETH` through the
  composite; children ship allowlist-disabled), documented in the `CompositeStrategy` header.
- [x] Deploy README (`docs/composite-deploy.md`) documents max-over-children exit latency, accepted
  weight drift, and the idempotent multi-step unpause sequence for the composite plus every child.

## Non-goals — do not build these

- Rebalancing existing positions between children.
- Automatic weight optimisation, or any on-chain yield comparison.
- Oracle-dependent children. All current children are oracle-free; keep the composite that way.
- New child strategies. This task composes existing ones.
- Per-strategy minting caps (a `StvStETHPool` change, scoped separately).
- Mainnet deploy configs.

## Ask me before proceeding if

- Constraint 7 turns out to require changing `Factory` or the pool's allowlist semantics.
- The composite-factory-deploys-children pattern conflicts with `createPoolStart` /
  `createPoolFinish`'s commitment-hash validation — that machinery is sensitive and I want to review
  any change to it.
- Milestone 1 gas costs make small deposits obviously uneconomic; report the numbers.
