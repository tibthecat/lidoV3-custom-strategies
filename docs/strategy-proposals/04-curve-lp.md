# 04 — Curve wstETH/ETH LP + Gauge (`CurveLPStrategy`)

**Congruent:** no (mild) · **Exit:** synchronous · **Oracle:** none required · **Risk:** medium ·
**Effort:** M (1–3 wks) · **Recommendation:** build only if the fee data supports it — see §Verdict

**Status: BLOCKED (as of 2026-08-12)** — the §Verdict data gate was run against live Curve mainnet
data and **fails**, on two counts. (1) The rate-oraclised **wstETH/ETH** pool this doc is built around
**does not exist** on mainnet — across all 382 Ethereum Curve pools, every wstETH pool pairs it with
another LST (pufETH, rETH, sfrxETH, tBTC), never plain ETH. The only deep Lido ETH pool is the
1:1-pegged **stETH/ETH** pair (no rate provider), which reintroduces the wstETH↔stETH unwrap step and
removes the rate-provider mechanism the "Revised" note below hinges on. (2) Combined fee+emissions
yield on that pool is ~**1.2–2%** today (ETH/stETH `0xDC24…`: $77.2M TVL, ~1.2% fee, ~0% CRV;
stETH-ng `0x21E27…`: $18.6M TVL, ~1.36% fee, 0.25–0.61% CRV; **no live LDO incentive**), well below
the ~3.8% available from simply lending wstETH via [02](02-lending-router.md). Do not start
implementation until a live LDO/CRV incentive program, a negative lending-carry regime, or a
materially better pool flips the gate — and re-target any revived version at **stETH/ETH + unwrap**,
not wstETH/ETH.

---

> **Revised.** The first draft of this proposal claimed a *structural* bleed: that because wstETH
> appreciates against ETH as staking rewards accrue, a correlated-pair LP continuously sells the
> appreciating asset, and that this drift was the strategy's central risk. **That was wrong for a
> modern pool.** Curve Stableswap-NG supports rate-oraclised tokens, and for wstETH the pool
> multiplies the token balance by a rate factor from an external rate provider — the same rate by
> which wstETH redeems for stETH. The curve is therefore centred on wstETH's *true, accruing* rate
> rather than on 1:1, so the pool does not systematically arbitrage away the staking yield. The
> drift objection is defused. The objection that survives is different and simpler: **fee revenue on
> this pair is thin**, which is what §Verdict now turns on.

---

## Description

Supply the user's minted wstETH into a Curve **Stableswap-NG wstETH/ETH** pool, stake the LP token
in the associated gauge, and collect swap fees plus CRV/LDO incentives. Exit is a synchronous
`remove_liquidity_one_coin` back to wstETH.

This is the "liquidity provision" leg of the same playbook the Lido stRATEGY vault runs (it
allocates across lending *and* LP venues including Uniswap). Curve is preferable to Uniswap here for
operational reasons: Curve's stableswap curve on a rate-adjusted correlated pair is **passive**,
whereas concentrated liquidity needs per-user range management, which per-user forwarders make
expensive (overview §2.3.2).

With Core V2 having pulled Symbiotic's yield partly into lending venues (see
[05](05-symbiotic-restaking.md)), this is now the **only remaining proposal whose yield is not a
lending rate** — its diversification value went up, even as its standalone case got weaker.

## Advantages

- **Genuinely uncorrelated yield source.** Trading fees and emissions, not a lending spread. After
  the Symbiotic V2 repositioning, [01](01-morpho-leverage.md), [02](02-lending-router.md) and
  [05](05-symbiotic-restaking.md) all now earn some form of lending rate. This is the only escape
  from that, which matters most for [06](06-composite-router.md).
- **Works when the lending carry is negative.** Given the April 2026 data point (wstETH ~3.8% vs
  ~5.5% borrow), a fee-based strategy earns precisely in the regime where leverage doesn't.
