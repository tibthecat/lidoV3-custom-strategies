# stVault Strategy Proposals — Overview

Research pass on candidate strategies to add alongside `AaveStrategy`, `MellowStrategy` and
`GGVStrategy`. Nothing here is implemented; each numbered file is a standalone proposal.

- Research: 2026-08-08. Reviewed and revised same day (see §7 for what changed).
- Repo state assumed: `AaveStrategy` (supply-only) live on Hoodi, `AaveLeverageStrategy` WIP,
  `MellowStrategy` + `GGVStrategy` complete.
- **Six proposals, down from eight.** Two were cut on review; see §6.

> **Note:** `docs/` is gitignored (`.gitignore:28`), so these files are local-only and nothing under
> `docs/` is tracked. That's presumably deliberate for the large mirrored reference dumps
> (`llms-full.txt`), but this is original work product. If you want it committed, it needs a
> `!docs/strategy-proposals/` negation or a different location — flagging rather than changing your
> ignore rules unasked.

---

## 1. What the market is actually doing

| Source | What they built | Takeaway for us |
|---|---|---|
| **Chorus One** | PoC leveraged staking on stVaults using **Morpho** callbacks — "enter a leveraged position in a single transaction, at any target leverage level, without looping", gas constant regardless of leverage. Product line is "vanilla staking" + "looped staking". | Validates leverage as the #1 differentiator. They chose Morpho over Aave. See [01](01-morpho-leverage.md). |
| **Lido stRATEGY vault** (Mellow Core Vault stack, ~$70M) | Allocates ETH/wstETH across **Aave, Spark, Ethena, Fluid**; 1% mgmt + 10% perf fee; 7-day avg APY ~3.7%. | Multi-venue rotation is the mainstream "safe" product. See [02](02-lending-router.md). |
| **GG Vault (Veda Labs)** | One-click "blue-chip DeFi" Boring Vault, ETH/wstETH in. | Already integrated (`GGVStrategy`). |
| **Mellow DVV** | Decentralised Validator Vault. | Already integrated (`MellowStrategy`). |
| **Symbiotic** | wstETH is **64.3%** of all collateral restaked. **Core V2 (1 Jul 2026)** pivoted from restaking to collateral markets, routing idle vault capital into Aave/Morpho. | Largest untapped wstETH venue, but V2 changes the thesis. See [05](05-symbiotic-restaking.md). |
| **Pendle** | PT/YT yield tokenisation; PT bought at a discount = fixed APY to maturity. Runs concentrated markets for major LSTs including wstETH. | The only way to offer a *fixed* rate. See [03](03-pendle-fixed-rate.md). |

**One important reality check on leverage.** April 2026: wstETH staking ~3.8% vs Spark USDS borrow
~5.5% — the unlooped carry was *negative*. Leverage strategies are not structurally profitable; they
are a bet on a spread that is not reliably positive. Any leverage strategy needs rate-aware entry
gating, not just a health-factor floor. I could not verify current live APRs and have deliberately
quoted no forward-looking numbers anywhere.

---

## 2. Constraints any new strategy must satisfy

Read this before evaluating the proposals — several otherwise-attractive strategies are awkward
specifically because of how this codebase is built. Claims here were checked against source.

### 2.1 Debt-asset congruence (the dominant axis)

