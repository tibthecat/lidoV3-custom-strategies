# 02 — Multi-Venue Lending Router (`LendingRouterStrategy`)

**Congruent:** yes · **Exit:** synchronous · **Oracle:** none · **Risk:** low · **Effort:** M (1–3 wks)

---

## Description

Generalise `AaveStrategy` from "supply wstETH to Aave" to "supply wstETH to whichever of N
whitelisted lending venues currently pays best". This is the mainstream Lido V3 product shape: the
Lido **stRATEGY** vault (~$70M, on the Mellow Core Vault stack) does exactly this, allocating
ETH/wstETH across **Aave, Spark, Ethena and Fluid** with automated allocation, monitoring and
rebalancing, for a 1% management + 10% performance fee.

The design keeps the codebase's existing philosophy — no on-chain rate comparison, no oracle. The
contract does not *decide* where to go; it enforces that funds only ever sit in an
admin-whitelisted venue, and exposes a `rebalance` entry point that an off-chain keeper (or the user)
calls with an explicit source and destination. On-chain we get the safety rails; off-chain we get
the rate intelligence.

Venue adapters follow the `ISwapAdapter` precedent already in the repo: a minimal, venue-agnostic
interface with one thin concrete adapter per protocol, deployed and wired per environment.

```
interface ILendingVenueAdapter {
    function asset() external view returns (address);           // must be WSTETH
    function positionToken() external view returns (address);   // aToken / eToken / fToken / share
    function supplyCalls(uint256 amount, address holder) external view returns (Call[] memory);
    function withdrawCalls(uint256 amount, address holder) external view returns (Call[] memory);
    function balanceOf(address holder) external view returns (uint256 wsteth);
}
```
The adapter returns *calldata* for the forwarder to execute (rather than executing itself), so
custody never leaves the per-user `StrategyCallForwarder` and the strategy stays the only privileged
caller — consistent with how `AaveStrategy` composes `fwd.doCall` sequences today.

Initial adapters: Aave v3 (port `AaveStrategy`'s three-call sequence verbatim), Morpho Blue (supply
to a vault or market), Euler v2, Fluid, Spark.

## Advantages

- **Strictly dominates supply-only Aave.** Same risk class, same congruent wstETH-in/wstETH-out
  shape, same synchronous exit — but never stuck on a venue whose rate has gone stale. There is no
  scenario where a user is worse off than in `AaveStrategy`, modulo rebalance gas.
- **Lowest-risk item in this document.** No leverage, no swaps, no oracle, no basis risk against the
  pool's stETH-share debt. The failure modes are the venues' own solvency, which the user is already
  accepting with `AaveStrategy`.
- **Directly reuses proven code.** `AaveStrategy` is ~313 lines and most of it (views,
  `burnWsteth`, `requestWithdrawalFromPool`, exit bookkeeping) transfers unchanged. The Aave adapter
  is a mechanical extraction of its existing call sequence.
- **Extensible without redeploying the strategy.** New venue = new adapter + one admin
  `addVenue` call through the timelock. That's a meaningfully better operational story than
  redeploying a pool per venue.
- **Defensive value.** If a venue is exploited, frozen, or has its caps cut, the admin can
  `removeVenue` (blocking new supply) and the keeper can migrate existing positions out — something
  `AaveStrategy` cannot do at all today.
- Good first strategy to build after `AaveStrategy`: it exercises the adapter pattern that
  [08](06-composite-router.md) later reuses.

## Disadvantages

- **Rebalancing is per-user, and cannot be netted** (overview §2.3.2). Moving 500 users from Aave to
  Euler is 500 withdraw+supply pairs. For small positions the gas can exceed the rate improvement,
  so the keeper needs a profitability threshold, and the strategy needs to tolerate a partially
  migrated user set (different users on different venues simultaneously). That's the main added
  complexity versus `AaveStrategy`.
- **Who pays for rebalance gas?** If the operator pays, it's an ongoing cost centre. If the user
  pays, most users will never rebalance and the strategy degrades to whatever venue they entered on.
  Needs a product decision (see open question 2).
- **Multi-venue = union of smart-contract risk.** Five venues whitelisted means five audit surfaces
  the user is implicitly exposed to over time, even if only in one at a time.
- **Trusted keeper.** A malicious/compromised keeper can't steal (destinations are whitelisted and
  funds stay in the forwarder) but *can* grief: repeatedly rebalancing to burn gas, or parking users
  on the worst whitelisted venue. Needs rate-limiting and a `REBALANCE_ROLE`.
