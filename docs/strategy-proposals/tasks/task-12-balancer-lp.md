# Task: `BalancerLPStrategy` — wstETH/WETH stable pool · **GATED, do step 0 first**

**This task starts with a data check that may conclude "do not build this."** That is a legitimate,
expected outcome — the same gate `task-04-curve-lp.md` carried, and that one correctly came back
negative. Do step 0, write up the numbers, and only continue if the bar below is cleared.

Read `CLAUDE.md` first (it loads automatically). Background research:
`docs/strategy-proposals/07-next-wave.md` §B1 and `docs/strategy-proposals/04-curve-lp.md` (the
shelved Curve version — its analysis of why correlated-pair LP is hard applies almost verbatim).

## Step 0 — the gate

The thesis: Balancer's canonical LST pool (wstETH/WETH, Balancer v3) uses a **StableSurge hook** that
raises the swap fee when a trade pushes the pool off balance and lowers it when a trade restores
balance. That is the mechanically right answer to `04-curve-lp.md`'s central objection — organic fee
revenue on a correlated pair is suppressed because a single flat 0.30% swap costs a trader more than a
month of staking income. Surge pricing makes fees cheap on balancing flow and expensive on toxic flow.
Being rate-provider-centred, the wstETH-appreciation drift objection stays defused (see
`00-overview.md` §7).

The worry is **size**. Public figures at the time of research were roughly **$7.75M TVL against
~$30.7M 30-day volume** — small enough that realised fee APR is likely low single digits.

**Measure, do not estimate:**

1. Realised swap-fee revenue for the mainnet Balancer v3 wstETH/WETH pool over the trailing **30 and
   90 days**, divided by average TVL over the same windows → realised fee APR.
