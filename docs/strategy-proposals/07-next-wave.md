# Second research pass — what to build after the current set

Research date: **2026-08-13**. Supersedes the ranking in [00-overview.md](00-overview.md) §4 (that pass
was 2026-08-08, before 01/02/05/06 shipped).

## Where we are

| Proposal | Status |
|---|---|
| `AaveStrategy` / `AaveLeverageStrategy` (Aave **V3**) | shipped |
| `MellowStrategy`, `GGVStrategy` | shipped |
| [01] `MorphoLeverageStrategy` | shipped |
| [02] `LendingRouterStrategy` + `AaveVenueAdapter` / `MorphoVenueAdapter` | shipped |
| [05] `SymbioticStrategy` (Core V1) | shipped |
| [06] `CompositeStrategy` | shipped (integration test: Morpho + Symbiotic) |
| [03] Pendle PT fixed-rate | blocked (market-depth check failed 2026-08-11) |
| [04] Curve wstETH/ETH LP | shelved (no wstETH/ETH pool; fees+emissions lose to lending) |

Two things changed the calculus since the first pass:

- **`LendingRouterStrategy` exists**, so "add venue X" is now an `ILendingVenueAdapter` — five view
  functions returning `Call[]` ([`ILendingVenueAdapter.sol:34`](../../src/interfaces/lending/ILendingVenueAdapter.sol#L34)),
  not a strategy. Marginal cost of a new *supply* venue collapsed from weeks to days.
- **`CompositeStrategy` exists**, so a thin/low-capacity venue no longer has to carry a whole pool on
  its own — it can be a capped child. That lowers the bar for anything liquidity-constrained.

Consequence: the interesting question is no longer "which venue pays most" (adapters are cheap) but
**which venue needs a genuinely new contract shape**, and **what breaks if we do nothing**.

---

## Macro context (two facts that gate the whole leverage family)

1. **The carry is positive but thin.** ~2.6% consensus yield vs ~1.5% WETH borrow ⇒ roughly **+1.1pp**
   unlevered spread as of Aug 2026 — better than the April 2026 negative-carry datapoint quoted in
   [00-overview.md](00-overview.md) §1, but a ~1pp spread levered 4x is still a bet, not a product.
2. **EIP-8363 ("Tapered Issuance Burn", draft 2026-08-04)** would burn a rising share of validator
   rewards, reaching **0% staking yield at a 50% staking ratio**. Loops only clear when staking yield
   beats borrow by ~1–1.5pp, so this is an *existential* risk to `AaveLeverageStrategy` /
   `MorphoLeverageStrategy`, not a haircut. Aave's and ether.fi's founders are publicly opposed and
   passage looks unlikely — but the exposure argues for a **rate-aware entry gate** (already flagged in
   the first pass, still not built) before adding any more leverage surface.

---

## The list — 10 candidates, ranked

> **Update 2026-08-13 (post-Step-0): A1 is PAUSED, and the reason invalidates part of this ranking.**
> Source research for A1 found that **wstETH is a collateral-only asset on Aave in both v3 and v4**, so
> a supply-only Aave venue earns structurally 0% — including the v3 one already shipped. v4 also has no
> flash-loan primitive, and the carry is negative. Full write-up:
> [`../aave-v4-integration-notes.md`](../aave-v4-integration-notes.md). Read the A1 and A2 sections
> below with that correction in mind.

| # | Candidate | Shape | Congruent | Oracle | Effort | Verdict |
|---|---|---|---|---|---|---|
| A1 | **Aave V4 adapter + e-mode spoke leverage** | adapter + strategy | Yes | No | M–L | ~~Build. Not optional.~~ **Paused 2026-08-13** |
| A2 | **Router venue pack — Euler v2, Spark, Fluid Lending** | 3 adapters | Yes | No | S | **Build.** |
| A3 | **Fluid smart-collateral wstETH/ETH vault** | new strategy | Yes | No | M | **Build** — NFT gate checked, clears |
| B1 | **Balancer v3 wstETH/WETH (StableSurge)** | new strategy | Mildly no | No | M | Replaces [04]; still fee-gated |
| B2 | **EigenLayer wstETH restaking** | adapter-ish, reuses [05] shape | Yes | No | S–M | Only as a composite child |
| B3 | **Liquity V2 trove + sBOLD carry** | new strategy | **No** | Yes* | M–L | Research only |
| C1 | **Morpho Midnight fixed-rate** | new strategy | Yes | No | M | Blocked — recheck Q4 2026 |
| C2 | **Symbiotic Core V2 migration** | rework of shipped [05] | Yes | No | M | Watch, don't act yet |
| C3 | **Market-neutral / hedged staking (perp overlay)** | new everything | n/a | Yes | XL | Research only |
| C4 | **Reward-claim module (Merkl et al.)** | cross-cutting infra | n/a | No | S | Build alongside A2 |

\* Liquity is oracle-free for its own accounting, but `wstethOf()` on a BOLD-denominated position is not.

### A1 — Aave V4 adapter + e-mode spoke leverage · ~~highest priority~~ **paused 2026-08-13**

> **Outcome.** Step 0 was executed and the thesis below did not survive it. Three findings, all
> source-verified against `aave/aave-v4@2524fe40` and mainnet block 25,747,165:
>
> 1. **The venue earns nothing, and neither does the v3 venue we already run.** wstETH is not borrowable
>    on any v4 spoke (`borrowable == false` on all three), and on v3 `borrowingEnabled` (bit 58) reads
>    `0` for wstETH. Since the strategy's wstETH asset and its stETH-share debt both track staking yield
>    and cancel, the venue's supply APY is the whole return. On Aave that is zero, by design, in both
>    versions. The "V3 surface we integrate against is the one liquidity is leaving" framing below is
>    still true but much less consequential than it reads: what we would be preserving is a
>    zero-yield collateral slot.
> 2. **v4 ships no flash loan.** `rg -i flash` over the whole repo returns zero matches, so the leverage
>    milestone's build leg has nothing to port onto.
> 3. **The carry is negative**: stETH 2.20% APR vs 2.556% WETH borrow on the v4 Lido spoke (v3: 2.105%).
>    The +1.1pp in [§Macro](#macro-context-two-facts-that-gate-the-whole-leverage-family) held on
>    neither leg.
>
> The e-mode spoke *does* exist and is live and well-capitalised (Lido spoke, 95.5% CF, 5,204 wstETH of
> headroom) — the architecture guess below was right. It is the economics that fail.
>
> **Un-pause on:** wstETH becoming borrowable on a v4 spoke, or v3 WETH borrow depth deteriorating
> enough to threaten the shipped leverage strategies.

Aave V4 went live on Ethereum mainnet **2026-03-30** with a hub-and-spoke architecture (3 Liquidity
Hubs, 11 spokes), Lido among the launch partners, and dedicated **e-Mode spokes for price-correlated
collateral/borrow pairs** — i.e. exactly the wstETH-collateral / ETH-debt shape both leverage
strategies use. It has since expanded (Avalanche, 2026-07), and DeFi Saver shipped a one-transaction
V3→V4 position migration tool on **2026-08-04**.

This is the only item on the list that is *maintenance*, not upside: **the V3 surface we integrate
against is the one liquidity is leaving.** And it does not port for free — V4 splits `supply` /
`borrow` / `repay` / `withdraw` across Spoke contracts that talk to the Hub via `draw()` / `restore()`,
with Hub-level accounting that differs from V3's per-asset state. A supply-only adapter is a modest
rewrite; `AaveLeverageStrategy`'s flash-loan + credit-delegation legs need real rework (V4 flash-loan
and delegation semantics must be re-verified against `aave/aave-v4` source, not assumed).

Sequence it as: (1) `AaveV4VenueAdapter` for the router — small, ships fast, hedges the migration;
(2) leverage support once V4 caps and e-mode params on the Lido spoke are non-conservative enough to
matter. Do **not** delete the V3 path; run both venues side by side in the router and let liquidity
decide.

### A2 — Router venue pack: Euler v2, Spark, Fluid Lending · **cheapest yield per line of code**

Three adapters, one PR each, all congruent / sync-exit / oracle-free, all reusing
`ILendingVenueAdapter` verbatim:

- **Euler v2** — ~$890M TVL on Ethereum (Apr 2026), wstETH escrow vaults ~$210M. EVK vaults are
  ERC-4626, so `supplyCalls` = `approve` + `deposit`, `withdrawCalls` = `withdraw`, `balanceOf` =
  `convertToAssets`. Roughly the minimum possible adapter. One wrinkle worth checking: escrow vaults
  are collateral-only and borrowing is enabled through the EVC — for a supply-only router that's
  irrelevant, and it's fine to ignore the EVC entirely.
- **Spark (SparkLend)** — an Aave V3 fork, so in the best case `AaveVenueAdapter` is reusable with a
  different pool address and no new contract at all. Validated by Lido's own stRATEGY vault allocating
  there. **⚠️ Check `borrowingEnabled` on Spark's wstETH reserve before writing anything** — being an
  Aave v3 fork, it may inherit the collateral-only wstETH configuration that makes the Aave venues pay
  zero (see the A1 update above). If borrowing is off, drop Spark rather than ship a zero-yield adapter.
- **Fluid Lending** — the plain `fToken` (ERC-4626) side of Fluid, separate from A3's vault product.

Doing all three at once also makes the router's venue-selection and rebalancing logic actually earn
its keep — with two venues it's barely a router.

### A3 — Fluid smart-collateral wstETH/ETH vault · **the Curve thesis, done right**

Fluid (Instadapp) unifies lending and a DEX so the *same* capital earns lending interest and swap
fees; ~$1.6B TVL across Ethereum/Arbitrum/Base/Polygon as of Apr 2026. Its "Smart Collateral / Smart
Debt" vaults let a **wstETH↔ETH LP position itself be the collateral** while the debt is also an LP
position, at LTVs quoted up to ~95%.

Why this is more interesting than the shelved [04]: the LP is wstETH/ETH — an ETH-correlated pair
whose value is congruent with our wstETH-denominated debt — and the fee income comes bundled with
lending yield instead of competing with it. It answers [04]'s actual objection (organic fee revenue on
this pair is too thin to stand alone) rather than re-litigating it. It is also the closest thing on
the market to what our pool structurally wants: leverage on a pair that cannot de-correlate.

**NFT gate — checked 2026-08-13, it clears.** Fluid vault positions are ERC-721s, and
[`StrategyCallForwarder`](../../src/strategy/StrategyCallForwarder.sol) implements **no
`onERC721Received`** (constraint [00-overview.md](00-overview.md) §2.3.1), so this looked like a
blocker. It isn't — Fluid avoids `_safeMint` *on purpose*. From `VaultFactoryERC721.mint`
([`vault/factory/main.sol`](https://github.com/Instadapp/fluid-contracts-public/blob/main/contracts/protocols/vault/factory/main.sol)):

```solidity
function mint(uint256 vaultId_, address user_) external returns (uint256 tokenId_) {
    if (msg.sender != getVaultAddress(vaultId_)) revert FluidVaultError(ErrorTypes.VaultFactory__InvalidVault);
    tokenId_ = _mint(user_, vaultId_);
    emit NewPositionMinted(msg.sender, user_, tokenId_);
}
```

with an explicit comment that `_mint()` is used instead of `_safeMint()` specifically "to allow any
msg.sender to receive ERC721 without onERC721Received holder". **No forwarder change, no core-contract
change, no custody compromise** — A3 stays a self-contained strategy.

Two related findings from the same read of
[`vaultT1/coreModule/main.sol`](https://github.com/Instadapp/fluid-contracts-public/blob/main/contracts/protocols/vault/vaultT1/coreModule/main.sol),
both of which suit our shape:

- **The NFT is minted to `msg.sender`**, not to a `to_` parameter — `nftId_ = VAULT_FACTORY.mint(VAULT_ID, msg.sender)`.
  So the forwarder calling `operate` becomes the owner automatically. This is the *good* case: it
  matches `AaveStrategy`'s per-user custody exactly, with no `onBehalf` indirection.
- **Ownership is enforced only on the value-extracting legs:**
  `if ((newCol_ < 0 || newDebt_ > 0) && VAULT_FACTORY.ownerOf(nftId_) != msg.sender) revert Vault__NotAnOwner;`
  Withdraw and borrow must come from the forwarder; **deposit and payback are permissionless**. Useful
  (the strategy can top up or repay a position without owning it) but worth noting for `wstethOf()`:
  a third party can push collateral into a user's position from outside, so position value is not
  solely a function of our own calls. Not a safety issue — it only ever increases collateral — but
  don't write accounting that assumes otherwise.

Remaining gate: the 20x/39x figures circulating for this vault are marketing. Our ceiling is
`1/reserveRatio` from the pool ([00-overview.md](00-overview.md) §2.5) and must be quoted from pool
config regardless of what Fluid allows. Also still to verify against a *deployed* vault (the above is
`main` branch source): that the mainnet wstETH↔ETH smart-collateral vault is a T1-family vault using
this same factory/`operate` path, since the smart-collateral variants (T2/T3/T4) have their own
modules.

### B1 — Balancer v3 wstETH/WETH · **the surviving version of [04]**

Balancer's canonical LST pool, with a **StableSurge hook** that raises fees when a trade pushes the
pool off balance and lowers them when a trade restores it — which is the mechanically right answer to
[04]'s "one 0.30% swap costs a trader a month of staking income" problem: fees are cheap on
balancing flow and expensive on toxic flow. Rate-provider-centred like Stableswap-NG, so the drift
objection stays defused.

But the size is small — roughly $7.75M TVL against ~$30.7M 30-day volume on the v3 pool — implying
low single-digit fee APR before incentives. **Same verdict as [04], different reason:** gated on
realised fee APR clearing the lending baseline. The difference now is that `CompositeStrategy` means
it doesn't need to clear it *alone* — it can be a small capped child for diversification away from
lending-protocol risk. That is the only framing under which I'd build it.

### B2 — EigenLayer wstETH restaking · **only as a second composite child**

EigenLayer supports wstETH as an LST strategy, on-chain slashing went live in early 2026, and
Programmatic Incentives v2 raised the restaker share of EIGEN incentives from 1% → 4%. Exit is
request → escrow → claim, which is **the same third shape `SymbioticStrategy` already implements** —
so this is largely a re-parameterisation of code we own rather than new design.

Ranked low anyway: it buys a second dose of an exposure ([05]) we already have, with token-denominated
rewards that the per-user forwarder must claim individually (see C4). Build it only if a specific
counterparty asks for EigenLayer specifically, or to give the composite two independent restaking
venues.

### B3 — Liquity V2 trove + sBOLD · **structurally interesting, economically unproven**

Liquity V2 takes wstETH collateral (83.33% LTV) in its own isolated branch, and lets the borrower
**set their own interest rate**; BOLD can then sit in that branch's Stability Pool. The per-address
trove model is an unusually clean fit for our per-user forwarders — one forwarder, one trove, no
netting penalty for once, and Liquity is immutable so there's no governance-parameter risk.

Two reasons it stays research-only. **Non-congruent**: the position is BOLD-denominated against
wstETH-denominated pool debt, so `wstethOf()` needs a price — exactly the oracle dependency every
shipped strategy avoids. And **redemptions**: BOLD redemptions hit the lowest-interest-rate troves
first, so a passive per-user trove gets redeemed against (collateral swapped out for debt reduction)
unless someone actively manages the rate — that "someone" is a keeper we don't have, per user. Revisit
only if we ever accept a keeper role in the architecture.

### C1 — Morpho Midnight · **the fixed-rate slot, still empty**

[03] (Pendle) is blocked on depth. Morpho **Midnight** — a protocol-level fixed-rate/fixed-term credit
system, launched **2026-07-21** — is the natural replacement thesis: fixed rates built into the
protocol rather than layered on a variable-rate market. But right now it launched **on Base**, seeded
with cbBTC/USDC, and liquidity is explicitly described as thin. No wstETH market, wrong chain.

**Verdict: the fixed-rate product remains unbuildable, and the reason has moved from Pendle to the
whole category.** Recheck both Pendle wstETH depth and Midnight's Ethereum/wstETH status in Q4 2026;
build whichever clears first. Nothing to do before then.

### C2 — Symbiotic Core V2 · **watch, don't migrate**

V2 launched 2026-07-01 and routes idle vault collateral into Aave/Morpho for base yield (claimed ~70%
capital-efficiency gain over standalone pools). Early adopters are credit/insurance/RWA-side (Nexus
Mutual, Cap, Midas, Fasanara) — not wstETH restaking. Our V1 pin ([05]'s decision, recorded in memory)
still looks right, and V2's Aave/Morpho routing partly *duplicates* exposure we already have via [02].
Re-evaluate when a curated **wstETH** V2 vault with real TVL exists; until then this is a note in the
strategy's docs, not work.

### C3 — Market-neutral / hedged staking · **the one genuine gap, and it's expensive**

Lido's own stVault operator roundup names two advanced strategy categories: looped staking (we have
it, twice) and **market-neutral designs that hedge directional ETH exposure while capturing staking
yield** (we have nothing). Ethena proves the economics — spot staking yield plus perp funding, which
has run 8–15%+ in positive-funding regimes.

Every part of it fights this codebase: a perp hedge needs a price oracle and margin management
(§2.2 says no oracles in consensus-critical paths), per-user forwarders mean **N separate hedges** with
N sets of margin calls and liquidation risk (§2.3.2), and funding can go negative for extended periods.
The honest framing is that this is a *pooled* product, not a per-user-forwarder product — it would
want netting at the strategy level, which is a different architecture from the one we've committed to.
Worth a design memo before anyone assumes it's a strategy-sized task; it isn't.

### C4 — Reward-claim module · **small, unglamorous, unblocks yield we already earn**

Several venues now pay a meaningful part of their return in separately-claimable incentives (Merkl
campaigns for wstETH are live and referenced by Summer.fi's ETH vault, EigenLayer's EIGEN incentives,
Symbiotic/curator rewards). With per-user forwarders, **nobody claims them today** — and per-user
claiming has fixed gas cost that can exceed the reward for small depositors (§2.3.2).

Scope it as a permissionless `claimRewards(user, Call[] calldata)`-style path validated against an
admin-set allowlist of claim targets, plus a decision on whether claimed tokens are swept to the user
or converted. Small, but it's the difference between quoting gross and net APR honestly. Do it
alongside A2.

---

## Dropped / unchanged

- **Contango, Gearbox and other leverage aggregators** — redundant. We build leverage natively through
  the pool at a capacity ceiling (`1/reserveRatio`) no external venue can beat, and routing through a
  third party adds a fee layer and a trust dependency for nothing.
- **Tokenized T-bill / RWA carry** — unchanged from [00-overview.md](00-overview.md) §6. Aave
  **Horizon** has matured (Superstate USTB/USCC, Centrifuge JTRSY/JAAA, $1B deposit target for 2026),
  which makes the *venue* real, but every blocker was off-chain: per-forwarder issuer whitelisting,
  qualified-purchaser minimums, calendar-bound T+1 redemption. Still a BD question, not an
  engineering one.
- **Floating sUSDe / stablecoin carry** — unchanged: non-congruent, and buying the fixed version was
  always the better trade. Parked behind C1.
- **[04] Curve wstETH/ETH** — formally superseded by B1. No wstETH/ETH Curve pool exists; if we ever
  do correlated-pair LP, do it on Balancer v3 or inside Fluid (A3).
- **LRTs (ether.fi, Renzo, Kelp)** — they take ETH and stake it. Our pool already stakes natively; this
  would be paying a second protocol fee to duplicate our own product.

## Recommended order

~~**A1 (V4 adapter) → A2 (venue pack) + C4 (claims) → A1 (V4 leverage) → A3 (Fluid)**~~

**Revised 2026-08-13, after A1's Step 0: A2 (venue pack) + C4 (claims) → A3 (Fluid). A1 is paused.**

Everything below that line is conditional on data that doesn't exist yet.

The A1 finding generalises into a **test every remaining venue candidate must pass first: is wstETH
actually borrowable on the target market?** If it is not, the venue pays zero no matter how large or
well-branded it is, because our wstETH asset nets against our stETH-share debt and only the venue's
supply APY is left over. This kills the Aave venues in both versions, it is an open question for
Spark and for Euler's escrow vaults (A2), and it is the reason
[`MorphoVenueAdapter`](../../src/strategy/adapters/MorphoVenueAdapter.sol) — which supplies wstETH as
a market's *loan token* — is the right precedent to copy rather than
[`AaveVenueAdapter`](../../src/strategy/adapters/AaveVenueAdapter.sol).

It also raises a question this pass did not ask: **what is the shipped Aave v3 venue actually
contributing?** By the same arithmetic, approximately nothing. Worth a deliberate look at whether it
should stay registered in the router — not urgent, and not a code change, but it should not keep being
assumed to earn.

Also still outstanding from the first pass and now wanted by more callers: **per-strategy minting
caps** on `StvStETHPool` (a pool change, not a strategy change), and the **rate-aware entry gate** for
the leverage family that EIP-8363 makes newly urgent.

---

## Sources

- [Aave V4 is Live on Ethereum](https://aave.com/blog/aave-v4-live-ethereum) · [Aave v4 Overview (docs)](https://aave.com/docs/aave-v4) · [Aave Spokes (docs)](https://aave.com/docs/aave-v4/liquidity/spokes) · [Aave V4 launches on Ethereum mainnet — The Block](https://www.theblock.co/post/395617/aave-v4-launches-ethereum-mainnet)
- [Aave Horizon Launches](https://aave.com/blog/horizon-launch)
- [DeFi Saver Newsletter: August 2026](https://blog.defisaver.com/defi-saver-newsletter-august-2026/) (V3→V4 migration tool; EIP-8363 impact on LST loopers)
- [EIP-8363: Ethereum's Tapered Issuance Burn](https://defiprime.com/ethereum-tapered-issuance-burn-eip-8363) · [Aave and ether.fi founders lead opposition — The Defiant](https://thedefiant.io/news/blockchains/eip-8363-staking-issuance-burn-reaction-kulechov-silagadze) · [CryptoSlate on the loop economics](https://cryptoslate.com/if-ethereums-proposed-54-reward-cut-passes-defis-favorite-loop-threatens-to-become-a-daily-loss-machine/)
- [Fluid Technical Docs](https://docs.fluid.instadapp.io/) · [Introducing Fluid DEX](https://blog.instadapp.io/fluid-dex/) · [Understanding Fluid — Messari](https://messari.io/report/understanding-fluid-a-comprehensive-overview)
- [Euler V2 — DefiLlama](https://defillama.com/protocol/euler-v2)
- [Balancer — canonical LST pool (wstETH/wETH, StableSurge hook)](https://x.com/Balancer/status/2044478655569793248)
- [Liquity V2 — Borrowing and Multiply (docs)](https://docs.liquity.org/v2-faq/borrowing-and-liquidations) · [Guide: Liquity V2](https://www.liquity.org/blog/guide-liquity-v2)
- [Morpho launches Midnight on Base — The Block](https://www.theblock.co/post/409062/morpho-midnight-fixed-rate-lending-protocol-base-onchain-credit-markets) · [Morpho V2 fixed-rate markets](https://morpho.org/blog/morpho-v2-liberating-the-potential-of-onchain-loans/)
- [Symbiotic pivots to collateral markets with Core V2 — The Block](https://www.theblock.co/post/406862/symbiotic-officially-pivots-to-collateral-markets-with-core-v2-launch)
- [EigenLayer: Activating Additional Rewards for Restaked LSTs — p2p.org](https://p2p.org/economy/eigenlayer-activating-additional-rewards-for-restaked-lsts/)
- [Chorus One — Lido Vault Strategies Explained](https://chorus.one/articles/lido-vault-strategies-explained-how-lido-v3-unlocks-institutional-grade-staking-and-defi) · [Lido V3 stVaults mainnet rollout — The Block](https://www.theblock.co/post/387769/lido-stvaults-mainnet)
- [wstETH APY — vaults.fyi (updated 2026-08-12)](https://blog.vaults.fyi/wsteth-yield/) · [Inside the Microstructure of Aave Lending Markets — Coin Metrics](https://coinmetrics.substack.com/p/state-of-the-network-issue-365)