- **Rate-provider pools do not eat the staking yield.** Per the correction above — this is what
  makes the strategy coherent at all, and it's worth verifying on the specific pool before building.
- **Synchronous, single-call exit.** `remove_liquidity_one_coin(lp, wstETH_index, minOut)` returns
  wstETH immediately. The `AaveStrategy` exit precedent applies unchanged — no queue, no epoch, no
  maturity, no cooldown. Operationally the simplest exit of any proposal here.
- **No leverage, no liquidation, no borrow leg.** Downside is IL + emissions decay, not a cascade.
- **No oracle needed for `wstethOf`.** `calc_withdraw_one_coin` is a pool-internal calculation, not
  a price feed. Manipulable within a transaction, so it must not gate anything — but as a view it is
  honest and dependency-free.
- Deep, long-lived liquidity on Lido pairs; withdrawal capacity is unlikely to bind.

## Disadvantages

- **Organic fee yield on this pair is structurally thin, and this is now the main objection.**
  Correlated assets give traders little reason to trade, so volume-to-TVL is low. The sharpest way
  to see it: wstETH accrues only ~3–4%/yr (~0.008%/day), so **a single 0.30% swap costs a trader
  more than a month of staking income** — which suppresses exactly the arbitrage flow an LP would
  earn from. Low-fee tiers help but shrink revenue per unit volume. Net: do not expect the fee leg
  alone to beat simply lending the wstETH.
- **Which makes the return emissions-dependent, and emissions are governance-dependent.** CRV gauge
  weights and any LDO incentive programme can be cut with little notice. A strategy whose case rests
  on incentives is a strategy whose case can be voted away. Trailing APY is especially misleading here.
- **Still non-congruent, just mildly.** LP value is a mix of wstETH and ETH, so exit proceeds are not
  a fixed wstETH amount and can fall short of the minted stETH-share debt (overview §2.1). Much
  smaller than the first draft implied, but not zero — imbalance and exit slippage are real.
- **Depeg risk is asymmetric and this is the wrong side of it.** In a stETH depeg the pool fills with
  the cheap asset, so LPs hold disproportionately more wstETH exactly when it's worth less — and
  that's also when users want out. Exit slippage and IL peak together. A rate provider does not help
  here; it tracks the *redemption* rate, not the market price.
- **Rate-provider risk is a new dependency.** If the rate oracle stalls or is misconfigured, the
  curve is centred on a stale rate and the pool is arbitrageable against LPs. Curve's own docs flag
  volatile-oracle deployment risk. Pin and verify the specific pool's rate provider.
- **Reward claiming is per-user and often gas-negative.** Each forwarder must
  `gauge.claim_rewards()`, and converting CRV/LDO → wstETH is a swap — re-introducing
  `ISwapAdapter`, slippage and MEV. Small positions will not clear the gas cost (overview §2.3.2).
- Older Curve pools have had re-entrancy-sensitive `get_virtual_price` behaviour; any view we expose
  must be documented as non-authoritative.

## Verdict

**Conditional.** The mechanism is sound once the rate-provider correction is applied, and the
diversification argument is now stronger than it was. But the *yield* case rests on emissions rather
than organic fees, and that is not something to underwrite on faith.

Concretely: before writing Solidity, pull the target pool's realised fee APR and gauge emissions
APR over the last 6–12 months and compare against simply supplying wstETH via
[02](02-lending-router.md). If fees + durable emissions don't clear the lending rate by a margin
that justifies the extra contract, don't build it. That's a data task measured in hours, and it
gates weeks of work.

## Implementation plan

**New interfaces** — `src/interfaces/curve/`:
- `ICurveStableSwapNG.sol` — `add_liquidity(uint256[] amounts, uint256 minMintAmount)`,
  `remove_liquidity_one_coin(uint256 burnAmount, int128 i, uint256 minReceived)`,
  `calc_token_amount`, `calc_withdraw_one_coin`, `coins(uint256)`, `N_COINS`,
  and the rate-provider accessors (`stored_rates()` / `rate_multipliers()`).
