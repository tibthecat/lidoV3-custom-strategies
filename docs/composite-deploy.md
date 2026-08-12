# Deploying `CompositeStrategy`

This walks through deploying the composite meta-strategy (proposal 06, Milestone 1): pointing a
`CompositeStrategyFactory` at the pool through the main `Factory`, and — the steps that are easy to
forget — **encoding the child config** and **bringing the composite AND every child out of the
shipped-paused state.**

Run everything under WSL Foundry on Windows (see [README.md](../README.md#prerequisites)).

## What the composite is

`CompositeStrategy` owns no venue integration of its own. It splits a user's supply across N child
strategies by configured weight and fans exits back out — `IStrategy` in, `IStrategy` out. From the
main `Factory`'s point of view it is just another `IStrategyFactory`, so it lifts the
one-strategy-per-pool limit without any change to `Factory`, the two-phase commitment hash, or the
role grants.

Children can be **synchronous** (`AaveStrategy`, `LendingRouterStrategy` — the exit settles inside
`requestExitByWsteth`) or **asynchronous / epoch-bounded** (`SymbioticStrategy` — the exit is queued
into a vault epoch and only claimable once it elapses). `finalizeRequestExit` runs a partial-settlement
state machine: it settles whichever child sub-requests are claimable now and leaves the rest for a
later call, so an exit spanning a sync and an epoch child settles the sync leg immediately and the
epoch leg once its epoch matures. `settlementStatusOf(id)` returns `(settled, total)` sub-requests.

## `strategyDeployBytes` encoding

`CompositeStrategyFactory.deploy(pool, deployBytes)` decodes:

```solidity
abi.encode(
    bool      allowListEnabled,   // the COMPOSITE's allowlist (the single user-facing gate)
    address[] childFactories,     // one IStrategyFactory per child (<= 8)
    uint16[]  weightsBps,         // seed weights, MUST sum to 10_000
    bytes[]   childDeployBytes    // per-child deployBytes forwarded to childFactory.deploy(pool, ...)
)
```

The factory deploys each child *implementation* for this pool (`childFactory.deploy(pool,
childDeployBytes[i])`), because children need the `POOL` address at construction and it only exists at
`createPoolFinish` time. It hands those impls to the `CompositeStrategy` constructor;
`CompositeStrategy.initialize` (run by the `OssifiableProxy` that `Factory` wraps the composite in)
wraps each child impl in its own `OssifiableProxy` (proxy-admin = the pool timelock) and initializes
it with `(timelock, emergencyCommittee)`.

Example for `AaveStrategy` + `LendingRouterStrategy` (single Aave venue), 50/50:

```solidity
address[] childFactories = [aaveStrategyFactory, lendingRouterStrategyFactory];
uint16[]  weightsBps     = [5_000, 5_000];
bytes[]   childDeployBytes = [
    abi.encode(false),                          // AaveStrategy: allowlist disabled
    abi.encode(false, aaveVenueAdapters, 0)     // LendingRouterStrategy: allowlist off, default venue 0
];
bytes deployBytes = abi.encode(false, childFactories, weightsBps, childDeployBytes);
```

### ⚠️ Children MUST be deployed with their own allowlist disabled (constraint 7)

`StvPool._deposit` allowlist-checks `msg.sender`. Only the **composite** proxy is allowlisted by
`Factory.createPoolFinish` — the children are not. The composite therefore performs the `depositETH`
leg itself (it is the allowlisted caller) and calls each child's `supply(...)` with `msg.value == 0`;
children only mint (`mintWsteth`, which is not allowlist-gated) and supply into their venue. For that
to work, `forwarder_C` (the composite's per-user forwarder, which each child sees as its caller) must
not be rejected by a child's own allowlist — so **every child's `allowListEnabled` must be `false`**
in `childDeployBytes`. The composite is the single allowlist gate. Misconfiguring this surfaces
immediately as a reverting supply in smoke testing.

## 1. Deploy the factory

```bash
POOL_FACTORY_DEPLOYMENT_JSON=deployments/pool-factory-hoodi.json \
  forge script script/DeployCompositeStrategyFactory.s.sol --rpc-url "$RPC_URL" --broadcast
```

This records `compositeStrategyFactory` into the pool-factory deployment JSON, carrying forward the
child factories it composes (`aaveStrategyFactory`, `lendingRouterStrategyFactory`, …), which must
already be deployed.

## 2. Deploy the pool

Point `Factory.createPoolStart` / `createPoolFinish` at `compositeStrategyFactory` with the
`strategyDeployBytes` above (see [README.md](../README.md#deployment) for the two-phase flow). The
composite is allowlisted on the pool automatically; the children are not, by design.

## 3. 🚨 Multi-step unpause (composite + every child)

The composite ships **paused**, and so do its children — with one wrinkle:

| Contract | Ships paused? | Reason |
|----------|---------------|--------|
| `CompositeStrategy` | **yes** | `initialize` re-pauses `SUPPLY_FEATURE` on the proxy |
| `LendingRouterStrategy` child | **yes** | same — re-pauses in `initialize` |
| `AaveStrategy` child | **no** | its constructor `_pauseFeature` never reaches the proxy, and `initialize` does not re-pause |
| `SymbioticStrategy` child | **no** | same as `AaveStrategy` — ships unpaused |

Nothing in `src/` grants `SUPPLY_RESUME_ROLE`. The pool timelock is `DEFAULT_ADMIN_ROLE` on the
composite **and** on every child, so for each still-paused contract it must grant `SUPPLY_RESUME_ROLE`
to a resumer and call `resumeSupply()`.

**The resume step MUST be idempotent — resume only what is actually paused** — because the
`AaveStrategy` child is already unpaused and calling `resumeSupply()` on it reverts
(`FeaturePauseExpected`). Read each contract's `isFeaturePaused(SUPPLY_FEATURE())` first. Child
addresses are enumerable via `composite.childCount()` / `composite.childAt(i)`.

Until this is done, every `supply` reverts with `SupplyFailed`.

## Operating notes (bake these into the product spec, not just the code)

- **Exit latency is the max over children.** A composite is only fully exited once its slowest child
  settles. A composite of synchronous children only (e.g. Aave + LendingRouter) exits in one
  transaction. Including an epoch-bounded child (e.g. Symbiotic) makes the whole product epoch-bounded:
  `finalizeRequestExit` settles the sync legs immediately and must be called again after the epoch
  elapses to settle the epoch leg. `settlementStatusOf(id)` and `ICompositeChild.isClaimable` /
  `claimableAt` let a front-end track and time the second finalize. This is a product decision (what
  exit UX you advertise), not just a code path.
- **Weight drift is accepted.** Children accrue at different rates, so realized weights diverge from
  the configured targets continuously. `setWeights` (`ALLOCATION_MANAGER_ROLE`, the timelock)
  reweights **new flow only** — existing positions are never moved between children (that is not
  atomic across heterogeneous exit models). The advertised allocation is therefore a target for
  incoming deposits, not an enforced invariant on the standing book.
- **Enabled weights always sum to 10 000.** To disable a weighted child, zero its weight via
  `setWeights` first, then `setChildEnabled(i, false)`. Disabling blocks new supply into a child but
  never blocks exits, burns, or withdrawals from it.
- **A paused or broken child never blocks the others.** Exit and finalize fan out best-effort
  (per-child try/catch); `skipChildRequest(compositeRequestId, i)` (`ALLOCATION_MANAGER_ROLE`) is the
  escape hatch to mark a permanently stuck sub-request settled without calling the child.
- **`wstethOf` can decrease.** It sums live child balances with no caching. Do not build monitoring
  that assumes monotonic growth.
