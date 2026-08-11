# Deploying `LendingRouterStrategy`

This walks through deploying a multi-venue lending router: deploying the launch venue adapters
(Aave v3 + Morpho Blue), pointing a `LendingRouterStrategyFactory` at the pool through the main
`Factory`, and — the steps that are easy to forget — **seeding the venue registry** and **bringing
the strategy out of its shipped-paused state.**

Run everything under WSL Foundry on Windows (see [README.md](../README.md#prerequisites)).

## What is fixed where

`LendingRouterStrategy` reads no venue APYs on-chain: it only enforces that funds sit in an
admin-whitelisted venue, and exposes a `rebalance` entry point that a keeper (`REBALANCE_ROLE`) or the
user calls with an explicit source and destination. Rate intelligence stays off-chain.

Each venue is a stateless, immutable **adapter** (`ILendingVenueAdapter`) that returns `Call[]`
calldata the user's forwarder executes — custody never leaves the forwarder. Venue-specific config
(the Aave pool/aToken, the Morpho market tuple) is pinned on the **adapters**, not the strategy. The
strategy holds a `uint16 venueId => adapter` registry:

- Venue ids `0..len-1` are seeded from `initialAdapters` at deploy time (see step 3).
- More venues can be added later by the timelock via `addVenue(id, adapter)` (`VENUE_MANAGER_ROLE`)
  **without redeploying the strategy** — that is the whole point of the router.

The only per-pool constructor knob is `allowListEnabled` (the strategy's own allowlist).

## 1. (Testnets only) Deploy Mock fixtures

Hoodi has no real Aave or Morpho markets, so broadcast the mocks as standing fixtures:

```bash
NETWORK=hoodi WSTETH=0x... forge script script/DeployAaveMock.s.sol --rpc-url "$RPC_URL" --broadcast
NETWORK=hoodi forge script script/DeployMorphoMock.s.sol --rpc-url "$RPC_URL" --broadcast
```

These write `deployments/aave-mock-hoodi.json` (`pool`, `aToken`) and `deployments/morpho-mock-hoodi.json`
(`morpho`, `oracle`). For the Morpho venue the router supplies wstETH **as the loan token**, so no WETH
liquidity seeding is needed for the supply/withdraw path (unlike the leverage strategy).

## 2. Deploy the venue adapters

Point the adapters at the markets (real on mainnet, mocks on Hoodi). wstETH must be the Morpho market's
loan token — the `MorphoVenueAdapter` constructor reverts otherwise.

```bash
export WSTETH=0x...                        # wstETH (mainnet: 0x7f39...E2Ca0)
export AAVE_POOL=0x...                     # Aave v3 Pool  (or MockAavePool on Hoodi)
export A_TOKEN=0x...                       # aWSTETH        (or the mock's aToken)
export MORPHO=0x...                        # Morpho Blue singleton (or MockMorpho on Hoodi)
export MORPHO_COLLATERAL_TOKEN=0x...       # the wstETH-loan market's collateral token
export MORPHO_ORACLE=0x...                 # the market's oracle
export MORPHO_IRM=0x...                    # the market's IRM
export MORPHO_LLTV=860000000000000000      # the market's lltv (e.g. 0.86e18)

forge script script/DeployLendingRouterAdapters.s.sol --rpc-url "$RPC_URL" --broadcast
```

This writes `deployments/lending-router-adapters-hoodi.json` with `aaveVenueAdapter` (venue 0) and
`morphoVenueAdapter` (venue 1). **Keep this venue-id order** — it is what the strategy seeds from.

## 3. Deploy the strategy factory

```bash
export POOL_FACTORY_DEPLOYMENT_JSON=deployments/pool-factory-hoodi.json
forge script script/DeployLendingRouterStrategyFactory.s.sol --rpc-url "$RPC_URL" --broadcast
```

This records the factory address into the pool-factory JSON under
`factories.lendingRouterStrategyFactory`. Copy that into your pool config's `strategyFactory` field.

The strategy's `strategyDeployBytes` is:

```
abi.encode(bool allowListEnabled, address[] initialAdapters, uint16 defaultVenueId)
```

Set `initialAdapters = [aaveVenueAdapter, morphoVenueAdapter]` (from step 2, in that order),
`defaultVenueId = 0` (Aave) or `1` (Morpho), and `allowListEnabled = true` (strategy pools require the
allowlist). These are seeded into the registry by `initialize` — so both launch venues are live the
moment the strategy is out of pause; no post-deploy `addVenue` is needed for them.

## 4. Deploy the pool (two-phase start → finish)

Follow the standard `Factory.createPoolStart` → `createPoolFinish` sequence
(see [README.md](../README.md#deployment)), passing the `strategyFactory` and `strategyDeployBytes`
above. `createPoolFinish` is payable and pulls `VAULT_HUB.CONNECT_DEPOSIT()` of ETH.

## 5. 🚨 Go-live: the strategy ships PAUSED

`initialize()` pauses `SUPPLY_FEATURE` **on the proxy**, and **nothing in `src/` grants
`SUPPLY_RESUME_ROLE`.** Until the timelock acts, every `supply` reverts. (This is unlike
`AaveStrategy`, whose constructor-time pause never reached its proxy — here the pause is real, by
design: `initialize` re-pauses so the proxy genuinely ships paused.)

Bringing it live is a deliberate timelock action (`DEFAULT_ADMIN_ROLE` is the pool timelock), subject
to the timelock's execution delay:

1. `timelock.schedule(strategy, 0, grantRole(SUPPLY_RESUME_ROLE, resumer), 0, 0, delay)` then
   `timelock.execute(...)` — where `resumer` is the address that will resume (often the timelock
   itself, or a keeper).
2. From `resumer`: `strategy.resumeSupply()`.

Exits, `burnWsteth`, `requestWithdrawalFromPool` and `rebalance` are **not** gated by
`SUPPLY_FEATURE`, so even while supply is paused users can always exit and migrate positions.

## Operating the router

- **Add a venue later:** deploy a new adapter (wstETH-in/wstETH-out; `asset()` must equal WSTETH),
  then `timelock` → `addVenue(id, adapter)`. New id, unused so far.
- **Retire a venue:** `setVenueEnabled(id, false)` blocks *new* supply into it but never blocks exits
  or rebalances *out* of it. Then the keeper can migrate stragglers out with `rebalanceBatch`.
- **Rebalance gas is operator-subsidised.** The keeper runs as an ordinary funded EOA/relayer; there
  is no on-chain fee. Bound a compromised keeper's ability to burn that budget with
  `setMinRebalanceInterval(seconds)` — it applies only to keeper-initiated rebalances of a given user;
  self-rebalance is exempt. Set a small `setRebalanceToleranceBps` to absorb live-venue rounding on
  the rebalance value-loss post-condition (0 is fine against the 1:1 mocks).

## Out of scope (per the task)

- The off-chain keeper itself, and rate monitoring/alerting.
- Euler / Fluid / Spark adapters (Aave + Morpho only at launch).
- Mainnet deploy configs — a Hoodi config + these scripts are in scope; mainnet is not.
- Leverage of any kind (that is `MorphoLeverageStrategy`, a separate strategy).