The pool lends **stETH shares** (`mintWsteth`) and the exit path requires handing back **actual
wstETH** ([`AaveStrategy.sol:306`](../../src/strategy/AaveStrategy.sol#L306) approves and burns wstETH
held by the forwarder). So every strategy is either:

- **Congruent** — position denominated in wstETH, redeems to wstETH (Aave/Morpho supply, Symbiotic,
  PT-wstETH held to maturity, Mellow, GGV). Debt and asset move together; no basis risk.
- **Non-congruent** — denominated in something else (an LP token, a USD-denominated PT). If that
  asset underperforms wstETH, **strategy proceeds may not cover the minted debt**, and the shortfall
  lands on the user's stv principal via `requestWithdrawal`'s rebalance leg.

After the review cut, only [04](04-curve-lp.md) is (mildly) non-congruent among the survivors.

### 2.2 `wstethOf()` needs a live valuation, and we've avoided oracles so far

`AaveStrategy.wstethOf()` reads a live aToken balance deliberately; `AaveLeverageStrategy` design
note #1 goes further — **no on-chain price oracle**, sizing passed in by the caller.

Non-congruent strategies strain this: an LP token or a pre-maturity PT has no 1:1 wstETH balance, so
`wstethOf()` must either call the venue's own preview (a new trust dependency) or report principal at
cost. Recommendation throughout: report the oracle-free value and expose a separately-named
`previewRedeemWsteth()` for front-ends, keeping oracles out of anything consensus-critical.

**All six surviving proposals are oracle-free.** That is a direct result of the review — the two cut
proposals were the only ones that fundamentally required a price feed.

### 2.3 The per-user `StrategyCallForwarder` is a hard shape

[`StrategyCallForwarder`](../../src/strategy/StrategyCallForwarder.sol) is `Ownable` +
`ReentrancyGuard` with `doCall` / `doCallWithValue` / `sendValue` / `safeTransferERC20`, and addresses
are `CREATE2`-deterministic (`_generateSalt` = `chainid, STRATEGY_ID, strategy, user`).

1. **No callback hooks.** No `executeOperation`, no `onMorpho*`, and — worth flagging — **no
   `onERC721Received` / `onERC1155Received`**. Any venue that `safeTransferFrom`s an NFT or 1155 to
   the position holder will revert. Uniswap v3's `NonfungiblePositionManager.mint` uses plain `_mint`
   so it happens to be fine, but check per venue. Callback strategies must make the **strategy** the
   receiver and act `onBehalf` of the forwarder — see [01](01-morpho-leverage.md)'s custody caveat.
2. **No netting.** N users = N protocol positions. For venues with per-position minimums, fixed
   redemption costs, epoch mechanics or recurring keeper upkeep (PT rollovers, small-balance reward
   claims), cost scales linearly with user count and can dominate yield for small depositors. This
   constraint alone kills more strategies than any market factor.
3. **Whitelist onboarding is per-forwarder.** For permissioned venues the *forwarder* holds the
   token, not the user — so KYC applies to a counterfactual CREATE2 address. This is what sank the
   RWA proposal (§6).

### 2.4 Exit must fit `requestExitByWsteth` → `finalizeRequestExit`

Both precedents already exist: Aave does the real work in `requestExitByWsteth` with
`finalizeRequestExit` as idempotent bookkeeping; Mellow/GGV do the real work in `finalizeRequestExit`.
Epoch- or maturity-bounded venues need a third shape — request → wait → claim — which makes
`finalizeRequestExit` fail-until-ready rather than idempotent, and needs an `isClaimable()` view.

### 2.5 Leverage is capped by the pool, not the venue — and capacity is linear

Native minting leverage is bounded by `remainingMintingCapacitySharesOf`, driven by
`poolReserveRatioBP()` = VaultHub's `reserveRatioBP` + `RESERVE_RATIO_GAP_BP`
([`StvStETHPool.sol:475`](../../src/StvStETHPool.sol#L475)). Since
`calcStethSharesToMintForAssets` is `mulDiv(assets, BP - reserveRatio, BP)`
([`StvStETHPool.sol:396`](../../src/StvStETHPool.sol#L396)) — strictly linear, no floors or
thresholds — recursive minting sums to `E/reserveRatio`, so **max native leverage = 1/reserveRatio**.
No external venue's LTV can exceed that; quote "up to Nx" from pool config, never from Aave/Morpho.

Linearity also means **splitting a user's stv across multiple forwarders is capacity-neutral**, which
is what makes [06](06-composite-router.md)'s nested-forwarder custody model viable.

### 2.6 Other plumbing every proposal inherits

- `_checkFreshReport()` on deposit — ETH-depositing strategies inherit an oracle-liveness dependency
  and revert on a stale report.
- stv **is transferable**, subject to guards — not a non-transferable token. `transfer`/`transferFrom`
  are stock OpenZeppelin; only `_update` is overridden, with two pool-wide freezes (bad debt, unassigned
  liability, [`StvPool.sol:342`](../../src/StvPool.sol#L342)) plus a sender-side check that the sender
  retains enough stv to back their own minted stETH shares
  ([`StvStETHPool.sol:817`](../../src/StvStETHPool.sol#L817)) — a holder with `mintedStethSharesOf == 0`
  transfers freely. Transfers are **not** allowlist-gated (see next bullet), so stv can reach a
  non-allowlisted address even on a strategy pool. Behavior is pinned by
  [`test/unit/stv-pool/Transfers.test.sol`](../../test/unit/stv-pool/Transfers.test.sol) and
  [`test/unit/stv-steth-pool/TransferBlocking.test.sol`](../../test/unit/stv-steth-pool/TransferBlocking.test.sol).
- What *is* non-portable is the **strategy position**, for a different reason: a forwarder is keyed by
  `keccak256(chainid, STRATEGY_ID, strategy, user)`
  ([`StrategyCallForwarderRegistry.sol:63`](../../src/strategy/StrategyCallForwarderRegistry.sol#L63)),
  so it's bound to the depositor's address. Moving stv does not move the aTokens/Mellow shares held in
  their forwarder. Making positions tokenized or secondary-tradable is therefore an explicit design
  problem (forwarder ownership handoff, or a wrapper), not something the stv token forbids.
- Strategy pools **require** an allowlist, and `Factory.createPoolFinish` allowlists only the strategy
  proxy ([`Factory.sol:629`](../../src/Factory.sol#L629)). `_checkAllowList` guards only `_deposit`
  ([`AllowList.sol:86`](../../src/AllowList.sol#L86)), so forwarders calling `mintWsteth`/`burnWsteth`
  are fine — but a strategy wanting forwarders to call `depositETH` directly would need them
  allowlisted too.
- Per-strategy plumbing: contract in `src/strategy/`, factory in `src/factories/` implementing
  `IStrategyFactory.deploy(pool, deployBytes)`, `initialize(admin, pauser)` via `OssifiableProxy`,
  `FeaturePausable` features + pause/resume roles, interfaces under `src/interfaces/<venue>/`, a
  `config/*.json`, a `script/Deploy*.s.sol`, unit tests with mocks, and a forked integration test.
- **Gap worth closing:** CLAUDE.md references `test/unit/aave/`, which does not exist — the Aave tests
  are integration-only (`test/integration/aave.test.sol`, `aave-mock.test.sol`). A mock-based unit
  suite is worth adding alongside the next strategy.

---

## 3. The six proposals

| # | Strategy | Congruent? | Exit | Oracle | Risk | Effort | Why |
|---|---|---|---|---|---|---|---|
| [01](01-morpho-leverage.md) | **Morpho Blue leverage** | Yes | Sync | No | High | L | The Chorus One design; fee-free callbacks, immutable isolated markets |
| [02](02-lending-router.md) | **Multi-venue lending router** | Yes | Sync | No | Low | M | The stRATEGY playbook; strictly dominates supply-only Aave |
| [03](03-pendle-fixed-rate.md) | **Pendle PT fixed-rate** | At maturity | Maturity | No* | Med | M | Only way to offer a fixed APR; absorbs the Ethena idea |
| [04](04-curve-lp.md) | **Curve wstETH/ETH LP** | Mildly no | Sync | No | Med | M | Only non-lending yield source left; conditional on fee data |
| [05](05-symbiotic-restaking.md) | **Symbiotic collateral** | Yes | Epoch | No | Med-High | M | wstETH is 64% of Symbiotic collateral; V1 vs V2 decision |
| [06](06-composite-router.md) | **Composite meta-strategy** | Inherited | Fan-out | No | Med | M | One pool = one strategy today; this lifts that limit |

\* PT-wstETH is oracle-free if `wstethOf` reports par. Effort: M ≈ 1–3 wks, L ≈ 3–6 wks, incl. tests.

---

## 4. Recommended sequencing

1. **[02] Lending router.** Low-risk, congruent, oracle-free, reuses everything `AaveStrategy`
   proved, and strictly improves on supply-only Aave. Immediately shippable; also builds the adapter
   pattern [06] later reuses.
2. **[01] Morpho leverage** — but consider it *instead of* finishing `AaveLeverageStrategy`, not
   after. Verified against Morpho source: `flashLoan` charges **no fee**, `onMorphoSupplyCollateral`
   fires before the collateral transfer, `repay` needs no authorization, and only `borrow` needs a
   single `setAuthorization`. Together these make the Morpho version cheaper *and* simpler than the
   Aave one, on top of immutable isolated markets vs governance-mutable e-mode params.
3. **[05] Symbiotic (V1)** — largest untapped wstETH venue, congruent, differentiated story for node
   operators. Target V1, not the five-week-old V2; see that file's V1/V2 table.
4. **[03] Pendle PT-wstETH** — the fixed-rate product. Gate on verifying live market depth first.
5. **[06] Composite** once there are ≥3 congruent children worth combining.
6. **[04] Curve** last, and only if the fee/emissions data clears the bar in its §Verdict.

**Shared prerequisite:** [03], [05] and [06] each independently asked for **per-strategy minting
caps**, which is a `StvStETHPool` change rather than a strategy change. Scope it once rather than
three times.

---

## 5. Honest gaps

Things I could not verify and that should be checked before committing effort:

- **Live APRs anywhere.** No current rate data for any venue; the April 2026 negative-carry figure is
  the only concrete rate datapoint and it's second-hand.
- **Pendle wstETH market depth and active maturities.** Markets exist; depth is unverified and
  determines whether [03] is viable at all.
- **Curve wstETH/ETH realised fee vs emissions APR.** [04] is explicitly gated on this.
- **Whether existing Symbiotic V1 curated wstETH vaults remain actively supported** post-V2 pivot.

---

## 6. Cut on review

Two proposals from the first draft were removed. Both were removed for structural reasons, not
because the underlying yield was uninteresting.

### Ethena sUSDe carry — *folded into [03](03-pendle-fixed-rate.md)*

Borrow stables against wstETH, hold sUSDe, harvest perp funding. Highest headline yield in the
original set (sUSDe realised roughly 4–30% across 2024–25, mostly 8–18%), and validated by stRATEGY's
Ethena allocation. **Cut because buying PT-sUSDe through [03]'s machinery strictly dominates it**:
same exposure, but the volatile funding rate is converted to a known fixed rate at purchase. Keeping a
separate contract for the floating version would mean building, auditing and operating a second
codepath for a strictly worse instrument. The surviving idea is documented in [03] as a possible
second market deployment — non-congruent, lower cap, explicitly not v1.

### Tokenized T-bill / RWA carry — *removed*

Borrow stables against wstETH, hold BUIDL/OUSG/USTB. Genuinely large market ($7–9B; BUIDL alone $2.8B
by April 2026) and it had one real architectural insight: `StvStrategyPool` **already requires an
allowlist**, so a KYC-gated user set is a prerequisite we uniquely already satisfy. That insight is
worth keeping.

**Cut because it isn't an engineering proposal.** Every hard part is off-chain: the token holder is
the user's CREATE2 forwarder, not the user, so each forwarder needs individual issuer whitelisting;
per-user positions collide directly with qualified-purchaser thresholds and per-subscription
minimums (§2.3.2); redemptions are T+1 *and calendar-bound*, so `finalizeRequestExit` can be
un-callable across a long weekend; and the issuer can freeze or force-transfer a position that still
owes pool debt. The first draft's own summary — "the contract is the easy part" and "legal review is
a hard prerequisite" — is the tell. It becomes viable only if an issuer confirms they will whitelist
counterfactual contract addresses at a workable minimum; that's a business-development question to
answer before any Solidity, not a strategy to schedule.

---

## 7. What the review changed

Beyond the two cuts:

- **[04] Curve — a mechanism error of mine, corrected.** The first draft's central objection was that
  wstETH's appreciation against ETH makes a correlated-pair LP continuously sell the winner. That is
  **wrong for a modern pool**: Stableswap-NG uses a rate provider for wstETH, centring the curve on
  wstETH's true accruing redemption rate. The drift objection is defused. The objection that survives
  is thinner and different — organic fee revenue on this pair is low (a single 0.30% swap costs a
  trader over a month of staking income, suppressing the very flow an LP earns from), making returns
  emissions-dependent. The proposal is now gated on data rather than rejected on a bad mechanism.
- **[05] Symbiotic — thesis updated for Core V2.** V2 launched 1 July 2026 and routes idle vault
  capital into Aave/Morpho. That partly collapses the "diversified from lending" argument and
  introduces a V1-vs-V2 choice that didn't exist in the first draft. Recommendation is now explicitly
  V1, with the reasoning laid out in a comparison table.
- **[01] Morpho — asserted claims replaced with verified ones.** Callback ordering, `onBehalf`
  authorization asymmetry and fee-free flash loans were checked against `morpho-blue/src/Morpho.sol`.
  All held. Added the custody caveat that follows from Morpho invoking the callback on `msg.sender`:
  wstETH transits the strategy mid-transaction rather than staying in the forwarder.
- **[06] Composite — a worry resolved.** The first draft flagged that fragmenting stv across child
  forwarders might reduce minting capacity. Checked: capacity is strictly linear in assets, so
  fragmentation is capacity-neutral (§2.5). The recommended custody model is safe on that axis.
- **Numbering** — the composite proposal moved from 08 to 06; cross-references updated.

---

## Sources

- [Lido V3 Is Live: Modular Infrastructure for a New Paradigm of Ethereum Staking](https://blog.lido.fi/lido-v3-is-live-modular-infrastructure-for-a-new-paradigm-of-ethereum-staking/)
- [Chorus One — Lido Vault Strategies Explained](https://chorus.one/articles/lido-vault-strategies-explained-how-lido-v3-unlocks-institutional-grade-staking-and-defi)
- [Lido V3 & Chorus One: Expanding Institutional ETH Staking with stVaults](https://blog.lido.fi/lido-v3-chorus-one-expanding-institutional-staking/)
- [Introducing the Lido stRATEGY Vault](https://blog.lido.fi/introducing-the-lido-strategy-vault/)
- [Lido debuts simplified Earn vaults with Veda and Mellow — Blockworks](https://blockworks.com/news/lido-earn-tab)
- [Morpho Docs — Flash Loans](https://docs.morpho.org/learn/concepts/flashloans/) and [`morpho-blue/src/Morpho.sol`](https://github.com/morpho-org/morpho-blue/blob/main/src/Morpho.sol)
- [Curve Docs — Stableswap-NG Pools Overview](https://docs.curve.finance/stableswap-exchange/stableswap-ng/pools/overview/)
- [MixBytes — Safe StableSwap-NG Deployment: Avoiding Risks from Volatile Oracles](https://mixbytes.io/blog/safe-stableswap-ng-deployment-how-to-avoid-risks-from-volatile-oracles)
- [wstETH Vaults on Symbiotic: The Leading Collateral Choice](https://www.inceptionlrt.com/blog/wstETH-symbiotic/)
- [Llama Risk — Current State of Symbiotic](https://llamarisk.com/research/current-state-of-symbiotic)
- [Symbiotic officially pivots to collateral markets with Core V2 launch — The Block](https://www.theblock.co/post/406862/symbiotic-officially-pivots-to-collateral-markets-with-core-v2-launch)
- [Symbiotic Launches Core V2, Bringing Shared Collateral to Insurance, Credit, and Tokenized Assets](https://www.globenewswire.com/news-release/2026/07/01/3320589/0/en/symbiotic-launches-core-v2-bringing-shared-collateral-to-insurance-credit-and-tokenized-assets.html)
- [Ethena Docs — Funding Risk](https://docs.ethena.fi/solution-overview/risks/funding-risk)
- [MixBytes — Yield Tokenization Protocols: Pendle](https://mixbytes.io/blog/yield-tokenization-protocols-how-they-re-made-pendle)
- [Pendle — Markets](https://app.pendle.finance/)
- [Complete List of DeFi Vaults & Yields — vaults.fyi](https://blog.vaults.fyi/complete-list-of-defi-vaults-yields-updated-daily/)