- `ICurveGauge.sol` — `deposit`, `withdraw`, `claim_rewards`, `balanceOf`, `reward_tokens`.
- Curve is Vyper — argument types (`int128` coin index, dynamic vs fixed-size arrays) vary by pool
  generation. **Pin the exact pool and generate from its real ABI**; do not assume.

**New contracts:**
- `src/strategy/CurveLPStrategy.sol` — `IStrategy`, `AllowList`, `FeaturePausable`,
  `StrategyCallForwarderRegistry`. Immutables: `POOL`, `WSTETH`, `CURVE_POOL`, `LP_TOKEN`, `GAUGE`,
  `WSTETH_INDEX`, `SWAP_ADAPTER`. Features: `SUPPLY_FEATURE`, `REWARD_CLAIM_FEATURE`.
  Constructor should assert `CURVE_POOL.coins(WSTETH_INDEX) == WSTETH` — cheap, and catches an
  index misconfiguration that would otherwise silently withdraw the wrong asset.
- `src/factories/CurveLPStrategyFactory.sol` — `STRATEGY_ID = keccak256("strategy.curve-lp.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled)`.

**Key signatures:**
```
supply(address referral, uint256 wstethToMint, bytes params)
  // params: abi.encode(uint256 minLpOut) — single-sided wstETH deposit, then gauge.deposit
requestExitByWsteth(uint256 wsteth, bytes params)
  // params: abi.encode(uint256 minWstethOut)
  // gauge.withdraw -> remove_liquidity_one_coin -> wstETH at forwarder (synchronous)
finalizeRequestExit(bytes32 requestId)        // bookkeeping, AaveStrategy precedent
claimRewards(address user, SwapPlan[] plans)  // claim CRV/LDO, optionally swap to wstETH
lpBalanceOf(address user) view
wstethOf(address user) view    // calc_withdraw_one_coin(lp, WSTETH_INDEX); non-authoritative
```

**Steps:**
1. **Run the fee-vs-emissions data check in §Verdict.** This is a gate, not a step.
2. Pin the exact pool + gauge, confirm it uses a rate provider, and generate interfaces from real ABIs.
3. `MockCurvePool` + `MockCurveGauge` in `test/mocks/` — the mock pool needs a settable imbalance
   *and* a settable rate multiplier, so both depeg and stale-rate scenarios are testable.
4. Implement supply (single-sided deposit + gauge stake) and the synchronous exit.
5. Reward claiming + optional swap-to-wstETH via `ISwapAdapter`.
6. Tests — `test/unit/curve/`: deposit slippage floor, exit at a balanced pool returns ≈ deposit,
   exit at an imbalanced pool returns *less* and the shortfall against `mintedStethSharesOf` is
   observable, depeg scenario, **stale rate-provider scenario**, reward claim + swap, and an
   assertion that a small-position claim is flagged rather than silently gas-negative.
   Integration: forked mainnet against the live pool.
7. Deploy scripts + config.

## Open questions

1. **Does the fee data clear the bar?** (§Verdict.) Do you have access to historical pool
   fee/emissions APR, or should I dig it out?
2. **Which pool exactly?** The canonical deep Lido Curve pool is historically **stETH/ETH**, which
   is a 1:1 pegged pair with no rate provider needed; **wstETH/ETH** is the rate-oraclised one. Our
   strategy holds wstETH, so wstETH/ETH avoids an unwrap step — but if stETH/ETH is materially
   deeper, unwrapping wstETH→stETH on entry may be worth it. Needs a liquidity comparison.
3. **Reward handling policy** — claim-and-hold, claim-and-swap-to-wstETH, or claim-only-on-exit?
   Recommend claim-only-on-exit for v1 (cheapest, avoids the keeper entirely).
4. **Single-sided or balanced deposit?** Single-sided incurs an imbalance fee; balanced requires
   selling half the wstETH for ETH first (a swap, more slippage). Recommend single-sided with a
   `minLpOut` floor.
