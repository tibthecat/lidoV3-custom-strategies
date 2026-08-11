# Task: implement `PendlePTStrategy` — fixed-rate wstETH via Pendle Principal Tokens

**STATUS: BLOCKED as of 2026-08-11 — do not start implementation.** Step 0 was run and failed the
depth bar; see the result logged at the end of that section. Re-run Step 0 before picking this task
back up, and only proceed if it passes.

Implement a new strategy for this repo that gives users a **fixed** wstETH-denominated yield by
buying Pendle Principal Tokens (PT) at a discount and holding to maturity.

Read `CLAUDE.md` first (it loads automatically). Background research, optional but useful:
`docs/strategy-proposals/03-pendle-fixed-rate.md`.

## Step 0 — verify the market exists and is deep enough. Do this before writing Solidity.

Pendle runs concentrated markets for major LSTs including wstETH, but I could not verify **current
pool depth or active maturities** from public sources, and depth determines both entry slippage and
whether early exit is viable at all.

Check `app.pendle.finance` for live PT-wstETH markets. Report back: which maturities are active, the
TVL/liquidity in each, and the implied fixed APY. **If there is no market with depth adequate for the
target TVL, stop and tell me — this strategy is not worth building without it.**

> **RESULT (checked 2026-08-11, chain 1 / Ethereum mainnet):** Two PT-wstETH markets exist.
> - **27 Aug 2026** expiry — 15 days left at check time; not viable, matures before/around when
>   implementation would finish.
> - **30 Dec 2027** expiry — 505 days left, the only one with runway. Total liquidity $3.47M, TVL
>   $3.83M, but **±10% price-impact depth was only $53,338** with **$0 24h volume**, and the market's
>   own UI showed a live "out of intended range, use limit orders" banner — normal AMM swaps were
>   already degraded. Implied fixed APY ~2.04%. For comparison, stablecoin PT markets on the same page
>   (AUSD, sUSDe, strUSD) had $8M–$89M of ±10% depth — two orders of magnitude more.
> - **Gate failed. Work stopped here — no Solidity was written.** Re-check `app.pendle.finance`
>   before resuming; either a new longer-dated wstETH market needs to launch with real liquidity, or
>   depth on the Dec 2027 market needs to grow substantially.

## Mechanism

Supply ETH → stv → mint wstETH → swap wstETH → PT-wstETH via the Pendle Router with a caller-supplied
`minPtOut`. The PT sits in the user's forwarder. At maturity, PT redeems **1:1 for wstETH** with no
market interaction and no slippage. Before maturity, exiting means selling PT back into the AMM at
whatever the market pays.

Buying PT below par locks a known APY: e.g. 1,000 PT bought at 0.917 redeeming at par is ~8.8%
annualised, fixed, if held to maturity.

The product framing: a user who mints wstETH against their stv is paying a *floating* liability and
receiving a *fixed* asset yield. That is a genuine rate view, and it is the only strategy in this
repo that offers one.

## Decisions already made — do not re-litigate

- `DECIDED:` **PT-wstETH only in v1.** Not PT-sUSDe. PT-wstETH is congruent — it redeems to the same
  asset the pool's debt is denominated in. A USD-denominated PT would redeem to USDe, requiring a swap
  back and carrying USD/ETH basis risk against the debt. PT-sUSDe is a possible later deployment of
  the same contract with a lower cap; out of scope here.
- `DECIDED:` **One deployment per maturity.** The market address is immutable, set at construction.
  **No rollover machinery in v1** — at expiry the position redeems to idle wstETH in the forwarder and
  the user decides what to do next. Rolling users automatically would silently change each user's
  fixed rate and re-charge entry slippage, which is a decision users must consent to.
- `DECIDED:` **`wstethOf` returns PT balance at par** (i.e. maturity value), not a live AMM quote.
  This keeps the contract oracle-free, consistent with `AaveStrategy`'s stated aversion to on-chain
  price dependencies. Expose a separately-named `previewRedeemWsteth()` that *does* query the AMM,
  clearly marked UI-only and non-authoritative. **Document loudly in the contract header that
  `wstethOf` is a maturity value and overstates pre-maturity redeemable value.**
- `DECIDED:` **Early exit gets its own pausable feature** (`EARLY_EXIT_FEATURE`), separate from
  supply, so an admin can disable pre-maturity selling in a liquidity crisis without freezing
  maturity redemptions. This also makes the risk explicit in the ABI.

## Repo conventions you must follow

- Solidity 0.8.30, Foundry. Run `forge fmt` before finishing — CI runs `forge fmt --check`.
- Unit tests: `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/pendle/*' -vvv`
- `SCREAMING_CASE` immutables/constants are intentional (`foundry.toml [profile.lint]` disables the
  mixed-case lints). Do not "fix" them.
- On Windows, run everything under WSL2.
- `src/strategy/AaveStrategy.sol` is the fully-commented reference. Match its habit of documenting
  design decisions inline.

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
4. **Pre-maturity exit can return less wstETH than was minted as debt.** The pool's debt is in stETH
   shares; if PT is sold at a discount, proceeds may not cover it and the shortfall hits the user's
   stv principal. The contract cannot prevent this — **document it in the header and demonstrate it in
   the test suite** (see tests).
