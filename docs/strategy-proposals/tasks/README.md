# Copy-paste task briefs

One file per strategy. **Each file is 100% prompt** — select all, paste into a new Claude Code
session opened in this repo. No preamble to strip.

| File | Strategy | Status | Blocking gate |
|---|---|---|---|
| [task-01-morpho-leverage.md](task-01-morpho-leverage.md) | Morpho Blue leverage | Ready | none |
| [task-02-lending-router.md](task-02-lending-router.md) | Multi-venue lending router | **Ready — start here** | none |
| [task-03-pendle-fixed-rate.md](task-03-pendle-fixed-rate.md) | Pendle PT fixed-rate | **Blocked** | market-depth check failed 2026-08-11 (see task file) |
| [task-04-curve-lp.md](task-04-curve-lp.md) | Curve wstETH/ETH LP | **Gated** | fee-vs-emissions data check (in prompt) |
| [task-05-symbiotic.md](task-05-symbiotic.md) | Symbiotic collateral (V1) | Ready | none |
| [task-06-composite.md](task-06-composite.md) | Composite meta-strategy | Ready | needs ≥2 children built first |

Background research for each lives in `../0X-*.md`. The briefs are self-contained, so reading the
research first is optional — but it carries the *why*, including risks the brief only states as
constraints.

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

`02 → 01 → 05 → 06 → 04`

02 first: lowest risk, and it builds the venue-adapter pattern that 06 reuses. 04 last because it's
gated on data that might say "don't build this." **03 is currently blocked** (its own market-depth
check, run 2026-08-11, failed — see its task file) and is dropped from the active order until
that's rechecked and passes.

## Shared prerequisite (not yet a task file)

Tasks 03, 05 and 06 each independently want **per-strategy minting caps** — a `StvStETHPool` change,
not a strategy change. None of them are blocked on it (each notes the workaround), but if you want it,
scope it once as its own task rather than three times.
