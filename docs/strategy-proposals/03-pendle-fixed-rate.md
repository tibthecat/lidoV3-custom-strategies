# 03 — Pendle Fixed-Rate / PT Strategy (`PendlePTStrategy`)

**Congruent:** yes *at maturity only* · **Exit:** sync (market sell) or async (maturity redeem) ·
**Oracle:** partial · **Risk:** medium · **Effort:** M (1–3 wks)

**Status: BLOCKED (as of 2026-08-11)** — live PT-wstETH mainnet liquidity fails the depth bar this doc
itself sets (open question 4). Do not start implementation until that's rechecked and passes.

---

## Description

Give users a **fixed** wstETH-denominated yield instead of a floating one, by buying Pendle
**Principal Tokens** at a discount and holding to maturity.

Pendle splits a yield-bearing asset into a PT (redeemable 1:1 for the underlying at maturity) and a
YT (entitled to all yield until maturity). Buying PT below par locks a known APY: the worked example
from the research — PT-USDe at ~$0.917 with a June 2026 maturity, i.e. 1,000 PT for $917 redeeming
at $1,000, ≈ 8.8% fixed — is the exact mechanic, applied here to a wstETH market.

Flow: user supplies ETH → stv, mints wstETH, strategy swaps wstETH → PT-wstETH in the Pendle AMM
(via the Pendle Router, with a caller-supplied `minPtOut`), and the PT sits in the user's forwarder.
At maturity the PT redeems to wstETH with no market interaction and no slippage — which is where the
debt-congruence lands cleanly. Before maturity, exiting means selling PT back into the AMM at
whatever the market pays.

The interesting product framing: users who mint wstETH against their stv are *paying* a floating
liability and would be receiving a *fixed* asset yield. That's a genuine rate view, and it's the only
strategy in this set that offers it.

### Absorbed: the Ethena carry proposal

An earlier draft of this research included a standalone **Ethena sUSDe carry** strategy — borrow
stablecoins against wstETH collateral, hold sUSDe, harvest the perp funding rate. It has been
**removed and folded in here**, because a fixed-rate wrapper strictly dominates it.

sUSDe's realised APY ran roughly **4%–30% across 2024–2025**, mostly clearing 8–18% — attractive, but
that volatility *is* the product's central defect: the yield is a funding rate that can collapse to
near zero (Ethena's reserve fund and its shift into liquid stables cushion negative funding, so the
realistic bad case is "APY → 0", not principal loss). Buying **PT-sUSDe** through the same Pendle
machinery described here converts that volatile carry into a known fixed rate at purchase, which
removes the defect while keeping the yield.

So if Ethena exposure is wanted, the right shape is **a PT-sUSDe market inside this strategy**, not a
separate contract. Two caveats that come with it, both material:

- **PT-sUSDe is non-congruent** (overview §2.1) in a way PT-wstETH is not. A USD-denominated PT
  redeems to USDe, not wstETH, so exiting requires a swap back and the position carries USD/ETH
  basis risk against the pool's stETH-share debt. PT-wstETH has neither problem.
- It inherits USDe depeg and centralised-venue hedging risk that PT-wstETH does not.

Recommendation: **ship PT-wstETH first**, and treat PT-sUSDe as a later, separately-configured
deployment of the same contract with a lower minting cap — not as part of v1. See open question 5.

## Advantages

- **Predictable, quotable APY.** Uniquely marketable — "X% fixed until <date>" — versus every other
  strategy here, which can only quote trailing yield. Strong institutional appeal, and it pairs
  naturally with the KYC-gated strategy pools this repo already requires.
