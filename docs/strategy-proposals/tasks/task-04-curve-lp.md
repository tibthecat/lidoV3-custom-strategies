# Task: evaluate, then (conditionally) implement `CurveLPStrategy`

**This task is gated.** Step 0 is a data check that may conclude "don't build this." Do Step 0 and
report before writing any Solidity.

Read `CLAUDE.md` first (it loads automatically). Background research, optional but useful:
`docs/strategy-proposals/04-curve-lp.md`.

## Step 0 — the gate (do this first, report, then stop)

The strategy supplies minted wstETH into a Curve wstETH/ETH pool and stakes the LP token in the gauge,
earning swap fees plus CRV/LDO incentives.

The concern is that **organic fee revenue on this pair is structurally thin**. Correlated assets give
traders little reason to trade: wstETH accrues only ~3–4%/yr (~0.008%/day), so a single 0.30% swap
costs a trader more than a month of staking income — which suppresses exactly the arbitrage flow an LP
would earn from. That makes returns emissions-dependent, and emissions are governance-dependent (CRV
gauge weights and LDO incentive programmes can be cut with little notice).

**Pull the following and report:**

1. The target pool's **realised fee APR** over the last 6–12 months.
2. Its **gauge emissions APR** over the same window, and whether the incentive programme is committed
   or discretionary.
3. Current wstETH supply APR on Aave/Morpho, as the comparison baseline.
4. Which pool is actually deeper for our purposes: **wstETH/ETH** (rate-oraclised, no unwrap needed) or
   **stETH/ETH** (the historically deeper 1:1 pegged Lido pool, but requires unwrapping wstETH→stETH
   on entry and re-wrapping on exit).

**Decision rule:** if fees + *durable* emissions don't clear the plain lending rate by a margin that
justifies a whole extra contract and its audit, **stop and tell me**. This is a few hours of data work
gating several weeks of build.

## Background you need for Step 0 to be correct

An earlier draft of this research claimed a *structural* bleed — that because wstETH appreciates
against ETH, a correlated-pair LP continuously sells the appreciating asset. **That is wrong for a
modern pool and should not factor into your analysis.** Curve Stableswap-NG supports rate-oraclised
tokens; for wstETH the pool multiplies balances by a rate factor from an external rate provider (the
same rate at which wstETH redeems for stETH), so the curve is centred on wstETH's true accruing rate
rather than on 1:1. The pool does not systematically arbitrage away the staking yield. Confirm the
specific pool you evaluate actually uses a rate provider — if it doesn't, the drift objection *does*
apply and that alone is disqualifying.

---

# Everything below applies only if Step 0 passes

## Mechanism

Supply ETH → stv → mint wstETH → single-sided `add_liquidity` into the Curve pool with a
caller-supplied `minLpOut` → stake LP in the gauge. Exit is **synchronous**: `gauge.withdraw` then
`remove_liquidity_one_coin(lp, WSTETH_INDEX, minOut)` returns wstETH immediately.

This is the simplest exit path of any strategy in this repo — no queue, no epoch, no maturity, no
cooldown.

## Decisions already made — do not re-litigate

- `DECIDED:` **Curve, not Uniswap v3/v4.** Concentrated liquidity would capture more fees but needs
  per-user range management, and per-user forwarders (no netting) make that keeper cost brutal.
  Curve's stableswap curve on a rate-adjusted correlated pair is passive.
- `DECIDED:` **Single-sided wstETH deposit** with a `minLpOut` floor. A balanced deposit would require
  selling half the wstETH for ETH first — an extra swap and more slippage.
- `DECIDED:` **Claim-only-on-exit for rewards in v1.** No reward keeper, no auto-compounding, no
  CRV/LDO→wstETH swap path. Per-user claims of small reward balances are frequently gas-negative, and
  a keeper is a whole separate piece of infrastructure.
- `DECIDED:` **`wstethOf` uses `calc_withdraw_one_coin`**, documented as **non-authoritative** — it is
  a pool-internal calculation, manipulable within a transaction. It must not gate anything.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/curve/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2.
- `src/strategy/AaveStrategy.sol` is the fully-commented reference — its synchronous exit shape
  applies directly here.

## Architectural constraints — these cause real bugs if missed

1. Deployed behind `OssifiableProxy` by `Factory.createPoolFinish`, which calls
   `initialize(admin, pauser)`. Constructor must call `_disableInitializers()`.
2. **Use ERC-7201 namespaced storage** — follow `src/strategy/AaveLeverageStrategy.sol:139`.
   `AaveStrategy.sol:75-76` uses plain slots behind a proxy; a latent upgrade hazard, **do not copy
   it**.
3. **The strategy ships PAUSED.** Constructor calls `_pauseFeature(SUPPLY_FEATURE)`, and `Factory`
   grants only `DEFAULT_ADMIN_ROLE` and `SUPPLY_PAUSE_ROLE` — **`SUPPLY_RESUME_ROLE` is never granted
   by anything in `src/`.** Document in the deploy script that the timelock must grant it and call
   `resumeSupply()`.
