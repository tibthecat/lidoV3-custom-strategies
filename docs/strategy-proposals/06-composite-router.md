# 06 — Composite Meta-Strategy (`CompositeStrategy`)

**Congruent:** inherited from children · **Exit:** delegated/fan-out · **Oracle:** inherited ·
**Risk:** medium (mostly aggregation risk) · **Effort:** M (1–3 wks)

> *Renumbered from 08 after the Ethena and RWA proposals were removed. Content revised: the
> minting-capacity concern raised in the first draft has since been checked against the pool source
> and is resolved — see §Custody.*

---

## Description

A single `IStrategy` implementation that owns **no venue integration of its own** and instead splits
a user's supply across N child strategies by configured weight, fanning exits back out. It is
`IStrategy` in and `IStrategy` out — the composite pattern.

The motivation is a structural limit in the current architecture: `Factory.createPoolStart` takes
exactly one `strategyFactory`, and `createPoolFinish` deploys exactly one strategy proxy and
allowlists it ([`Factory.sol:619-630`](../../src/Factory.sol#L619)). **One pool = one strategy.** So
offering a diversified product today means either deploying several pools (fragmenting stv liquidity,
multiplying vaults, validators and timelocks) or writing a new bespoke multi-venue contract every
time the allocation changes.

This also mirrors where the market has landed. The Lido stRATEGY vault's whole value proposition is
allocation across Aave, Spark, Ethena and Fluid with automated rebalancing — a *portfolio*, not a
venue. GG Vault is pitched as one-click access to blue-chip strategies. Curated multi-strategy vaults
are the dominant 2026 product shape. This proposal is how this repo expresses that shape without
abandoning its per-user isolation model.

This is genuinely different from [02](02-lending-router.md): that one routes between *homogeneous,
congruent lending venues* behind one adapter interface and one accounting model. This one composes
*heterogeneous strategies* with different exit models (sync vs async vs epoch), different congruence,
and different oracle needs. The hard part is the aggregation semantics, not the plumbing.

## Custody: nested forwarders

Child strategies each maintain their own `StrategyCallForwarderRegistry`. Since salts are
`keccak256(chainid, STRATEGY_ID, address(this), user)` and each child has a distinct `STRATEGY_ID`
and address, the arrangement is:

```
user
 └─ CompositeStrategy ── forwarder_C (the composite's per-user forwarder)
     ├─ child A (LendingRouterStrategy)   -> forwarder_A, owned by child A, keyed on forwarder_C
     └─ child B (SymbioticStrategy)       -> forwarder_B, owned by child B, keyed on forwarder_C
```

The central design decision is **who the child strategies see as "the user"**:

- **(a) Composite passes the real user through.** Children key forwarders on the real user address,
  so child positions stay independently inspectable and recoverable per user. But children must
  accept calls made *on behalf of* a user, which today they don't — every child uses `_msgSender()`
  as the user, so the composite would appear as the user. Requires adding `supplyFor(user, ...)`
  plus a trusted-caller role to `IStrategy` **and every implementation**, i.e. re-auditing all of them.
- **(b) Composite is the user, from each child's perspective.** Children key forwarders on
  `forwarder_C`. Requires **no changes to existing strategies** — `forwarder_C` calls
  `child.supply(...)` and the child sees a normal `_msgSender()`. Cost is a two-level forwarder
  chain and that child positions are keyed on an address only the composite can map back to a user.

**Recommend (b)** — it composes `AaveStrategy`, `MellowStrategy` and `GGVStrategy` *exactly as they
are today*, with no modification and no re-audit.

### Minting capacity under fragmentation — checked, and it's fine

The first draft flagged a worry that fragmenting a user's stv across N child forwarders might reduce
their total minting capacity, since capacity is computed **per account**
([`StvStETHPool.sol:285`](../../src/StvStETHPool.sol#L285) —
`assetsOf(_account)` minus `mintedStethSharesOf(_account)`). Checked against the source: capacity is
strictly **linear** in assets —

```solidity
maxStethToMint = mulDiv(_assets, TOTAL_BASIS_POINTS - poolReserveRatioBP(), TOTAL_BASIS_POINTS)
```

([`StvStETHPool.sol:396`](../../src/StvStETHPool.sol#L396)) — with no per-account floor, threshold or
minimum. So splitting `E` across N forwarders yields the same total capacity as holding `E` in one,
up to per-forwarder rounding-down dust. **Fragmentation is capacity-neutral**, and option (b) is safe
on this axis. The only residual is rounding dust, which is bounded by N wei-scale truncations and
worth a test but not a design constraint.

## Advantages

- **Lifts the one-strategy-per-pool limit without touching `Factory`.** From the factory's point of
  view the composite is just another `IStrategyFactory`; `derivePoolType` keys off
  `strategyFactory != address(0)` only. No changes to the two-phase deployment, the commitment hash,
  or the role grants — meaningful de-risking, given how sensitive that machinery is.
- **Diversification is the point.** The surviving proposals were chosen for different yield sources:
  lending spread ([02](02-lending-router.md)), collateral/restaking premium
  ([05](05-symbiotic-restaking.md)), fixed term ([03](03-pendle-fixed-rate.md)), trading fees
  ([04](04-curve-lp.md)). A composite is what turns that variety into a product rather than a menu.
- **Reuses audited children as-is** under option (b). The composite adds aggregation logic only and
  holds no venue-specific code or risk — a small, reviewable surface for a large product gain.
- **Allocation changes become a config change, not a deployment.** Reweighting through the timelock
  beats deploying a new pool, migrating stv, and re-onboarding an allowlist.
- **Natural home for shared concerns.** Aggregate exposure limits and a portfolio-level
  `previewRedeemWsteth` belong at this layer rather than duplicated per child.
- Good architectural fit: the codebase already uses this shape twice (`ISwapAdapter`,
  `IStrategyFactory`) — pluggable interface, thin concrete implementations, wired per environment.

## Disadvantages

- **Heterogeneous exit semantics is the real difficulty, and it isn't small.**
  `requestExitByWsteth(wsteth)` must fan out to children whose exits are synchronous
  ([02](02-lending-router.md), [04](04-curve-lp.md)), epoch-bounded
  ([05](05-symbiotic-restaking.md)) and maturity-bounded ([03](03-pendle-fixed-rate.md)). A composite
  request completes only when the *slowest* child settles, so `finalizeRequestExit` needs partial
  settlement, per-child sub-request tracking, and the honest consequence that **a composite's exit
  latency is the max over its children**.
- **`wstethOf()` inherits the weakest child's valuation quality.** All four surviving children are
  oracle-free, so a composite over them stays oracle-free — that's a direct benefit of having cut
  the two oracle-dependent proposals. Adding any non-congruent, oracle-dependent child later would
  forfeit it for the whole composite.
- **`wstethOf()` inherits non-monotonicity too.** [05](05-symbiotic-restaking.md) can lose principal
  to slashing, so a composite including it has a `wstethOf` that can decrease. Aggregation logic must
  not assume monotonic growth.
- **Gas multiplies.** A supply touching three children is ~three supplies plus forwarder overhead,
  with an extra hop per call under option (b). Combined with no netting (overview §2.3.2), small
  deposits become uneconomic.
- **Rebalancing between children is much harder than [02]'s.** Moving value from an epoch-bounded
  child to a synchronous one is not atomic — exit, wait, then supply, with funds idle and weights
  wrong in between. v1 should rebalance **new flow only** and let existing positions drift.
- **Weight drift.** Children accrue at different rates, so actual weights diverge from targets
  continuously. Enforcing targets requires the non-atomic rebalance above; not enforcing means the
  advertised allocation is aspirational.
- **Aggregate failure coupling.** A paused or broken child can block composite exits for users who
  also hold other children, unless fan-out explicitly allows per-child partial exits. Needs a
  `skipChild` escape hatch.
- Under option (b), recovering a child position if the composite were retired depends on the
  composite's forwarder still functioning — a real, if remote, contract-level key-person risk.

## Implementation plan

**Interfaces** — extend `IStrategy` with the view surface the composite needs:
`previewRedeemWsteth(address)`, `isClaimable(bytes32)`, and `exitModel()` returning an enum
(`Sync | Async | Epoch | Maturity`). That's a one-line-per-strategy addition to the three existing
strategies and is useful to front-ends regardless — worth doing independently of this proposal.

**New contracts:**
- `src/strategy/CompositeStrategy.sol` — `IStrategy`, `AllowList`, `FeaturePausable`,
  `StrategyCallForwarderRegistry`. Immutables: `POOL`, `WSTETH`.
  - Storage (ERC-7201 namespaced, per `AaveLeverageStrategy`): `Child { address strategy; uint16
    weightBps; bool enabled; }`, `Child[] children`, `mapping(bytes32 => ChildRequest[]) subRequests`,
    `ChildRequest { uint8 childIndex; bytes32 childRequestId; bool settled; }`.
  - Roles: `SUPPLY_PAUSE_ROLE`/`SUPPLY_RESUME_ROLE`, plus `ALLOCATION_MANAGER_ROLE` (timelock) for
    weights and child enable/disable.
  - Invariant asserted on every weight change: enabled weights sum to `10_000`.
- `src/factories/CompositeStrategyFactory.sol` — `STRATEGY_ID = keccak256("strategy.composite.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled, address[] childFactories, uint16[] weightsBps)`.
  **Ordering problem:** children are strategies needing `POOL` at construction, and the pool address
  only exists inside `createPoolFinish`. So the composite factory must hold child *factory* addresses
  as immutables and call their `deploy(pool, ...)` from within its own `deploy` — it cannot accept
  pre-built child addresses. This is the one place the proposal touches the two-phase deployment's
  assumptions; design it deliberately.

**Key signatures:**
```
supply(address referral, uint256 wstethToMint, bytes params) payable
  // params: abi.encode(bytes[] perChildParams) — children have incompatible param encodings,
  // so the composite cannot synthesise these; caller supplies one blob per enabled child
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 compositeRequestId)
  // splits pro-rata across children by current value, records ChildRequest[]
finalizeRequestExit(bytes32 compositeRequestId)
  // settles every ready child sub-request; reverts only if none are; idempotent per child
settlementStatusOf(bytes32) view returns (uint256 settled, uint256 total)
wstethOf(address user) view          // sum over children
childCount() / childAt(uint256) / weightsOf() views
setWeights(uint16[] w) / setChildEnabled(uint8 i, bool)   // ALLOCATION_MANAGER_ROLE
```
The `perChildParams` fan-in is unavoidable — `MellowStrategy` needs a merkle proof and an `isSync`
flag, `GGVStrategy` needs `minimumMint`, `AaveStrategy` needs nothing. The composite stays agnostic
and passes blobs through.

**Steps:**
1. Settle the custody model (open question 1). Everything else depends on it. Recommend (b).
2. Add `exitModel()` + `previewRedeemWsteth()` to the three existing strategies — small,
   independently useful, and it forces the exit-model classification to be explicit.
3. Implement the composite over **congruent, synchronous children only** (`AaveStrategy` +
   [02](02-lending-router.md)) as a first milestone. This version is worth shipping on its own: the
   aggregation logic is provable and there's no partial-settlement machinery yet.
4. Add async/epoch children and the partial-settlement state machine as a second milestone.
5. Weight management + new-flow-only rebalancing. Defer position rebalancing.
6. Tests — `test/unit/composite/`: weight-sum invariant, pro-rata split with unequal child accrual,
   **partial settlement where one child is ready and one is not**, disabled-child exit still
   possible, paused child does not block others' exits, `perChildParams` length mismatch, nested
   forwarder ownership (only the composite's forwarder can drive child positions), **fragmentation
   rounding dust bounded** (per §Custody), and a full round trip over two real children against
   mocks. Integration: two live children on a forked chain.
7. Deploy scripts + config. The JSON schema here is more complex than existing strategies (nested
   child factory addresses + weights) — design it before the Solidity.

## Open questions

1. **Custody model (a) or (b)?** Recommend (b) — composes today's audited strategies with zero
   modification. (a) is cleaner long-term but requires re-auditing every existing strategy. This is
   the one decision that can't be deferred.
2. **Which children for v1?** Recommend `AaveStrategy`/[02](02-lending-router.md) +
   [05](05-symbiotic-restaking.md) — both congruent and oracle-free, with genuinely different yield
   sources (noting §Disadvantages: Symbiotic V2 would dilute that difference, which is a further
   argument for targeting V1 there).
3. **Is max-over-children exit latency acceptable as a product?** If not, the composite must be
   restricted to children sharing an exit model, which narrows its usefulness considerably. More a
   product question than a technical one.
4. **Per-strategy minting caps** were independently requested by [03](03-pendle-fixed-rate.md) Q3 and
   [05](05-symbiotic-restaking.md) Q4. Aggregate exposure limits fit naturally here, but caps against
   the *pool's* capacity really belong in `StvStETHPool`. Scope once as a shared prerequisite rather
   than three times — see [00 §6](00-overview.md).