- **Congruent at maturity, with zero exit slippage.** Held to term, PT-wstETH → wstETH is a
  contractual 1:1 redemption. No swap, no oracle, no liquidity dependency at the moment that matters
  most (repaying the pool's minted-stETH-share debt).
- **No liquidation risk.** Unlike [01](01-morpho-leverage.md), there is no borrow position against
  the strategy asset and nothing to liquidate. The downside is bounded by PT price, not unbounded.
- **Discount is a yield floor, not a bet on incentives.** The return comes from the PT/YT pricing
  identity enforced by the AMM and arbitrageurs, not from emissions that can be cut.
- **Fits the existing async exit precedent.** Pendle's maturity is a known timestamp, which is a
  *simpler* async model than Mellow's redeem queue — the "is it ready" check is `block.timestamp >=
  expiry`, no queue state to read.
- Mature, heavily-audited protocol with an established wstETH market history.

## Disadvantages

- **Pre-maturity exit has real, unbounded-in-practice slippage.** If a user needs out early, they
  sell PT into the AMM. In a stressed market PT can trade well below its accrual curve, so an early
  exit can return materially less wstETH than was minted — a direct shortfall against the pool debt.
  This is the central risk and it interacts badly with the pool's own withdrawal expectations.
- **Term/rollover management is unavoidable operational work.** PT matures. Someone has to redeem and
  either return funds or roll into the next expiry pool. Per-user positions (overview §2.3.2) means N
  rollovers per maturity, each a transaction. Rolling also re-exposes the user to entry slippage and
  a *different* fixed rate, so it's arguably a decision the user must consent to rather than something
  a keeper does silently.
- **`wstethOf()` is genuinely ambiguous before maturity.** PT is not wstETH. Options: report PT
  balance at par (overstates today's value, understates nothing at maturity), report the AMM's
  current quote (oracle dependency the codebase avoids — and a manipulable one), or report
  amortised accrual. None is clean. Recommend par + a separate `previewRedeemWsteth()` for UIs, and
  document loudly that `wstethOf` is a maturity value.
- **The locked APY decays for late entrants.** PT discounts narrow toward expiry, so users entering
  the same pool at different times get very different fixed rates. Front-end must quote per-entry,
  and the strategy shouldn't imply a single pool-wide APY.
- **AMM liquidity is per-maturity.** A thinly-traded new expiry means bad entry pricing; the
  strategy needs a `minPtOut` floor on every entry (same shape as `ISwapAdapter`'s slippage floor).
- Pendle markets for wstETH may not exist on Hoodi at all — integration testing will be mock-only.

## Implementation plan

**New interfaces** — `src/interfaces/pendle/`:
- `IPendleRouter.sol` — `swapExactTokenForPt`, `swapExactPtForToken`, `redeemPyToToken`, and the
  `ApproxParams` / `TokenInput` / `TokenOutput` / `LimitOrderData` structs (these are chunky; keep
  them minimal and only encode what we call).
- `IPendleMarket.sol` — `readTokens()`, `expiry()`, `isExpired()`.
- `IPendlePrincipalToken.sol` — ERC20 + `expiry()`, `isExpired()`.
- `IPendleOracle.sol` — only if open question 2 resolves toward on-chain quotes.

**New contracts:**
- `src/strategy/PendlePTStrategy.sol` — `IStrategy`, `AllowList`, `FeaturePausable`,
  `StrategyCallForwarderRegistry`. Immutables: `POOL`, `WSTETH`, `PENDLE_ROUTER`, `PENDLE_MARKET`,
  `PT`, `EXPIRY`. Features: `SUPPLY_FEATURE` plus `EARLY_EXIT_FEATURE` so the admin can disable
  pre-maturity selling independently (useful in a liquidity crisis, and it makes the risk explicit).
  Follow `AaveStrategy` for `stvOf`/`mintedStethSharesOf`/`burnWsteth`/`requestWithdrawalFromPool`
  verbatim.
- `src/factories/PendlePTStrategyFactory.sol` — `STRATEGY_ID =
  keccak256("strategy.pendle-pt.v1")`; `deployBytes = abi.encode(bool allowListEnabled, address
  market)`. **One deployment per maturity** (see open question 1).

**Key signatures:**
```
supply(address referral, uint256 wstethToMint, bytes params)
  // params: abi.encode(uint256 minPtOut, ApproxParams approx)
requestExitByWsteth(uint256 wsteth, bytes params)
  // params: abi.encode(bool waitForMaturity, uint256 minWstethOut)
  //  - post-expiry  -> redeemPyToToken, synchronous, no slippage; record request as settled
  //  - pre-expiry   -> swapExactPtForToken with minWstethOut; requires EARLY_EXIT_FEATURE active
finalizeRequestExit(bytes32 requestId)   // bookkeeping, AaveStrategy precedent
ptBalanceOf(address user) view
wstethOf(address user) view              // = PT balance at par; see open question 2
previewRedeemWsteth(address user) view   // live AMM quote, UI-only
EXPIRY() / isExpired()
```

**Steps:**
1. Settle the maturity/rollover model (open question 1) — it determines whether this is one contract
   or a family, and it's the hardest design call here.
2. Interfaces + `MockPendleRouter`/`MockPendleMarket`/`MockPT` in `test/mocks/` — mocks need a
   settable PT price and a togglable expiry to test both exit branches.
3. Implement supply with `minPtOut`, then the two exit branches, then views.
4. Tests — `test/unit/pendle/`: entry slippage floor, post-expiry redeem is exact 1:1, pre-expiry sell
   at a discount produces a shortfall and that shortfall is *observable* (assert the user cannot
   `burnWsteth` the full minted amount — this is the case most likely to surprise in production),
   `EARLY_EXIT_FEATURE` gating, exit idempotency, expiry boundary.
   Integration: forked mainnet against a live wstETH market.
5. Deploy scripts + `config/mainnet-pendle-<expiry>.json`.
6. **Operational runbook** for maturity handling — non-optional deliverable for this one.

## Open questions

1. **Rollover model.** Three options: (a) one strategy per maturity, pool retired at expiry, users
   must exit and re-enter a new pool — simplest and most honest, worst UX; (b) admin-settable market
   address so the same strategy rolls to the next expiry, with a keeper rolling all users —
   best UX, but silently changes each user's fixed rate and re-charges slippage; (c) keeper rolls
   only users who opted in, others auto-redeem to idle wstETH at expiry. Recommend (c) — but it's the
   most work. Which do you want?
2. **`wstethOf` semantics.** Par vs live quote. I recommend par (oracle-free, matches the codebase's
   stated aversion) with a clearly-named UI-only preview. Confirm — this affects how any downstream
   consumer of `IStrategy` reads position value.
3. **Should the pool cap minting for this strategy?** Because pre-maturity exit can be short against
   the debt, a lower minting cap than the congruent strategies would be prudent. Is per-strategy
   minting capacity something you'd want to add (it isn't in the pool today)?
4. **Is there a live Pendle wstETH market with enough depth for your target TVL?**
   `RESOLVED — NO, as of 2026-08-11.` Checked `app.pendle.finance` directly (chain 1 / Ethereum
   mainnet). Two PT-wstETH markets exist:
   - **27 Aug 2026** expiry — 15 days left at time of check. Not a viable integration target: build
     time alone would eat most or all of its remaining life.
   - **30 Dec 2027** expiry — 505 days left, the only one with runway. Total liquidity $3.47M, TVL
     $3.83M, but **±10% price-impact depth is only $53,338** — a single mid-five-figure trade moves
     the price 10%. 24h volume was **$0**. The market's own UI was showing a live banner: *"The
     market is out of its intended range (3.00%–7.25%). Please place limit orders to continue trading
     effectively"* — ordinary AMM swaps were already degraded. Implied (fixed) APY was ~2.04%, close
     to or below plain floating stETH staking, so there's little rate premium on offer either.
   - For scale: the stablecoin PT markets on the same page (AUSD, sUSDe, strUSD) had $8M–$89M of
     ±10% depth — PT-wstETH depth is roughly two orders of magnitude below that.
   - **Conclusion: this proposal is not worth building today.** Per this doc's own bar ("worthless
     without adequate depth"), the gate fails. Re-check `app.pendle.finance` before reviving this —
     either a new, longer-dated wstETH market needs to launch with real liquidity, or depth on the
     Dec 2027 market needs to grow substantially.
5. **PT-sUSDe as a second deployment?** Per the absorbed-proposal note above — same contract,
   different market, non-congruent, lower cap. Worth doing only after PT-wstETH is live, and only if
   there's demand for dollar-denominated yield. Do you want it scoped now or deferred entirely?