4. **Curve is Vyper, and ABIs vary by pool generation.** Argument types (`int128` vs `uint256` coin
   index, dynamic vs fixed-size arrays) differ. **Pin the exact pool and generate the interface from
   its real on-chain ABI** — do not assume a generation. `script/generate-interfaces.sh` exists.
5. **LP value is a mix of wstETH and ETH**, so exit proceeds are not a fixed wstETH amount and can fall
   short of the minted stETH-share debt. Smaller than the drift claim implied, but not zero — document
   it and test it.
6. **Depeg is asymmetric and we are on the wrong side.** In a stETH depeg the pool fills with the cheap
   asset, so LPs hold disproportionately more wstETH exactly when it's worth less — and that's when
   users want out. A rate provider does not help; it tracks the redemption rate, not market price.
7. Older Curve pools have had re-entrancy-sensitive `get_virtual_price` behaviour. Any view exposed
   must be documented as non-authoritative.
8. `StrategyCallForwarder` has no callback hooks and no `onERC721Received` / `onERC1155Received`.
   Confirm the gauge issues a plain ERC20 receipt.
9. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`); `_checkAllowList` guards
   only `_deposit` (`AllowList.sol:86`).
10. Watch the 24KB contract size limit.

## Scope — build this

**Interfaces** — `src/interfaces/curve/` (generated from the pinned pool's real ABI):
- `ICurveStableSwapNG.sol` — `add_liquidity`, `remove_liquidity_one_coin`, `calc_token_amount`,
  `calc_withdraw_one_coin`, `coins(uint256)`, and the rate-provider accessors (`stored_rates()` /
  `rate_multipliers()`).
- `ICurveGauge.sol` — `deposit`, `withdraw`, `claim_rewards`, `balanceOf`, `reward_tokens`.

**Contracts:**
- `src/strategy/CurveLPStrategy.sol` — implements `IStrategy`, inherits `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`.
  Immutables: `POOL`, `WSTETH`, `CURVE_POOL`, `LP_TOKEN`, `GAUGE`, `WSTETH_INDEX`.
  **The constructor must assert `CURVE_POOL.coins(WSTETH_INDEX) == address(WSTETH)`** — cheap, and
  catches an index misconfiguration that would otherwise silently withdraw the wrong asset.
- `src/factories/CurveLPStrategyFactory.sol` — mirror `src/factories/AaveStrategyFactory.sol`.
  `STRATEGY_ID = keccak256("strategy.curve-lp.v1")`.

**Key signatures:**
```solidity
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
  // params: abi.encode(uint256 minLpOut); single-sided deposit then gauge.deposit
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 requestId);
  // params: abi.encode(uint256 minWstethOut)
  // gauge.withdraw -> remove_liquidity_one_coin -> wstETH at forwarder; synchronous
finalizeRequestExit(bytes32 requestId);   // bookkeeping, AaveStrategy precedent
lpBalanceOf(address user) view returns (uint256);
wstethOf(address user) view returns (uint256);  // calc_withdraw_one_coin — NON-AUTHORITATIVE
```
Reward claiming happens as part of the exit path (per the `DECIDED:` above) — CRV/LDO land in the
forwarder and the user withdraws them manually.

## Tests required

`test/unit/curve/` with `MockCurvePool` and `MockCurveGauge` in `test/mocks/`. The mock pool needs a
**settable imbalance** *and* a **settable rate multiplier** so both depeg and stale-rate scenarios are
reachable. Cover:

- deposit `minLpOut` slippage floor
- exit at a balanced pool returns ≈ the deposit
- **exit at an imbalanced pool returns less, and the shortfall against `mintedStethSharesOf` is
  observable** (constraint 5)
- depeg scenario (constraint 6)
- **stale rate-provider scenario** — the pool centred on a stale rate is arbitrageable against LPs
- constructor reverts if `coins(WSTETH_INDEX)` is not wstETH
- rewards land in the forwarder on exit
- exit idempotency, pause gating, and that a freshly-initialized strategy is paused

Plus `test/integration/curve-lp.test.sol` on a forked mainnet against the live pool.

## Acceptance criteria

- Step 0 completed, reported, and passed before any Solidity was written.
- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/curve/*'` all green.
- Contract under 24KB.
- Interfaces generated from the pinned pool's real ABI, not assumed.
- Contract header documents that `wstethOf` is non-authoritative and that returns are
  emissions-dependent.

## Non-goals — do not build these

- Any reward keeper, auto-compounding, or CRV/LDO→wstETH swap path.
- Uniswap v3/v4 concentrated liquidity, or a v4 hook.
- Balanced (two-sided) deposits.
- veCRV locking, gauge voting, or bribe capture.
- Mainnet deploy configs.

## Ask me before proceeding if

- Step 0 is ambiguous — report the numbers and your read; the go/no-go is mine.
- The deeper pool turns out to be stETH/ETH, making an unwrap/re-wrap step necessary. That changes the
  design and I want to weigh it.
- The pinned pool does not use a rate provider.
