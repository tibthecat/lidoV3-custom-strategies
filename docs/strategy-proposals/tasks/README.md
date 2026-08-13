# Copy-paste task briefs

One file per strategy. **Each file is 100% prompt** — select all, paste into a new Claude Code
session opened in this repo. No preamble to strip.

| File | Strategy | Status | Blocking gate |
|---|---|---|---|
| [task-01-morpho-leverage.md](task-01-morpho-leverage.md) | Morpho Blue leverage | **Done** | — |
| [task-02-lending-router.md](task-02-lending-router.md) | Multi-venue lending router | **Done** | — |
| [task-03-pendle-fixed-rate.md](task-03-pendle-fixed-rate.md) | Pendle PT fixed-rate | **Blocked** | market-depth check failed 2026-08-11; category-wide, see `../07-next-wave.md` §C1 |
| [task-04-curve-lp.md](task-04-curve-lp.md) | Curve wstETH/ETH LP | **Superseded** | replaced by task-12 (no wstETH/ETH Curve pool exists) |
| [task-05-symbiotic.md](task-05-symbiotic.md) | Symbiotic collateral (V1) | **Done** | — |
| [task-06-composite.md](task-06-composite.md) | Composite meta-strategy | **Done** | — |
| [task-08-aave-v4.md](task-08-aave-v4.md) | Aave v4 adapter + e-mode leverage | **Paused** | Step 0 done 2026-08-13: Aave pays 0% on wstETH supply in *both* versions, v4 has no flash loan, carry negative. See `../../aave-v4-integration-notes.md` |
| [task-09-router-venue-pack.md](task-09-router-venue-pack.md) | Euler v2 / Spark / Fluid Lending adapters | Ready — **start here** | none, but see the wstETH-borrowability warning below |
| [task-10-fluid-smart-collateral.md](task-10-fluid-smart-collateral.md) | Fluid wstETH/ETH smart collateral | Ready | NFT gate checked 2026-08-13, clears |
| [task-11-reward-claims.md](task-11-reward-claims.md) | `RewardClaimable` incentive claiming | Ready | none |
| [task-12-balancer-lp.md](task-12-balancer-lp.md) | Balancer v3 wstETH/WETH LP | **Gated** | realised fee-APR check (in prompt) — may conclude "don't build" |

Background research for each lives in `../0X-*.md`. Tasks 01–06 come from `../00-overview.md`; tasks
08–12 come from the second research pass in [`../07-next-wave.md`](../07-next-wave.md) (2026-08-13).
The briefs are self-contained, so reading the research first is optional — but it carries the *why*,
including risks the brief only states as constraints.

There is no task-07: `07-next-wave.md` is the research pass those tasks derive from, and the numbering
is kept aligned with the proposal docs.

## How these were written

- **Blocking decisions are pre-resolved.** Every open question from the research that would stall an
  agent has a decision baked in, marked `DECIDED:`. Each says what was chosen and why, so you can
  override by editing one line instead of re-deriving the tradeoff.
- **Repo traps are inlined.** Two were found by reading source and are easy to get wrong:
  a deployed strategy ships **paused** with no role granted to unpause it, and the two existing
  strategies **disagree on storage layout** behind a proxy. Both appear in every brief.
- **Scope is bounded** with explicit non-goals, so an agent doesn't wander into keepers, monitoring,
  or mainnet deploy scripts you didn't ask for.

## Suggested order

`09 + 11 → 10 → 12` — with **08 paused** (was first; see below).

09 and 11 are small and independent; 11 makes the venues 09 adds quotable at *net* APR rather than
gross. 10 is the largest new strategy. 12 last, because its gate might say "don't build this" — as
04's correctly did.

### Why 08 is no longer first

It was ranked first as maintenance — v4 is live, our Aave integration is v3, doing nothing loses
ground. Step 0 (2026-08-13) undercut the premise. The full write-up is in
[`../../aave-v4-integration-notes.md`](../../aave-v4-integration-notes.md); the load-bearing finding is
that **a supply-only Aave venue earns structurally 0%, in v3 as much as in v4**, because wstETH is
collateral-only on Aave and the strategy's wstETH asset nets against its stETH-share debt. The v4
adapter's remaining value was a liquidity-migration hedge on a collateral slot whose only consumer
(leverage) is itself blocked — v4 ships no flash loan, and the carry is currently negative. Owner's
call: not worth building.

### ⚠️ Read this before task 09

The same test applies to every new lending venue: **check that wstETH is actually borrowable on the
target market before writing the adapter.** If it is not, the venue pays zero and the adapter is
decoration.

- **Spark (SparkLend) is an Aave v3 fork** and may well inherit the same collateral-only wstETH
  configuration. Verify `borrowingEnabled` on its wstETH reserve first — if it is off, drop Spark from
  the pack rather than shipping a zero-yield adapter.
- Euler v2 escrow vaults are explicitly collateral-only; 09 must target a *borrowable* wstETH vault,
  not an escrow one.
- Precedent for what a venue that actually earns looks like:
  [`MorphoVenueAdapter`](../../../src/strategy/adapters/MorphoVenueAdapter.sol) supplies wstETH as a
  market's **loan token**, so real borrowers pay for it.

The original order (`02 → 01 → 05 → 06 → 04`) is complete except for 04, which task-12 supersedes.

## Shared prerequisites (not yet task files)

- **Per-strategy minting caps** — a `StvStETHPool` change, not a strategy change, independently wanted
  by tasks 03, 05 and 06. Note the pool-*wide* variant was built once and deliberately reverted; keep
  these distinct. task-12 works around it with a strategy-local `maxTotalWsteth`.
- **A rate-aware entry gate for the leverage family.** `AaveLeverageStrategy` and
  `MorphoLeverageStrategy` currently gate only on a health-factor floor, so they will happily build
  leverage into a negative carry. As of Aug 2026 the unlevered spread is only ~+1.1pp, and **EIP-8363**
  (draft 2026-08-04) would drive staking yield to zero at a 50% staking ratio. Scope it once, across
  both strategies — `task-08-aave-v4.md` explicitly excludes it so it doesn't get built in halves.
