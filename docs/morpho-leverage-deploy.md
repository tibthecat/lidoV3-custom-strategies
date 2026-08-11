# Deploying `MorphoLeverageStrategy`

This walks through deploying a leveraged Morpho pool: pointing a `MorphoLeverageStrategyFactory` at
one immutable Morpho Blue market, deploying the pool through the main `Factory`, and — the step that
is easy to forget — **bringing the strategy out of its shipped-paused state.**

Run everything under WSL Foundry on Windows (see [README.md](../README.md#prerequisites)).

## ⚠️ Read first: is the carry even positive?

Leverage multiplies the spread between the wstETH staking yield and the WETH borrow cost. That spread
is **not reliably positive**: as of April 2026 wstETH staked ~3.8% against ~5.5% Morpho borrow costs —
i.e. the un-levered carry was **negative**, and leverage would have multiplied a loss. This contract
does **not** gate entry on the live carry (out of scope). Deciding whether the position makes sense at
today's rates is a product/operator judgment that must happen before anyone is onboarded.

## What is fixed where

A Morpho market is an immutable `(loanToken, collateralToken, oracle, irm, lltv)` tuple that governance
cannot change. All of it — plus the Morpho singleton, the WETH address, the swap adapter, and the
advisory `MIN_HEALTH_FACTOR_WAD` — is pinned on the **factory** at deploy time. The only per-pool knob
is `allowListEnabled` (the strategy's own allowlist). **If a better market launches, redeploy the
factory** — there is deliberately no admin-settable market.

`MIN_HEALTH_FACTOR_WAD` is **advisory only**: it is published for keepers/UIs to compare against
`healthFactorOf()`, but it is *not* enforced on-chain. The authoritative on-chain gates are the
caller-supplied `minCollateralAfter` / `maxDebtAfter` post-conditions plus Morpho's own health check.

## 1. (Testnets only) Deploy a MockMorpho fixture

Hoodi has no real Morpho market, so broadcast the mock singleton + oracle as a standing fixture
(mirrors `DeployAaveMock`):

```bash
NETWORK=hoodi forge script script/DeployMorphoMock.s.sol --rpc-url "$RPC_URL" --broadcast
```

This writes `deployments/morpho-mock-hoodi.json` with `morpho` and `oracle` addresses. For the
**leveraged** flow against the mock you must additionally fund the MockMorpho with WETH (a plain ERC20
transfer) so borrow/flashLoan can pay out, and deploy + seed a swap adapter for the unwind leg.

## 2. Deploy the strategy factory

Point the factory at the market. On mainnet use the real Morpho singleton, real WETH/wstETH, and a
**verified live market's** oracle/irm/lltv; on Hoodi use the mock addresses from step 1.

```bash
export MORPHO=0x...                    # Morpho Blue singleton (mainnet: 0xBBBB...EEFFCb)
export WETH=0x...                      # WETH (mainnet: 0xC02a...756Cc2)
export SWAP_ADAPTER=0x...              # your ISwapAdapter deployment
export MIN_HEALTH_FACTOR_WAD=1100000000000000000   # 1.1e18 (advisory floor, must be > 1e18)
export MARKET_LOAN_TOKEN=$WETH
export MARKET_COLLATERAL_TOKEN=0x...   # wstETH (mainnet: 0x7f39...E2Ca0)
export MARKET_ORACLE=0x...             # the market's oracle
export MARKET_IRM=0x...                # the market's IRM (mainnet adaptive: 0x870a...Ba00BC)
export MARKET_LLTV=945000000000000000  # e.g. 0.945e18
export POOL_FACTORY_DEPLOYMENT_JSON=deployments/pool-factory-hoodi.json

forge script script/DeployMorphoLeverageStrategyFactory.s.sol --rpc-url "$RPC_URL" --broadcast
```

This records the factory address into the pool-factory JSON under
`factories.morphoLeverageStrategyFactory`. Copy that address into your pool config's
`strategyFactory` field (`config/hoodi-morpho.json`).

## 3. Deploy the pool (two-phase start → finish)

```bash
export FACTORY_ADDRESS=0x...                                  # the main Factory
export MORPHO_LEVERAGE_POOL_PARAMS_JSON=config/hoodi-morpho.json

# start + finish in one go (or set DEPLOY_MODE=start / DEPLOY_MODE=finish to split them)
forge script script/DeployMorphoLeverageStrategy.s.sol --rpc-url "$RPC_URL" --broadcast
```

`createPoolFinish` is payable and pulls `connectDepositWei` (`VAULT_HUB.CONNECT_DEPOSIT()`) of ETH.
The final addresses land in `deployments/morpho-leverage-pool-latest.json`.

## 4. 🚨 Go-live: the strategy ships PAUSED

`initialize()` pauses **both** `SUPPLY_FEATURE` and `LEVERAGE_FEATURE` on the proxy, and **nothing in
`src/` grants `SUPPLY_RESUME_ROLE` or `LEVERAGE_RESUME_ROLE`.** Until the timelock acts, every
`supply` / `supplyLeveraged` reverts. (This is unlike `AaveStrategy`, whose constructor-time pause
never reached its proxy — here the pause is real.)

Bringing it live is a deliberate timelock action (`DEFAULT_ADMIN_ROLE` is the pool timelock), subject
to the timelock's execution delay. For each of `SUPPLY_RESUME_ROLE` and `LEVERAGE_RESUME_ROLE`:

1. `timelock.schedule(strategy, 0, grantRole(role, resumer), 0, 0, delay)` then
   `timelock.execute(...)` — where `resumer` is the address that will resume (often the timelock
   itself, or a keeper).
2. From `resumer`: `strategy.resumeSupply()` and `strategy.resumeLeverage()`.

Leaving `LEVERAGE_FEATURE` paused while resuming only `SUPPLY_FEATURE` is a valid, intentional state:
plain supply/exit work, but building leverage is disabled. Unwinding is **never** gated by
`LEVERAGE_FEATURE`, so users can always deleverage — even mid-crisis with leverage paused.

## Unwinding: partial vs. full close

`unwind(collateralToWithdraw, p)` deleverages. Two modes:

- **Partial** — set `p.borrowWeth` to the WETH amount to repay. Repays by assets, withdraws
  `collateralToWithdraw`, swaps `p.wstethToSwap` back to WETH to fund the repay, returns the rest.
- **Full close** — set `p.borrowWeth = type(uint256).max`. This repays the position's entire
  `borrowShares` **by shares**, the only way to clear a Morpho debt to exactly zero: repaying the
  ceil-rounded full debt *by assets* maps to more shares than the position holds and reverts
  (underflow). Size `p.wstethToSwap` / `p.minSwapOut` against `debtWethOf` (what Morpho will pull),
  and pass the full collateral as `collateralToWithdraw` — it's withdrawable once the debt is zero.

Both are covered by unit tests (mock) and mainnet-fork integration tests
(`testBuildAndPartialUnwind`, `testBuildAndFullClose`).

## Out of scope (required before mainnet)

The deleverage keeper, health monitoring, and liquidation protection are **not** part of this
contract. `MIN_HEALTH_FACTOR_WAD` is an entry-time advisory floor, not protection over time. Shipping
this responsibly needs an off-chain health monitor plus a proactive-deleverage keeper.