- **Exit is slightly more complex than Aave's.** `requestExitByWsteth` must know which venue(s) the
  user is in and may need to draw from more than one.
- Adapters are per-environment: Hoodi has none of these protocols, so integration testing needs
  mocks for each (extending the existing `DeployAaveMock.s.sol` approach).

## Implementation plan

**New interfaces** — `src/interfaces/lending/`:
- `ILendingVenueAdapter.sol` (above) and a shared `Call { address target; bytes data; }` struct.
- Per-venue interfaces under `src/interfaces/{morpho,euler,fluid}/` as needed.

**New contracts:**
- `src/strategy/LendingRouterStrategy.sol` — `IStrategy`, `AllowList`, `FeaturePausable`,
  `StrategyCallForwarderRegistry`.
  - Storage (ERC-7201 namespaced, following `AaveLeverageStrategy`'s example):
    `mapping(uint16 venueId => address adapter)`, `venueEnabled`, `defaultVenueId`,
    `mapping(address user => uint16[] activeVenues)` (or a bitmap — cheaper, capped at 256 venues),
    plus the `ExitRequest` mapping copied from `AaveStrategy`.
  - Roles: `SUPPLY_PAUSE_ROLE`/`SUPPLY_RESUME_ROLE` as today, plus `VENUE_MANAGER_ROLE` (timelock)
    and `REBALANCE_ROLE` (keeper).
- `src/strategy/adapters/AaveVenueAdapter.sol`, `MorphoVenueAdapter.sol`,
  `EulerVenueAdapter.sol`, `FluidVenueAdapter.sol` — stateless, immutable, no storage.
- `src/factories/LendingRouterStrategyFactory.sol` — `STRATEGY_ID =
  keccak256("strategy.lending-router.v1")`; `deployBytes = abi.encode(bool allowListEnabled,
  address[] initialAdapters, uint16 defaultVenueId)`.

**Key signatures:**
```
supply(address referral, uint256 wstethToMint, bytes params)   // params: abi.encode(uint16 venueId)
rebalance(address user, uint16 fromVenue, uint16 toVenue, uint256 amount)  // REBALANCE_ROLE
rebalanceBatch(address[] users, uint16 from, uint16 to)                    // REBALANCE_ROLE
requestExitByWsteth(uint256 wsteth, bytes params)             // params: venue draw order
addVenue(uint16 id, address adapter) / setVenueEnabled(uint16 id, bool)    // VENUE_MANAGER_ROLE
wstethOf(address user)                                        // sum of adapter.balanceOf across venues
venueBalanceOf(address user, uint16 venueId)
```

**Steps:**
1. Extract `AaveStrategy`'s supply/withdraw call sequences into `AaveVenueAdapter` and prove the
   router reproduces `AaveStrategy`'s behaviour exactly — run the existing
   `test/integration/aave.test.sol` assertions against the router as a regression gate.
2. Add the venue registry + admin surface + `wstethOf` aggregation.
3. Add `rebalance` with a post-condition that total wstETH value did not decrease beyond a
   configurable tolerance (guards against adapter bugs and grief).
4. Add the second adapter (Morpho recommended — reuses interfaces from [01](01-morpho-leverage.md)).
5. Tests — `test/unit/lending-router/`: multi-venue supply, partial exit spanning venues, rebalance
   accounting, disabled-venue rejection, keeper grief limits, adapter-returns-bad-calldata handling.
   Integration: forked mainnet across two real venues; Hoodi with mocks.
6. Deploy scripts + configs, mirroring the Aave set.

## Open questions

1. **Which venues at launch?** Recommend Aave v3 + Morpho Blue only, then add Euler/Fluid/Spark once
   the adapter pattern has been through an audit. Do you have a target list?
2. **Rebalance gas payer** — operator-subsidised keeper, user-initiated, or a minimum deposit size
   that makes operator-paid rebalancing economic? This is the main product decision.
3. **One venue per user or many?** Many is more flexible (and needed if a single venue's supply cap
   binds); one is much simpler accounting. Recommend starting with many-allowed but keeper-enforced
   single-venue in practice.
4. Should `rebalance` be callable by the *user* for their own position without `REBALANCE_ROLE`?
   Seems clearly yes, and removes the grief concern for self-service users.
