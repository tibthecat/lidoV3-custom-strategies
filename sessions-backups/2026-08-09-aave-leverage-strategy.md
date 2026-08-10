# Handoff — Aave leveraged-loop strategy (Phase 3)

**Date:** 2026-08-09
**Branch:** `test/aave-strategy-coverage` (identical to `master` — both at `84f9f15`)
**Remote:** `origin/master` is at `3e0e8fa`, **8 commits behind**. Nothing has been pushed.

---

## 1. Read these first

- [src/strategy/AaveLeverageStrategy.sol](../src/strategy/AaveLeverageStrategy.sol) — contract-level
  NatSpec carries five numbered design decisions. Read them before changing anything; they explain
  *why*, not just what.
- [src/scenarios.md](../src/scenarios.md) — the pool's own accounting/withdrawal scenarios. Its final
  heading, **"What if strategy returns not enough stETH"**, is empty and is precisely the question
  this strategy raises. Still unanswered.
- [CLAUDE.md](../CLAUDE.md) § "Invoking WSL from a Windows shell" — you will not be able to run
  anything without this.

## 2. Running things (Windows host)

`forge` is **not** on the Windows PATH. It lives in WSL at `~/.foundry/bin`, which `foundryup` adds
via `~/.bashrc` — a file non-interactive shells never source. So `wsl bash -c` and `wsl bash -lc`
both report Foundry as missing. Export the path explicitly:

```bash
wsl -e bash -c 'export PATH=$HOME/.foundry/bin:$HOME/.local/bin:$PATH; cd /mnt/e/dev/tibthecat/lidoV3/lidoV3-custom-strategies; just test-unit'
```

Gotchas: the repo is at `/mnt/e/...` (lowercase drive letter); prefix with `set -f` whenever an
argument contains a glob (bash expands `--match-path test/unit/aave-leverage/*` into a file list
before forge sees it); and PowerShell mangles nested quotes and parentheses — for anything with a
pipeline, write a `.sh` file and run that instead.

**`just` lives at `/snap/bin/just`, not `~/.local/bin`.** It was installed via snap on this
machine, so the PATH export the earlier draft suggested (`.foundry/bin:.local/bin`) still reports
`just: command not found`. Use `.foundry/bin:/snap/bin:.local/bin`:

```bash
wsl -e bash -c 'export PATH=$HOME/.foundry/bin:/snap/bin:$HOME/.local/bin:$PATH; cd /mnt/e/dev/tibthecat/lidoV3/stVault_strategies/vaults-wrapper; just test-unit'
```

(Also note the repo path is `.../stVault_strategies/vaults-wrapper`, not the
`lidoV3-custom-strategies` in the older example above.)

## 3. What was decided (do not re-litigate without reason)

| # | Decision | Choice | Rationale |
|---|----------|--------|-----------|
| 1 | Custody / borrower model | Shared strategy + per-user `StrategyCallForwarder` + credit delegation | Keeps the user's pool position and Aave position in one contract. The alternative (per-user ERC-1167 clone, Chorus One's model) removes delegation but splits each user across two contracts and complicates upgrades. |
| 2 | Delegation scope | **Per transaction, exact amount** | At rest a forwarder has zero borrow authority. Matters because the strategy is behind an upgradeable proxy. |
| 3 | Exit paths | Both; **express (flash loan + swap) first**, patient shelved | See §6 — patient turned out to be an N-round loop with a stranding trap, not a two-phase flow. |
| 4 | `wstethOf()` under debt | **Gross**, documented, plus a caller-priced `netWstethOf` | Netting on-chain requires Aave's CAPO oracle — the one that misfired in March 2026. |

## 4. Commits made this session (all on top of `3e0e8fa`)

```
84f9f15  Add a mainnet-fork integration test for the leveraged Aave strategy
bcbde41  Opt leverage forwarders into Aave E-Mode
5a68bfa  Scope Aave borrow delegation to a single transaction
b27d888  Document how to invoke Foundry inside WSL from a Windows shell
398962c  Document prerequisites and first-time setup in the README
9fc3117  Harden the Aave mocks with real health-factor and LTV gates
d51ae50  Repay Aave debt before releasing collateral in the leveraged unwind
d088cac  Add unit test coverage for the Aave strategies   <- pre-existing, from a parallel task
```

**Verified:** `just test-unit` → 730 passed, 0 failed, 102 skipped. `forge build` clean.
`forge fmt --check` clean on every file touched.

**Not verified:** the mainnet fork test in `84f9f15` has **never been run** (see §5).

## 5. DONE — fork test run and passing (2026-08-10)

`test/integration/aave-leverage.test.sol` was run against a mainnet fork and **all 5 tests passed**,
with no code changes needed. Locator `0xC1d0b3DE6792Bf6b4b37EccdcC24e45978Cfd2Eb`; Infura mainnet
RPC in `.env.mainnet.local` (gitignored).