2. Any incentive/emission APR on top, and whether it is committed or discretionary.
3. Current TVL and how much of it is a single LP (concentration = our exit is someone else's price).
4. The wstETH lending baseline over the same window (Aave v3 / Morpho supply APR for wstETH) — the
   thing this must beat, since that is where the same wstETH would otherwise sit via
   `LendingRouterStrategy`.

**Bar:**

- **fee + committed incentives < 1.5% over lending baseline is not the test** — LP carries impermanent
  drift and venue risk that lending does not, so:
- If **fee + incentive APR < ~1.5% absolute**: **stop, do not build.** Write the finding into
  `docs/strategy-proposals/07-next-wave.md` §B1 and this file's header, and report back.
- If it clears ~1.5% but does **not** beat the lending baseline: build it, but **only** as a capped
  `CompositeStrategy` child (see the DECIDED below). Its value is diversification away from
  lending-protocol risk, not yield.
- If it beats the lending baseline: build it as a normal standalone-capable strategy.

Also verify before building, and report: whether adding/removing liquidity via the Balancer v3 Router
requires **Permit2** (if so, confirm the forwarder can do `approve(permit2)` + `permit2.approve(...)`
as plain calls — it should, but check), and whether the pool's BPT is a plain ERC-20 at the position
holder (it should be — no NFT, so the forwarder's missing `onERC721Received` is not in play).

## Decisions already made — do not re-litigate

- `DECIDED:` **Single-sided entry, wstETH only.** Users arrive holding pool-minted wstETH. Do not
  require them to source WETH.
- `DECIDED:` **All slippage bounds are caller-supplied.** Sizing and min-outs arrive in `params`; the
  contract enforces them and never derives them. Same rule as `AaveLeverageStrategy`.
- `DECIDED:` **`wstethOf` uses Lido's own conversion rate, not a market oracle.** Read the position's
  underlying token amounts from the Balancer vault and convert the WETH leg with
  `wstETH.getWstETHByStETH` / `getStETHByWstETH` — the pool's own accounting rate. Do **not** read
  `getRate()` as a price, and do not read a DEX or Chainlink feed. Document inline that this is an
  accounting value, not a liquidation value, and overstates the WETH leg during a stETH/ETH de-peg.
- `DECIDED:` **Implement `ICompositeChild` with `exitModel() == Sync`.** Balancer exits settle in the
  same transaction — `requestExitByWsteth` does the real work, `finalizeRequestExit` is idempotent
  bookkeeping (the `AaveStrategy` precedent).
- `DECIDED:` **A per-strategy deposit cap is in scope here**, unlike in earlier strategies. Given the
  pool size, an uncapped strategy could become a large fraction of the pool's TVL, at which point our
  own exit moves the price. Add an admin-settable `maxTotalWsteth` enforced on `supply`. Keep it
  local to this strategy — do **not** build the pool-wide minting cap (`StvStETHPool` change,
  explicitly deferred elsewhere).
- `DECIDED:` **No gauge staking, no veBAL, no BAL/AURA claiming in this task.** Reward claiming is
  `task-11-reward-claims.md`'s job; if it exists by then, this strategy can inherit the mixin, but do
  not build a bespoke claim path here.

## Repo conventions, constraints, and shape

Everything in `task-10-fluid-smart-collateral.md`'s "Repo conventions" and "Architectural constraints"
sections applies verbatim: `_disableInitializers()` in the constructor, **ERC-7201 namespaced
storage** (follow `AaveLeverageStrategy.sol:139`, not `AaveStrategy`'s plain slots), ships **paused**
with **`SUPPLY_RESUME_ROLE` never granted by anything in `src/`** (document it in the deploy script,
and pause in `initialize` not the constructor), forwarder limited to
`doCall`/`doCallWithValue`/`sendValue`/`safeTransferERC20` with no callback hooks, exit must end in
**real wstETH** at the forwarder because `burnWsteth` needs it, forwarders don't need allowlisting for
`mintWsteth`/`burnWsteth`, and watch the 24KB limit.

Build, mirroring `src/strategy/AaveStrategy.sol` for structure and comment density:

- `src/interfaces/balancer/` — the v3 Router/Vault methods actually used, and the pool's token-amount
  read. Only what is needed.
- `src/strategy/BalancerLPStrategy.sol` — `IStrategy` + `ICompositeChild`, inheriting `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`. Namespaced storage: BPT accounting per user, the
  `ExitRequest` mapping modelled on `AaveStrategy.sol:63-76`, and `maxTotalWsteth`.
  ```solidity
  supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
    // params: abi.encode(uint256 minBptOut)
  requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32);
    // params: abi.encode(uint256 maxBptIn, uint256 minWstethOut)
  finalizeRequestExit(bytes32 requestId);
  setMaxTotalWsteth(uint256 cap);                   // admin role
  wstethOf(address) / previewRedeemWsteth(address) / exitModel() / isClaimable(bytes32)
  ```
  `burnWsteth`, `requestWithdrawalFromPool`, `stvOf`, `mintedStethSharesOf`,
  `remainingMintingCapacitySharesOf` are near-verbatim from `AaveStrategy`.
- `src/factories/BalancerLPStrategyFactory.sol` mirroring `AaveStrategyFactory`.
  `STRATEGY_ID = keccak256("strategy.balancer-lp.v1")`.
- `config/*.json` + `script/DeployBalancerLPStrategy.s.sol`.

## Tests required

`test/unit/balancer/` with a `SetupBalancerLPStrategy.sol` harness (MockDashboard-backed
`StvStETHPool` + a `MockBalancerVault`/`MockStablePool` with settable fee accrual and imbalance).
Cover: single-sided supply and `minBptOut` enforcement; full and partial exit ending in raw wstETH;
`minWstethOut` unmet reverts; `wstethOf` tracking fee accrual and moving with the Lido rate;
`maxTotalWsteth` enforced on supply and not on exit; `finalizeRequestExit` twice reverts;
`exitModel() == Sync`; pause/resume gating and a freshly-initialized strategy being paused;
composite compatibility as a child alongside a second synchronous child.

Plus a forked `test/integration/balancer.test.sol` against the **real** mainnet pool, which is also
where you sanity-check that realistic entry/exit sizes do not move the price more than the step-0
analysis assumed.

**Foundry footgun:** `vm.prank` / `vm.expectRevert` are consumed by the *next* external call — hoist
role constants and views into locals before pranking.

## Acceptance criteria

- Step 0 written up with actual numbers, and the go/no-go stated explicitly.
- If building: `forge build` + `forge fmt --check` clean; `test/unit/balancer/*` green; under 24KB;
  no price oracle anywhere; every `DECIDED:` respected; `SUPPLY_RESUME_ROLE` gotcha documented.

## Non-goals

- Gauge staking, veBAL, BAL/AURA claiming or any incentive harvesting (see `task-11-reward-claims.md`).
- Two-sided entry, or requiring users to hold WETH.
- Any price oracle.
- Leverage against the BPT.
- Curve, or reviving `task-04-curve-lp.md` — it is formally superseded by this task.
- The pool-wide minting cap on `StvStETHPool` (deferred elsewhere; the local `maxTotalWsteth` is what
  is in scope).

## Ask me before proceeding if

- Step 0's numbers land near the bar and the call is genuinely marginal — report them and recommend,
  don't decide alone.
- Adding or removing liquidity cannot be done as plain calls from the forwarder (Permit2 signatures,
  a router callback, or anything requiring `onERC721Received`).
- An oracle-free `wstethOf` is not possible — e.g. the only way to read the position's token
  composition is a quote function that can revert or be manipulated within a transaction.