5. `StrategyCallForwarder` has no callback hooks and no `onERC721Received` / `onERC1155Received`.
   Confirm the Pendle Router only ever transfers plain ERC20s to the recipient.
6. Only the strategy proxy is allowlisted on the pool (`Factory.sol:629`); `_checkAllowList` guards
   only `_deposit` (`AllowList.sol:86`), so forwarders calling `mintWsteth` work unallowlisted.
7. Watch the 24KB contract size limit — Pendle's router structs are chunky, so keep interfaces minimal
   and encode only what you call.

## Scope — build this

**Interfaces** — `src/interfaces/pendle/`:
- `IPendleRouter.sol` — `swapExactTokenForPt`, `swapExactPtForToken`, `redeemPyToToken`, plus the
  minimal `ApproxParams` / `TokenInput` / `TokenOutput` / `LimitOrderData` structs. **Keep these
  minimal** — only encode what you actually call.
- `IPendleMarket.sol` — `readTokens()`, `expiry()`, `isExpired()`.
- `IPendlePrincipalToken.sol` — ERC20 + `expiry()`, `isExpired()`.

**Contracts:**
- `src/strategy/PendlePTStrategy.sol` — implements `IStrategy`, inherits `AllowList`,
  `FeaturePausable`, `StrategyCallForwarderRegistry`.
  Immutables: `POOL`, `WSTETH`, `PENDLE_ROUTER`, `PENDLE_MARKET`, `PT`, `EXPIRY`.
  Features: `SUPPLY_FEATURE` + `EARLY_EXIT_FEATURE`.
  The constructor should assert that the market's underlying resolves to wstETH — cheap, and catches
  wiring the wrong market at deploy time.
- `src/factories/PendlePTStrategyFactory.sol` — mirror `src/factories/AaveStrategyFactory.sol`.
  `STRATEGY_ID = keccak256("strategy.pendle-pt.v1")`;
  `deployBytes = abi.encode(bool allowListEnabled, address market)`.

**Key signatures:**
```solidity
supply(address referral, uint256 wstethToMint, bytes params) payable returns (uint256 stv);
  // params: abi.encode(uint256 minPtOut, ApproxParams approx)
requestExitByWsteth(uint256 wsteth, bytes params) returns (bytes32 requestId);
  // params: abi.encode(uint256 minWstethOut)
  //  - post-expiry: redeemPyToToken — synchronous, exact, no slippage
  //  - pre-expiry:  swapExactPtForToken with minWstethOut; requires EARLY_EXIT_FEATURE active
finalizeRequestExit(bytes32 requestId);   // bookkeeping, AaveStrategy precedent
ptBalanceOf(address user) view returns (uint256);
wstethOf(address user) view returns (uint256);           // PT at par — maturity value
previewRedeemWsteth(address user) view returns (uint256); // live AMM quote, UI-only
isExpired() view returns (bool);
```
`burnWsteth`, `requestWithdrawalFromPool`, `stvOf`, `mintedStethSharesOf` and
`remainingMintingCapacitySharesOf` are near-verbatim copies from `AaveStrategy`.

## Tests required

`test/unit/pendle/` with `MockPendleRouter`, `MockPendleMarket` and `MockPT` in `test/mocks/`. The
mocks need a **settable PT price** and a **togglable expiry** so both exit branches are reachable.
Cover:

- entry `minPtOut` slippage floor reverts correctly
- **post-expiry redemption is exactly 1:1** — assert no slippage
- **pre-expiry sale at a discount produces a shortfall, and it is observable**: assert the user cannot
  `burnWsteth` the full minted amount afterwards. This is the case most likely to surprise in
  production and demonstrates constraint 4.
- `EARLY_EXIT_FEATURE` paused → pre-expiry exit reverts, post-expiry redemption still works
- expiry boundary behaviour (exactly at `EXPIRY`)
- `wstethOf` vs `previewRedeemWsteth` diverge pre-maturity and converge at maturity
- exit idempotency, pause gating, and that a freshly-initialized strategy is paused

Plus `test/integration/pendle.test.sol` on a forked mainnet against a live wstETH market.

## Acceptance criteria

- Step 0 completed and reported before Solidity was written.
- `forge build` clean, `forge fmt --check` clean.
- `FOUNDRY_PROFILE=test forge test --match-path 'test/unit/pendle/*'` all green.
- Contract under 24KB.
- Contract header documents: `wstethOf` is a maturity value; pre-maturity exit can be short against
  the debt; there is no rollover.
- Deploy README includes a **maturity runbook**: what happens at expiry, who redeems, what the user
  must do. This is a required deliverable, not documentation polish.

## Non-goals — do not build these

- Rollover machinery, or any keeper that moves users to the next maturity.
- PT-sUSDe or any non-wstETH market.
- YT (yield token) exposure of any kind.
- Pendle LP provision.
- Per-strategy minting caps. (A lower cap would be prudent given constraint 4, but it is a
  `StvStETHPool` change scoped separately. Note the desire in the header; do not implement it.)
- Mainnet deploy configs.

## Ask me before proceeding if

- Step 0 shows inadequate depth, or no active wstETH maturity.
- The Pendle Router requires the recipient to implement a callback or receive a non-ERC20
  (constraint 5).
- Encoding the router structs pushes the contract near 24KB.