```bash
just -E .env.mainnet.local test-integration aave-leverage.test.sol
# 5 passed; 0 failed; 0 skipped  (finished in ~74s)
```

The one that mattered — `testAaveBlocksCollateralTransferWhileInDebt` — passed against the *real*
Aave v3 market, confirming Aave genuinely rejects moving aTokens out of an indebted account. So the
repay-before-release reorder in `d51ae50` was solving a real problem, not a fixture artefact.
`AAVE_EMODE_CATEGORY_ID` default (1) held and leverage sizes needed no adjustment.

## 6. Then: the remaining work, in order

1. **`previewUnwind` / `netWstethOf`** — ✅ DONE (2026-08-10, commit `3e758a9`). Both views added to
   [AaveLeverageStrategy.sol](../src/strategy/AaveLeverageStrategy.sol) with unit coverage in
   [Views.test.sol](../test/unit/aave-leverage/Views.test.sol).
   - `netWstethOf(user, wethPerWstethWad)` — gross collateral minus debt-in-wstETH, floored at zero,
     debt leg rounded up. Price is a caller-supplied param (design notes 1 & 4), not oracle-read.
   - `previewUnwind(flashBorrowWethForRepay, wethPerWstethWad, maxSlippageBps)` → returns
     `(wstethToSwapForRepay, minWethOutFromSwap)`. **Scope decision:** it sizes only the *swap leg*,
     taking the repay amount as an input rather than computing the whole unwind from position state.
     Rationale: how much debt to clear and how much collateral to pull are the user's risk choices;
     the genuinely-hard, error-prone bit is converting a repay amount → swap size + floor at a given
     price/slippage, and that is what the helper removes. `maxSlippageBps` means *total* swap cost
     (DEX/adapter fee + market impact); `minWethOutFromSwap` is exactly the flash-loan owed. Pass
     `debtWethOf(user)` for a full unwind. A test drives a real full unwind from its output alone.
   - **Note for item 2 below:** because the swap is exact-input and sized for worst-case slippage,
     previewUnwind's recommended params *intentionally over-recover WETH* on good execution — so the
     WETH-sweep gap is now the natural next thing to close.
2. **WETH sweep** — ✅ DONE (2026-08-10, commit `b91cc9d`). The unwind now sweeps any WETH balance
   left in the strategy back to the forwarder, right after the existing wstETH sweep at the end of
   `requestExitByWsteth`. Chose a full-balance sweep over threading `repay`'s return value: it
   covers *both* stranding sources (over-borrow where Aave's repay caps at the debt, and the
   over-recovering swap from item 1) in one line, and the strategy holds no WETH of its own between
   transactions so the whole balance is this exit's. Tested in
   [Exit.test.sol](../test/unit/aave-leverage/Exit.test.sol)
   (`test_RequestExit_UnwindSweepsOverRecoveredWethToForwarder`).
3. **A production `ISwapAdapter`** — only `MockSwapAdapter` exists (fixed rate, test-only). Required
   before any deployment and the largest new audit surface. Needs real slippage/MEV protection.
4. **Deploy scripts + config** — ✅ DONE (2026-08-10, commit `7b8cf97`). The
   `AaveLeverageStrategyFactory` contract already existed; what was missing was the way to deploy
   it and a pool using it. Added, mirroring the plain-Aave path:
   - [DeployAaveLeverageStrategyFactory.s.sol](../script/DeployAaveLeverageStrategyFactory.s.sol) —
     deploys the factory from its market-level immutables (Aave pool, aToken, WETH, debt-WETH, swap
     adapter, E-Mode category via `AAVE_EMODE_CATEGORY_ID`, default 1), records
     `aaveLeverageStrategyFactory` into the pool-factory JSON, carrying forward the base factories
     plus the mellow and plain-aave entries.
   - [DeployAaveLeverageStrategy.s.sol](../script/DeployAaveLeverageStrategy.s.sol) — two-phase
     start/finish pool deploy. Differs from `DeployAaveStrategy` only in the strategy `deployBytes`:
     `(bool allowListEnabled, uint256 minHealthFactorWad)`. Validates the floor exceeds 1e18,
     matching the strategy's constructor guard. Env: `AAVE_LEVERAGE_POOL_PARAMS_JSON`, `DEPLOY_MODE`.
   - [config/hoodi-aave-leverage.json](../config/hoodi-aave-leverage.json) — params template;
     `strategyFactory` is the zero placeholder, fill from the factory deploy output.
   - `justfile`: `deploy-aave-leverage-strategy-factory` + `deploy-aave-leverage-pool[-start|-finish]`.
   - **Not yet run on-chain.** Scripts compile and are fmt-clean; not exercised against a live
     factory (needs a deployed `Factory` + a real/mock Aave market + swap adapter address). The
     swap-adapter address in particular waits on item 3.
5. **Patient unwind** — deliberately shelved, see below.

## 7. Open questions

**The patient unwind is not a two-phase flow.** This was verified by reading
`WithdrawalQueue._requestWithdrawal` → `StvStETHPool._transferWithLiability`. Good news: rebalancing
moves the *liability record* plus stv to the queue and touches no wstETH token, so a user can shed
pool liability while their wstETH is locked in Aave. But the queue only pays out
`assets − liability`, i.e. their equity on the pool side, which is not enough to clear the Aave
debt. Breaking the circularity without a DEX takes ~3 queue round-trips, each gated by
`MIN_WITHDRAWAL_DELAY_TIME_IN_SECONDS` plus finalization and a fresh oracle report.

The non-obvious rule: **never shed more pool liability than you still need to burn the collateral
you have yet to withdraw.** `burnWsteth` is the only free conversion (collateral → liability
reduction, no cash). Clear the liability too early and returned wstETH has nowhere to go — the user
is stranded mid-unwind, still owing Aave, with a DEX as the only way out.

Unresolved if patient mode is revived:
- Who drives the rounds — user or keeper?
- What state persists between rounds?
- **Abandonment**: a user does round 1 and walks away, partially deleveraged with interest accruing.
  Permissionless "continue"? Express bailout? Nothing? This is the failure mode that will happen.
- The `IStrategy` `requestExitByWsteth` → `finalizeRequestExit` shape is one wait; this is three.

**Minting capacity saturates with size.** In the unit fixture, a 1 ETH borrow mints 0.68 wstETH but
a 7 ETH borrow mints only 2.04 — so larger borrows *worsen* the collateral ratio. This caps
achievable leverage independently of E-Mode. If it reflects the real pool, it constrains the
product. Confirm against a real market before sizing anything. (It also made a
"crosses the LTV boundary" test a fixture artefact; that test was abandoned in favour of asserting
risk parameters and borrowing power directly.)

**`forge fmt --check` fails repo-wide** on files nobody has touched, e.g.
`src/factories/AaveStrategyFactory.sol`. Cause: `core.autocrlf=true` checks files out with CRLF and
`forge fmt` wants LF. Same root cause as the ~2400 phantom "modified" entries in `git status`. CI
runs this check. Not investigated — separate from this work, and `.gitattributes` was left alone.

**`scenarios.md`'s empty "What if strategy returns not enough stETH"** should be filled in with the
decision-4 caveat: under leverage, `wstethOf` reports gross collateral and overstates what a user
can actually hand back.

## 8. Context worth having

**Chorus One's implementation is public but abandoned.**
[ChorusOne/vaults-wrapper](https://github.com/ChorusOne/vaults-wrapper) — a fork of
`lidofinance/vaults-wrapper` (same ancestor as this repo, older `Wrapper.sol` generation).
`src/MorphoLoopedStrategy.sol` was written 11–13 Nov 2025 and untouched since; 19 commits, 1 star.
Useful signals: they deliberately moved *away from* flash loans to Morpho's supply/repay callbacks
(Aave has no equivalent, so our flash loan is forced, not chosen); they never swap on either leg,
minting and burning natively through the Dashboard; and they use a per-user ERC-1167 clone so no
credit delegation exists. Their no-swap exit is **not** portable here — it bypasses the wrapper's
per-user minting-capacity accounting, which is safe only for their single-user vault. Their code
also has no access control, no reentrancy guards, no pause, no slippage protection, and never
queries the oracle it stores.

**The Aave market is real, not theoretical.** wstETH is the third-largest collateral on Aave
(Oct 2025), E-Mode exists for correlated WETH/wstETH, and there is a dedicated Prime instance
(formerly the Lido market) tuned for this loop. Aave has no per-pair markets like Morpho Blue —
wstETH is a reserve you supply, WETH one you borrow, and E-Mode is the configuration tying them,
which is why `setUserEMode` is a prerequisite rather than a tuning knob.

**March 2026 CAPO incident** — Aave's correlated-asset oracle ran a 2.85% error on exactly this
pair and force-liquidated 34 E-Mode positions worth $27M. The realistic failure mode is an oracle
misconfiguration, not a wstETH depeg, and it hits E-Mode loops hardest. `MIN_HEALTH_FACTOR_WAD`
needs headroom above ~3% of *oracle* error, not just market movement.

**Two liquidation surfaces, not one.** Aave health factor *and* the pool's own reserve-ratio /
forced-rebalance / loss-socialization machinery in `StvStETHPool`. A vault underperformance event
burns user stv while Aave sees nothing (the collateral is aWSTETH, unaffected). A user can be wiped
out on the pool side with a healthy Aave position. No view, invariant, or test covers this;
`test/solvency/` exists (currently Mellow only) and would be the place.
